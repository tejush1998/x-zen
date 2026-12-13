## Endpoints, tokens and feature flags, copied from twifork (twikit/constants.py,
## twikit/client/gql.py, twikit/client/v11.py) so requests look exactly like the ones
## twifork sent.

const
  bearerToken* = "AAAAAAAAAAAAAAAAAAAAANRILgAAAAAAnNwIzUejRCOuH5E6I8xnZz4puTs%3D1Zv7ttfk8LF81IUq16cHjhLTvJu4FA33AGWWjCpTnA"

  # twifork's default user agent. It's a Safari string even though the TLS layer
  # impersonates Chrome 124; that's the combination X accepted from twifork,
  # so it's kept as is.
  userAgent* = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_6_1) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
  impersonateTarget* = "chrome124"
  language* = "en-US"

  gql = "https://x.com/i/api/graphql/"
  homeTimelineUrl* = gql & "-X_hcgQzmHGl29-UXxz4sw/HomeTimeline"
  favoriteTweetUrl* = gql & "lI07N6Otwv1PhnEgXILM7A/FavoriteTweet"
  # from x.com's logged-in JS bundle (queryId:"…",operationName:"CreateTweet"), as x-people used on 2026-11-16
  createTweetQid* = "l4hk8uVGvR-a8kzQ4nOhPA"
  createTweetUrl* = gql & createTweetQid & "/CreateTweet"
  unfavoriteTweetUrl* = gql & "ZYKSe-w7KEslx3JhSIk5LA/UnfavoriteTweet"
  userByScreenNameUrl* = gql & "NimuplG1OB7Fd2btCLdBOw/UserByScreenName"
  createFriendshipsUrl* = "https://x.com/i/api/1.1/friendships/create.json"
  destroyFriendshipsUrl* = "https://x.com/i/api/1.1/friendships/destroy.json"
  settingsUrl* = "https://api.x.com/1.1/account/settings.json"
  mediaUploadUrl* = "https://upload.x.com/i/media/upload.json"
  homePageUrl* = "https://x.com/i/jf/"   ## the page the transaction-id handshake reads

  features* = """{"creator_subscriptions_tweet_preview_api_enabled":true,""" &
    """"c9s_tweet_anatomy_moderator_badge_enabled":true,""" &
    """"tweetypie_unmention_optimization_enabled":true,""" &
    """"responsive_web_edit_tweet_api_enabled":true,""" &
    """"graphql_is_translatable_rweb_tweet_is_translatable_enabled":true,""" &
    """"view_counts_everywhere_api_enabled":true,""" &
    """"longform_notetweets_consumption_enabled":true,""" &
    """"responsive_web_twitter_article_tweet_consumption_enabled":true,""" &
    """"tweet_awards_web_tipping_enabled":false,""" &
    """"longform_notetweets_rich_text_read_enabled":true,""" &
    """"longform_notetweets_inline_media_enabled":true,""" &
    """"rweb_video_timestamps_enabled":true,""" &
    """"responsive_web_graphql_exclude_directive_enabled":true,""" &
    """"verified_phone_label_enabled":false,""" &
    """"freedom_of_speech_not_reach_fetch_enabled":true,""" &
    """"standardized_nudges_misinfo":true,""" &
    """"tweet_with_visibility_results_prefer_gql_limited_actions_policy_enabled":true,""" &
    """"responsive_web_media_download_video_enabled":false,""" &
    """"responsive_web_graphql_skip_user_profile_image_extensions_enabled":false,""" &
    """"responsive_web_graphql_timeline_navigation_enabled":true,""" &
    """"responsive_web_enhance_cards_enabled":false,""" &
    """"profile_label_improvements_pcf_label_in_post_enabled":true}"""

  userFeatures* = """{"hidden_profile_likes_enabled":true,""" &
    """"hidden_profile_subscriptions_enabled":true,""" &
    """"responsive_web_graphql_exclude_directive_enabled":true,""" &
    """"verified_phone_label_enabled":false,""" &
    """"subscriptions_verification_info_is_identity_verified_enabled":true,""" &
    """"subscriptions_verification_info_verified_since_enabled":true,""" &
    """"highlights_tweets_tab_ui_enabled":true,""" &
    """"responsive_web_twitter_article_notes_tab_enabled":false,""" &
    """"creator_subscriptions_tweet_preview_api_enabled":true,""" &
    """"responsive_web_graphql_skip_user_profile_image_extensions_enabled":false,""" &
    """"responsive_web_graphql_timeline_navigation_enabled":true,""" &
    """"profile_label_improvements_pcf_label_in_post_enabled":true}"""
