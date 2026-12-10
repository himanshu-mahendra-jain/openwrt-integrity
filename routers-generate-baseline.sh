#!/usr/bin/env bash
set -euo pipefail

# ------------------------------------------------------------
# Arguments
#
# They are read before routers-common.sh loads routers.conf, so
# the usage text is shown even when that file is missing.
# ------------------------------------------------------------
usage() {
    echo "Usage: $0 [--force] [baseline-directory]"
    echo
    echo "  --force  Replace an existing baseline. The old baseline"
    echo "           is kept as <baseline-directory>.bak-<timestamp>."
    exit 1
}

FORCE=0
BASELINE="./known-good"
DIRECTORIES=0

while (( $# > 0 )); do
    case "$1" in
        --force) FORCE=1 ;;
        -*) usage ;;
        *)
            BASELINE="$1"
            DIRECTORIES=$((DIRECTORIES + 1))
            ;;
    esac
    shift
done

(( DIRECTORIES <= 1 )) || usage

# Every trailing slash is removed, because the backup and the
# temporary directory are named by adding a suffix to this path.
while [[ "$BASELINE" == */ ]]; do
    BASELINE="${BASELINE%/}"
done

[[ -n "$BASELINE" ]] || usage

source "$(dirname "${BASH_SOURCE[0]}")/routers-common.sh"

# ------------------------------------------------------------
# Functions
# ------------------------------------------------------------
error() {
    echo
    echo "ERROR: $*"
    echo
    exit 1
}

WORK=""
MESSAGES=""
LOCK=""

cleanup() {
    stop_ssh

    if [[ -n "$WORK" ]]; then
        rm -rf -- "$WORK"
    fi

    # LOCK is set only once this run has created the directory, so
    # another run's lock is never removed.
    if [[ -n "$LOCK" ]]; then
        rmdir -- "$LOCK" 2> /dev/null || true
    fi

    if [[ -n "$MESSAGES" ]]; then
        rm -f -- "$MESSAGES"
    fi
}

trap cleanup EXIT

# Runs a command with its error output collected in a file, then
# prints that output through print_router_text: ssh's error output
# includes text that the router sends. The text is printed on
# stderr, because the caller may redirect stdout to a baseline
# file. Returns the command's status.
with_safe_messages() {
    local STATUS=0

    "$@" 2> "$MESSAGES" || STATUS=$?
    print_router_text < "$MESSAGES" >&2
    return "$STATUS"
}

collect() {
    local ROUTER="$1"
    local CMD="$2"
    local OUT="$3"
    local LABEL="$4"

    with_safe_messages router_ssh "$ROUTER" "$CMD" > "$OUT" ||
        error "Could not collect $LABEL from $ROUTER."

    if grep -q '^ERROR  ' "$OUT"; then
        grep '^ERROR  ' "$OUT" | print_router_text
        error "Could not fully collect $LABEL from $ROUTER."
    fi
}

generate_baseline() {
    local ROUTER="$1"
    local NAME="$2"
    local DIR="$WORK/$NAME"

    mkdir -p "$DIR"

    echo
    echo "========================================"
    echo " Router:   $ROUTER"
    echo " Baseline: $BASELINE/$NAME"
    echo "========================================"
    echo

    with_safe_messages open_ssh_master "$ROUTER" ||
        error "Could not connect to $ROUTER."

    echo "[1/8] System information"
    collect "$ROUTER" "$REMOTE_SYSTEM" "$DIR/system.txt" "system information"

    echo "[2/8] Critical file hashes"
    collect "$ROUTER" "$REMOTE_FILES" "$DIR/files.sha256" "file hashes"

    [[ -s "$DIR/files.sha256" ]] ||
        error "No file hashes were generated for $ROUTER."

    echo "[3/8] Installed packages"
    collect "$ROUTER" "$REMOTE_PACKAGES" "$DIR/packages.txt" "package list"

    [[ -s "$DIR/packages.txt" ]] ||
        error "Could not obtain package list from $ROUTER."

    echo "[4/8] UID 0 accounts"
    collect "$ROUTER" "$REMOTE_UID0" "$DIR/uid0.txt" "UID 0 accounts"

    [[ -s "$DIR/uid0.txt" ]] ||
        error "Could not obtain UID 0 accounts from $ROUTER."

    echo "[5/8] SSH authorized keys"
    collect "$ROUTER" "$REMOTE_KEYS" "$DIR/authorized_keys" "SSH authorized keys"

    echo "[6/8] Overlay changes"
    collect "$ROUTER" "$REMOTE_OVERLAY" "$DIR/overlay.sha256" "overlay changes"

    echo "[7/8] Cron configuration"
    collect "$ROUTER" "$REMOTE_CRON" "$DIR/crontabs.txt" "cron configuration"

    echo "[8/8] File permissions and owners"
    collect "$ROUTER" "$REMOTE_PERMISSIONS" "$DIR/permissions.txt" \
        "file permissions and owners"

    [[ -s "$DIR/permissions.txt" ]] ||
        error "No file permissions were collected from $ROUTER."

    echo
    echo "✓ $NAME baseline complete"
    echo
    echo "Files:"
    ls -lh "$DIR"
}

