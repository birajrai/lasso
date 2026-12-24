#!/usr/bin/env bash
set -euo pipefail

# Lasso vs MinIO benchmark using WARP (https://github.com/minio/warp)
# Usage: ./tests/bench.sh [options]
#   --duration=30s       Duration per benchmark (default: 30s)
#   --scenarios=all      Comma-separated: put-small,put-med,put-large,get-small,get-med,mixed,multipart
#   --lasso-host=HOST    Use external Lasso (skip starting server)
#   --minio-host=HOST    Use external MinIO (skip starting server)
#   --lasso-bin=PATH     Path to lasso binary (default: ./lasso or ./target/release/lasso)
#   --help               Show this help

DURATION="30s"
SCENARIOS="all"
LASSO_HOST=""
MINIO_HOST=""
LASSO_BIN=""
LASSO_PORT=9800
MINIO_PORT=9801
ACCESS_KEY="lassoadmin"
SECRET_KEY="lassoadmin"
OUTDIR=$(mktemp -d /tmp/lasso-bench-XXXXXX)
RESULTS_FILE="$OUTDIR/results.md"
LASSO_DATA="$OUTDIR/lasso-data"
MINIO_DATA="$OUTDIR/minio-data"
BIN_DIR="$HOME/.cache/lasso-bench/bin"
LASSO_PID=""
MINIO_PID=""

# --- Colors ---
red()    { printf "\033[31m%s\033[0m\n" "$1"; }
green()  { printf "\033[32m%s\033[0m\n" "$1"; }
yellow() { printf "\033[33m%s\033[0m\n" "$1"; }
bold()   { printf "\033[1m%s\033[0m\n" "$1"; }
dim()    { printf "\033[2m%s\033[0m\n" "$1"; }

# --- Argument parsing ---
for arg in "$@"; do
    case "$arg" in
        --duration=*)  DURATION="${arg#*=}" ;;
        --scenarios=*) SCENARIOS="${arg#*=}" ;;
        --lasso-host=*) LASSO_HOST="${arg#*=}" ;;
        --minio-host=*) MINIO_HOST="${arg#*=}" ;;
        --lasso-bin=*)  LASSO_BIN="${arg#*=}" ;;
        --help)
            head -12 "$0" | tail -10
            exit 0
            ;;
        *) red "Unknown argument: $arg"; exit 1 ;;
    esac
done

# Resolve scenario list
ALL_SCENARIOS="put-small put-med put-large get-small get-med mixed multipart"
if [ "$SCENARIOS" = "all" ]; then
    SCENARIOS="$ALL_SCENARIOS"
else
    SCENARIOS=$(echo "$SCENARIOS" | tr ',' ' ')
fi

# --- Platform detection ---
detect_platform() {
    local os arch
    os=$(uname -s | tr '[:upper:]' '[:lower:]')
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
    esac
    echo "${os}-${arch}"
}

PLATFORM=$(detect_platform)

# --- Auto-download dependencies ---
# Add cache dir to PATH so previously downloaded binaries are found
export PATH="$BIN_DIR:$BIN_DIR/go/bin:$PATH"

GO_VERSION="1.25.8"

ensure_go() {
    if command -v go &>/dev/null; then return; fi
    mkdir -p "$BIN_DIR"
    bold "Downloading Go $GO_VERSION..."
    local arch url
    case "$PLATFORM" in
        linux-amd64)  arch="amd64" ;;
        linux-arm64)  arch="arm64" ;;
        darwin-amd64) arch="amd64" ;;
        darwin-arm64) arch="arm64" ;;
        *) red "Unsupported platform: $PLATFORM"; exit 1 ;;
    esac
    local os
    case "$PLATFORM" in
        linux-*)  os="linux" ;;
        darwin-*) os="darwin" ;;
    esac
    url="https://go.dev/dl/go${GO_VERSION}.${os}-${arch}.tar.gz"
    curl -fsSL "$url" | tar xz -C "$BIN_DIR" 2>/dev/null
    export PATH="$BIN_DIR/go/bin:$PATH"
    export GOPATH="$BIN_DIR/gopath"
    green "  Go $GO_VERSION downloaded"
}

