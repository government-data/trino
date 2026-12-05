# A worker's sizing (core decision 0090, point 6.1, tier L: workers of 8–16
# vCPU and 32–64 GB): estimates until T11 to T13 measure them. Any value
# can be set in the environment instead. No heap dump, no -Xms.
# shellcheck shell=bash
tier() {
  local heap headroom cap
  case "${TRINO_TIER:-l}" in
    # A smaller worker, for tests and pilots only.
    s) heap=10G headroom=3GB cap=5GB ;;
    l) heap=26G headroom=6GB cap=7GB ;;
    *) echo "TRINO_TIER: s or l, not ${TRINO_TIER}" >&2; return 1 ;;
  esac
  # A tier assumes its machine's memory: on a smaller one the heap shrinks
  # to TRINO_HEAP_PERCENT (70) of it and the headroom and cap with it, or
  # the kernel kills the JVM before it reaches -Xmx. Values set in the
  # environment are kept.
  if [ -z "${TRINO_HEAP:-}" ]; then
    fit "$heap" "$headroom" "$cap"
  fi
  TRINO_HEAP=${TRINO_HEAP:-$heap}
  TRINO_HEADROOM=${TRINO_HEADROOM:-$headroom}
  TRINO_NODE_CAP=${TRINO_NODE_CAP:-$cap}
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

# The tier's heap, headroom and cap (`heap`, `headroom`, `cap` in the
# caller) shrunk to the machine when its heap does not fit: the heap to
# TRINO_HEAP_PERCENT of the memory, the headroom to the tier's share of
# the heap, the cap to what is left of the pool.
fit() {
  local memory most heap_mb
  memory=$(memory_mb) || return 0
  [ -n "$memory" ] || return 0
  most=$((memory * ${TRINO_HEAP_PERCENT:-70} / 100))
  heap_mb=$(mb "$1")
  ((heap_mb > most)) || return 0
  headroom=$(($(mb "$2") * most / heap_mb))MB
  cap=$(($(mb "$3") * most / heap_mb))MB
  if (($(mb "$cap") > most - $(mb "$headroom"))); then
    cap=$((most - $(mb "$headroom")))MB
  fi
  heap=${most}M
}
