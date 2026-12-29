# Build from the repository root: docker build -f connector/packaging/Dockerfile .
FROM oven/bun:1.3.14 AS build
WORKDIR /build
COPY connector/package.json ./package.json
COPY connector/src ./src
# The core uses the shared conversation protocol from the monorepo.
COPY relay/src/conversation-protocol.ts /relay/src/conversation-protocol.ts
RUN bun build --compile --minify --no-compile-autoload-dotenv --no-compile-autoload-bunfig src/cli/main.ts --outfile /unbound-connector

FROM debian:bookworm-slim
RUN groupadd --gid 10001 unbound-connector \
 && useradd --uid 10001 --gid 10001 --home-dir /data --no-create-home --shell /usr/sbin/nologin unbound-connector \
 && mkdir -p /data /etc/unbound-connector \
 && chown 10001:10001 /data \
 && chmod 0700 /data
COPY --from=build /unbound-connector /usr/local/bin/unbound-connector
COPY connector/packaging/docker-config.json /etc/unbound-connector/config.json
USER 10001:10001
VOLUME ["/data"]
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD ["/usr/local/bin/unbound-connector", "status", "--json", "--config", "/etc/unbound-connector/config.json"]
ENTRYPOINT ["/usr/local/bin/unbound-connector"]
CMD ["serve", "--config", "/etc/unbound-connector/config.json"]