# ------------------------------------------------------------
# Main
# ------------------------------------------------------------
echo "========================================"
echo " OpenWrt Multi-Router Baseline"
echo "========================================"
echo
echo "Baseline directory: $BASELINE"

# The -L test covers a symlink whose target is missing: -e is false
# for it, yet the name is taken.
if [[ -e "$BASELINE" || -L "$BASELINE" ]] && (( ! FORCE )); then
    error "Baseline already exists: $BASELINE
Use --force to replace it. The old baseline will be kept as a backup."
fi

start_ssh

# The new baseline is built in a temporary directory, so a failed
# run never leaves a partial baseline behind or damages the
# existing one. The file for ssh's error output is created outside
# that directory, because the whole directory becomes the baseline.
mkdir -p "$(dirname "$BASELINE")"
WORK="$(mktemp -d "$BASELINE.new.XXXXXX")"
MESSAGES="$(mktemp)"

for ROUTER in "${ROUTER_ADDRS[@]}"; do
    generate_baseline "$ROUTER" "$(router_name "$ROUTER")"
done

# Two runs for one baseline directory could otherwise both find it
# absent and then replace each other's result. mkdir either creates
# the lock directory or fails, so only one run at a time gets past
# this point.
mkdir -- "$BASELINE.lock" 2> /dev/null ||
    error "Another run is saving this baseline, or left its lock behind:
  $BASELINE.lock
The new baseline was not saved. If no other run is active, remove that
directory and run the command again."

LOCK="$BASELINE.lock"
BACKUP=""

if [[ -e "$BASELINE" || -L "$BASELINE" ]]; then
    # The test from the start of the run is repeated here, because
    # another run may have saved a baseline in the meantime.
    (( FORCE )) ||
        error "Baseline already exists: $BASELINE
It was created while this run was collecting, and was not replaced.
Use --force to replace it."

    BACKUP="$BASELINE.bak-$(date +%Y%m%d-%H%M%S)"

    # mv would move the baseline into an existing directory of
    # that name instead of renaming it.
    [[ ! -e "$BACKUP" && ! -L "$BACKUP" ]] ||
        error "Backup already exists: $BACKUP
The baseline was not replaced. Run the command again."

    mv -- "$BASELINE" "$BACKUP"
fi

# If the new baseline cannot be moved into place, the previous one
# is moved back, so the baseline path is never left empty.
if ! mv -- "$WORK" "$BASELINE"; then
    if [[ -z "$BACKUP" ]]; then
        error "Could not save the new baseline as $BASELINE."
    elif mv -- "$BACKUP" "$BASELINE"; then
        error "Could not save the new baseline as $BASELINE.
The previous baseline was put back."
    else
        error "Could not save the new baseline as $BASELINE.
The previous baseline is in $BACKUP."
    fi
fi

WORK=""

if [[ -n "$BACKUP" ]]; then
    echo
    echo "Previous baseline moved to: $BACKUP"
fi

echo
echo "========================================"
echo " All baselines generated"
echo "========================================"
echo

find "$BASELINE" -maxdepth 2 -type f -print | sort

echo
echo "IMPORTANT:"
echo "Only generate these baselines when the routers"
echo "are known to be clean."
echo
