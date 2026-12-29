#!/bin/sh
# SPDX-License-Identifier: MIT
set -eu
umask 077
mkdir -p /data/tls
if [ ! -f /data/tls/mailbox.key ] && [ ! -f /data/tls/mailbox.crt ]; then
  echo '{"code":"dev.tls.started"}'
  if ! openssl req -x509 -newkey rsa:3072 -nodes -days 30 \
    -keyout /data/tls/mailbox.key -out /data/tls/mailbox.crt \
    -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 \
    -addext basicConstraints=critical,CA:TRUE >/dev/null 2>&1; then
    echo '{"code":"dev.tls.failed","errorCode":"dev_tls_generation_failed","errorRuntimeType":"OpenSSLError"}' >&2
    exit 1
  fi
  echo '{"code":"dev.tls.ok"}'
fi
if [ ! -s /data/tls/mailbox.key ] || [ ! -s /data/tls/mailbox.crt ]; then
  echo '{"code":"dev.tls.failed","errorCode":"dev_tls_incomplete","errorRuntimeType":"ConfigError"}' >&2
  exit 1
fi
echo '{"code":"dev.stack.started","mode":"embedded","witness":"required"}'
exec unbound-connector --serve --config /etc/unbound/config.json