ensure_warp() {
    if command -v warp &>/dev/null; then return; fi
    ensure_go
    mkdir -p "$BIN_DIR"
    bold "Building warp from source..."
    export GOPATH="${GOPATH:-$BIN_DIR/gopath}"
    export GOBIN="$BIN_DIR"
    go install github.com/minio/warp@latest 2>&1
    chmod +x "$BIN_DIR/warp"
    green "  warp built"
}

ensure_minio() {
    if [ -n "$MINIO_HOST" ]; then return; fi
    if command -v minio &>/dev/null; then return; fi
    mkdir -p "$BIN_DIR"
    bold "Downloading minio..."
    local os arch url
    case "$PLATFORM" in
        linux-amd64)  os="linux";  arch="amd64" ;;
        linux-arm64)  os="linux";  arch="arm64" ;;
        darwin-amd64) os="darwin"; arch="amd64" ;;
        darwin-arm64) os="darwin"; arch="arm64" ;;
        *) red "Unsupported platform: $PLATFORM"; exit 1 ;;
    esac
    url="https://dl.min.io/server/minio/release/${os}-${arch}/minio"
    curl -fsSL -o "$BIN_DIR/minio" "$url"
    chmod +x "$BIN_DIR/minio"
    green "  minio downloaded"
}

# --- Resolve or download lasso binary ---
ensure_lasso() {
    if [ -n "$LASSO_HOST" ]; then return; fi
    if [ -n "$LASSO_BIN" ]; then
        if [ ! -f "$LASSO_BIN" ]; then
            red "Lasso binary not found: $LASSO_BIN"
            exit 1
        fi
        return
    fi
    # Check common locations (cwd, cargo target)
    if [ -f ./lasso ]; then
        LASSO_BIN="./lasso"
    elif [ -f ./target/release/lasso ]; then
        LASSO_BIN="./target/release/lasso"
    else
        # Always download latest release from GitHub (don't cache — version matters)
        mkdir -p "$BIN_DIR"
        bold "Downloading lasso (latest release)..."
        local arch url
        case "$PLATFORM" in
            linux-amd64)  arch="amd64" ;;
            linux-arm64)  arch="arm64" ;;
            darwin-arm64) arch="arm64" ;;
            *) red "No Lasso release for $PLATFORM. Provide with: --lasso-bin=PATH"; exit 1 ;;
        esac
        local os_name
        case "$PLATFORM" in
            linux-*)  os_name="linux" ;;
            darwin-*) os_name="macos" ;;
        esac
        # Get latest release tag via GitHub API
        local tag
        tag=$(curl -fsSL "https://api.github.com/repos/birajrai/lasso/releases/latest" \
            | grep '"tag_name"' | cut -d'"' -f4)
        local version="${tag#v}"
        url="https://github.com/birajrai/lasso/releases/download/${tag}/lasso-${os_name}-${arch}-${version}.tar.gz"
        curl -fsSL "$url" | tar xz -C "$BIN_DIR" 2>/dev/null
        chmod +x "$BIN_DIR/lasso"
        LASSO_BIN="$BIN_DIR/lasso"
        export PATH="$BIN_DIR:$PATH"
        green "  lasso $version downloaded"
    fi
}

ensure_warp
ensure_minio
ensure_lasso

