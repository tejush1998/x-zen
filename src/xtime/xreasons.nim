# x-time "Why they think this" panel on tweet pages: the tweet + a sample of its
# replies → the claim, the main pushback and LLM-written searches limited to the
# author's own posts (from:author, replies included) → pooled results → the LLM
# picks the author's tweets that back the claim, each labelled with the kind of
# reason it gives, plus the replies that would prove it wrong.
# The panel shows the real tweets; the LLM only writes the labels and notes.
# Runs in the background per tweet id; /api/reasons polls a run's progress.
# Runs live in memory, so a restart forgets them.
import std/[json, asyncdispatch, strutils, tables, sets, options, times, algorithm, sequtils]
from std/unicode import runeLen, runeSubStr
import karax/vdom
import ".."/[types, api, query, formatters]
import ../views/tweet
from ../auth import readyIn, requestsLeft
from ../consts import graphSearchTimeline
from ./xllm import callLlmChat
from ./xconfig import ReasonsOpts, LlmProvider
from ./xstore import XStore, epochMs, getTweetReasons, setTweetReasons

type
  ReasonSearch* = object
    label*: string
    query*: Query
    retried*: string      # the narrower query run after this one found nothing
    count*: int
    done*: bool
    error*: string

  ReasonPick* = object
    tweet*: Tweet
    kind*: string         # evidence | source | mechanism | answers | endorsed | against
    note*: string

  ReasonsRun* = ref object
    tweetId*: string
    author*: string
    status*: string       # running | done | error
    stage*: int           # 0 reading, 1 writing searches, 2 searching, 3 picking, 4 finished
    replies*: int
    claim*, challenge*, test*: string
    subjects*: seq[string]
    searches*: seq[ReasonSearch]
    picks*: seq[ReasonPick]     # the author's reasons, in kind order
    against*: seq[ReasonPick]   # replies that would prove the claim wrong
    endorsed*: HashSet[int64]   # pool posts by others that the author retweeted
    poolSize*: int
    recent*: int          # of poolSize, posts from the author's Replies tab
    error*: string
    saved*: bool          # stored in SQLite (tweet_reasons)
    startedAt*, finishedAt*: int64

const
  maxRuns = 100
  maxRecent = 40  # most of the author's latest posts the picking LLM call reads
  maxFound = 50   # most search results it reads, the most-liked first
  candClip = 400  # characters of each candidate the picking LLM call reads
  # the order the panel shows the kinds in
  reasonKinds = ["evidence", "source", "mechanism", "answers"]
  maxEndorsed = 3 # most retweeted posts shown
  maxRetries = 1  # searches that found nothing and run again narrower, per run
  operatorPrefixes = ["filter:", "min_faves:", "min_retweets:", "min_replies:",
    "lang:", "since:", "until:", "from:", "to:", "include:"]

var
  reasonsOpts: ReasonsOpts
  reasonsStore: XStore
  runs = initTable[string, ReasonsRun]()
  runOrder: seq[string]

proc initReasons*(opts: ReasonsOpts; store: XStore) =
  reasonsOpts = opts
  reasonsStore = store

# ---------------------------------------------------------------- text helpers

proc clip(s: string; n: int): string =
  if s.runeLen > n: s.runeSubStr(0, n) else: s

proc plainText(t: Tweet): string =
  stripHtml(t.text).strip()

proc replyText(t: Tweet): string =
  ## Reply text without the leading "@a @b" mentions.
  result = plainText(t)
  while result.startsWith("@"):
    let sp = result.find({' ', '\n'})
    if sp < 0: return ""
    result = result[sp + 1 .. ^1].strip(trailing = false)

proc fullText(t: Tweet): string =
  ## What the LLM reads for one tweet: its text, what it quotes, and its link card.
  result = replyText(t)
  if t.quote.isSome and not t.quote.get.isNil:
    let q = t.quote.get
    result &= "\n[quoting @" & q.user.username & ": " & plainText(q).clip(400) & "]"
  if t.card.isSome:
    let c = t.card.get
    if c.title.len > 0: result &= "\n[link: " & c.title.clip(200) & "]"
  if t.media.len > 0 and result.len == 0: result = "[image only]"

