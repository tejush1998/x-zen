## X-Client-Transaction-Id generation, ported from twifork's
## twikit/x_client_transaction (transaction.py, cubic_curve.py, interpolate.py,
## rotation.py, utils.py).
##
## The handshake reads two things: the x.com home page (a site-verification key and
## four SVG "loading" animations) and one webpack chunk, ondemand.s.<hash>a.js (which
## bytes of the key to use). From those it derives an "animation key" once; after that,
## every id is a SHA-256 of method, path, time and that key, XORed with a random byte.
##
## This module only does the math and the HTML/JS parsing; fetching is left to the caller.

import std/[base64, math, random, strutils, times]
import nimcrypto/sha2

randomize()

const
  defaultKeyword = "obfiowerehiring"
  additionalRandomNumber = 3'u8
  epochOffset = 1682924400

type
  TransactionError* = object of CatchableError
  ## The handshake page bounced to /account/access (account locked or suspended).
  SessionError* = object of TransactionError

  TransactionKeys* = object
    keyBytes*: seq[byte]
    animationKey*: string

# ---------------------------------------------------------------- page parsing

proc isDigitStr(s: string): bool =
  s.len > 0 and s.allCharsInSet(Digits)

proc onDemandChunkUrl*(html: string): string =
  ## The URL of the ondemand.s chunk. Mirrors the regexes
  ## `,(\d+):["']ondemand\.s["']` and `,<id>:"([0-9a-f]+)"`.
  var chunkId = ""
  var pos = 0
  while chunkId.len == 0:
    let i = html.find("ondemand.s", pos)
    if i < 0: break
    pos = i + 1
    let after = i + "ondemand.s".len
    if i < 3 or after >= html.len: continue
    let q = html[i - 1]
    if q notin {'"', '\''} or html[after] notin {'"', '\''} or html[i - 2] != ':':
      continue
    var j = i - 3
    while j >= 0 and html[j] in Digits: dec j
    if j >= 0 and html[j] == ',' and j < i - 3:
      chunkId = html[j + 1 .. i - 3]
  if chunkId.len == 0:
    if "ondemand.s" notin html:
      if "/account/access" in html:
        raise newException(SessionError,
          "x.com redirected to /account/access instead of serving the app. The " &
          "account is restricted: open https://x.com/account/access in a browser to " &
          "see whether it's locked or suspended.")
      # Not a cookie problem: the handshake page serves the chunk map logged out too,
      # and expired cookies show up as a 401 on the API call instead.
      raise newException(TransactionError,
        "the x.com page (" & $html.len & " bytes) has no ondemand.s chunk map, so " &
        "X probably changed its web app. The cookies are not the cause.")
    raise newException(TransactionError,
      "Couldn't find the ondemand.s chunk id in the x.com page (its layout changed).")

  let needle = "," & chunkId & ":\""
  pos = 0
  while true:
    let i = html.find(needle, pos)
    if i < 0: break
    pos = i + 1
    let start = i + needle.len
    var e = start
    while e < html.len and html[e] in HexDigits and html[e] notin {'A'..'F'}: inc e
    if e > start and e < html.len and html[e] == '"':
      return "https://abs.twimg.com/responsive-web/client-web/ondemand.s." &
        html[start ..< e] & "a.js"
  raise newException(TransactionError,
    "Couldn't find the ondemand.s hash for chunk id " & chunkId & ".")

proc keyByteIndices*(js: string): tuple[row: int, rest: seq[int]] =
  ## Mirrors `\[(\d+)\],\s*16` over the ondemand.s chunk.
  var found: seq[int]
  var pos = 0
  while true:
    let i = js.find("],", pos)
    if i < 0: break
    pos = i + 1
    var k = i + 2
    while k < js.len and js[k] in Whitespace: inc k
    if not (k + 1 < js.len and js[k] == '1' and js[k + 1] == '6'): continue
    var j = i - 1
    while j >= 0 and js[j] in Digits: dec j
    if j >= 0 and js[j] == '[' and j < i - 1:
      found.add parseInt(js[j + 1 ..< i])
  if found.len == 0:
    raise newException(TransactionError, "Couldn't get the key byte indices from ondemand.s.")
  (found[0], found[1 .. ^1])

