# The Soldat Reloaded website, account API and lobby. One static Go binary: the SQLite
# driver is pure Go and the site's templates and assets are embedded. The runtime image
# carries ffmpeg for the fallback transcode of AVI-only clip uploads from older clients;
# new clients upload their own H.264/AAC MP4.
FROM golang:1.27-bookworm AS build

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/platform ./cmd/platform

FROM debian:bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl ffmpeg \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --home-dir /app --shell /usr/sbin/nologin soldat \
    && mkdir -p /app /data \
    && chown -R soldat:soldat /app /data

COPY --from=build /out/platform /app/platform

WORKDIR /app
USER soldat
EXPOSE 8080

ENTRYPOINT ["/app/platform"]