proc cleanKeywords(q: string): string =
  ## Drop operators the LLM adds anyway; from:/since: are added here.
  var words: seq[string]
  for w in q.splitWhitespace():
    let bare = w.strip(trailing = false, chars = {'-'}).toLowerAscii()
    var isOperator = false
    for p in operatorPrefixes:
      if bare.startsWith(p): isOperator = true
    if not isOperator and not w.startsWith("@"): words.add w
  words.join(" ").clip(120)

proc cleanError(msg: string): string =
  ## One line, without the async traceback Nim appends to re-raised errors.
  msg.split("\nAsync traceback:")[0].splitWhitespace().join(" ").clip(300)

proc idStr(n: JsonNode): string =
  if n.isNil: ""
  elif n.kind == JString: n.getStr()
  elif n.kind == JInt: $n.getBiggestInt()
  else: ""

proc firstTerm(q: string): string =
  ## The first OR group, quoted name or word of a search: what a search that
  ## found nothing is retried with.
  let q = q.strip()
  if q.len == 0: return ""
  if q[0] in {'(', '"'}:
    let close = q.find(if q[0] == '(': ')' else: '"', 1)
    if close > 0: return q[0 .. close]
  let sp = q.find(' ')
  if sp > 0: q[0 ..< sp] else: q

let searchReq = ApiReq(cookie: ApiUrl(endpoint: graphSearchTimeline),
                       oauth: ApiUrl(endpoint: graphSearchTimeline))

proc searchLimitMsg(): string =
  ## Why X search can't take a whole run right now, or "" if it can: the
  ## run's searches plus one retry, without dipping under the floor the
  ## session pool keeps (so Recommended and site search still work).
  let need = reasonsOpts.searches + 1
  let wait = readyIn(searchReq)
  if wait < 0: return "No X sessions loaded; check sessions.jsonl and restart"
  let (left, resetIn) = requestsLeft(searchReq)
  if wait == 0 and left >= need: return ""
  let mins = (max(wait, resetIn) + 59) div 60
  "X search limit: " & $left & " searches left and this needs " & $need &
    "; try again in about " & $max(mins, 1) & " min"

# ---------------------------------------------------------------- prompts

proc planPrompt(searches: int): string =
  """You help a reader understand WHY the author of an X (Twitter) post believes what the post says, by finding the author's own earlier posts that give the reasons.
You get the post, what it quotes or links, the thread before it, a sample of replies, and the author's latest posts (to learn the words they use).
Return:
- "subjects": 6-10 CONCRETE things the author's argument depends on, most important first: places, assets, markets, organisations, people, physical objects, named data series. Think about what has to be true for the claim to hold and what the author would have posted about before reaching it, not just what the post mentions. Write each the way the author writes it (check their latest posts: e.g. "UST" not "Treasuries" if that is their word).
  Good: Hormuz, tankers, drones, pipeline, SPR, inventories, Bessent, yields, freight, Yanbu.
  Bad (abstract or meta words, never subjects): balances, reality, thesis, outlook, narrative, hegemon, situation, prices, war, impact. Also never dates or quarter codes (1q27, 2027, December).
- "searches": exactly $1 X searches over the AUTHOR'S OWN posts (from:author is added for you), built from "subjects". Between them, cover:
  * the facts on the ground behind the claim;
  * the cause-and-effect chain the author believes follows from it;
  * the evidence against the claim (including the strongest objection in the replies), so the author's answers to it turn up.
Search rules:
- X requires EVERY term in a search, so each search is ONE subject, or an OR group of 2-4 subjects that mean similar things: e.g. Hormuz | (tankers OR shipping OR freight) | (pipeline OR pipelines OR Yanbu) | (yields OR UST).
- At most one extra word outside the OR group, and only when the subject alone is too broad (e.g. (yields OR UST) oil).
- Each search must use different subjects; no word may appear in two searches.
- "double quotes" only around multi-word names. No @handles, hashtags, or operators such as from:, since: or min_faves:.
- "label": 2-4 words naming the angle, shown to the reader.
Respond with ONLY a JSON object: {"subjects": ["..."], "searches": [{"label": "...", "query": "..."}]}""" % [$searches]