proc attr(tag, name: string): string =
  for q in ['"', '\'']:
    let needle = " " & name & "=" & q
    let i = tag.find(needle)
    if i >= 0:
      let s = i + needle.len
      let e = tag.find(q, s)
      if e > s: return tag[s ..< e]
  ""

proc siteVerificationKey*(html: string): string =
  ## content of <meta name="twitter-site-verification" content="...">
  var pos = 0
  while true:
    let i = html.find("<meta", pos)
    if i < 0: break
    let e = html.find('>', i)
    if e < 0: break
    pos = e
    let tag = html[i .. e]
    if attr(tag, "name") == "twitter-site-verification":
      let c = attr(tag, "content")
      if c.len > 0: return c
  raise newException(SessionError,
    "The x.com page has no twitter-site-verification key, so it wasn't served " &
    "logged in. Refresh AUTH_TOKEN and CT0.")

proc animationFrames*(html: string): seq[string] =
  ## For each element whose id starts with "loading-x-anim", in page order, the `d`
  ## attribute of the second path in its first group: what twifork reads as
  ## list(list(frame.children)[0].children)[1].get("d").
  var pos = 0
  while true:
    var i = html.find("id=\"loading-x-anim", pos)
    if i < 0: i = html.find("id='loading-x-anim", pos)
    if i < 0: break
    let close = html.find("</svg>", i)
    if close < 0: break
    pos = close
    let body = html[i ..< close]
    var ds: seq[string]
    var p = 0
    while ds.len < 2:
      let k = body.find(" d=\"", p)
      if k < 0: break
      let e = body.find('"', k + 4)
      ds.add body[k + 4 ..< e]
      p = e
    if ds.len < 2:
      raise newException(TransactionError, "An x.com loading animation has no path data.")
    result.add ds[1]
  if result.len < 4:
    raise newException(TransactionError,
      "Found " & $result.len & " loading animations on the x.com page, expected 4.")

# ---------------------------------------------------------------- Python-compatible math

proc pyRound(x: float): int =
  ## Python's round(x): halves go to the even neighbour.
  let f = floor(x)
  let d = x - f
  if d > 0.5: int(f) + 1
  elif d < 0.5: int(f)
  elif int(f) mod 2 == 0: int(f)
  else: int(f) + 1

proc pyRound2(x: float): float =
  ## Python's round(x, 2), which rounds the exact binary value like printf does.
  parseFloat(formatFloat(x, ffDecimal, 2))

proc floatToHex(x0: float): string =
  var x = x0
  var quotient = int(x)
  var fraction = x - float(quotient)
  while quotient > 0:
    quotient = int(x / 16)
    let remainder = int(x - float(quotient) * 16)
    result.insert(if remainder > 9: $chr(remainder + 55) else: $remainder, 0)
    x = float(quotient)
  if fraction == 0: return
  result.add '.'
  while fraction > 0:
    fraction *= 16
    let integer = int(fraction)
    fraction -= float(integer)
    result.add(if integer > 9: chr(integer + 55) else: chr(integer + ord('0')))

proc hexLower(n: int): string =
  if n == 0: return "0"
  var v = n
  while v > 0:
    result.insert($("0123456789abcdef"[v and 15]), 0)
    v = v shr 4

proc cubicCalc(a, b, m: float): float =
  3.0 * a * (1 - m) * (1 - m) * m + 3.0 * b * (1 - m) * m * m + m * m * m

proc cubicValue(c: seq[float], time: float): float =
  if time <= 0.0:
    var startGradient = 0.0
    if c[0] > 0.0: startGradient = c[1] / c[0]
    elif c[1] == 0.0 and c[2] > 0.0: startGradient = c[3] / c[2]
    return startGradient * time
  if time >= 1.0:
    var endGradient = 0.0
    if c[2] < 1.0: endGradient = (c[3] - 1.0) / (c[2] - 1.0)
    elif c[2] == 1.0 and c[0] < 1.0: endGradient = (c[1] - 1.0) / (c[0] - 1.0)
    return 1.0 + endGradient * (time - 1.0)
  var start = 0.0
  var stop = 1.0
  var mid = 0.0
  while start < stop:
    mid = (start + stop) / 2
    let xEst = cubicCalc(c[0], c[2], mid)
    if abs(time - xEst) < 0.00001:
      return cubicCalc(c[1], c[3], mid)
    if xEst < time: start = mid
    else: stop = mid
  cubicCalc(c[1], c[3], mid)

