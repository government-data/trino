# A worker's sizing (core decision 0090, point 6.1, tier L: workers of 8–16
# vCPU and 32–64 GB). Any value can be set in the environment instead. No
# heap dump, no -Xms.
#
# Measured on the load test of 2026-12-09 (r6i.xlarge workers, 4 vCPU /
# 31 GiB): a query took at most 27 % of the heap per node (cap 5946MB of
# 22087M) and the workers' memory stayed at 5–6 GiB. A query may now take
# TRINO_CAP_PERCENT (55) of the heap per node, with TRINO_HEADROOM_PERCENT
# (20, at least 1 GB) kept for what Trino does not track; the rest of the
# pool is for the other queries running beside it.
# shellcheck shell=bash
tier() {
  local heap headroom cap
  case "${TRINO_TIER:-l}" in
    # A smaller worker, for tests and pilots only.
    s) heap=10G ;;
    l) heap=26G ;;
    *) echo "TRINO_TIER: s or l, not ${TRINO_TIER}" >&2; return 1 ;;
  esac
  # A tier assumes its machine's memory: on a smaller one the heap shrinks
  # to TRINO_HEAP_PERCENT (70) of it, or the kernel kills the JVM before it
  # reaches -Xmx. Values set in the environment are kept.
  if [ -z "${TRINO_HEAP:-}" ]; then
    fit "$heap"
  fi
  TRINO_HEAP=${TRINO_HEAP:-$heap}
  shares "$(mb "$TRINO_HEAP")"
  TRINO_HEADROOM=${TRINO_HEADROOM:-$headroom}
  TRINO_NODE_CAP=${TRINO_NODE_CAP:-$cap}
}

# The headroom and a query's cap per node for a heap of $1 MB (`headroom`,
# `cap` in the caller): shares of the heap, the cap never past what the
# headroom leaves.
shares() {
  local heap=$1 h c
  h=$((heap * ${TRINO_HEADROOM_PERCENT:-20} / 100))
  ((h >= 1024)) || h=1024
  c=$((heap * ${TRINO_CAP_PERCENT:-55} / 100))
  ((c <= heap - h)) || c=$((heap - h))
  headroom=${h}MB
  cap=${c}MB
}

# A size (`26G`, `3GB`, `512MB`, `512M`) in MB.
mb() {
  local n=${1%B}
  case "$n" in
    *G) echo $((${n%G} * 1024)) ;;
    *M) echo "${n%M}" ;;
    *) echo $((n / 1048576)) ;;
  esac
}

# The memory this container may use, in MB: its cgroup's limit, else the
# machine's (TRINO_MEMINFO, /proc/meminfo).
memory_mb() {
  local limit key value _
  if [ -r "${TRINO_CGROUP_MAX:-/sys/fs/cgroup/memory.max}" ] &&
    read -r limit <"${TRINO_CGROUP_MAX:-/sys/fs/cgroup/memory.max}" && [ "$limit" != max ]; then
    echo $((limit / 1048576))
    return
  fi
  while read -r key value _; do
    if [ "$key" = MemTotal: ]; then
      echo $((value / 1024))
      return
    fi
  done <"${TRINO_MEMINFO:-/proc/meminfo}"
}

# The tier's heap (`heap` in the caller) shrunk to the machine when it
# does not fit: to TRINO_HEAP_PERCENT of the memory.
fit() {
  local memory most heap_mb
  memory=$(memory_mb) || return 0
  [ -n "$memory" ] || return 0
  most=$((memory * ${TRINO_HEAP_PERCENT:-70} / 100))
  heap_mb=$(mb "$1")
  ((heap_mb > most)) || return 0
  heap=${most}M
}
