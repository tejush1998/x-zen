<p align="center"><img src="public/xtime/logo.svg" width="88" alt=""></p>

# X Zen

**Your X feed as a short list of topics. Then it ends.**

One scrape. One list. And you've caught up. No infinite scroll, no replies, no posting.
Self-hosted, free and open source.

<p align="center">
  <img src="screenshots/x-zen.gif" alt="A doomscroll gets pulled into X Zen's list of topics, the list ends, and a tweet opens in Nitter with its replies and the author's profile" width="100%">
</p>

The best way to keep up with your feed is as a list of topics. It saves you from excessive context switching and keeps doomscrolling from taking over. It's about taking in information with a level head, and taking back your time without the fear of missing out.

## What can I do and not do?

You can't post, reply, or scroll a regular chronological home timeline. If that
sounds hard, it is. But that's the point: nothing to
post, no replies to check, nothing pulling you back in every five minutes.

You can still like a tweet or follow someone. Those are one-sided: you act on
what you read, and nothing comes back to pull you in. If you really need to
post, see the end of [Setup](#setup).

## What does it do differently?

- **Gists**: every tweet gets a one-line gist above it: what it claims or
  implies and the reason it gives ("Argues X because Y"). The same LLM call that
  sorts tweets into topics writes it, so it costs no extra calls; the tweet itself
  sits underneath, two lines until you click it. **Reclassify this batch** in
  **Settings** adds gists to tweets scraped before this existed.
- **Folds**: tweets you rarely open sit under a "+N more …" line at the end of
  their topic, one click away. You can fold explainers and opinion in other
  languages, and how-tos outside the interests you describe. Set it up in the
  `"fold"` section of `data/xtime.config.jsonc`; without it nothing folds.
- **One scrape a day**: once today's scrape is done, the Scrape button waits
  until tomorrow. Change `"scrapesPerDay"` in `data/xtime.config.jsonc` for
  more (0 for no limit).
- **Tweet recommendations** — switch it on
  from the dashboard's **Settings** menu. While it is on, every tweet page gets a **Recommended** button
  in the sidebar; clicking it finds 4-5 tweets worth reading next (nothing
  runs until you click). The LLM reads the tweet and a sample of its replies,
  writes three X searches (the core topic, an angle the replies raise, and
  fresh takes), then picks the best results with a one-line reason each.
  The picks are optimized for similarity to the tweet you're reading, not
  for clicks.
- **Profile summaries**: the ✦ button next to a profile's follow button
  toggles a section above the bio summarizing the user's posts, quotes and
  replies from the last two weeks (up to 100, no plain retweets): a
  one-line overview, then one line per topic they post about with their
  stance on it. 
- **Why they think this**: the **⋯** menu next to a tweet's date has
  "Why does @author think this?", which finds the author's own earlier
  posts that explain it. The LLM states the claim and the main
  pushback from the replies, then searches the author's posts from the last
  six months and reads their latest posts and replies. It shows their tweets
  as a list of one-line notes, each linking to the tweet: evidence, what
  sources tell them, cause and effect, and answers to the pushback, plus
  posts by others they retweeted when those make a point more fully. Settings in the
  `"reasons"` section of `data/xtime.config.jsonc`; on/off in **Settings**.
  A run uses about 4 of the account's 50 X searches per 15 minutes and
  won't start when too few are left. Results are kept in SQLite, so
  reopening a tweet costs nothing; Refresh searches again.
- **Live translation**: on profiles, tweet pages and search, non-English
  tweets, quoted tweets and the bio are translated to English in place, with
  a "Show original" toggle under each.


## Setup

You need Docker, an X account and an LLM API key.

1. **Copy two cookies from X.** Log in to x.com in your browser, open
   DevTools → Application (Firefox: Storage) → Cookies → `https://x.com`, and
   copy the values of `auth_token` and `ct0`. They last for months and give
   full access to your account, so keep `.env` private.
2. **Get an LLM API key.** The default config uses
   [OpenRouter](https://openrouter.ai/keys): sign up, create a key and add a
   few dollars of credit. To use another OpenAI-compatible provider or a local
   model, see the FAQ.
3. **Download X Zen and fill in `.env`:**

   ```bash
   git clone https://github.com/tejush1998/x-zen.git
   cd x-zen
   cp .env.example .env
   ```

   Paste the two cookies into `AUTH_TOKEN` and `CT0`, and the key into
   `LLM_API_KEY`.

4. **Start it:**

   ```bash
   docker compose up -d --build
   ```

5. Open `http://localhost:8080` and click **Scrape**. Nitter's own
   pages (profiles, tweets, search, RSS) are at `http://localhost:8080/`.

Settings are in `data/xtime.config.jsonc`, each explained in a comment; run
`docker compose restart` after editing. When a scrape fails with "Cookies are
expired or invalid", put fresh values in `.env` and run
`docker compose up -d --force-recreate`.

If you really want to post, ask your coding agent to run `tools/post "text"`
(`--reply-to <tweet URL>`, `--media FILE`). It shows the text and asks before posting.

## FAQ

**Are my cookies safe?** `auth_token` and `ct0` stay in `.env` on your
machine and are only sent to x.com, the same way your browser sends them.
The only other service X Zen talks to is the LLM you configure. It gets tweet
text to sort and translate, never your cookies.

**Can my X account get banned?** Unlikely with normal use, but automated
access is against X's terms, so it's not risk-free. I've used it daily for
months without a ban.

**What does it cost?** X Zen is free. The LLM calls are on your key: a
scrape sends the new tweets (about 60) to the LLM to name the topics and sort
the tweets (and write each one's gist), plus any translations. On a small, fast model that's a fraction
of a cent per scrape.

**Can I use a local model?** Any OpenAI-compatible server that supports JSON
mode should work, with no API key. Add a provider in
`data/xtime.config.jsonc` and set `"provider"` to it, for example:

```jsonc
"local": {
  "model": "qwen3:8b",
  // Docker: the host machine is host.docker.internal, not localhost
  "baseUrl": "http://host.docker.internal:11434/v1",
  "apiKeyEnv": ""
}
```

**Why not just use the Following tab?** It's still a feed: chronological,
mixed topics, and it never ends. X Zen reads your For You feed (the one that
knows what you're into), groups it by topic so you aren't jumping from
politics to AI to crypto, and stops when you've seen it all.

## Without Docker

For working on the code, or to run X Zen as a single native binary. You
need [Nim](https://nim-lang.org/install.html) 2.2, libsass and
[libcurl-impersonate](https://github.com/lexiforest/curl-impersonate) (on a Mac,
`brew install curl-impersonate`; on Linux, a release build in `/usr/local/lib`);
on Debian/Ubuntu also `libpcre3` and `libsqlite3-0`. With `.env` filled in as
above, from the repo root:

```bash
nimble install -y --depsOnly
nimble scss && nimble md      # the CSS and the About page
cp nitter.example.conf nitter.conf
cp xtime.config.example.jsonc xtime.config.jsonc
nim c -d:release -o:xclient/bin/xclient xclient/src/xclient.nim
set -a; . ./.env; set +a; xclient/bin/xclient sessions   # again whenever the cookies change
nim c -d:release -o:./xnitter src/nitter.nim && ./xnitter
```

On a Mac, `nimble scss` can't find Homebrew's libsass. Build the CSS generator
and run it directly instead:
`nim c -o:/tmp/gencss tools/gencss && DYLD_LIBRARY_PATH=/opt/homebrew/opt/libsass/lib /tmp/gencss`.

Based on [Nitter](https://github.com/zedeus/nitter) (AGPLv3).
