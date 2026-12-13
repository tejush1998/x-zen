# x-time folds: which tweets the dashboard tucks under "+N more", and the config
# and prompt pieces they rely on.
import std/[unittest, json, os, options, strutils, tables]
import ".."/src/xtime/[xstore, xconfig, xfold, xllm, xevents]

proc tweet(id, created: string; lang = "en"): Tweet =
  Tweet(id: id, text: "t" & id, authorUsername: "a", createdAt: created, lang: lang)

proc labelled(store: XStore, id, form: string, relevant: Option[bool]) =
  store.setTweetForms(@[Assignment(tweetId: id, form: form, relevant: relevant)])

let dbPath = getTempDir() / "xfold_test.db"
for suffix in ["", "-wal", "-shm"]: removeFile(dbPath & suffix)
let store = openStore(dbPath)

# eight tweets on one event over two days, plus a Chinese opinion and two how-tos
var tweets: seq[Tweet] = @[]
for i in 1 .. 8:
  tweets.add tweet($i, "2026-12-0" & (if i <= 4: "5" else: "6") & "T0" & $i & ":00:00+00:00")
tweets.add tweet("zh1", "2026-12-06T10:00:00+00:00", "zh")
tweets.add tweet("how1", "2026-12-06T11:00:00+00:00")
tweets.add tweet("how2", "2026-12-06T12:00:00+00:00")
discard store.insertTweets(tweets, "1796563627955")
store.setDayEvents("2026-12-05", %*[{"title": "Jensen Huang resigns", "summary": "",
  "tweetIds": ["1", "2", "3", "4"]}], 4)
# the same event the next day, its title spelled differently
store.setDayEvents("2026-12-06", %*[{"title": "jensen huang resigns", "summary": "",
  "tweetIds": ["5", "6", "7", "8"]}], 4)
store.setTweetLanguages(@[("zh1", "zh")])  # classification stores lang, not insertTweets
store.labelled("zh1", "opinion", some(false))
store.labelled("how1", "how_to", some(false))
store.labelled("how2", "how_to", some(true))
store.labelled("7", "launch", some(true))  # relevant launches keep showing
store.labelled("8", "launch", some(false))

proc loaded(id: string): Tweet =
  result = store.getTweetById(id)
  check not result.isNil

let opts = FoldOpts(enabled: true, takes: 3, takesDays: 7, langs: @["zh"],
  otherHowTo: true, interests: "AI coding")

suite "fold rules":
  test "an event's tweets are numbered across days, oldest first":
    let takes = store.eventTakes("2026-12-06", 7)
    check takes["1"][1] == 1
    check takes["4"][1] == 4
    check takes["8"][1] == 8
    check takes["8"][0] == "jensen huang resigns"  # the latest day's spelling

  test "the first takes show and later ones fold, except relevant launches":
    let f = newFolder(store, opts, "2026-12-06")
    check f.foldLabel(loaded("3")) == ""
    check f.foldLabel(loaded("4")) == "more takes on jensen huang resigns"
    check f.foldLabel(loaded("7")) == ""
    check f.foldLabel(loaded("8")) == "more takes on jensen huang resigns"

  test "language and how-to folds":
    let f = newFolder(store, opts, "2026-12-06")
    check f.foldLabel(loaded("zh1")) == "Chinese explainers and opinion"
    check f.foldLabel(loaded("how1")) == "how-tos outside your interests"
    check f.foldLabel(loaded("how2")) == ""

  test "nothing folds when the section is missing or a rule is off":
    check newFolder(store, FoldOpts(), "2026-12-06").foldLabel(loaded("8")) == ""
    var noTakes = opts
    noTakes.takes = 0
    check newFolder(store, noTakes, "2026-12-06").foldLabel(loaded("8")) == ""

suite "config and prompts":
  test "fold section parsing":
    let path = getTempDir() / "xfold_conf.jsonc"
    let base = """{"provider": "p", "providers": {"p": {"model": "m", "baseUrl": "u"}}"""
    writeFile(path, base & "}")
    let off = loadXTimeConf(path)
    check not off.fold.enabled
    check not off.classify.forms
    check off.events.lookbackDays == 0
    writeFile(path, base & """, "fold": {"langs": ["ZH"], "otherHowTo": true}}""")
    let noInterests = loadXTimeConf(path)
    check noInterests.fold.enabled
    check noInterests.fold.takes == 3
    check noInterests.fold.langs == @["zh"]
    check not noInterests.fold.otherHowTo  # meaningless without interests
    check noInterests.classify.forms
    check noInterests.events.lookbackDays == 7
    writeFile(path, base & """, "fold": {"otherHowTo": true, "interests": "AI coding"}}""")
    let full = loadXTimeConf(path)
    check full.fold.otherHowTo
    check full.classify.interests == "AI coding"

  test "classify prompt asks for form and relevance only when configured":
    let plain = buildClassifySystemPrompt(@[], 20)
    check "form" notin plain
    let forms = buildClassifySystemPrompt(@[], 20, true, "")
    check "\"form\":\"news\"" in forms
    check "relevant" notin forms
    let both = buildClassifySystemPrompt(@[], 20, true, "AI coding")
    check "interests are: AI coding" in both
    check "\"relevant\":false" in both

  test "events prompt lists earlier titles to reuse":
    check "previous days" notin buildEventsSystemPrompt(2)
    let p = buildEventsSystemPrompt(2, @["Jensen Huang resigns"])
    check "- Jensen Huang resigns" in p
    check "exactly as written" in p
