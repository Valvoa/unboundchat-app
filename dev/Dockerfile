# Build from the monorepo root; only source files enter the build context layers.
FROM oven/bun:1.3.14 AS build
WORKDIR /build/connector
COPY connector/package.json ./package.json
COPY connector/src ./src
COPY relay/src /build/relay/src
COPY protocol/reference/ts /build/protocol/reference/ts
RUN bun build --compile --minify --no-compile-autoload-dotenv --no-compile-autoload-bunfig src/cli/main.ts --outfile /unbound-connector

FROM python:3.11.14-slim-bookworm AS connector
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates openssl \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd --gid 10001 agent \
 && useradd --uid 10001 --gid 10001 --create-home agent \
 && mkdir -p /data /home/agent/.hermes /workspace \
 && chown -R 10001:10001 /data /home/agent /workspace \
 && chmod 0700 /data /home/agent/.hermes /workspace
COPY --from=build /unbound-connector /usr/local/bin/unbound-connector
COPY dev/connector-config.json /etc/unbound/config.json
COPY dev/connector-entrypoint.sh /opt/dev/connector-entrypoint.sh
ENV HOME=/home/agent HERMES_HOME=/home/agent/.hermes \
    XDG_CACHE_HOME=/home/agent/.hermes/cache \
    PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
USER 10001:10001
ENTRYPOINT ["sh", "/opt/dev/connector-entrypoint.sh"]

FROM connector AS hermes
USER root
# Stock Hermes v0.22.2, the same immutable upstream revision as the connector
# contract fixture. No patch, plugin, editable install or moving branch.
RUN apt-get update \
 && apt-get install -y --no-install-recommends build-essential git \
 && rm -rf /var/lib/apt/lists/* \
 && python -m pip install --no-cache-dir 'hermes-agent[all] @ https://github.com/NousResearch/hermes-agent/archive/91483c6294d6e4cfc28ea18bf97badff33eb82e0.tar.gz'
COPY dev/hermes-entrypoint.py /opt/dev/hermes-entrypoint.py
USER 10001:10001
WORKDIR /workspace
ENTRYPOINT ["python", "/opt/dev/hermes-entrypoint.py"]