proc pickPrompt(picks: int): string =
  """You show a reader the reasons behind an X (Twitter) post, using the author's own earlier posts.
You get the post, what it quotes or links, the thread before it, the replies, and candidate posts by the same author.
First write:
- "claim": the post's central claim in one plain sentence, with the specifics a reader needs (what, which direction, by when). If the post reacts to a headline or another post, say what that is. Call the author "the author", never by name.
- "challenge": the strongest objection in the replies, in one sentence ("" if the replies raise none).
- "test": one sentence naming what would show the claim wrong, concretely and checkably (a price, a date, an event).
Then pick up to $1 candidates that best explain WHY the author believes the claim. Label each with exactly one kind:
- "evidence": a concrete fact or observation on the ground (events, data, what is happening) that supports the claim.
- "source": what people close to the matter tell the author (insiders, operators, officials, people in the industry), especially when it rules out an obvious objection.
- "mechanism": an explicit cause-and-effect chain the author believes, ideally with numbers (X leads to Y leads to Z).
- "answers": the author explaining why evidence that seems to contradict the claim (e.g. a price move, an official statement, the challenge) is misleading.
Candidates with "retweeted_from" are posts by someone else that the author retweeted, so they show what the author agrees with. Pick one (at most $2) only when it gives a reason more fully or more concretely than the author's own posts do; label it with the kind of reason it gives.
Never pick posts that are only jokes, sarcasm, mockery, slogans, general scepticism of officials, or self-promotion; a post must carry a reason. A quote-tweet counts when the author's comment plus what it quotes makes the point.
Prefer specific posts over vague ones, and cover different kinds and different facts rather than repeating one point. Fewer good picks beat padding.
"note": one short sentence (max ~20 words) on how this post supports the claim. Do not restate the post.

Also pick up to 3 REPLIES (from "replies", by id) that make the best substantive case AGAINST the claim — data, a counter-mechanism, a fact the author ignores. Check the direction: a reply whose data actually supports the claim (e.g. tight supply when the claim is that prices will rise) is NOT against it. Skip insults, one-liners and replies that agree. "note": one sentence on the counter-argument.
Respond with ONLY a JSON object: {"claim": "...", "challenge": "...", "test": "...", "picks": [{"tweet_id": "...", "kind": "...", "note": "..."}], "against": [{"tweet_id": "...", "note": "..."}]}""" % [$picks, $maxEndorsed]

proc postContext(focal: Tweet; before: seq[Tweet]; replies: seq[Tweet]): JsonNode =
  var thread = newJArray()
  for t in before:
    thread.add %*{"author": t.user.username, "text": fullText(t).clip(500)}
  var rs = newJArray()
  for r in replies:
    rs.add %*{"id": $r.id, "author": r.user.username, "text": fullText(r).clip(400)}
  let date = if focal.time.isInitialized: focal.time.utc.format("yyyy-MM-dd") else: ""
  %*{"post": {"author": focal.user.username, "date": date, "text": fullText(focal)},
     "thread_before": thread, "replies": rs}

# ---------------------------------------------------------------- pipeline

proc authorsPost(run: ReasonsRun; t: Tweet; author: string; focal: Tweet): Tweet =
  ## The post a search or timeline result stands for, or nil to skip it: the
  ## author's own post, or for the author's retweet the original post (marked
  ## in run.endorsed). A retweet's date is the original's, so it is kept even
  ## when the retweet came after the viewed tweet only if the original is older.
  if t.isNil or t.id == 0 or t.isAd or not t.available: return nil
  if t.user.username.toLowerAscii != author.toLowerAscii: return nil
  var post = t
  if t.retweet.isSome:
    post = t.retweet.get
    if post.isNil or post.id == 0 or not post.available or post.id == focal.id: return nil
  elif t.pinned or t.id == focal.id: return nil
  if fullText(post).len == 0: return nil
  # nothing posted after the viewed tweet: those can't be its reasons
  if focal.time.isInitialized and post.time.isInitialized and post.time > focal.time: return nil
  if t.retweet.isSome: run.endorsed.incl post.id
  post

