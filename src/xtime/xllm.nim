# x-time LLM calls: OpenAI-compatible chat/completions over HTTPS
# Classification (chunked) + batched translation that tries the fallbacks
import std/[json, asyncfutures, asyncdispatch, httpclient, strutils, os, options, tables]
from std/unicode import runeLen, runeSubStr
import zippy
import ./xstore
import ./xconfig
import ./xstatus

type
  LLMTimeoutError* = object of CatchableError
  LLMHttpError* = object of CatchableError
    status*: int
    respBody*: string

proc postJson*(url: string, apiKey: string, body: string,
    timeoutMs: int): Future[tuple[status: int, text: string]] {.async.} =
  ## POST JSON with Bearer auth; raises LLMTimeoutError on timeout.
  var headers = newHttpHeaders({
    "Content-Type": "application/json",
    "Accept": "application/json",
    "Accept-Encoding": "gzip, deflate",
    "Connection": "keep-alive"
  })
  if apiKey.len > 0:
    headers.add("Authorization", "Bearer " & apiKey)
  let client = newAsyncHttpClient(userAgent = "", headers = headers)
  try:
    let reqFut = client.request(url, HttpPost, body)
    var resp: AsyncResponse
    if not await withTimeout(reqFut, timeoutMs):
      raise newException(LLMTimeoutError,
        "LLM API timeout after " & $timeoutMs & "ms")
    resp = reqFut.read()
    let bodyFut = resp.body
    var text: string
    if not await withTimeout(bodyFut, timeoutMs):
      raise newException(LLMTimeoutError,
        "LLM API timeout after " & $timeoutMs & "ms reading response body")
    text = bodyFut.read()
    # Nim doesn't auto-decompress when we set Accept-Encoding ourselves
    if resp.headers.getOrDefault("content-encoding") == "gzip" and text.len >= 2:
      try: text = zippy.uncompress(text, dfGzip)
      except: discard
    result = (resp.code.int, text)
  finally:
    try: client.close()
    except: discard

proc parseJsonContent*(content: string): JsonNode =
  ## Parse LLM JSON output; tolerate ```json fences.
  var s = content.strip()
  if s.startsWith("```"):
    var nl = s.find('\n')
    if nl >= 0: s = s[(nl+1) .. ^1]
    if s.strip().endsWith("```"):
      s = s.strip()[0 ..< ^3]
    s = s.strip()
  if s.len == 0:
    raise newException(ValueError, "LLM returned empty JSON content")
  try:
    return parseJson(s)
  except:
    let start = s.find('{')
    let finish = s.rfind('}')
    if start >= 0 and finish > start:
      return parseJson(s[start .. finish])
    raise

proc langOf*(s: string): string =
  ## lowercase ISO-639-1/2 code or ""
  let v = s.strip().toLowerAscii()
  if v.len < 2 or v.len > 3: return ""
  for c in v:
    if c notin {'a'..'z'}: return ""
  return v

proc chatCompletionsBody*(model: string, systemPrompt: string,
    userContent: string; reasoningEffort = ""; maxTokens = 0;
    extraBody: JsonNode = nil): JsonNode =
  result = %*{
    "model": model,
    "temperature": 0,
    "response_format": {"type": "json_object"},
    "messages": [
      {"role": "system", "content": systemPrompt},
      {"role": "user", "content": userContent}
    ]
  }
  # reasoning models think for seconds by default; "low" answers these in about 1s
  if reasoningEffort.len > 0:
    result["reasoning_effort"] = %reasoningEffort
  # a model stuck repeating itself stops here instead of running into the timeout
  if maxTokens > 0:
    result["max_tokens"] = %maxTokens
  # provider-specific fields from the config (e.g. OpenRouter's "provider" routing)
  if extraBody != nil:
    for k, v in extraBody: result[k] = v

