# SPDX-License-Identifier: AGPL-3.0-only
import httpclient, asyncdispatch, options, strutils, uri, times, math, tables
import jsony, packedjson, zippy, oauth/oauth1
import types, auth, consts, parserutils, http_pool, tid
import experimental/types/common

const
  rlRemaining = "x-rate-limit-remaining"
  rlReset = "x-rate-limit-reset"
  rlLimit = "x-rate-limit-limit"
  npCache = "x-np-cache"
  errorsToSkip = {null, doesntExist, tweetNotFound, timeout, unauthorized, badRequest}
  requestTimeoutMs = 6_000    # per attempt; pool.use retries once on a fresh connection
  slowRequestSec = 3.0        # requests slower than this are logged

proc isCloudflareHtml*(body: string): bool =
  ## Detect Cloudflare HTML error pages returned instead of JSON
  if body.len < 14 or body[0] != '<': return false
  body[0 ..< 14].toLowerAscii() == "<!doctype html" and "Cloudflare" in body

proc cfTitle*(body: string): string =
  ## Extract <title> from Cloudflare HTML for log diagnostics
  let start = body.find("<title>")
  if start < 0: return "unknown"
  let contentStart = start + 7
  let stop = body.find("</title>", contentStart)
  if stop < 0: return "unknown"
  body[contentStart ..< stop].splitWhitespace().join(" ")

type RawError = object
  code: int

proc errorCodes(body: string): seq[int] =
  ## The codes in a response's top-level "errors" array. Read as ints, not the Error enum,
  ## because X sends codes the enum doesn't list and those would fail to parse.
  for e in body.fromJson(tuple[errors: seq[RawError]]).errors:
    result.add e.code

proc hasAny(codes: seq[int]; errs: set[Error]): bool =
  for c in codes:
    for e in errs:
      if c == ord(e): return true

var
  pool: HttpPool
  disableTid: bool
  apiProxy: string
  maxRetries: int
  retryDelayMs: int

proc setDisableTid*(disable: bool) =
  disableTid = disable

proc setMaxRetries*(n: int) =
  maxRetries = n

proc setRetryDelayMs*(ms: int) =
  retryDelayMs = ms

proc setApiProxy*(url: string) =
  apiProxy = ""
  if url.len > 0:
    apiProxy = url.strip(chars={'/'}) & "/"
    if "http" notin apiProxy:
      apiProxy = "http://" & apiProxy

proc toUrl*(req: ApiReq; sessionKind: SessionKind): Uri =
  let url = case sessionKind
    of oauth:  req.oauth
    of cookie: req.cookie
  let base = case sessionKind
    of oauth:  "https://api.x.com"
    of cookie: "https://x.com/i/api"
  let prefix = if url.endpoint.startsWith("1.1/"): "" else: "graphql/"
  parseUri(base) / (prefix & url.endpoint) ? url.params

proc getOauthHeader(url, oauthToken, oauthTokenSecret: string): string =
  let
    encodedUrl = url.replace(",", "%2C").replace("+", "%20")
    params = OAuth1Parameters(
      consumerKey: consumerKey,
      signatureMethod: "HMAC-SHA1",
      timestamp: $int(round(epochTime())),
      nonce: "0",
      isIncludeVersionToHeader: true,
      token: oauthToken
    )
    signature = getSignature(HttpGet, encodedUrl, "", params, consumerSecret, oauthTokenSecret)

  params.signature = percentEncode(signature)

  return getOauth1RequestHeader(params)["authorization"]

proc getCookieHeader(authToken, ct0: string): string =
  "auth_token=" & authToken & "; ct0=" & ct0