# --- Cleanup ---
cleanup() {
    echo
    dim "Cleaning up..."
    if [ -n "$LASSO_PID" ] && kill -0 "$LASSO_PID" 2>/dev/null; then
        kill "$LASSO_PID" 2>/dev/null || true
        wait "$LASSO_PID" 2>/dev/null || true
    fi
    if [ -n "$MINIO_PID" ] && kill -0 "$MINIO_PID" 2>/dev/null; then
        kill "$MINIO_PID" 2>/dev/null || true
        wait "$MINIO_PID" 2>/dev/null || true
    fi
    # Remove raw benchmark data (results.md is printed to stdout)
    rm -rf "$OUTDIR"
}
trap cleanup EXIT

# --- Port check ---
check_port() {
    if command -v lsof &>/dev/null; then
        if lsof -i :"$1" &>/dev/null; then
            red "Port $1 is already in use."
            exit 1
        fi
    elif command -v ss &>/dev/null; then
        if ss -tlnp | grep -q ":$1 " 2>/dev/null; then
            red "Port $1 is already in use."
            exit 1
        fi
    fi
}

# --- Wait for server health ---
wait_for_health() {
    local url="$1" name="$2" max_wait=20
    printf "  Waiting for %s..." "$name"
    for i in $(seq 1 $max_wait); do
        if curl -sf "$url" &>/dev/null; then
            green " ready (${i}s)"
            return 0
        fi
        sleep 1
    done
    red " timeout after ${max_wait}s"
    exit 1
}

# --- Start servers ---
start_lasso() {
    if [ -n "$LASSO_HOST" ]; then
        yellow "Using external Lasso: $LASSO_HOST"
        return
    fi
    check_port "$LASSO_PORT"
    mkdir -p "$LASSO_DATA"
    bold "Starting Lasso on port $LASSO_PORT..."
    "$LASSO_BIN" --data-dir "$LASSO_DATA" --port "$LASSO_PORT" &>/dev/null &
    LASSO_PID=$!
    wait_for_health "http://localhost:$LASSO_PORT/lasso/health/live" "Lasso"
}

start_minio() {
    if [ -n "$MINIO_HOST" ]; then
        yellow "Using external MinIO: $MINIO_HOST"
        return
    fi
    check_port "$MINIO_PORT"
    mkdir -p "$MINIO_DATA"
    bold "Starting MinIO on port $MINIO_PORT..."
    MINIO_ROOT_USER="$ACCESS_KEY" \
    MINIO_ROOT_PASSWORD="$SECRET_KEY" \
    minio server "$MINIO_DATA" --address ":$MINIO_PORT" &>/dev/null &
    MINIO_PID=$!
    wait_for_health "http://localhost:$MINIO_PORT/minio/health/live" "MinIO"
}

# --- Resolve hosts ---
lasso_host() {
    echo "${LASSO_HOST:-localhost:$LASSO_PORT}"
}

minio_host() {
    echo "${MINIO_HOST:-localhost:$MINIO_PORT}"
}

# --- Benchmark runner ---
SCENARIO_NUM=0
TOTAL_SCENARIOS=$(echo $SCENARIOS | wc -w | tr -d ' ')

# Arrays for summary table
declare -a SUMMARY_LABELS=()
declare -a SUMMARY_LASSO=()
declare -a SUMMARY_MINIO=()

# Extract average throughput from warp output (e.g. " * Average: 14.30 MiB/s, 3661.75 obj/s")
# Takes the last "* Average:" line which is the total/combined result
extract_throughput() {
    local avg
    avg=$(echo "$1" | grep '\* Average:' | tail -1 | sed 's/.*\* Average: //')
    echo "${avg:-N/A}"
}