proc callLlmChat*(model: string, baseUrl: string, apiKeyEnv: string,
    systemPrompt: string, userContent: string,
    timeoutMs: int; reasoningEffort = ""; maxTokens = 0;
    extraBody: JsonNode = nil): Future[JsonNode] {.async.} =
  ## One chat/completions call; returns parsed content JSON or raises.
  let apiKey = if apiKeyEnv.len > 0: getEnv(apiKeyEnv) else: ""
  let url = baseUrl.strip(leading = false, trailing = true, {'/'}) & "/chat/completions"
  let body = $chatCompletionsBody(model, systemPrompt, userContent, reasoningEffort, maxTokens,
    extraBody)
  let (status, text) = await postJson(url, apiKey, body, timeoutMs)
  if status < 200 or status >= 300:
    var hint = text
    if hint.len > 300: hint = hint[0 ..< 300]
    raise newException(LLMHttpError,
      "LLM API error " & $status &
      " (hint 401 invalid key / 429 rate limit): " & hint)
  let respJson = parseJson(text)
  if respJson{"choices"}{0}{"finish_reason"}.getStr() == "length":
    raise newException(ValueError,
      "LLM answer was cut off at its token limit (model: " & model & ")")
  let content = respJson{"choices"}{0}{"message"}{"content"}
  if content.isNil or content.kind != JString or content.getStr().len == 0:
    raise newException(ValueError,
      "LLM API returned no content (model: " & model & ")")
  return parseJsonContent(content.getStr())

# ---------------------------------------------------------------- classify

const directMaxWords = 40  # longer tweets always show their gist

const tweetForms* = ["how_to", "mechanism", "data", "news", "launch", "opinion", "social"]

proc buildClassifySystemPrompt*(topics: seq[string], maxTopics: int;
    forms = false; interests = ""): string =
  var lines: seq[string] = @[
    "You classify tweets by assigning exactly ONE topic per tweet.",
    "Topics must be specific and mutually exclusive."
  ]
  if topics.len > 0:
    var parts: seq[string] = @[]
    for t in topics: parts.add("\"" & t & "\"")
    lines.add("Allowed topics: " & parts.join(", ") & ".")
    if "other" in topics:
      lines.add("Use \"other\" only when no allowed topic fits at all.")
  else:
    lines.add("Invent topics on the fly, preferring short named nouns " &
      "(examples: \"Anthropic\", \"DeepSeek\", \"portfolio allocation\", " &
      "\"drone news\", \"personal ramblings\"). " &
      "Reuse the same topic name for tweets about the same subject. " &
      "Use \"other\" only as a fallback.")
  if maxTopics > 0:
    lines.add("Use AT MOST " & $maxTopics & " distinct topic names.")
  lines.add("""Mark noise=true for: ads, memes, engagement bait, motivational quotes, off-topic posts, shoutouts, low-effort replies; pure negativity without a solution, alternative, or takeaway; heavy personal opinion with low insight, UNLESS it contains a generalizable insight.
Facts, mechanics, comparisons, data, reasoning, or a concrete takeaway are NOT noise.
When in doubt, prefer noise=true. Noisy tweets still get the most accurate topic.
confidence is 0..1. lang is the tweet language as a lowercase ISO 639-1 code ("en" for mostly English).
gist is the tweet boiled down to one line in English, at most 25 words: what it claims or implies, and the reason it gives, e.g. "Claims X will happen because Y" or "Shows benchmark: A beats B on Z". No "This tweet", no hashtags or @handles; for jokes and banter just say what the joke is.
direct is true when the tweet gets to its point the way a gist would: it makes one point, or two at most, straight away and in plain English, without beating around the bush. Length alone doesn't decide: a 40-word tweet stating one clear point is direct, and so is a plain claim, a clear joke or a direct question.
direct is false when the tweet builds up, circles, tells a story or buries its point; makes three or more points; implies its real claim or is sarcastic or ironic; is over 40 "words"; or is not in English.
Always write the gist, even for direct tweets.""")
  var shape = "\"tweet_id\":\"...\",\"topic\":\"...\",\"noise\":false,\"confidence\":0.8,\"lang\":\"en\",\"gist\":\"...\",\"direct\":false"
  if forms:
    lines.add("""form is what the tweet GIVES the reader, not its subject; exactly one of:
  how_to: a technique, prompt, config, workflow or tool usage the reader could apply themselves
  mechanism: explains how or why something works or happened, with reasoning
  data: mainly concrete numbers, benchmarks, prices, financials or a chart as evidence
  news: reports that something happened (announcement, deal, resignation) without explaining it
  launch: announces or promotes a product, feature, release or post
  opinion: a take, prediction or verdict without supporting mechanism or data
  social: personal life, banter, jokes, replies, memes, vague one-liners""")
    shape.add ",\"form\":\"news\""
    if interests.len > 0:
      lines.add("relevant is true if the tweet directly matters to a reader whose interests are: " &
        interests & " (their work, tools, security or costs), else false.")
      shape.add ",\"relevant\":false"
  lines.add("Respond with JSON only, no commentary, in exactly this shape:\n{\"results\":[{" & shape &
    "}]}\nInclude exactly one result per input tweet, using the same tweet_id values.")
  lines.join("\n")