proc genHeaders*(session: Session, url: Uri, skipTid: bool): Future[HttpHeaders] {.async.} =
  result = newHttpHeaders({
    "accept": "*/*",
    "accept-encoding": "gzip",
    "accept-language": "en-US,en;q=0.9",
    "content-type": "application/json",
    "origin": "https://x.com",
    "user-agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Safari/537.36",
    "x-twitter-active-user": "yes",
    "x-twitter-client-language": "en",
    "priority": "u=1, i"
  }, titleCase=true)

  case session.kind
  of SessionKind.oauth:
    result["authorization"] = getOauthHeader($url, session.oauthToken, session.oauthSecret)
  of SessionKind.cookie:
    result["x-twitter-auth-type"] = "OAuth2Session"
    result["x-csrf-token"] = session.ct0
    result["cookie"] = getCookieHeader(session.authToken, session.ct0)
    result["referer"] = "https://x.com/"
    result["sec-ch-ua"] = """"Google Chrome";v="142", "Chromium";v="142", "Not A(Brand";v="24""""
    result["sec-ch-ua-mobile"] = "?0"
    result["sec-ch-ua-platform"] = "Windows"
    result["sec-fetch-dest"] = "empty"
    result["sec-fetch-mode"] = "cors"
    result["sec-fetch-site"] = "same-origin"
    if disableTid or skipTid or "/1.1/" in url.path:
      result["authorization"] = bearerToken2
    else:
      result["authorization"] = bearerToken
      result["x-client-transaction-id"] = await genTid(url.path)

proc getAndValidateSession*(req: ApiReq): Future[Session] {.async.} =
  result = await getSession(req)
  case result.kind
  of SessionKind.oauth:
    if result.oauthToken.len == 0:
      echo "[sessions] Empty oauth token, session: ", result.pretty
      raise rateLimitError()
  of SessionKind.cookie:
    if result.authToken.len == 0 or result.ct0.len == 0:
      echo "[sessions] Empty cookie credentials, session: ", result.pretty
      raise rateLimitError()

template fetchImpl(result, fetchBody) {.dirty.} =
  once:
    pool = HttpPool()

  try:
    var resp: AsyncResponse
    let skipTid = case session.kind
      of oauth: req.oauth.skipTid
      of cookie: req.cookie.skipTid
    let headers = await genHeaders(session, url, skipTid)

    pool.use(headers):
      template getContent =
        # TODO: this is a temporary simple implementation
        # Nim's client has no timeout of its own: a connection that died while the
        # laptop slept or changed networks would hang the page for minutes.
        # Failing with HttpRequestError makes pool.use drop it and retry once.
        let target = if apiProxy.len > 0 and "/1.1/" notin url.path:
                       ($url).replace("https://", apiProxy)
                     else: $url
        let
          targetUri = parseUri(target)
          connWhy = connReason(c, targetUri)
          connStart = epochTime()
        let respFut = c.get(target)
        if not await withTimeout(respFut, requestTimeoutMs):
          c.close()
          raise newException(HttpRequestError,
            "no response from X after " & $(requestTimeoutMs div 1000) & "s")
        resp = respFut.read()
        let bodyFut = resp.body
        if not await withTimeout(bodyFut, requestTimeoutMs):
          c.close()
          raise newException(HttpRequestError,
            "X stopped sending the response after " & $(requestTimeoutMs div 1000) & "s")
        result = bodyFut.read()
        pool.noteConn(targetUri, connWhy, epochTime() - connStart)

      getContent()

      if resp.status == $Http503:
        badClient = true
        raise newException(BadClientError, "Bad client")

      if resp.status == $Http404 and result.len == 0:
        echo "[sessions] transient 404 (empty body), retrying: ", url.path, ", session: ", session.pretty
        raise rateLimitError()

    let cacheStatus = resp.headers.getOrDefault(npCache)
    if cacheStatus notin ["HIT", "STALE"] and resp.headers.hasKey(rlRemaining):
      let
        remaining = parseInt(resp.headers[rlRemaining])
        reset = parseInt(resp.headers[rlReset])
        limit = parseInt(resp.headers[rlLimit])
      session.setRateLimit(req, remaining, reset, limit)

    if result.len > 0:
      if resp.headers.getOrDefault("content-encoding") == "gzip":
        result = uncompress(result, dfGzip)

      if isCloudflareHtml(result):
        echo "[cloudflare] ", resp.status, " (", cfTitle(result), "), API: ", url.path, ", session: ", session.pretty
        raise rateLimitError()

      # X can send "errors" next to "data" (e.g. a locked account gets the user but no timeline),
      # so look for the key anywhere in the top-level object, not only at the start.
      if result.startsWith('{') and "\"errors\":" in result:
        let errors = errorCodes(result)
        if not errors.hasAny(errorsToSkip):
          echo "Fetch error, API: ", url.path, ", errors: ", errors, ", session: ", session.pretty
          if errors.hasAny({locked}):
            # Keep the session: once the account is unlocked on x.com it works again without a restart.
            echo "[sessions] X account is locked; log in to x.com to unlock it, session: ", session.pretty
            raise newException(AccountLockedError, "X account is locked")
          elif errors.hasAny({expiredToken, badToken}):
            invalidate(session)
            raise rateLimitError()
          elif errors.hasAny({rateLimited}):
            # rate limit hit, resets after 24 hours
            setLimited(session, req)
            raise rateLimitError()
      elif result.startsWith("429 Too Many Requests"):
        echo "[sessions] 429 error, API: ", url.path, ", session: ", session.pretty
        raise rateLimitError()

    fetchBody

    if resp.status == $Http400:
      echo "ERROR 400, ", url.path, ": ", result, ", session: ", session.pretty
      raise newException(InternalError, $url)
  except InternalError as e:
    raise e
  except AccountLockedError as e:
    raise e
  except BadClientError as e:
    raise e
  except Exception as e:
    let s = session.pretty
    echo "error: ", e.name, ", msg: ", e.msg, ", session: ", s, ", url: ", url
    raise rateLimitError()
  finally:
    release(session)

