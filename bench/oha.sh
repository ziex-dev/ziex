#!/bin/bash

# ─── Config ──────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Locate benchfig.zon: copied next to this script (container), or in the
# site source tree (host checkout).
BENCHFIG=""
for candidate in \
    "$SCRIPT_DIR/benchfig.zon" \
    "$SCRIPT_DIR/../site/app/pages/benchfig.zon"; do
    if [ -f "$candidate" ]; then BENCHFIG="$candidate"; break; fi
done

die() { echo -e "\033[31merror:\033[0m $1" >&2; exit 1; }

[ -n "$BENCHFIG" ] || die "benchfig.zon not found (looked next to oha.sh and in ../site/app/pages/)"

# Read a required field from the flat benchfig.zon (.field = value).
zon_field() {
    local key="$1" val
    val=$(grep -oE "\.$key[[:space:]]*=[[:space:]]*[^,]+" "$BENCHFIG" \
        | head -1 | sed -E "s/.*=[[:space:]]*//; s/^\"//; s/\"$//; s/[[:space:]]*$//")
    [ -n "$val" ] || die "missing required field '.$key' in $BENCHFIG"
    echo "$val"
}

REQUESTS=$(zon_field requests) || exit 1
CONCURRENCY=$(zon_field concurrency) || exit 1
RUNS=$(zon_field runs) || exit 1
ENDPOINT=$(zon_field endpoint) || exit 1
RESULTS_FILE="result.csv"

# Counter values all have the same digit count (e.g. 10000..12999 for 3000
# requests), so every response from a framework has the same size.
N_BASE=$((10 ** ${#REQUESTS}))

# oha sends `Accept-Encoding: gzip, ...` by default; the benchmark measures rendering,
# so ask every framework for uncompressed responses.
OHA_FLAGS="--disable-compression"

HOST_PREFIX="http://"
HOST_SUFFIX=""

# ─── Colors ──────────────────────────────────────────
BOLD='\033[1m'
DIM='\033[2m'
GREEN='\033[32m'
RED='\033[31m'
NC='\033[0m'

ALL_FRAMEWORKS="ziex jetzig leptos dioxus solidjs nextjs"

# ─── Helpers ─────────────────────────────────────────
get_port() {
    case "$1" in
        ziex)    echo 3000 ;;
        jetzig)  echo 3000 ;;
        leptos)  echo 3000 ;;
        dioxus)  echo 3000 ;;
        solidjs) echo 3000 ;;
        nextjs)  echo 3000 ;;
    esac
}

get_label() {
    case "$1" in
        ziex)    echo "Ziex" ;;
        jetzig)  echo "Jetzig" ;;
        leptos)  echo "Leptos" ;;
        dioxus)  echo "Dioxus" ;;
        nextjs)  echo "Next.js" ;;
        *)       echo "$1" ;;
    esac
}

# ─── Parse args ──────────────────────────────────────

# Parse args
IN_CONTAINER=false
QUIET=false
ARGS=()
for arg in "$@"; do
    if [ "$arg" = "--container" ]; then
        IN_CONTAINER=true
    elif [ "$arg" = "--quiet" ]; then
        QUIET=true
    else
        ARGS+=("$arg")
    fi
done

