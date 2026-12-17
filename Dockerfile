# The gather game server: the Odin dedicated server, built with its WM-v4 defaults and
# the maps in assets/ (ctf_Tv included), linked against Ubuntu 24.04's system libraries.
# It runs beside the platform, sharing the /data SQLite volume.
FROM ubuntu:24.04 AS build

ARG ODIN_VERSION=dev-2026-10

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates curl xz-utils clang \
        libsqlite3-dev libenet-dev libcurl4-openssl-dev zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL "https://github.com/odin-lang/Odin/releases/download/${ODIN_VERSION}/odin-linux-amd64-${ODIN_VERSION}.tar.gz" \
        | tar -xz -C /opt \
    && mv /opt/odin-linux-amd64-* /opt/odin \
    && ln -s /opt/odin/odin /usr/local/bin/odin \
    && bash /opt/odin/vendor/stb/src/build_stb.sh unix

WORKDIR /src
COPY core ./core
COPY apps/server ./apps/server
RUN mkdir -p /out && odin build apps/server -o:speed -out:/out/soldatreloaded-server

FROM ubuntu:24.04

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates libsqlite3-0 libenet7 libcurl4t64 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --home-dir /app --shell /usr/sbin/nologin soldat \
    && mkdir -p /app /data \
    && chown -R soldat:soldat /app /data

COPY --from=build --chown=soldat:soldat /out/soldatreloaded-server /app/soldatreloaded-server
COPY --chown=soldat:soldat assets/data /app/data
COPY --chown=soldat:soldat assets/weapons.ini /app/weapons.ini
COPY --chown=soldat:soldat assets/server.config.mjson /app/server.config.mjson
COPY --chown=soldat:soldat license.md /app/license.md

WORKDIR /app
USER soldat
EXPOSE 23073/udp

ENTRYPOINT ["/app/soldatreloaded-server"]
