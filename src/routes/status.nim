# SPDX-License-Identifier: AGPL-3.0-only
import asyncdispatch, strutils, sequtils, uri, options, sugar

import jester, karax/vdom

import router_utils
import ".."/[types, formatters, api]
import ../views/[general, status]
import ../xtime/xrecommend
from ../xtime/xlabs import reasonsOn

export uri, sequtils, options, sugar
export router_utils
export api, formatters
export status
export xrecommend

proc createStatusRouter*(cfg: Config) =
  router status:
    get "/@name/status/@id/?":
      cond '.' notin @"name"
      let id = @"id"

      if id.len > 19 or id.any(c => not c.isDigit):
        resp Http404, showError("Invalid tweet ID", cfg)

      let
        prefs = requestPrefs()
        sort = parseEnum[RankingMode](@"sort".toLowerAscii.capitalizeAscii, Relevance)

      # used for the infinite scroll feature
      if @"scroll".len > 0:
        let replies = await getReplies(id, getCursor(), sort)
        if replies.content.len == 0:
          resp Http204
        resp $renderReplies(replies, prefs, getPath(), sort=sort)

      let conv = await getTweet(id, getCursor(), sort)

      if conv == nil or conv.tweet == nil or conv.tweet.id == 0:
        var error = "Tweet not found"
        if conv != nil and conv.tweet != nil and conv.tweet.tombstone.len > 0:
          error = conv.tweet.tombstone
        resp Http404, showError(error, cfg)

      let
        title = pageTitle(conv.tweet)
        ogTitle = pageTitle(conv.tweet.user)
        desc = conv.tweet.text

      var
        images = conv.tweet.getPhotos.mapIt(it.url)
        video = ""

      let
        firstMediaKind = if conv.tweet.media.len > 0: conv.tweet.media[0].kind
                         else: photoMedia

      if firstMediaKind == videoMedia:
        images = @[conv.tweet.media[0].getThumb]
        video = getVideoEmbed(cfg, conv.tweet.id)
      elif firstMediaKind == gifMedia:
        images = @[conv.tweet.media[0].getThumb]
        video = getPicUrl(conv.tweet.media[0].gif.url)
      elif conv.tweet.card.isSome():
        let card = conv.tweet.card.get()
        if card.image.len > 0:
          images = @[card.image]
        elif card.video.isSome():
          images = @[card.video.get().thumb]

      let
        tweetUrl = getUrlPrefix(cfg) & "/" & conv.tweet.user.username & "/status/" & $conv.tweet.id
        oembedUrl = getUrlPrefix(cfg) & "/api/oembed?url=" & encodeUrl(tweetUrl)

      # x-time (experimental, toggled from the dashboard's Labs menu): the
      # sidebar starts this tweet's recommendations run via /api/recommend
      # only when its Recommended button is clicked. The replies fold under a
      # toggle, opened when sorting or paging through them.
      var html: VNode
      if recommendEnabled():
        let openReplies = @"sort".len > 0 or getCursor().len > 0
        html = renderRecommendLayout(
          renderConversation(conv, prefs, getPath() & "#m", sort,
                             collapseReplies = true, openReplies = openReplies,
                             reasonsPanel = reasonsOn), id)
      else:
        html = renderConversation(conv, prefs, getPath() & "#m", sort,
                                  reasonsPanel = reasonsOn)
      resp renderMain(html, request, cfg, prefs, title, desc, ogTitle,
                      images=images, video=video, oembed=oembedUrl)

    get "/@name/status/@id/history/?":
      cond '.' notin @"name"
      let id = @"id"

      if id.len > 19 or id.any(c => not c.isDigit):
        resp Http404, showError("Invalid tweet ID", cfg)

      let edits = await getGraphEditHistory(id)
      if edits.latest == nil or edits.latest.id == 0:
        resp Http404, showError("Tweet history not found", cfg)

      let
        prefs = requestPrefs()
        title = "History for " & pageTitle(edits.latest)
        ogTitle = "Edit History for " & pageTitle(edits.latest.user)
        desc = edits.latest.text

      let html = renderEditHistory(edits, prefs, getPath())
      resp renderMain(html, request, cfg, prefs, title, desc, ogTitle)

    get "/@name/@s/@id/@m/?@i?":
      cond @"s" in ["status", "statuses"]
      cond @"m" in ["video", "photo"]
      redirect("/$1/status/$2" % [@"name", @"id"])

    get "/@name/statuses/@id/?":
      redirect("/$1/status/$2" % [@"name", @"id"])

    get "/i/web/status/@id":
      redirect("/i/status/" & @"id")

    get "/@name/thread/@id/?":
      redirect("/$1/status/$2" % [@"name", @"id"])
