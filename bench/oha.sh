#!/bin/bash
# Runs inside the bench container, called by run.sh. Measures one server from the outside
# via host /proc and cgroup counters, so nothing but the server runs on its cores.
#
#   oha.sh round <framework> <container-id>      one full round, prints key=value lines
#   oha.sh syscalls <framework> <container-id>   strace -c table for $SYSCALL_REQUESTS requests

set -euo pipefail

: "${CONCURRENCY:?}" "${WARMUP_S:?}" "${DURATION_S:?}" "${ENDPOINT:?}" "${SERVER_CPUS:?}" "${LOAD_CPUS:?}"

MODE=$1
FW=$2
CID=$3
URL="http://$FW:3000/$ENDPOINT"
URLS="/tmp/urls-$FW.txt"
READY_TIMEOUT_S=30

# oha asks for gzip by default; the benchmark measures rendering, not compression
OHA=(oha --disable-compression --no-tui --output-format json -c "$CONCURRENCY" --urls-from-file)

die() { echo "error: $FW: $*" >&2; exit 1; }

calc() { awk "BEGIN {printf \"$1\", $2}"; }

# Works for both the systemd and the cgroupfs driver
find_cgroup() {
  local dir
  for dir in "/sys/fs/cgroup/system.slice/docker-$CID.scope" "/sys/fs/cgroup/docker/$CID"; do
    if [ -n "$(cat "$dir/cgroup.procs" 2>/dev/null)" ]; then
      echo "$dir"
      return
    fi
  done
  return 1
}

cpu_us() { awk '$1 == "usage_usec" {print $2}' "$1/cpu.stat"; }

# Sum of a /proc/<pid>/status memory field over the server's processes, in MB
proc_mem_mb() {
  local field=$1 pid
  while read -r pid; do
    cat "/proc/$pid/status" 2>/dev/null || true
  done < "$SERVER_CG/cgroup.procs" | awk -v f="$field:" '$1 == f {kb += $2} END {printf "%.1f", kb / 1024}'
}

# "<steal> <total>" jiffies of the whole machine
steal_total() { awk '$1 == "cpu" {for (i = 2; i <= 9; i++) t += $i; print $9, t}' /proc/stat; }

# oha has no counter mode; it picks a random line per request, so every request carries a
# value the page must render. Equal digit counts keep a framework's responses equal in size.
write_urls() { seq 10000 19999 | sed "s|^|$URL?n=|" > "$URLS"; }

# Every response of a load run must be a 200
check_load() {
  jq -e '(.statusCodeDistribution | keys) == ["200"] and .errorDistribution == {}' "$1" > /dev/null \
    || die "$2 had failures: $(jq -c '{statusCodeDistribution, errorDistribution}' "$1")"
}

# The page must contain exactly the items "SSR <n>-0" .. "SSR <n>-49". Hydration markers
# (<!-- -->, <!>) that frameworks put between text nodes are ignored.
verify() {
  local n=$((10000 + RANDOM % 10000)) body=/tmp/body.html got expected
  curl -fsS --max-time 5 "$URL?n=$n" -o "$body" || die "verification request failed"
  got=$(sed -E 's/<!--[^>]*-->//g; s/<!>//g' "$body" | grep -oE ">SSR $n-[0-9]+<" | tr -d '<>' || true)
  expected=$(seq 0 49 | sed "s/^/SSR $n-/")
  [ "$got" = "$expected" ] || die "expected 50 items \"SSR $n-0..49\", got $(grep -c . <<< "$got" || true)"
  echo "resp_bytes=$(stat -c %s "$body")"
}

sample_cpu_peak() {
  local prev_cpu prev_ns cpu ns
  prev_cpu=$(cpu_us "$SERVER_CG"); prev_ns=$(date +%s%N)
  while sleep 0.5; do
    cpu=$(cpu_us "$SERVER_CG"); ns=$(date +%s%N)
    calc '%.1f\n' "($cpu - $prev_cpu) * 100000 / (($ns - $prev_ns) * $SERVER_CPUS)"
    prev_cpu=$cpu; prev_ns=$ns
  done
}

