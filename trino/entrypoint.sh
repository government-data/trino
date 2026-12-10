#!/bin/bash
# Starts a query-trino worker (quality-sdk decision 0011): bash, coreutils,
# curl and the JDK only (the image has no sed or grep).
#
#   - the tier's settings render Trino's etc directory under /data/trino/etc;
#   - the coordinator's shared secret and the lake user's keys are read
#     from their files into the environment Trino reads, never printed
#     (the catalogs the coordinator sends resolve `${ENV:…}` here);
#   - on SIGTERM the worker shuts down gracefully: it is told
#     `SHUTTING_DOWN`, takes no new task, finishes the running ones and
#     leaves, so a rolling restart cuts no query (V3, T16).
set -euo pipefail
MODULE=/etc/trino-module
# shellcheck source=tiers.sh
. "$MODULE/tiers.sh"
tier

ETC=/data/trino/etc
mkdir -p "$ETC"
cp "$MODULE"/etc/*.properties "$ETC/"
jvm=$(<"$MODULE/etc/jvm.config.in")
printf '%s\n' "${jvm//@HEAP@/$TRINO_HEAP}" >"$ETC/jvm.config"
cat >>"$ETC/config.properties" <<PROPS

# Tier ${TRINO_TIER:-l} (tiers.sh): the pool is the heap less the headroom;
# spill on its own volume, at the image's /home/trino (compose.yml).
memory.heap-headroom-per-node=${TRINO_HEADROOM}
query.max-memory-per-node=${TRINO_NODE_CAP}
spill-enabled=true
spiller-spill-path=/home/trino
spill-compression-codec=LZ4
shutdown.grace-period=${TRINO_SHUTDOWN_GRACE:-10s}
PROPS

secret() { # the first line of a secret file
  local line
  IFS= read -r line <"$1" || [ -n "$line" ]
  printf '%s' "$line"
}
TRINO_SHARED_SECRET=$(secret /run/secrets/trino-shared-secret)
TRINO_LAKE_ACCESS_KEY=$(secret /run/secrets/lake-query-engine-access-key)
TRINO_LAKE_SECRET_KEY=$(secret /run/secrets/lake-query-engine-secret-key)
export TRINO_SHARED_SECRET TRINO_LAKE_ACCESS_KEY TRINO_LAKE_SECRET_KEY

# The memory limits just written, for the observability module's Alloy:
# Trino exports neither (no bean of 484 carries query.max-memory-per-node
# or the headroom), so one JSON line with `qd_trino_limits` names them in
# bytes, at start and every TRINO_LIMITS_EVERY seconds (600). Alloy turns
# it into gauges (trino_limits_*) and drops the line before Loki; repeated
# so a restarted Alloy has them again within that time. A value it cannot
# read is left out.
limit_bytes() { # a Trino or JVM size (12GB, 5946MB, 26G) in bytes
  [[ ${1:-} =~ ^0*([0-9]+)(B|kB|K|MB|M|GB|G|TB|T)$ ]] || return 0
  local n=${BASH_REMATCH[1]}
  case ${BASH_REMATCH[2]} in
    B) echo "$n" ;;
    kB | K) echo $((n * 1024)) ;;
    MB | M) echo $((n * 1048576)) ;;
    GB | G) echo $((n * 1073741824)) ;;
    *) echo $((n * 1099511627776)) ;;
  esac
}
limits_line() {
  local pair var value line='{"level":"info","message":"memory limits","qd_trino_limits":true'
  for pair in headroom:TRINO_HEADROOM node_cap:TRINO_NODE_CAP; do
    var=${pair#*:}
    value=$(limit_bytes "${!var:-}")
    [ -z "$value" ] || line+=",\"${pair%%:*}_bytes\":$value"
  done
  echo "$line}"
}
(limits_line; while sleep "${TRINO_LIMITS_EVERY:-600}"; do limits_line; done) &

# The launcher's pid file of an earlier start (the data directory is the
# worker-data volume): it names a PID of the earlier container (16), which
# in this one may be another of its processes, and the launcher would
# refuse "already running as 16" (seen on a recreate at an update).
rm -f /data/trino/var/run/launcher.pid
/usr/lib/trino/bin/launcher run --etc-dir "$ETC" &
trino=$!
leave() {
  echo "graceful shutdown asked" >&2
  local code
  code=$(curl -sS -o /dev/stderr -w '%{http_code}' -X PUT -H 'X-Trino-User: qd-admin' \
    -H 'Content-Type: application/json' --data '"SHUTTING_DOWN"' \
    http://127.0.0.1:8091/v1/info/state) || code=000
  echo "state change: HTTP $code" >&2
  # Refused (a server still initializing answers 503) or unreachable: it
  # would never leave by itself and the stop would wait stop_grace_period
  # (30 min), so it is stopped now; it runs no task yet.
  case $code in 2??) ;; *) kill -TERM "$trino" ;; esac
}
trap leave TERM INT
# `wait` returns when a trapped signal arrives: wait again for Trino itself.
while kill -0 "$trino" 2>/dev/null; do
  wait "$trino" || true
done
