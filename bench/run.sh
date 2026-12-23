#!/bin/bash
# Benchmarks each framework's server in Docker and writes result.csv. See README.md.
# Usage: ./run.sh [--no-build] [--build-time] [--no-syscalls] [framework...]

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

ALL_FRAMEWORKS=(ziex jetzig leptos dioxus solidjs nextjs)
RESULTS_FILE="result.csv"
ROUNDS_FILE="rounds.csv"
SYSCALLS_FILE="syscalls.txt"
ENV_FILE="environment.txt"
BENCHFIG="../site/app/pages/benchfig.zon"

die() { echo "error: $*" >&2; exit 1; }

# Read a required field from the flat benchfig.zon (.field = value).
zon_field() {
  local val
  val=$(sed -nE "s/^[[:space:]]*\.$1[[:space:]]*=[[:space:]]*\"?([^\",]+)\"?,.*/\1/p" "$BENCHFIG")
  [ -n "$val" ] || die "missing required field '.$1' in $BENCHFIG"
  echo "$val"
}

[ -f "$BENCHFIG" ] || die "$BENCHFIG not found"
# BENCH_* variables shorten local trial runs; published numbers use benchfig.zon.
RUNS=${BENCH_RUNS:-$(zon_field runs)}
CONCURRENCY=$(zon_field concurrency)
WARMUP_S=${BENCH_WARMUP_S:-$(zon_field warmup_s)}
DURATION_S=${BENCH_DURATION_S:-$(zon_field duration_s)}
ENDPOINT=$(zon_field endpoint)
SYSCALL_REQUESTS=3000

BUILD=true
MEASURE_BUILD_TIME=false
MEASURE_SYSCALLS=true
FRAMEWORKS=()
for arg in "$@"; do
  case "$arg" in
    --no-build) BUILD=false ;;
    --build-time) MEASURE_BUILD_TIME=true ;;
    --no-syscalls) MEASURE_SYSCALLS=false ;;
    -*) die "unknown option '$arg'" ;;
    *)
      [[ " ${ALL_FRAMEWORKS[*]} " == *" $arg "* ]] || die "unknown framework '$arg' (available: ${ALL_FRAMEWORKS[*]})"
      FRAMEWORKS+=("$arg")
      ;;
  esac
done
[ ${#FRAMEWORKS[@]} -gt 0 ] || FRAMEWORKS=("${ALL_FRAMEWORKS[@]}")
if [ "$BUILD" = false ] && [ "$MEASURE_BUILD_TIME" = true ]; then die "--build-time needs a build"; fi

# Servers get cores 0,1; the load generator gets every other core.
export SERVER_CPUSET="0,1"
SERVER_CPUS=2
NCPU=$(docker info --format '{{.NCPU}}')
[ "$NCPU" -ge 4 ] || die "needs at least 4 CPUs, Docker has $NCPU: the load generator would compete with the servers"
export BENCH_CPUSET="2-$((NCPU - 1))"
LOAD_CPUS=$((NCPU - 2))

get_label() {
  case "$1" in
    ziex) echo "Ziex" ;;
    jetzig) echo "Jetzig" ;;
    leptos) echo "Leptos" ;;
    dioxus) echo "Dioxus" ;;
    solidjs) echo "SolidStart" ;;
    nextjs) echo "Next.js" ;;
    *) echo "$1" ;;
  esac
}

# Server binary of compiled frameworks
binary_path() {
  case "$1" in
    ziex) echo "/app/ziex_app" ;;
    jetzig) echo "/app/jetzig-demo" ;;
    leptos) echo "/app/leptos-ssr" ;;
    dioxus) echo "/app/server" ;;
  esac
}

to_mb() { awk -v b="$1" -v f="$2" 'BEGIN {printf f, b / 1048576}'; }