template retry(bod) {.dirty.} =
  var session: Session
  var retrySuccess = false
  let startedAt = epochTime()
  var attempts = 0
  defer:
    let took = epochTime() - startedAt
    if took > slowRequestSec:
      echo "[nitter] slow: ", req.cookie.endpoint.split('/')[^1], " took ",
        formatFloat(took, ffDecimal, 1), "s (", attempts, " attempt",
        (if attempts == 1: "" else: "s"), (if retrySuccess: "" else: ", failed"), ")"
  for i in 0 ..< maxRetries:
    inc attempts
    try:
      session = nil
      bod
      retrySuccess = true
      break
    except RateLimitError:
      let api = if session.isNil: req.cookie.endpoint
                else: req.endpoint(session)
      if session.isNil:
        echo "[sessions] Rate limited, retrying ", api,
             " request (", i, "/", maxRetries, ")..."
      else:
        echo "[sessions] Rate limited, retrying ", api,
             " request (", i, "/", maxRetries, ")..., session: ", session.pretty
      session = nil
      if retryDelayMs > 0:
        await sleepAsync(retryDelayMs)
  if not retrySuccess:
    raise rateLimitError()

proc fetch*(req: ApiReq): Future[JsonNode] {.async.} =
  retry:
    var body: string
    session = await getAndValidateSession(req)

    let url = req.toUrl(session.kind)

    fetchImpl body:
      if body.startsWith('{') or body.startsWith('['):
        result = parseJson(body)
      else:
        echo resp.status, ": ", body, " --- url: ", url, ", session: ", session.pretty
        result = newJNull()

      let error = result.getError
      if error != null and error notin errorsToSkip:
        echo "Fetch error, API: ", url.path, ", error: ", error, ", session: ", session.pretty
        if error in {expiredToken, badToken, locked}:
          invalidate(session)
          raise rateLimitError()

proc fetchRaw*(req: ApiReq): Future[string] {.async.} =
  retry:
    session = await getAndValidateSession(req)
    let url = req.toUrl(session.kind)

    fetchImpl result:
      if not (result.startsWith('{') or result.startsWith('[')):
        echo resp.status, ": ", result, " --- url: ", url, ", session: ", session.pretty
        result.setLen(0)