proc buildClassifyUserContent*(tweets: seq[Tweet]): string =
  ## Tweets as t1..tN: with 19-digit ids the model pinned some gists on the wrong tweet.
  var items: seq[JsonNode] = @[]
  for i, tw in tweets:
    var text = tw.text
    if text.runeLen > 1200: text = text.runeSubStr(0, 1200)  # the gist needs the whole argument
    items.add %*{
      "id": "t" & $(i + 1),
      "author": "@" & tw.authorUsername,
      "text": text,
      "words": tw.text.splitWhitespace().len,  # small models misjudge length; the gist rule keys on this
      "has_links": tw.links.len > 0,
      "has_media": tw.media.len > 0
    }
  $(%*{"tweets": items})

proc buildTopicPlanSystemPrompt*(maxTopics: int): string =
  "You name the topics a batch of tweets will be sorted into; each tweet is classified afterwards.\n" &
    "Pick AT MOST " & $maxTopics & " topics that together cover the batch, preferring short named nouns " &
    "(examples: \"Anthropic\", \"DeepSeek\", \"portfolio allocation\", \"drone news\", \"personal ramblings\").\n" &
    "A topic should gather several related tweets, so name what they share rather than each tweet's detail. " &
    "Every tweet with a subject should fit one, so prefer a broader topic over leaving tweets out, " &
    "and include \"personal ramblings\" for reactions, jokes and personal chatter. " &
    "Tweets that fit none go to \"other\", so don't list it.\n" &
    "Respond with JSON only, in exactly this shape:\n{\"topics\":[\"...\"]}"

proc planTopics(tweets: seq[Tweet], opts: ClassifyOpts): Future[seq[string]] {.async.} =
  ## Up to maxTopics - 1 names for the whole batch, plus "other".
  setClassifyPhase("naming topics", -1, "naming topics for " & $tweets.len & " tweets")
  setClassifyAttempt(CurrentAttempt(
    label: "primary", model: opts.model, baseUrl: opts.baseUrl,
    timeoutMs: opts.timeoutMs, chunk: 0, chunks: 1))
  let parsed = await callLlmChat(
    opts.model, opts.baseUrl, opts.apiKeyEnv, buildTopicPlanSystemPrompt(opts.maxTopics - 1),
    buildClassifyUserContent(tweets), opts.timeoutMs, opts.reasoningEffort, extraBody = opts.extraBody, maxTokens = 1500)
  var seen: Table[string, bool]
  for t in parsed{"topics"}.getElems():
    let name = t.getStr().strip()
    let key = name.toLowerAscii()
    if name.len == 0 or key == "other" or seen.hasKey(key): continue
    seen[key] = true
    result.add name
    if result.len == opts.maxTopics - 1: break
  if result.len == 0:
    raise newException(ValueError, "LLM named no topics (model: " & opts.model & ")")
  result.add "other"

