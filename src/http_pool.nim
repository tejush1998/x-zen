# SPDX-License-Identifier: AGPL-3.0-only
import httpclient, uri, strutils, std/importutils

type
  HttpPool* = ref object
    conns*: seq[AsyncHttpClient]

var
  maxConns: int
  proxy: Proxy

proc setMaxHttpConns*(n: int) =
  maxConns = n

proc setHttpProxy*(url: string; auth: string) =
  if url.len > 0:
    proxy = newProxy(url, auth)
  else:
    proxy = nil

proc release*(pool: HttpPool; client: AsyncHttpClient; badClient=false) =
  if pool.conns.len >= maxConns or badClient:
    try: client.close()
    except: discard
  elif client != nil:
    pool.conns.insert(client)

proc acquire*(pool: HttpPool; heads: HttpHeaders): AsyncHttpClient =
  if pool.conns.len == 0:
    result = newAsyncHttpClient(userAgent="", headers=heads, proxy=proxy)
  else:
    result = pool.conns.pop()
    result.headers = heads

# Connection reuse stats. Nim's client keeps its socket (and TLS session) open between
# requests and only dials again when the client is new, the host changed, or the
# socket was closed (std/httpclient newConnection). These logs show which one happened.
const connSummaryEvery = 50

var
  connReused, connNew: int
  connReusedSec, connNewSec: float

proc connReason*(c: AsyncHttpClient; url: Uri): string =
  ## Why the next request on `c` will open a new connection, or "" if it reuses one.
  privateAccess(HttpClientBase)
  if c.currentURL.hostname.len == 0: "new client"
  elif not c.connected: "previous connection closed"
  elif c.currentURL.hostname != url.hostname or c.currentURL.port != url.port:
    "host changed from " & c.currentURL.hostname
  else: ""

proc noteConn*(pool: HttpPool; url: Uri; reason: string; took: float) =
  ## Record one request's connection use; logs each new connection and a periodic summary.
  let secs = formatFloat(took, ffDecimal, 2)
  if reason.len == 0:
    inc connReused
    connReusedSec += took
  else:
    inc connNew
    connNewSec += took
    echo "[http] new connection to ", url.hostname, " (", reason, "), request took ",
      secs, "s, idle in pool: ", pool.conns.len
  let total = connReused + connNew
  if total mod connSummaryEvery == 0:
    let avg = proc (s: float; n: int): string =
      if n == 0: "-" else: formatFloat(s / n.float, ffDecimal, 2) & "s"
    echo "[http] ", total, " requests so far: ", connReused, " reused an open connection (avg ",
      avg(connReusedSec, connReused), "), ", connNew, " opened a new one (avg ",
      avg(connNewSec, connNew), ")"

template use*(pool: HttpPool; heads: HttpHeaders; body: untyped): untyped =
  var
    c {.inject.} = pool.acquire(heads)
    badClient {.inject.} = false

  try:
    body
  except BadClientError, ProtocolError, HttpRequestError, OSError:
    # Connection-level failure (503, closed conn, ETIMEDOUT): discard the
    # connection so it is not reused, then retry once with a fresh one
    pool.release(c, true)
    badClient = false
    c = pool.acquire(heads)
    try:
      body
    except BadClientError, ProtocolError, HttpRequestError, OSError:
      pool.release(c, true)
      badClient = true
      raise
  finally:
    pool.release(c, badClient)