run_bench() {
    local name="$1" label="$2"
    shift 2
    local warp_cmd="$1"
    shift
    SCENARIO_NUM=$((SCENARIO_NUM + 1))

    echo
    bold "============================================================"
    bold "  BENCHMARK $SCENARIO_NUM/$TOTAL_SCENARIOS: $label"
    bold "============================================================"

    local lasso_file="$OUTDIR/lasso-${name}.csv.zst"
    local minio_file="$OUTDIR/minio-${name}.csv.zst"
    local lasso_output minio_output

    # Run against Lasso
    echo
    green "--- Lasso ($(lasso_host)) ---"
    lasso_output=$(warp "$warp_cmd" \
        --host "$(lasso_host)" \
        --access-key "$ACCESS_KEY" \
        --secret-key "$SECRET_KEY" \
        --benchdata "$lasso_file" \
        --duration "$DURATION" \
        --bucket "warp-$name" \
        --no-color \
        "$@" 2>&1) || true
    echo "$lasso_output"

    # Run against MinIO
    echo
    green "--- MinIO ($(minio_host)) ---"
    minio_output=$(warp "$warp_cmd" \
        --host "$(minio_host)" \
        --access-key "$ACCESS_KEY" \
        --secret-key "$SECRET_KEY" \
        --benchdata "$minio_file" \
        --duration "$DURATION" \
        --bucket "warp-$name" \
        --no-color \
        "$@" 2>&1) || true
    echo "$minio_output"

    # Compare (MinIO as baseline, Lasso as "after")
    echo
    yellow "--- Comparison ($label) ---"
    warp cmp "$minio_file" "$lasso_file" --no-color 2>&1 || true

    # Store for summary table
    SUMMARY_LABELS+=("$label")
    SUMMARY_LASSO+=("$(extract_throughput "$lasso_output")")
    SUMMARY_MINIO+=("$(extract_throughput "$minio_output")")
}

# --- Run selected scenarios ---

start_lasso
start_minio

echo
bold "============================================================"
bold "  Lasso vs MinIO Benchmark"
bold "  Duration per test: $DURATION"
bold "  Scenarios: $TOTAL_SCENARIOS"
bold "============================================================"

for scenario in $SCENARIOS; do
    case "$scenario" in
        put-small)
            run_bench "put-small" "PUT 4KiB" put \
                --obj.size 4KiB --concurrent 8
            ;;
        put-med)
            run_bench "put-med" "PUT 1MiB" put \
                --obj.size 1MiB --concurrent 8
            ;;
        put-large)
            run_bench "put-large" "PUT 64MiB" put \
                --obj.size 64MiB --concurrent 4
            ;;
        get-small)
            run_bench "get-small" "GET 4KiB" get \
                --obj.size 4KiB --concurrent 8
            ;;
        get-med)
            run_bench "get-med" "GET 1MiB" get \
                --obj.size 1MiB --concurrent 8
            ;;
        mixed)
            run_bench "mixed" "Mixed 1MiB" mixed \
                --obj.size 1MiB --concurrent 8 \
                --get-distrib 45 --put-distrib 30 \
                --stat-distrib 15 --delete-distrib 10
            ;;
        multipart)
            run_bench "multipart" "Multipart 100MiB" multipart \
                --parts 10 --part.size 10MiB --concurrent 4
            ;;
        *)
            yellow "Unknown scenario: $scenario (skipping)"
            ;;
    esac
done

# --- Generate markdown summary table ---
generate_summary() {
    local md="$RESULTS_FILE"
    {
        echo "# Lasso vs MinIO Benchmark"
        echo ""
        echo "- **Date**: $(date '+%Y-%m-%d %H:%M')"
        echo "- **Duration**: $DURATION per scenario"
        echo "- **Lasso**: $(lasso_host)"
        echo "- **MinIO**: $(minio_host)"
        echo ""
        echo "| Scenario | Lasso | MinIO |"
        echo "|----------|-------|-------|"
        for i in "${!SUMMARY_LABELS[@]}"; do
            printf "| %-16s | %s | %s |\n" \
                "${SUMMARY_LABELS[$i]}" \
                "${SUMMARY_LASSO[$i]}" \
                "${SUMMARY_MINIO[$i]}"
        done
    } > "$md"

    echo
    bold "============================================================"
    bold "  RESULTS"
    bold "============================================================"
    echo
    cat "$md"
}

generate_summary
