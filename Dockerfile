FROM nimlang/nim:2.2.10 AS nim

RUN apt-get update \
    && apt-get install -y --no-install-recommends libsass-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src/nitter

COPY nitter.nimble .
RUN nimble install -y --depsOnly

COPY . .
RUN nimble build -d:release -d:strip \
    && nimble scss \
    && nimble md \
    && nim c -d:release -d:strip --hints:off -o:xclient-bin xclient/src/xclient.nim

# Same Debian release as the build stage, so the binary finds the glibc it was linked against
FROM debian:bookworm-slim
LABEL org.opencontainers.image.source="https://github.com/tejush1998/x-zen"

RUN apt-get update \
    && apt-get install -y --no-install-recommends libpcre3 libsqlite3-0 ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

# libcurl-impersonate: the X client (xclient) sends requests through it so X sees a
# real browser's TLS fingerprint. Loaded at runtime from /usr/local/lib.
ARG TARGETARCH
ARG CURL_IMPERSONATE_VERSION=2.3.3
RUN set -e; \
    case "$TARGETARCH" in \
      amd64) arch=x86_64; sum=5148bed592cd55ac6850634054d3a13233d4697cd36bb3147d026885fbfa4552 ;; \
      arm64) arch=aarch64; sum=c6b7a6c81f2c9968a84fff28bd8856d630a12b278884748d914627f03b78c8ef ;; \
      *) echo "no libcurl-impersonate build for $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /tmp/ci.tgz "https://github.com/lexiforest/curl-impersonate/releases/download/v${CURL_IMPERSONATE_VERSION}/libcurl-impersonate-v${CURL_IMPERSONATE_VERSION}.${arch}-linux-gnu.tar.gz"; \
    echo "$sum  /tmp/ci.tgz" | sha256sum -c -; \
    tar -xzf /tmp/ci.tgz -C /usr/local/lib --wildcards 'libcurl-impersonate.so*'; \
    rm /tmp/ci.tgz; ldconfig

WORKDIR /app
COPY --from=nim /src/nitter/nitter ./xnitter
# the X client on its own, for tools/post
COPY --from=nim /src/nitter/xclient-bin ./xclient
COPY --from=nim /src/nitter/public ./public
COPY nitter.example.conf xtime.config.example.jsonc docker-entrypoint.sh ./

# Everything that changes at runtime lives in /data
ENV NITTER_CONF_FILE=/data/nitter.conf \
    NITTER_SESSIONS_FILE=/data/sessions.jsonl \
    XTIME_CONF_FILE=/data/xtime.config.jsonc \
    XTIME_DB_FILE=/data/feed.db
VOLUME /data
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --retries=2 \
    CMD curl -fsS -o /dev/null http://127.0.0.1:8080/xtime/
ENTRYPOINT ["./docker-entrypoint.sh"]
