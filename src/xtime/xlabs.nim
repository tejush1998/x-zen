# Labs switches: the AI features the dashboard's Labs menu turns on and off.
# xrouter loads them from the meta table (experiment.<name>) at start and saves
# changes there; views and the engine just read these flags.
# Tweet recommendations keep their own flag in xrecommend.

var
  summaryOn* = true        # the ✦ summary button on profiles
  reasonsOn* = true        # the "Why they think this" panel on tweet pages
  feedTranslateOn* = true  # scrapes translate non-English feed tweets
  pageTranslateOn* = true  # profile/tweet pages translate automatically (off: a Translate link per tweet)
  classifyOn* = true       # scrapes sort new tweets into topics and noise
  eventsOn* = false        # scrapes look for events several tweets mention; off and out of the dashboard,
                           # since the per-tweet gist (classification) took its place
