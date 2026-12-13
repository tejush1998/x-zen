# x-time events: one LLM pass over a day's tweets that lists the things that
# happened which several of them talk about (the dashboard's Events tab).
# Topics answer "what is my feed about"; events answer "what happened today".
# It runs after classification on every scrape, over all of the day's tweets
# (not just the new batch), because classification goes in 20-tweet chunks and
# two tweets about one event often land in different chunks.
import std/[json, asyncdispatch, strutils, tables, sets, algorithm, options]
import xconfig, xstore, xllm, xstatus

const tweetChars = 400  # of each tweet's text the LLM reads

proc buildEventsSystemPrompt*(minTweets: int; earlier: seq[string] = @[]): string =
  result = "You read one day of someone's X feed and list the EVENTS in it: specific things that happened " &
    "(an announcement, release, launch, deal, ruling, vote, incident, result, earnings, statement, " &
    "resignation, death, market move...). An ongoing theme, a debate, an opinion trend or a general " &
    "topic is NOT an event; a concrete happening that people are reacting to is.\n" &
    "List only events that at least " & $minTweets & " different tweets talk about, directly or by " &
    "reacting to them. A tweet belongs to at most one event; most tweets belong to none.\n" &
    "For each event give: title, a short headline naming who did what (at most 10 words, no hashtags); " &
    "summary, one sentence on what happened as the tweets report it; tweets, the ids of every tweet " &
    "about it.\n" &
    "Respond with JSON only, in exactly this shape:\n" &
    "{\"events\":[{\"title\":\"...\",\"summary\":\"...\",\"tweets\":[\"t1\",\"t7\"]}]}\n" &
    "If no event has " & $minTweets & " tweets, answer {\"events\":[]}."
  if earlier.len > 0:
    # the same title across days lets the dashboard count an event's tweets over several days
    result.add "\nEvents from the previous days, which some of today's tweets may continue:\n"
    for t in earlier: result.add "- " & t & "\n"
    result.add "When an event is one of these, use its title exactly as written above."

proc buildEventsUserContent*(tweets: seq[Tweet]): string =
  ## Tweets as t1..tN: short ids keep the answer small and the model copies them right.
  var items: seq[JsonNode] = @[]
  for i, tw in tweets:
    var text = (if tw.translation.len > 0: tw.translation else: tw.text).strip()
    if text.len > tweetChars: text = text[0 ..< tweetChars]
    items.add %*{"id": "t" & $(i + 1), "author": "@" & tw.authorUsername, "text": text}
  $(%*{"tweets": items})

proc eventsChat(systemPrompt, userContent: string, opts: EventsOpts): Future[JsonNode] {.async.} =
  ## callLlmChat against each configured provider in order until one answers.
  var failures: seq[string]
  for i, p in opts.providers:
    setClassifyAttempt(CurrentAttempt(
      label: (if i == 0: "primary" else: "fallback"), model: p.model, baseUrl: p.baseUrl,
      timeoutMs: p.timeoutMs, chunk: 0, chunks: 1))
    try:
      return await callLlmChat(p.model, p.baseUrl, p.apiKeyEnv,
        systemPrompt, userContent, p.timeoutMs,
        p.reasoningEffort, extraBody = p.extraBody, maxTokens = 4000)
    except CatchableError as e:
      let msg = cleanErrMsg(e.msg)
      echo "[xtime] events: ", p.name, " (", p.model, ") failed: ", msg
      failures.add p.name & ": " & msg
  raise newException(ValueError, "All LLM providers failed — " & failures.join(" | "))

proc parseEvents*(parsed: JsonNode, tweets: seq[Tweet], minTweets: int): JsonNode =
  ## The model's events with their t-ids mapped back to tweet ids. Drops unknown
  ## ids, gives each tweet to the first event that claims it, and keeps only
  ## events left with minTweets tweets, biggest first.
  var events: seq[JsonNode] = @[]
  var claimed = initHashSet[string]()
  for ev in parsed{"events"}.getElems():
    let title = ev{"title"}.getStr().strip()
    if title.len == 0: continue
    var ids: seq[string] = @[]
    for t in ev{"tweets"}.getElems():
      let key = t.getStr().strip().toLowerAscii()
      if not key.startsWith("t"): continue
      let n = try: parseInt(key[1 .. ^1]) except ValueError: 0
      if n < 1 or n > tweets.len: continue
      let id = tweets[n - 1].id
      if claimed.containsOrIncl(id): continue
      ids.add id
    if ids.len < minTweets: continue
    events.add %*{"title": title, "summary": ev{"summary"}.getStr().strip(), "tweetIds": ids}
  events.sort(proc(a, b: JsonNode): int = cmp(b["tweetIds"].len, a["tweetIds"].len))
  %events

proc findEvents*(store: XStore, opts: EventsOpts, day: string): Future[JsonNode] {.async.} =
  ## Looks for the day's events, stores them and returns them. Promoted tweets
  ## are left out; with fewer tweets than minTweets there is nothing to ask.
  var tweets: seq[Tweet] = @[]
  for tw in store.getTweetsOnDay(day, opts.maxTweets):
    if not tw.promoted: tweets.add tw
  var events = newJArray()
  if tweets.len >= opts.minTweets:
    setClassifyPhase("finding events", -1, "finding events in " & $tweets.len & " tweets")
    let content = buildEventsUserContent(tweets)
    var earlier: seq[string] = @[]
    var seen = initHashSet[string]()
    if opts.lookbackDays > 0:
      for (d, evs) in store.getRecentEvents(day, opts.lookbackDays):
        for ev in evs.getElems():
          let title = ev{"title"}.getStr().strip()
          if title.len > 0 and not seen.containsOrIncl(title.toLowerAscii()): earlier.add title
    let system = buildEventsSystemPrompt(opts.minTweets, earlier)
    var parsed: JsonNode
    try:
      parsed = await eventsChat(system, content, opts)
    except CatchableError:
      parsed = await eventsChat(system, content, opts)  # one retry: a stalled call usually goes through
    events = parseEvents(parsed, tweets, opts.minTweets)
  store.setDayEvents(day, events, tweets.len)
  echo "[xtime] events for ", day, ": ", events.len, " from ", tweets.len, " tweets"
  events

proc dayEventsJson*(store: XStore, day: string, tweetsJson: proc(t: seq[Tweet]): JsonNode): JsonNode =
  ## What the Events tab shows for a day: each event with its tweets.
  ## events is null until the day has been looked at.
  result = %*{"day": day, "events": newJNull(), "foundAt": newJNull(), "tweetCount": 0}
  let stored = store.getDayEvents(day)
  if stored.isNone: return
  var byId = initTable[string, Tweet]()
  for tw in store.getTweetsOnDay(day): byId[tw.id] = tw
  var events = newJArray()
  for ev in stored.get.events.getElems():
    var tweets: seq[Tweet] = @[]
    for id in ev{"tweetIds"}.getElems():
      if byId.hasKey(id.getStr()): tweets.add byId[id.getStr()]
    if tweets.len == 0: continue  # its tweets moved to a later day's batch
    events.add %*{"title": ev{"title"}.getStr(), "summary": ev{"summary"}.getStr(),
                  "count": tweets.len, "tweets": tweetsJson(tweets)}
  result["events"] = events
  result["foundAt"] = %stored.get.createdAt
  result["tweetCount"] = %stored.get.tweetCount