proc recentPosts(run: ReasonsRun; focal: Tweet; pages: int): Future[seq[Tweet]] {.async.} =
  ## The author's latest posts and replies (their Replies tab) from before the
  ## viewed tweet. Uses the profile timeline's rate limit, not search's, and
  ## catches recent replies that no keyword search would find.
  let me = focal.user.username.toLowerAscii
  var
    cursor = ""
    seen: HashSet[int64]
  for page in 0 ..< pages:
    let prof = await getGraphUserTweets(focal.user.id, TimelineKind.replies, cursor)
    for chain in prof.tweets.content:
      for raw in chain:
        let t = authorsPost(run, raw, me, focal)
        if t.isNil or t.id in seen: continue
        seen.incl t.id
        result.add t
        if result.len >= maxRecent: return
    let next = prof.tweets.bottom
    if next.len == 0 or next == cursor: break
    cursor = next

proc chat(systemPrompt, userContent: string): Future[JsonNode] {.async.} =
  ## callLlmChat against each configured provider in order until one answers.
  var failures: seq[string]
  for p in reasonsOpts.providers:
    try:
      return await callLlmChat(p.model, p.baseUrl, p.apiKeyEnv,
        systemPrompt, userContent, p.timeoutMs, p.reasoningEffort, extraBody = p.extraBody)
    except CatchableError as e:
      let msg = cleanError(e.msg)
      echo "[xtime] reasons: ", p.name, " (", p.model, ") failed: ", msg
      failures.add p.name & ": " & msg
  raise newException(ValueError, "All LLM providers failed — " & failures.join(" | "))

proc planSearches(run: ReasonsRun; ctx: JsonNode; recent: seq[Tweet];
    author, since: string) {.async.} =
  var ctx = ctx.copy
  var latest = newJArray()
  for t in recent:
    latest.add %fullText(t).clip(160)
    if latest.len >= 25: break
  ctx["author_latest_posts"] = latest
  let parsed = await chat(planPrompt(reasonsOpts.searches), $ctx)
  echo "[xtime] reasons plan: ", ($ctx).len, " chars in"
  for sj in parsed{"subjects"}.getElems():
    let w = sj.getStr().strip()
    if w.len > 0 and run.subjects.len < 12: run.subjects.add w
  var seen: HashSet[string]
  for s in parsed{"searches"}.getElems():
    let keywords = cleanKeywords(s{"query"}.getStr())
    if keywords.len == 0 or keywords.toLowerAscii in seen: continue
    seen.incl keywords.toLowerAscii
    var label = s{"label"}.getStr().strip()
    if label.len == 0: label = keywords
    # Replies stay in: much of the reasoning is in replies.
    run.searches.add ReasonSearch(label: label,
      query: Query(kind: QueryKind.top, text: keywords, fromUser: @[author],
                   since: since))  # retweets included: what they endorse counts
    if run.searches.len >= reasonsOpts.searches: break
  if run.searches.len == 0:
    raise newException(ValueError, "LLM returned no usable searches")

proc pickReasons(run: ReasonsRun; ctx: JsonNode; pool: seq[Tweet];
    replies: seq[Tweet]) {.async.} =
  var ctx = ctx.copy
  var cands = newJArray()
  for t in pool:
    cands.add %*{"id": $t.id,
      "date": (if t.time.isInitialized: t.time.utc.format("yyyy-MM-dd") else: ""),
      "text": fullText(t).clip(candClip), "likes": t.stats.likes}
    if t.id in run.endorsed:
      cands[^1]["retweeted_from"] = %t.user.username
  ctx["candidates"] = cands
  let parsed = await chat(pickPrompt(reasonsOpts.picks), $ctx)
  echo "[xtime] reasons pick: ", ($ctx).len, " chars in"
  run.claim = parsed{"claim"}.getStr().strip()
  run.challenge = parsed{"challenge"}.getStr().strip()
  run.test = parsed{"test"}.getStr().strip()
  if parsed{"picks"}.isNil or parsed{"picks"}.kind != JArray:
    raise newException(ValueError, "LLM response has no \"picks\" array")

  var byId: Table[string, int]
  for i, t in pool: byId[$t.id] = i
  var used: HashSet[string]
  var chosen: seq[ReasonPick]
  for p in parsed{"picks"}:
    let id = idStr(p{"tweet_id"})
    var kind = p{"kind"}.getStr().strip().toLowerAscii()
    if id notin byId or id in used or kind notin reasonKinds: continue
    let t = pool[byId[id]]
    if t.id in run.endorsed:
      if chosen.countIt(it.kind == "endorsed") >= maxEndorsed: continue
      kind = "endorsed"
    used.incl id
    chosen.add ReasonPick(tweet: t, kind: kind, note: p{"note"}.getStr().strip())
    if chosen.len >= reasonsOpts.picks: break
  # group by kind, keeping the LLM's order inside each kind
  for k in @reasonKinds & "endorsed":
    for c in chosen:
      if c.kind == k: run.picks.add c

  var replyById: Table[string, int]
  for i, r in replies: replyById[$r.id] = i
  for a in parsed{"against"}.getElems():
    let id = idStr(a{"tweet_id"})
    if id notin replyById or id in used: continue
    used.incl id
    run.against.add ReasonPick(tweet: replies[replyById[id]], kind: "against",
                               note: a{"note"}.getStr().strip())
    if run.against.len >= 3: break

