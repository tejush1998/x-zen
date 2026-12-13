# x-time folds: tweets the dashboard tucks under a "+N more" line in their topic,
# because you rarely open or like them (the "fold" section of the config):
# - takes: an event's tweets after its first few, the pile-on
# - langs: explainers and opinion in the listed languages
# - otherHowTo: how-tos outside your interests
# Tweets classified before forms existed have no form, so only "takes" can fold them.
import std/[json, tables, sets, strutils, algorithm, options]
import xconfig, xstore

const langNames = {"zh": "Chinese", "ja": "Japanese", "ko": "Korean", "ru": "Russian",
  "es": "Spanish", "pt": "Portuguese", "fr": "French", "de": "German", "it": "Italian",
  "hi": "Hindi", "ar": "Arabic", "tr": "Turkish", "id": "Indonesian", "vi": "Vietnamese"}.toTable

proc langFoldLabel*(code: string): string =
  langNames.getOrDefault(code, code.toUpperAscii) & " explainers and opinion"

const otherHowToLabel* = "how-tos outside your interests"

proc keepsTakes(tw: Tweet): bool =
  ## Relevant how-tos, launches and data still show however late they come in an event.
  tw.relevant.get(false) and tw.form in ["how_to", "launch", "data"]

proc eventTakes*(store: XStore, day: string, days: int): Table[string, (string, int)] =
  ## tweet id -> (event title, its 1-based place among the event's tweets by time),
  ## over the events of `day` and the days before it. Events match by title,
  ## which xevents keeps the same across days.
  var byTitle = initOrderedTable[string, (string, seq[string])]()  # lowercased -> (title, ids)
  var dayEvents = store.getRecentEvents(day, days - 1)
  let today = store.getDayEvents(day)
  if today.isSome: dayEvents.add (day: day, events: today.get.events)
  var all: seq[string] = @[]
  var seen = initHashSet[string]()
  for (d, events) in dayEvents:
    for ev in events.getElems():
      let title = ev{"title"}.getStr().strip()
      if title.len == 0: continue
      let key = title.toLowerAscii()
      if not byTitle.hasKey(key): byTitle[key] = (title, @[])
      byTitle[key][0] = title  # the latest day's spelling
      for id in ev{"tweetIds"}.getElems():
        let s = id.getStr()
        if s.len == 0 or seen.containsOrIncl(s): continue  # a tweet stays with its first event
        byTitle[key][1].add s
        all.add s
  let times = store.getCreatedTimes(all)
  for key, entry in byTitle.pairs:
    let title = entry[0]
    var sorted = entry[1]
    sorted.sort(proc(a, b: string): int =
      let c = cmp(times.getOrDefault(a), times.getOrDefault(b))
      if c != 0: c else: cmp(a, b))
    for i, id in sorted: result[id] = (title, i + 1)

type Folder* = object
  opts: FoldOpts
  takes: Table[string, (string, int)]

proc newFolder*(store: XStore, opts: FoldOpts, day: string): Folder =
  ## Numbers the recent events' tweets once, for every topic of a snapshot.
  result.opts = opts
  if opts.enabled and opts.takes > 0 and day.len > 0:
    result.takes = store.eventTakes(day, opts.takesDays)

proc foldLabel*(f: Folder, tw: Tweet): string =
  ## Why the tweet folds (the "+N more ..." line's wording), or "" when it shows.
  if not f.opts.enabled: return ""
  if f.takes.hasKey(tw.id):
    let (title, place) = f.takes[tw.id]
    if place > f.opts.takes and not keepsTakes(tw):
      return "more takes on " & title
  if tw.lang in f.opts.langs and tw.form in ["mechanism", "opinion"]:
    return langFoldLabel(tw.lang)
  if f.opts.otherHowTo and tw.form == "how_to" and tw.relevant == some(false):
    return otherHowToLabel
  ""
