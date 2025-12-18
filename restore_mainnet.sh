#!/bin/bash
set -euo pipefail

# Configuration
source /home/monad/.env
NETWORK="mainnet"
NETWORK_TITLE_CASE="$(echo "${NETWORK:0:1}" | tr '[:lower:]' '[:upper:]')$(echo "${NETWORK:1}" | tr '[:upper:]' '[:lower:]')"
HOST="https://support.synergynodes.com/snapshots/$CHAIN"
DEST_FOLDER="/home/monad/monad-bft/snapshots"
REQUIRED_BINARIES="aria2c wget unzstd tar sha256sum /usr/local/bin/monad-mpt /usr/local/bin/monad-cli"
REQUIRED_SPACE_GB=${REQUIRED_SPACE_GB:-100}
MAX_CONNECTIONS=${MAX_CONNECTIONS:-8}

# Logging function
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

# Cleanup function
cleanup() {
    local exit_code=$?
    if [[ $exit_code -ne 0 ]]; then
        log "ERROR: Script failed! Cleaning up..."
        find "$DEST_FOLDER" -name "*.aria2" -delete 2>/dev/null || true
    fi
}

# Set up trap for cleanup
trap cleanup EXIT ERR

# Check service status function
check_service_status() {
    local service=$1
    timeout 15 systemctl is-active --quiet "$service" 2>/dev/null
}

log "Starting Monad-$NETWORK_TITLE_CASE snapshot download and setup process..."

# Check if required binaries are available
log "Checking required binaries..."
for binary in $REQUIRED_BINARIES; do
    if ! command -v "$binary" >/dev/null 2>&1; then
        log "ERROR: Required binary not found: $binary"
        exit 1
    fi
done
log "Required binaries found"

# Check if bft and execution services are running
log "Checking service status..."
running_1="monad-bft"
running_2="monad-bft-fullnode"
running_3="monad-execution"

if check_service_status "$running_1" || check_service_status "$running_2" || check_service_status "$running_3"; then
    log "INFO: ($running_1 or $running_2 or $running_3) is already running. Exiting..."
    exit 0
fi
log "No services are running. Continuing..."

# Check disk space
log "Checking available disk space..."
mkdir -p "$DEST_FOLDER"
available_space=$(df "$DEST_FOLDER" | awk 'NR==2 {print int($4/1024/1024)}')
if (( available_space < REQUIRED_SPACE_GB )); then
    log "ERROR: Insufficient disk space. Required: ${REQUIRED_SPACE_GB}GB, Available: ${available_space}GB"
    exit 1
fi
log "Disk space OK: ${available_space}GB available"

# Check if TrieDB is initialized
log "Checking TrieDB status..."
if [[ $(/usr/local/bin/monad-mpt --storage /dev/triedb 2>&1) == *"FATAL"* ]]; then
    log "TrieDB has not been initialized. Initializing..."
    /usr/local/bin/monad-mpt --storage /dev/triedb --create
    log "Triedb initialized successfully"
else
    log "Triedb already initialized"
fi

# Fetch latest snapshot information
log "Fetching latest snapshot information..."
if ! latest=$(wget -qO- "$HOST/latest.txt" 2>/dev/null); then
    log "ERROR: Failed to fetch latest.txt from $HOST."
    exit 1
fi
log "Latest snapshot: $latest"

block_id=$(echo "$latest")
if [[ -z "$block_id" ]]; then
    log "ERROR: Could not extract block_id from filename: $latest"
    exit 1
fi
log "Block ID: $block_id"

base="monad_${latest%.tar.lz4}"

# Change to destination folder
cd "$DEST_FOLDER" || {
    log "ERROR: Cannot change to directory $DEST_FOLDER"
    exit 1
}

# Download snapshot and checksum files
log "Starting snapshot download..."
for ext in tar.lz4 checksum; do
    file="$base.$ext"
    log "Downloading $file..."
    if ! aria2c \
        -x "$MAX_CONNECTIONS" \
        -s "$MAX_CONNECTIONS" \
        --continue=true \
        --summary-interval=10 \
        "$HOST/$file"; then
        log "ERROR: Failed to download $file"
        exit 1
    fi
    log "Downloaded $file successfully"
done

# Verify checksum
log "Verifying checksum..."
if ! sha256sum -c "$base.tar.lz4.sha256"; then
    log "ERROR: Failed to verify checksum"
    exit 1
fi
log "Checksum verified successfully"

# Extract snapshot
log "Extracting snapshot (this may take a while)..."
if ! unzstd -c "$DEST_FOLDER/$base.tar.lz4" | tar -xf - -C "$DEST_FOLDER"; then
    log "ERROR: Failed to extract snapshot"
    exit 1
fi
log "Snapshot extracted successfully"

# Import snapshot
log "Importing snapshot into TrieDB..."
if ! /usr/local/bin/monad-cli \
    --db /dev/triedb \
    --load_binary_snapshot "$DEST_FOLDER" \
    --version "$block_id" \
    --sq_thread_cpu 15; then
    log "ERROR: Failed to import snapshot"
    exit 1
fi
log "Snapshot imported successfully"

# Clean up old snapshots
log "Cleaning up old snapshots..."
find "$DEST_FOLDER" -name "*.tar.lz4" -type f | sort -V | head -n -1 | xargs -r rm -f
find "$DEST_FOLDER" -name "*.checksum" -type f | sort -V | head -n -1 | xargs -r rm -f

# Set ownership
chown -R monad:monad /home/monad/

log "==================================="
log "Snapshot imported at block ID: $block_id"
log "You can now start the node by:"
log " 1. Fetching a new forkpoint file"
log " 2. Starting SystemD services"
log "==================================="