proc runReasons(run: ReasonsRun; conv: Conversation) {.async.} =
  try:
    # don't spend an LLM call writing searches that can't run
    let limitMsg = searchLimitMsg()
    if limitMsg.len > 0:
      raise newException(ValueError, limitMsg)
    var conv = conv
    if conv.isNil:
      conv = await getTweet(run.tweetId)
    if conv.isNil or conv.tweet.isNil or conv.tweet.id == 0:
      raise newException(ValueError, "Tweet not found")
    if conv.tweet.retweet.isSome:
      conv = await getTweet($conv.tweet.retweet.get.id)
    let focal = conv.tweet
    let author = focal.user.username
    run.author = author

    var replies: seq[Tweet]
    for chain in conv.replies.content:
      if chain.related or chain.content.len == 0: continue
      let r = chain.content[0]
      if r.isAd or not r.available or replyText(r).len == 0: continue
      if r.user.username.toLowerAscii == author.toLowerAscii: continue
      replies.add r
      if replies.len >= reasonsOpts.replySample: break
    run.replies = replies.len
    let ctx = postContext(focal, conv.before.content, replies)
    run.stage = 1
    var mark = epochMs()
    template lap(what: string) =
      echo "[xtime] reasons ", run.tweetId, " timing: ", what, " ", epochMs() - mark, "ms"
      mark = epochMs()
    lap("tweet")

    # the author's latest posts go to the planning call too, so its searches
    # use their words
    var recent: seq[Tweet]
    try:
      recent = await recentPosts(run, focal, reasonsOpts.timelinePages)
    except CatchableError as e:
      echo "[xtime] reasons ", run.tweetId, ": recent posts failed: ", cleanError(e.msg)
    run.recent = recent.len
    lap("recent")
    let oldest = (if focal.time.isInitialized: focal.time else: now().utc) -
                 reasonsOpts.days.days
    await planSearches(run, ctx, recent, author, oldest.utc.format("yyyy-MM-dd"))
    run.stage = 2
    lap("plan")
    echo "[xtime] reasons ", run.tweetId, ": searching ", run.searches.len,
      " queries over @", author

    # Searches go one after another, Top ranking only: it reaches across the
    # whole window, and the author's latest posts (above) already cover what
    # Latest would add, without using search quota. A search that finds
    # nothing runs again with just its first term, at most maxRetries times.
    var
      pool: seq[Tweet]
      seen = toHashSet([run.tweetId, $focal.id])
      retries = 0
    for t in recent: seen.incl $t.id
    for i in 0 ..< run.searches.len:
      for attempt in 0 .. 1:
        var q = run.searches[i].query
        if attempt == 1:
          let narrower = firstTerm(q.text)
          if run.searches[i].count > 0 or run.searches[i].error.len > 0 or
             retries >= maxRetries or narrower.len == 0 or narrower == q.text: break
          inc retries
          run.searches[i].retried = narrower
          q.text = narrower
        try:
          let timeline = await getGraphTweetSearch(q)
          for group in timeline.content:
            for t in group:
              inc run.searches[i].count
              let post = authorsPost(run, t, author, focal)
              if post.isNil or $post.id in seen: continue
              seen.incl $post.id
              pool.add post
        except CatchableError as e:
          run.searches[i].error = cleanError(e.msg)
      run.searches[i].done = true
    run.poolSize = pool.len + recent.len
    if pool.len > maxFound:
      pool.sort(proc (a, b: Tweet): int = cmp(b.stats.likes, a.stats.likes))
      pool.setLen maxFound
    pool = recent & pool
    run.stage = 3
    lap("searches")

    if pool.len > 0 or replies.len > 0:
      await pickReasons(run, ctx, pool, replies)
    run.stage = 4
    lap("pick")
    run.status = "done"
  except CatchableError as e:
    run.status = "error"
    run.error = cleanError(e.msg)
    echo "[xtime] reasons ", run.tweetId, " failed: ", run.error
  run.finishedAt = epochMs()
  echo "[xtime] reasons ", run.tweetId, ": ", run.endorsed.len, " retweets in pool"
  echo "[xtime] reasons ", run.tweetId, ": ", run.status, " — ", run.picks.len,
    "/", run.poolSize, " picked, ", run.against.len, " against, in ",
    run.finishedAt - run.startedAt, "ms"