TMP=$(mktemp -d)
cleanup() {
  docker compose down --timeout 0 > /dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

bench_exec() {
  docker exec \
    -e CONCURRENCY="$CONCURRENCY" -e WARMUP_S="$WARMUP_S" -e DURATION_S="$DURATION_S" \
    -e ENDPOINT="$ENDPOINT" -e SERVER_CPUS="$SERVER_CPUS" -e LOAD_CPUS="$LOAD_CPUS" \
    -e SYSCALL_REQUESTS="$SYSCALL_REQUESTS" "$BENCH_CID" "$@"
}


echo -e "\033[1mBenchmark config\033[0m"
echo "  endpoint    : /$ENDPOINT"
echo "  concurrency : $CONCURRENCY"
echo "  rounds      : $RUNS x (${WARMUP_S}s warm-up + ${DURATION_S}s measured)"
echo "  cores       : servers $SERVER_CPUSET, load generator $BENCH_CPUSET"
echo "  frameworks  : ${FRAMEWORKS[*]}"
echo ""


# ─── Build ───────────────────────────────────────────
if [ "$BUILD" = true ]; then
  echo "▸ Building images..."
  docker compose build bench > "$TMP/build.log" 2>&1 || { cat "$TMP/build.log" >&2; die "bench image build failed"; }
fi
for fw in "${FRAMEWORKS[@]}"; do
  build_s=0
  if [ "$BUILD" = true ]; then
    flags=()
    [ "$MEASURE_BUILD_TIME" = false ] || flags=(--no-cache)
    t0=$SECONDS
    docker compose build ${flags[@]+"${flags[@]}"} "$fw" > "$TMP/build.log" 2>&1 \
      || { cat "$TMP/build.log" >&2; die "$fw image build failed"; }
    [ "$MEASURE_BUILD_TIME" = false ] || build_s=$((SECONDS - t0))
    echo "  $fw done"
  fi
  image_bytes=$(docker image inspect "ziex_bench-$fw" --format '{{.Size}}') || die "image ziex_bench-$fw not found"
  binary_bytes=0
  if [ -n "$(binary_path "$fw")" ]; then
    binary_bytes=$(docker run --rm --entrypoint stat "ziex_bench-$fw" -c %s "$(binary_path "$fw")")
  fi
  echo "$build_s,$(to_mb "$image_bytes" %.0f),$(to_mb "$binary_bytes" %.1f)" > "$TMP/static-$fw"
done


# ─── Rounds ──────────────────────────────────────────
# Leftovers of an interrupted run would share the servers' cores
docker compose down --timeout 0 > /dev/null 2>&1 || true
docker compose up -d --no-build bench > /dev/null 2>&1 || die "could not start the load generator"
BENCH_CID=$(docker compose ps -q bench)

{
  echo "date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "commit: $(git rev-parse HEAD 2>/dev/null || echo unknown)"
  echo "config: $RUNS rounds, ${WARMUP_S}s warm-up, ${DURATION_S}s measured, $CONCURRENCY connections"
  echo "docker: $(docker version --format '{{.Server.Version}}')"
  echo "kernel: $(docker exec "$BENCH_CID" uname -srm)"
  docker exec "$BENCH_CID" lscpu | grep -E '^(Model name|CPU\(s\)|Thread|Core|Socket|L[123]|Hypervisor)' || true
  docker exec "$BENCH_CID" lscpu -e=CPU,CORE,SOCKET || true
} > "$ENV_FILE"

METRICS=(idle_mb peak_mb cold_start_ms cpu_avg_pct cpu_peak_pct rps p50_ms p99_ms cpu_us_req resp_bytes load_cpu_pct steal_pct)
(IFS=,; echo "round,framework,${METRICS[*]}") > "$ROUNDS_FILE"
: > "$SYSCALLS_FILE"

field() { sed -n "s/^$1=//p" "$2"; }

# Runs one framework alone in a fresh container.
run_round() {
  local round=$1 fw=$2 cid out="$TMP/out" fifo="$TMP/fifo" line exec_pid started_ns row key val

  docker compose create --no-build --force-recreate "$fw" > /dev/null 2>&1 || die "could not create $fw"
  cid=$(docker compose ps -aq "$fw")

  rm -f "$fifo"; mkfifo "$fifo"
  bench_exec ./oha.sh round "$fw" "$cid" > "$fifo" &
  exec_pid=$!
  exec 3< "$fifo"
  read -r line <&3 || true
  [ "$line" = "waiting" ] || die "$fw: load generator failed to start"
  docker start "$cid" > /dev/null
  cat <&3 > "$out"
  exec 3<&-
  if ! wait "$exec_pid"; then
    docker logs --tail 30 "$cid" >&2 || true
    die "$fw failed in round $round"
  fi

  # Container start to first 200, both on the Docker host's clock
  started_ns=$(docker exec "$BENCH_CID" date -d "$(docker inspect -f '{{.State.StartedAt}}' "$cid")" +%s%N)
  echo "cold_start_ms=$(( ($(field ready_ns "$out") - started_ns) / 1000000 ))" >> "$out"

  row="$round,$fw"
  for key in "${METRICS[@]}"; do
    val=$(field "$key" "$out")
    [ -n "$val" ] || die "$fw: no value for $key in round $round"
    row="$row,$val"
  done
  echo "$row" >> "$ROUNDS_FILE"
  printf '  %-10s %9.0f req/s   p99 %7.2f ms   %8.1f us CPU/req   cold %4d ms\n' "$(get_label "$fw")" \
    "$(field rps "$out")" "$(field p99_ms "$out")" "$(field cpu_us_req "$out")" "$(field cold_start_ms "$out")"

  # Tracing slows the server, so it comes after the last measured load
  if [ "$round" -eq "$RUNS" ] && [ "$MEASURE_SYSCALLS" = true ]; then
    bench_exec ./oha.sh syscalls "$fw" "$cid" > "$TMP/strace-$fw" || die "$fw: strace pass failed"
    { echo "## $fw ($SYSCALL_REQUESTS requests, $CONCURRENCY connections)"; cat "$TMP/strace-$fw"; echo; } >> "$SYSCALLS_FILE"
    awk -v n="$SYSCALL_REQUESTS" '$NF == "total" {printf "%.1f", $4 / n}' "$TMP/strace-$fw" > "$TMP/syscalls-$fw"
  fi

  docker rm -f "$cid" > /dev/null
}

# Interleaved, starting with a different framework each round, so slow drift of the
# machine and position in the round affect every framework alike.
for ((round = 1; round <= RUNS; round++)); do
  echo "▸ Round $round/$RUNS"
  for ((i = 0; i < ${#FRAMEWORKS[@]}; i++)); do
    run_round "$round" "${FRAMEWORKS[$(((i + round - 1) % ${#FRAMEWORKS[@]}))]}"
  done
done
echo ""


# ─── Results ─────────────────────────────────────────
# agg <framework> <metric> median|spread|max   (spread = (max - min) / median, in %)
agg() {
  awk -F, -v fw="$1" -v metric="$2" '
    NR == 1 {for (i = 1; i <= NF; i++) if ($i == metric) col = i; next}
    $2 == fw {print $col}' "$ROUNDS_FILE" | sort -n | awk -v op="$3" '
    {v[NR] = $1}
    END {
      median = NR % 2 ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
      if (op == "median") printf "%.2f", median
      else if (op == "max") printf "%.2f", v[NR]
      else printf "%.1f", median ? (v[NR] - v[1]) * 100 / median : 0
    }'
}
exceeds() { awk -v a="$1" -v b="$2" 'BEGIN {exit !(a > b)}'; }

# site/app/pages/bench.zig reads the first 12 columns by position: only append.
echo "framework,idle_mb,peak_mb,build_time_s,image_mb,binary_mb,cold_start_ms,cpu_avg_pct,cpu_peak_pct,rps,p50_ms,p99_ms,cpu_us_req,syscalls_req,rps_spread_pct,resp_bytes,load_cpu_pct" > "$RESULTS_FILE"
WARNINGS=()
for fw in "${FRAMEWORKS[@]}"; do
  m() { agg "$fw" "$1" median; }
  IFS=, read -r build_s image_mb binary_mb < "$TMP/static-$fw"
  syscalls=$(cat "$TMP/syscalls-$fw" 2>/dev/null || true)
  spread=$(agg "$fw" rps spread)
  load_cpu=$(m load_cpu_pct)
  echo "$fw,$(m idle_mb),$(m peak_mb),$build_s,$image_mb,$binary_mb,$(m cold_start_ms),$(m cpu_avg_pct),$(m cpu_peak_pct),$(m rps),$(m p50_ms),$(m p99_ms),$(m cpu_us_req),${syscalls:-0},$spread,$(m resp_bytes),$load_cpu" >> "$RESULTS_FILE"

  label=$(get_label "$fw")
  if exceeds "$spread" 10; then WARNINGS+=("$label: req/s varied by $spread% between rounds"); fi
  if exceeds "$load_cpu" 90; then WARNINGS+=("$label: load generator used $load_cpu% of its CPU, req/s is a lower bound"); fi
  steal=$(agg "$fw" steal_pct max)
  if exceeds "$steal" 1; then WARNINGS+=("$label: up to $steal% CPU stolen by other VMs on the host"); fi
done

# summary.md: also the CI job summary
{
  echo "| Framework | Req/s | ± spread | vs fastest | P50 (ms) | P99 (ms) | CPU (us/req) | Avg CPU (%) | Peak CPU (%) | Idle (MB) | Peak (MB) | Cold start (ms) | Image (MB) | Binary (MB) | Build (s) | Syscalls/req | Response (bytes) | Load gen CPU (%) |"
  echo "|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|"
  best=$(awk -F, 'NR > 1 && $10 > b {b = $10} END {print b}' "$RESULTS_FILE")
  tail -n +2 "$RESULTS_FILE" | while IFS=, read -r fw idle peak build image binary cold cpu_avg cpu_peak rps p50 p99 cpu_req sys spread bytes load_cpu; do
    printf '| %s | %.0f | %s%% | %.3fx | %s | %s | %s | %.1f | %.1f | %.1f | %.1f | %.0f | %s | %s | %s | %s | %.0f | %.1f |\n' \
      "$(get_label "$fw")" "$rps" "$spread" "$(awk -v a="$rps" -v b="$best" 'BEGIN {print a / b}')" "$p50" "$p99" "$cpu_req" \
      "$cpu_avg" "$cpu_peak" "$idle" "$peak" "$cold" "$image" "$binary" "$build" "$sys" "$bytes" "$load_cpu"
  done
  echo ""
  echo "Median of $RUNS rounds, ${DURATION_S}s each after ${WARMUP_S}s warm-up, $CONCURRENCY connections."
  if [ ${#WARNINGS[@]} -gt 0 ]; then
    echo ""
    for w in "${WARNINGS[@]}"; do echo "- ⚠️ $w"; done
  fi
  echo ""
  echo '```'
  cat "$ENV_FILE"
  echo '```'
} > summary.md

printf '%-11s %9s %8s %9s %9s %10s %7s %8s %8s %7s %8s\n' \
  "Framework" "Req/s" "Spread" "P50 ms" "P99 ms" "CPU us/rq" "CPU %" "Idle MB" "Peak MB" "Cold ms" "Sys/req"
tail -n +2 "$RESULTS_FILE" | while IFS=, read -r fw idle peak _ _ _ cold cpu_avg _ rps p50 p99 cpu_req sys spread _; do
  printf '%-11s %9.0f %7s%% %9.2f %9.2f %10.1f %7.1f %8.1f %8.1f %7.0f %8s\n' \
    "$(get_label "$fw")" "$rps" "$spread" "$p50" "$p99" "$cpu_req" "$cpu_avg" "$idle" "$peak" "$cold" "$sys"
done
if [ ${#WARNINGS[@]} -gt 0 ]; then
  echo ""
  for w in "${WARNINGS[@]}"; do echo "warning: $w" >&2; done
fi
echo ""
echo "Results: $RESULTS_FILE, every round: $ROUNDS_FILE, tables: summary.md, $SYSCALLS_FILE, machine: $ENV_FILE"