proc classifyChunk(tweets: seq[Tweet], opts: ClassifyOpts, systemPrompt: string,
    allowed: Table[string, string], chunk, chunks: int): Future[seq[Assignment]] {.async.} =
  ## allowed maps lowercased topic names to their spelling; when set, any other name becomes "other".
  setClassifyAttempt(CurrentAttempt(
    label: "primary", model: opts.model, baseUrl: opts.baseUrl,
    timeoutMs: opts.timeoutMs, chunk: chunk, chunks: chunks))
  let userContent = buildClassifyUserContent(tweets)
  let parsed = await callLlmChat(
    opts.model, opts.baseUrl, opts.apiKeyEnv, systemPrompt, userContent, opts.timeoutMs,
    opts.reasoningEffort, extraBody = opts.extraBody, maxTokens = 260 * tweets.len)  # answers take 70-120 per tweet with the gist

  var byId: Table[string, bool]
  var wordsOf: Table[string, int]
  for tw in tweets:
    byId[tw.id] = true
    wordsOf[tw.id] = tw.text.splitWhitespace().len
  var count = 0
  if parsed{"results"} != nil and parsed{"results"}.kind == JArray:
    for r in parsed{"results"}:
      let key = r{"tweet_id"}.getStr().strip().toLowerAscii()
      let n = if key.startsWith("t"): (try: parseInt(key[1 .. ^1]) except ValueError: 0) else: 0
      if n < 1 or n > tweets.len: continue
      let id = tweets[n - 1].id
      if not byId.getOrDefault(id, false): continue
      byId[id] = false  # the model sometimes answers for a tweet twice
      var conf: Option[float] = none(float)
      if r{"confidence"} != nil and r{"confidence"}.kind == JFloat:
        conf = some(r{"confidence"}.getFloat())
      elif r{"confidence"} != nil and r{"confidence"}.kind == JInt:
        conf = some(r{"confidence"}.getInt().float)
      var topic = if r{"topic"} != nil and r{"topic"}.kind == JString and
          r{"topic"}.getStr().len > 0: r{"topic"}.getStr() else: "other"
      if allowed.len > 0:
        let named = topic
        topic = allowed.getOrDefault(topic.strip().toLowerAscii(), "other")
        if topic == "other" and named.cmpIgnoreCase("other") != 0:
          echo "[xtime] classify: \"", named, "\" isn't one of the batch's topics, filed under other"
      var a = Assignment(
        tweetId: id,
        topic: topic,
        noise: r{"noise"} != nil and r{"noise"}.getBool(),
        confidence: conf,
        lang: langOf(r{"lang"}.getStr()),
        summary: r{"gist"}.getStr().strip()
      )
      # a direct tweet already reads like its gist, so it shows on its own; the
      # model calls long and non-English tweets direct too, hence the limits here
      if r{"direct"}.getBool() and a.lang in ["", "en"] and
          wordsOf[id] <= directMaxWords:
        a.summary = ""
      if opts.forms:
        let form = r{"form"}.getStr().strip().toLowerAscii()
        if form in tweetForms: a.form = form
        if opts.interests.len > 0 and r{"relevant"} != nil and r{"relevant"}.kind == JBool:
          a.relevant = some(r{"relevant"}.getBool())
      result.add a
      count.inc
  addClassifyProgress(count)

proc classifyTweets*(tweets: seq[Tweet], opts: ClassifyOpts): Future[seq[Assignment]] {.async.} =
  ## One LLM call for the whole batch, or one per chunkSize tweets.
  ## GLM can loop on a long answer, repeating one result until the timeout; 20 tweets don't.
  if tweets.len == 0: return @[]
  let size = if opts.chunkSize > 0: opts.chunkSize else: tweets.len
  var chunks: seq[seq[Tweet]] = @[]
  for i in countup(0, tweets.high, size):
    chunks.add tweets[i ..< min(i + size, tweets.len)]
  # a chunk only sees its own tweets, so maxTopics would hold per chunk; one call
  # names the batch's topics first, and chunks may use only those
  var topics = opts.topics
  var allowed: Table[string, string]
  if chunks.len > 1 and topics.len == 0 and opts.maxTopics > 1:
    var plan = planTopics(tweets, opts)
    yield plan
    if plan.failed: plan = planTopics(tweets, opts)  # one retry, like the chunks below
    topics = await plan
    for t in topics: allowed[t.toLowerAscii()] = t
  setClassifyPhase("classifying", tweets.len, "classifying " & $tweets.len & " tweets")
  let systemPrompt = buildClassifySystemPrompt(topics, opts.maxTopics, opts.forms, opts.interests)
  let wave = max(opts.chunkConcurrency, 1)
  var firstError: ref Exception
  var pending: seq[int] = @[]
  for i in 0 ..< chunks.len: pending.add i
  # any call can stall or loop, and the same chunk usually goes through on a second try
  for attempt in 1 .. 2:
    var failed: seq[int] = @[]
    for start in countup(0, pending.high, wave):
      let ids = pending[start ..< min(start + wave, pending.len)]
      var running: seq[Future[seq[Assignment]]] = @[]
      for i in ids:
        running.add classifyChunk(chunks[i], opts, systemPrompt, allowed, i + 1, chunks.len)
      for k, f in running:
        yield f
        if f.failed:
          failed.add ids[k]
          if firstError.isNil: firstError = f.error
        else:
          result.add f.read()
    pending = failed
    if pending.len == 0: break
  # a failed chunk stays unassigned for the next reclassify; fail only if every chunk did
  if result.len == 0 and not firstError.isNil:
    raise firstError