FRAMEWORKS=""
if [ ${#ARGS[@]} -gt 0 ]; then
    for arg in "${ARGS[@]}"; do
        port=$(get_port "$arg" 2>/dev/null)
        [ -n "$port" ] || die "unknown framework '$arg' (available: $ALL_FRAMEWORKS)"
        FRAMEWORKS="$FRAMEWORKS $arg"
    done
    FRAMEWORKS=$(echo "$FRAMEWORKS" | xargs)
else
    FRAMEWORKS="$ALL_FRAMEWORKS"
fi

command -v oha &>/dev/null || die "oha not installed (cargo install oha)"

echo -e "\n${BOLD}Ziex Benchmark Suite${NC}"
echo -e "${DIM}───────────────────────────────────────${NC}\n"

# ─── Build ───────────────────────────────────────────
if [ "$IN_CONTAINER" = false ]; then
    echo -ne "Building images..."
    docker compose build --parallel $FRAMEWORKS &>/dev/null
    echo -e " ${GREEN}✓${NC}\n"
fi

# ─── Prepare CSV ─────────────────────────────────────
running_all=false
[ "$FRAMEWORKS" = "$ALL_FRAMEWORKS" ] && running_all=true

if [ "$running_all" = true ] || [ ! -f "$RESULTS_FILE" ]; then
    echo "framework,rps,p50_ms,p99_ms" > "$RESULTS_FILE"
else
    # Preserve results for frameworks not being re-benchmarked
    tmpfile=$(mktemp)
    head -1 "$RESULTS_FILE" > "$tmpfile"
    tail -n +2 "$RESULTS_FILE" | while IFS=',' read -r fw rest; do
        skip=false
        for target in $FRAMEWORKS; do
            [ "$fw" = "$target" ] && { skip=true; break; }
        done
        $skip || echo "$fw,$rest" >> "$tmpfile"
    done
    mv "$tmpfile" "$RESULTS_FILE"
fi

# ─── Verify ──────────────────────────────────────────
# Fetches one page through `oha --debug` and checks it rendered all 50 items
# with the requested value: "SSR <n>-0" .. "SSR <n>-49". Hydration markers
# (<!-- -->, <!>) that frameworks put between text nodes are stripped first.
verify() {
    local name=$1 url=$2
    local n=$(( N_BASE + (RANDOM * 32768 + RANDOM) % REQUESTS ))

    echo -ne "  Verifying ?n=$n..."
    local body
    body=$(oha $OHA_FLAGS --debug "$url?n=$n" 2>&1 | sed -E 's/<!--[^>]*-->//g; s/<!>//g')

    local got expected
    got=$(grep -oE "SSR $n-[0-9]+" <<< "$body" | sort -u)
    expected=$(seq 0 49 | sed "s/^/SSR $n-/" | sort -u)

    if ! grep -qE "status: 200" <<< "$body" || [ "$got" != "$expected" ]; then
        echo -e " ${RED}✗${NC}"
        echo -e "  ${RED}expected 50 items \"SSR $n-0..49\", got $(grep -c . <<< "$got")${NC}"
        grep -E "status:|body:" <<< "$body" | cut -c1-300 | sed 's/^/    /'
        return 1
    fi
    echo -e " ${GREEN}✓${NC}"
}

# ─── Benchmark ───────────────────────────────────────
benchmark() {
    local name=$1
    local port=$(get_port "$name")
    local label=$(get_label "$name")
    local url="$HOST_PREFIX$name$HOST_SUFFIX:$port/$ENDPOINT"

    echo -e "${BOLD}▸ $label${NC} ${DIM}($name:$port)${NC}"

    # oha has no counter mode; it picks a random line per request, so every
    # request carries a counter value that the page must render.
    local urls="/tmp/${name}_urls.txt"
    seq $N_BASE $((N_BASE + REQUESTS - 1)) | sed "s|^|$url?n=|" > "$urls"

    verify "$name" "$url" || return 1

    # Benchmark runs
    echo -ne "  Benchmarking ×${RUNS}..."

    local total_rps=0 total_p50=0 total_p99=0

    for run in $(seq 1 $RUNS); do
        local out="/tmp/${name}_oha_${run}.txt"
        oha $OHA_FLAGS -n $REQUESTS -c $CONCURRENCY --urls-from-file "$urls" --no-tui > "$out" 2>&1

        if ! grep -qE "^\s*\[200\] $REQUESTS responses" "$out" || grep -q "Error distribution" "$out"; then
            echo -e " ${RED}✗${NC}"
            echo -e "  ${RED}run $run: expected $REQUESTS × 200 responses${NC}"
            sed -n '/Status code distribution/,$p' "$out" | sed 's/^/    /'
            return 1
        fi

        local rps p50 p99
        rps=$(grep "Requests/sec" "/tmp/${name}_oha_${run}.txt" | awk '{print $2}')
        p50=$(grep "50.00%" "/tmp/${name}_oha_${run}.txt" | awk '{print $3}')
        p99=$(grep "99.00%" "/tmp/${name}_oha_${run}.txt" | awk '{print $3}')

        rps=${rps:-0}; p50=${p50:-0}; p99=${p99:-0}

        total_rps=$(echo "$total_rps + $rps" | bc)
        total_p50=$(echo "$total_p50 + $p50" | bc)
        total_p99=$(echo "$total_p99 + $p99" | bc)

        sleep 0.5
    done

    local avg_rps avg_p50 avg_p99
    avg_rps=$(printf "%.2f" "$(echo "scale=4; $total_rps / $RUNS" | bc)")
    avg_p50=$(printf "%.2f" "$(echo "scale=4; $total_p50 / $RUNS" | bc)")
    avg_p99=$(printf "%.2f" "$(echo "scale=4; $total_p99 / $RUNS" | bc)")

    echo -e " ${GREEN}✓${NC}"
    printf "  ${GREEN}→${NC} ${BOLD}%.0f req/s${NC} · p50: %sms · p99: %sms\n" \
        "$avg_rps" "$avg_p50" "$avg_p99"

    echo "$name,$avg_rps,$avg_p50,$avg_p99" >> "$RESULTS_FILE"
}

failed=""
for fw in $FRAMEWORKS; do
    benchmark "$fw" || failed="$failed $fw"
done

# ─── Generate bench.zon ─────────────────────────────

# docker compose down &>/dev/null (remove auto-down)

# ─── Summary ─────────────────────────────────────────
if [ "$QUIET" = false ]; then
    echo -e "${DIM}───────────────────────────────────────${NC}"
    printf "  ${BOLD}%-12s %9s %10s %10s${NC}\n" "Framework" "Req/s" "P50" "P99"

    tail -n +2 "$RESULTS_FILE" | while IFS=',' read -r fw rps p50 p99; do
        label=$(get_label "$fw")
        printf "  %-12s %9.0f %8.2f ms %8.2f ms\n" \
            "$label" "$rps" "$p50" "$p99"
    done

    echo -e "${DIM}───────────────────────────────────────${NC}"
    echo -e "  ${DIM}Saved: ${RESULTS_FILE}${NC}"
    echo -e "  ${DIM}${REQUESTS} req × ${CONCURRENCY} conn × ${RUNS} runs${NC}"
    echo ""
fi

[ -z "$failed" ] || die "verification failed:$failed"