round() {
  local deadline ready_ns
  write_urls

  # run.sh starts the server once it reads this line
  echo "waiting"
  deadline=$((SECONDS + READY_TIMEOUT_S))
  until SERVER_CG=$(find_cgroup); do
    [ $SECONDS -lt $deadline ] || die "container did not start"
    sleep 0.005
  done
  until curl -fs --connect-timeout 0.2 --max-time 5 -o /dev/null "$URL?n=10000"; do
    [ $SECONDS -lt $deadline ] || die "not ready after ${READY_TIMEOUT_S}s"
    sleep 0.005
  done
  ready_ns=$(date +%s%N)
  echo "ready_ns=$ready_ns"

  sleep 2
  echo "idle_mb=$(proc_mem_mb VmRSS)"
  verify

  "${OHA[@]}" -z "${WARMUP_S}s" -w "$URLS" > /tmp/warmup.json
  check_load /tmp/warmup.json "warm-up"

  local load_cg cpu0 cpu1 load0 load1 ns0 ns1 steal0 total0 steal1 total1 sampler requests
  load_cg="/sys/fs/cgroup$(sed -n 's/^0:://p' /proc/self/cgroup)"
  sample_cpu_peak > /tmp/cpu_peak.txt &
  sampler=$!
  read -r steal0 total0 <<< "$(steal_total)"
  load0=$(cpu_us "$load_cg"); cpu0=$(cpu_us "$SERVER_CG"); ns0=$(date +%s%N)
  "${OHA[@]}" -z "${DURATION_S}s" -w "$URLS" > /tmp/load.json
  ns1=$(date +%s%N); cpu1=$(cpu_us "$SERVER_CG"); load1=$(cpu_us "$load_cg")
  read -r steal1 total1 <<< "$(steal_total)"
  kill "$sampler" 2>/dev/null || true
  wait "$sampler" 2>/dev/null || true
  check_load /tmp/load.json "load run"

  requests=$(jq '[.statusCodeDistribution[]] | add' /tmp/load.json)
  jq -r '"rps=\(.summary.requestsPerSec)",
         "p50_ms=\(.latencyPercentiles.p50 * 1000)",
         "p99_ms=\(.latencyPercentiles.p99 * 1000)"' /tmp/load.json
  echo "cpu_avg_pct=$(calc %.1f "($cpu1 - $cpu0) * 100000 / (($ns1 - $ns0) * $SERVER_CPUS)")"
  echo "cpu_peak_pct=$(sort -rn /tmp/cpu_peak.txt | head -1)"
  echo "cpu_us_req=$(calc %.2f "($cpu1 - $cpu0) / $requests")"
  echo "load_cpu_pct=$(calc %.1f "($load1 - $load0) * 100000 / (($ns1 - $ns0) * $LOAD_CPUS)")"
  echo "steal_pct=$(calc %.2f "($steal1 - $steal0) * 100 / ($total1 - $total0)")"
  # High-water mark since the container started, tracked by the kernel
  echo "peak_mb=$(proc_mem_mb VmHWM)"
}

syscalls() {
  local pids=() attach=() pid tracer
  SERVER_CG=$(find_cgroup) || die "not running"
  mapfile -t pids < "$SERVER_CG/cgroup.procs"
  for pid in "${pids[@]}"; do attach+=(-p "$pid"); done
  strace -c -f -o /tmp/strace.txt "${attach[@]}" 2> /tmp/strace.err &
  tracer=$!
  for pid in "${pids[@]}"; do
    until grep -qE '^TracerPid:[[:space:]]+[1-9]' "/proc/$pid/status"; do
      kill -0 "$tracer" 2>/dev/null || die "strace failed: $(cat /tmp/strace.err)"
      sleep 0.05
    done
  done
  sleep 0.5
  "${OHA[@]}" -n "${SYSCALL_REQUESTS:?}" "$URLS" > /tmp/strace.json
  kill -TERM "$tracer"
  wait "$tracer" || true
  check_load /tmp/strace.json "strace run"
  cat /tmp/strace.txt
}

case "$MODE" in
  round) round ;;
  syscalls) syscalls ;;
  *) die "unknown mode '$MODE'" ;;
esac