# ---------------------------------------------------------------- translate

proc buildTranslateSystemPrompt*(): string =
  """Translate each tweet into natural, fluent English.
Keep the original tone. Do not add interpretation or commentary.
Preserve @handles, #hashtags, $cashtags, URLs, numbers, and quoted speech exactly.
Keep names as-is. If a tweet is already in English, return it unchanged.
Respond with JSON only, in exactly this shape:
{"results":[{"tweet_id":"...","translation":"..."}]}
Include exactly one result per input tweet, using the same tweet_id values."""

proc buildTranslateUserContent*(tweets: seq[Tweet]): string =
  var items: seq[JsonNode] = @[]
  for tw in tweets:
    items.add %*{"id": tw.id, "text": tw.text.strip()}
  $(%*{"tweets": items})

const
  # as in /js/translate.js: astorias answers 5 posts in ~6s but 20 in ~22s,
  # and 11 long Chinese posts in one call ran past its 60s timeout
  translateBatch = 5
  translateBatchChars = 2000
  translateConcurrency = 5

proc translateChat(userContent: string, opts: TranslateOpts,
    chunk, chunks: int): Future[JsonNode] {.async.} =
  ## callLlmChat against each configured provider in order until one answers.
  var failures: seq[string]
  for i, p in opts.providers:
    setClassifyAttempt(CurrentAttempt(
      label: (if i == 0: "primary" else: "fallback"), model: p.model, baseUrl: p.baseUrl,
      timeoutMs: p.timeoutMs, chunk: chunk, chunks: chunks))
    try:
      return await callLlmChat(p.model, p.baseUrl, p.apiKeyEnv,
        buildTranslateSystemPrompt(), userContent, p.timeoutMs, p.reasoningEffort, extraBody = p.extraBody)
    except CatchableError as e:
      let msg = cleanErrMsg(e.msg)
      echo "[xtime] translate ", chunk, "/", chunks, ": ", p.name, " (", p.model, ") failed: ", msg
      failures.add p.name & ": " & msg
  raise newException(ValueError, "All LLM providers failed — " & failures.join(" | "))

proc translateChunk(tweets: seq[Tweet], opts: TranslateOpts,
    chunk, chunks: int): Future[seq[(string, string)]] {.async.} =
  let parsed = await translateChat(buildTranslateUserContent(tweets), opts, chunk, chunks)
  var byId: Table[string, bool]
  for tw in tweets: byId[tw.id] = true
  var count = 0
  if parsed{"results"} != nil and parsed{"results"}.kind == JArray:
    for r in parsed{"results"}:
      let id = r{"tweet_id"}.getStr()
      let tr = r{"translation"}.getStr().strip()
      if not byId.getOrDefault(id, false) or tr.len == 0: continue
      result.add (id, tr)
      count.inc
  addClassifyProgress(count)

proc translateTweets*(tweets: seq[Tweet], opts: TranslateOpts): Future[seq[(string, string)]] {.async.} =
  ## Translates the tweets to English in small batches, a few at a time; a
  ## failed batch is left for the next scrape or reclassify, and this raises
  ## only when every batch failed.
  if tweets.len == 0: return @[]
  setClassifyPhase("translating", tweets.len,
    "translating " & $tweets.len & " non-English tweets")
  var chunks: seq[seq[Tweet]] = @[]
  var chars = 0
  for tw in tweets:
    let n = tw.text.runeLen
    if chunks.len == 0 or chunks[^1].len >= translateBatch or chars + n > translateBatchChars:
      chunks.add @[]
      chars = 0
    chunks[^1].add tw
    chars += n
  var firstError: ref Exception
  for start in countup(0, chunks.high, translateConcurrency):
    var running: seq[Future[seq[(string, string)]]] = @[]
    for i in start ..< min(start + translateConcurrency, chunks.len):
      running.add translateChunk(chunks[i], opts, i + 1, chunks.len)
    for f in running:
      yield f
      if f.failed:
        if firstError.isNil: firstError = f.error
      else:
        result.add f.read()
  if result.len == 0 and not firstError.isNil:
    raise firstError
