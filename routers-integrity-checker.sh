#!/usr/bin/env bash
set -euo pipefail

# ------------------------------------------------------------
# Arguments
#
# They are read before routers-common.sh loads routers.conf, so
# the usage text is shown even when that file is missing.
# ------------------------------------------------------------
usage() {
    echo "Usage: $0 [baseline-directory]"
    echo
    echo "Verifies every router in routers.conf against its baseline"
    echo "(default: ./known-good)."
    exit 1
}

BASELINE="./known-good"

(( $# <= 1 )) || usage

if (( $# == 1 )); then
    [[ "$1" != -* ]] || usage
    BASELINE="$1"
fi

while [[ "$BASELINE" == */ ]]; do
    BASELINE="${BASELINE%/}"
done

[[ -n "$BASELINE" ]] || usage

source "$(dirname "${BASH_SOURCE[0]}")/routers-common.sh"

TOTAL_PASS=0
TOTAL_FAIL=0
TOTAL_WARN=0
TOTAL_ERROR=0

# ------------------------------------------------------------
# Functions
# ------------------------------------------------------------
pass() {
    echo "✓ PASS: $*"
    TOTAL_PASS=$((TOTAL_PASS + 1))
}

fail() {
    echo "✗ FAIL: $*"
    TOTAL_FAIL=$((TOTAL_FAIL + 1))
}

warn() {
    echo "! WARN: $*"
    TOTAL_WARN=$((TOTAL_WARN + 1))
}

# Reports a check that could not run. Unlike a FAIL, it says nothing
# about whether the router differs from its baseline.
error() {
    echo "✗ ERROR: $*"
    TOTAL_ERROR=$((TOTAL_ERROR + 1))
}

WORK=""

# The EXIT trap calls this function, which shellcheck does not detect.
# shellcheck disable=SC2317,SC2329
cleanup() {
    stop_ssh

    if [[ -n "$WORK" ]]; then
        rm -rf -- "$WORK"
    fi
}

trap cleanup EXIT

# Runs a remote command and compares its output with a baseline file.
check() {
    local ROUTER="$1"
    local NAME="$2"
    local DIR="$3"
    local FILE="$4"
    local LABEL="$5"
    local CMD="$6"

    if [[ ! -f "$DIR/$FILE" ]]; then
        warn "$NAME: $FILE baseline missing"
        return
    fi

    if ! router_ssh "$ROUTER" "$CMD" \
        > "$WORK/current" 2> "$WORK/error"; then

        error "$NAME: could not collect $LABEL"
        print_router_text < "$WORK/error"
        return
    fi

    # The baseline script never saves output that contains an ERROR
    # line, so such a line is a difference from the baseline.
    if grep -q '^ERROR  ' "$WORK/current"; then
        fail "$NAME: could not fully collect $LABEL"
        grep '^ERROR  ' "$WORK/current" | print_router_text
        print_router_text < "$WORK/error"
        return
    fi

    local COMPARISON=0

    # The -a option compares the files as text even when they
    # contain binary data. Without it, some versions of diff print
    # only that binary files differ and exit as if in trouble.
    diff -a -u \
        --label "baseline/$NAME/$FILE" \
        --label "current/$NAME/$FILE" \
        "$DIR/$FILE" "$WORK/current" \
        > "$WORK/diff" 2> "$WORK/error" || COMPARISON=$?

    # diff exits with 1 when the files differ, and with a higher
    # status when it could not compare them, for example because
    # the baseline file is unreadable.
    case "$COMPARISON" in
        0)
            pass "$NAME: $LABEL"
            ;;
        1)
            fail "$NAME: $LABEL changed"
            print_router_text < "$WORK/diff"
            ;;
        *)
            error "$NAME: could not compare $LABEL with the baseline"
            cat "$WORK/error"
            ;;
    esac
}

verify_router() {
    local ROUTER="$1"
    local NAME="$2"
    local DIR="$BASELINE/$NAME"

    echo
    echo "========================================"
    echo " Router:   $ROUTER"
    echo " Baseline: $DIR"
    echo "========================================"
    echo

    [[ -d "$DIR" ]] || {
        warn "$NAME: baseline directory missing"
        return
    }

    echo "[1/9] SSH connectivity"

    if open_ssh_master "$ROUTER" 2> "$WORK/error"; then

        pass "$NAME: SSH connectivity"
    else
        error "$NAME: SSH connection failed"
        print_router_text < "$WORK/error"
        return
    fi

    echo "[2/9] System information"
    check "$ROUTER" "$NAME" "$DIR" system.txt \
        "system information" "$REMOTE_SYSTEM"

    echo "[3/9] Critical file hashes"
    check "$ROUTER" "$NAME" "$DIR" files.sha256 \
        "critical file hashes" "$REMOTE_FILES"

    echo "[4/9] Installed packages"
    check "$ROUTER" "$NAME" "$DIR" packages.txt \
        "installed packages" "$REMOTE_PACKAGES"

    echo "[5/9] UID 0 accounts"
    check "$ROUTER" "$NAME" "$DIR" uid0.txt \
        "UID 0 accounts" "$REMOTE_UID0"

    echo "[6/9] SSH authorized keys"
    check "$ROUTER" "$NAME" "$DIR" authorized_keys \
        "SSH authorized keys" "$REMOTE_KEYS"

    echo "[7/9] Overlay changes"
    check "$ROUTER" "$NAME" "$DIR" overlay.sha256 \
        "overlay changes" "$REMOTE_OVERLAY"

    echo "[8/9] Cron configuration (persistence)"
    check "$ROUTER" "$NAME" "$DIR" crontabs.txt \
        "cron configuration" "$REMOTE_CRON"

    echo "[9/9] File permissions and owners"
    check "$ROUTER" "$NAME" "$DIR" permissions.txt \
        "file permissions and owners" "$REMOTE_PERMISSIONS"
}

# ------------------------------------------------------------
# Main
# ------------------------------------------------------------
echo "========================================"
echo " OpenWrt Multi-Router Integrity Check"
echo "========================================"
echo
echo "Baseline directory: $BASELINE"

[[ -d "$BASELINE" ]] || {
    echo
    echo "ERROR: Baseline directory not found: $BASELINE"
    exit 1
}

start_ssh

WORK="$(mktemp -d)"

for ROUTER in "${ROUTER_ADDRS[@]}"; do
    verify_router "$ROUTER" "$(router_name "$ROUTER")"
done

echo
echo "========================================"
echo " Overall Result"
echo "========================================"
echo
echo "PASS: $TOTAL_PASS"
echo "FAIL: $TOTAL_FAIL"
echo "WARN: $TOTAL_WARN"
echo "ERROR: $TOTAL_ERROR"
echo

# A detected modification outranks a check that could not run, which
# outranks an incomplete baseline.
if (( TOTAL_FAIL > 0 )); then
    echo "RESULT: MODIFICATION DETECTED"
    exit 2

elif (( TOTAL_ERROR > 0 )); then
    echo "RESULT: CHECK INCOMPLETE"
    exit 3

elif (( TOTAL_WARN > 0 )); then
    echo "RESULT: BASELINE INCOMPLETE"
    exit 1

else
    echo "RESULT: ALL CHECKS PASSED"
    exit 0
fi