proc evictOldRuns() =
  var i = 0
  while runOrder.len > maxRuns and i < runOrder.len:
    let run = runs.getOrDefault(runOrder[i])
    if run.isNil or run.status != "running":
      runs.del runOrder[i]
      runOrder.delete i
    else:
      inc i

proc findReasons*(id: string): ReasonsRun =
  runs.getOrDefault(id)

proc ensureReasons*(id: string; refresh = false): ReasonsRun =
  ## The run for this tweet, starting one if there is none, the last one
  ## errored, or refresh asks for a new one.
  let existing = runs.getOrDefault(id)
  if not existing.isNil:
    if existing.status == "running": return existing
    if not refresh and existing.status != "error": return existing
  result = ReasonsRun(tweetId: id, status: "running", startedAt: epochMs())
  let idx = runOrder.find(id)
  if idx >= 0: runOrder.delete idx
  runOrder.add id
  runs[id] = result
  evictOldRuns()
  asyncCheck runReasons(result, nil)

proc reasonsJson*(run: ReasonsRun; prefs: Prefs; path: string): JsonNode =
  var searches = newJArray()
  for s in run.searches:
    searches.add %*{"label": s.label, "keywords": s.query.text, "retried": s.retried,
      "query": genQueryParam(s.query), "url": "/search?" & genQueryUrl(s.query),
      "count": s.count, "done": s.done, "error": s.error}
  proc picksJson(ps: seq[ReasonPick]): JsonNode =
    result = newJArray()
    for p in ps:
      # A one-line note and a link, not the rendered tweet: the panel stays short.
      result.add %*{"url": getLink(p.tweet, focus = false), "user": p.tweet.user.username,
        "date": getShortTime(p.tweet), "kind": p.kind, "note": p.note}
  let endMs = if run.finishedAt > 0: run.finishedAt else: epochMs()
  %*{
    "tweetId": run.tweetId, "author": run.author, "status": run.status,
    "stage": run.stage, "replies": run.replies, "claim": run.claim,
    "challenge": run.challenge, "test": run.test, "subjects": run.subjects,
    "searches": searches,
    "picks": picksJson(run.picks), "against": picksJson(run.against),
    "poolSize": run.poolSize, "recent": run.recent, "days": reasonsOpts.days, "error": run.error,
    "elapsedMs": endMs - run.startedAt, "finishedAt": run.finishedAt
  }

proc reasonsResponse*(id: string; start, refresh: bool; prefs: Prefs; path: string): JsonNode =
  ## What /api/reasons returns. A finished result is stored once and served
  ## from SQLite after that (also after a restart), so reopening a tweet never
  ## searches X again; only refresh starts a new run over it.
  var run = runs.getOrDefault(id)
  if refresh:
    run = ensureReasons(id, refresh = true)
  elif run.isNil:
    let saved = if reasonsStore.isNil: "" else: reasonsStore.getTweetReasons(id)
    if saved.len > 0:
      try:
        result = parseJson(saved)
        result["cached"] = %true
        return
      except CatchableError:
        discard
    if not start: return %*{"status": "idle"}
    run = ensureReasons(id)
  elif start and run.status == "error":
    run = ensureReasons(id)
  result = reasonsJson(run, prefs, path)
  if run.status == "done" and not run.saved and not reasonsStore.isNil:
    reasonsStore.setTweetReasons(id, $result)
    run.saved = true