proc solve(value, minVal, maxVal: float, rounding: bool): float =
  let r = value * (maxVal - minVal) / 255 + minVal
  if rounding: floor(r) else: pyRound2(r)

proc animate(frames: seq[int], targetTime: float): string =
  let fromColor = [float(frames[0]), float(frames[1]), float(frames[2]), 1.0]
  let toColor = [float(frames[3]), float(frames[4]), float(frames[5]), 1.0]
  let toRotation = solve(float(frames[6]), 60.0, 360.0, true)
  var curves: seq[float]
  for i, item in frames[7 .. ^1]:
    curves.add solve(float(item), (if i mod 2 == 1: -1.0 else: 0.0), 1.0, false)
  let val = cubicValue(curves, targetTime)
  var parts: seq[string]
  for i in 0 ..< 3:
    let c = max(0.0, min(255.0, fromColor[i] * (1 - val) + toColor[i] * val))
    parts.add hexLower(pyRound(c))
  let rotation = 0.0 * (1 - val) + toRotation * val
  let rad = degToRad(rotation)
  for value in [cos(rad), -sin(rad), sin(rad), cos(rad)]:
    var rounded = pyRound2(value)
    if rounded < 0: rounded = -rounded
    let h = floatToHex(rounded)
    parts.add(if h.startsWith("."): ("0" & h).toLowerAscii
              elif h.len > 0: h
              else: "0")
  parts.add ["0", "0"]
  parts.join("").multiReplace((".", ""), ("-", ""))

proc parseFrameRow(d: string): seq[seq[int]] =
  ## d[9:].split("C"), each piece reduced to its integers.
  for item in d[min(9, d.len) .. ^1].split('C'):
    var row: seq[int]
    var cur = ""
    for ch in item & " ":
      if ch in Digits: cur.add ch
      elif cur.len > 0:
        row.add parseInt(cur)
        cur = ""
    result.add row

proc deriveKeys*(homeHtml, ondemandJs: string): TransactionKeys =
  ## Everything the handshake learns, from the two fetched documents.
  let key = siteVerificationKey(homeHtml)
  result.keyBytes = cast[seq[byte]](decode(key))
  let kb = result.keyBytes
  let (rowIdx, restIdx) = keyByteIndices(ondemandJs)
  let frames = animationFrames(homeHtml)
  if kb.len <= max(5, rowIdx):
    raise newException(TransactionError, "The site verification key is too short.")
  let arr = parseFrameRow(frames[int(kb[5]) mod 4])
  let rowIndex = int(kb[rowIdx]) mod 16
  var frameTime = 1
  for i in restIdx:
    if i >= kb.len: raise newException(TransactionError, "Key byte index out of range.")
    frameTime *= int(kb[i]) mod 16
  frameTime = int(floor(float(frameTime) / 10 + 0.5)) * 10
  if rowIndex >= arr.len or arr[rowIndex].len < 11:
    raise newException(TransactionError, "Unexpected loading-animation data.")
  result.animationKey = animate(arr[rowIndex], float(frameTime) / 4096)

proc generateId*(keys: TransactionKeys, meth, path: string,
    timeNow = int(epochTime()) - epochOffset): string =
  let data = meth & "!" & path & "!" & $timeNow & defaultKeyword & keys.animationKey
  let hash = sha256.digest(data).data
  var bytesArr = keys.keyBytes
  for i in 0 ..< 4: bytesArr.add byte((timeNow shr (i * 8)) and 0xff)
  bytesArr.add hash[0 ..< 16]
  bytesArr.add additionalRandomNumber
  let r = byte(rand(255))
  var outp = newString(bytesArr.len + 1)
  outp[0] = char(r)
  for i, b in bytesArr: outp[i + 1] = char(b xor r)
  encode(outp).strip(leading = false, chars = {'='})
