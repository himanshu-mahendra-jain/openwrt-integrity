#!/usr/bin/env bash
# Tests for routers-generate-baseline.sh and routers-integrity-checker.sh.
# The stand-ins in tests/stub-commands replace ssh and apk, so the
# scripts run against a directory tree instead of a router.
#
# Usage: tests/baseline-and-integrity-checker-tests.sh
#
# With TEST_BUSYBOX set to the path of a busybox binary, the remote
# commands run with busybox's sh and tools only, as they do on a
# router, where the system's tools would hide a missing option.
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$TESTS_DIR")"
PATH="$TESTS_DIR/stub-commands:$PATH"

SANDBOX=""
TOOLS=""
OUTPUT=""
STATUS=0
PROBLEMS=()

TEST_AGENT_PID=""
CALLER_AUTH_SOCK="${SSH_AUTH_SOCK:-}"
CALLER_AGENT_PID="${SSH_AGENT_PID:-}"

# Starts an ssh-agent that takes the place of the caller's agent for
# one test. The main loop stops it after the test. The process to
# stop is read from the new agent's own output: if the agent did not
# start, SSH_AGENT_PID would still name the caller's agent.
start_test_agent() {
    local STARTED

    if STARTED="$(ssh-agent -s)" && [[ "$STARTED" =~ SSH_AGENT_PID=([0-9]+) ]]; then
        TEST_AGENT_PID="${BASH_REMATCH[1]}"
        eval "$STARTED" > /dev/null
    else
        echo "tests/baseline-and-integrity-checker-tests.sh: could not start an ssh-agent" >&2
        exit 1
    fi
}

stop_test_agent() {
    [[ -n "$TEST_AGENT_PID" ]] || return 0

    SSH_AGENT_PID="$TEST_AGENT_PID" ssh-agent -k > /dev/null 2>&1
    TEST_AGENT_PID=""

    unset SSH_AUTH_SOCK SSH_AGENT_PID
    [[ -z "$CALLER_AUTH_SOCK" ]] || export SSH_AUTH_SOCK="$CALLER_AUTH_SOCK"
    [[ -z "$CALLER_AGENT_PID" ]] || export SSH_AGENT_PID="$CALLER_AGENT_PID"
}

cleanup() {
    stop_test_agent
    [[ -z "$SANDBOX" ]] || rm -rf -- "$SANDBOX"
    [[ -z "$TOOLS" ]] || rm -rf -- "$TOOLS"
}

# An interrupted run exits through the EXIT trap, so the agent of the
# test that was running is stopped.
trap cleanup EXIT
trap 'exit 130' HUP INT TERM

if [[ -n "${TEST_BUSYBOX:-}" ]]; then
    TOOLS="$(mktemp -d)"

    for APPLET in $("$TEST_BUSYBOX" --list); do
        ln -s "$TEST_BUSYBOX" "$TOOLS/$APPLET"
    done

    export STUB_SSH_TOOLS="$TOOLS"
fi

# ------------------------------------------------------------
# Test environment
# ------------------------------------------------------------

# Every test gets its own copy of the scripts, because they read
# routers.conf from their own directory, and its own stand-in router.
new_sandbox() {
    [[ -z "$SANDBOX" ]] || rm -rf -- "$SANDBOX"
    SANDBOX="$(mktemp -d)"

    mkdir "$SANDBOX/scripts"
    cp "$REPO_DIR"/routers-*.sh "$SANDBOX/scripts/"
    write_config '"root@router.test password"'

    export STUB_SSH_ROOT="$SANDBOX/root"
    export STUB_SSH_LOG="$SANDBOX/ssh-calls.log"
    unset STUB_SSH_CONNECT_ERROR STUB_SSH_UNREACHABLE STUB_SSH_CONFIG_IDENTITY
    unset STUB_SSH_COMMAND_STATUS STUB_SSH_FAILING_TOOL STUB_SSH_FAILING_IN
    unset STUB_SSH_COMMAND_STDERR

    local ETC="$STUB_SSH_ROOT/etc"
    local UPPER="$STUB_SSH_ROOT/overlay/upper"

    mkdir -p "$STUB_SSH_ROOT/root" "$UPPER/etc/config" "$UPPER/root" \
        "$ETC"/{config,crontabs,dropbear,init.d,rc.d}

    echo "DISTRIB_ID='OpenWrt'" > "$ETC/openwrt_release"
    printf '%s\n' 'root:x:0:0:root:/root:/bin/ash' \
        'daemon:*:1:1:daemon:/var:/bin/false' > "$ETC/passwd"
    echo "config interface 'lan'" > "$ETC/config/network"
    echo '#!/bin/sh /etc/rc.common' > "$ETC/init.d/network"
    ln -s ../init.d/network "$ETC/rc.d/S20network"
    echo '0 4 * * * sleep 1' > "$ETC/crontabs/root"
    echo 'ssh-ed25519 AAAA admin' > "$ETC/dropbear/authorized_keys"
    cp "$ETC/config/network" "$UPPER/etc/config/network"

    # Both files are excluded from the checks, so their content may
    # differ between the baseline and a later run.
    echo seed > "$ETC/urandom.seed"
    echo history > "$UPPER/root/.ash_history"

    printf '%s\n' 'busybox-1.37.0-r1 x86_64 {feeds/base} [installed]' \
        'dropbear-2025.88-r1 x86_64 {feeds/base} [installed]' \
        > "$STUB_SSH_ROOT/installed-packages"
}

# write_config <entry>...: each entry is one quoted ROUTERS line.
write_config() {
    printf 'ROUTERS=(\n' > "$SANDBOX/scripts/routers.conf"
    printf '    %s\n' "$@" >> "$SANDBOX/scripts/routers.conf"
    printf ')\n' >> "$SANDBOX/scripts/routers.conf"
}

# run <script> [argument]...: sets OUTPUT and STATUS. The sandbox is
# the working directory, so the default baseline is created inside it.
run() {
    local SCRIPT="$1"
    shift

    OUTPUT="$(cd "$SANDBOX" && "scripts/$SCRIPT" "$@" 2>&1 < /dev/null)"
    STATUS=$?
}

generate() { run routers-generate-baseline.sh "$@"; }
verify() { run routers-integrity-checker.sh "$@"; }

expect_status() {
    [[ "$STATUS" == "$1" ]] ||
        PROBLEMS+=("exit status is $STATUS, expected $1")
}

expect_output() {
    [[ "$OUTPUT" == *"$1"* ]] ||
        PROBLEMS+=("output lacks: $1")
}

expect_no_output() {
    [[ "$OUTPUT" != *"$1"* ]] ||
        PROBLEMS+=("output must not contain: $1")
}

expect_path() {
    [[ -e "$SANDBOX/$1" ]] ||
        PROBLEMS+=("missing: $1")
}

# ------------------------------------------------------------
# Tests
# ------------------------------------------------------------

test_baseline_then_check_passes() {
    local FILE

    generate
    expect_status 0

    for FILE in system.txt files.sha256 packages.txt uid0.txt \
        authorized_keys overlay.sha256 crontabs.txt permissions.txt; do
        expect_path "known-good/root@router.test/$FILE"
    done

    # The excluded files change between the two runs.
    echo other-seed > "$STUB_SSH_ROOT/etc/urandom.seed"
    echo other-history > "$STUB_SSH_ROOT/overlay/upper/root/.ash_history"

    verify
    expect_status 0
    expect_output "PASS: 9"
    expect_output "RESULT: ALL CHECKS PASSED"
}

test_baseline_in_custom_directory() {
    generate my-baseline
    expect_status 0
    expect_path "my-baseline/root@router.test/files.sha256"

    verify my-baseline
    expect_status 0
}

test_changed_file_is_reported() {
    generate
    echo "config interface 'wan'" >> "$STUB_SSH_ROOT/etc/config/network"

    verify
    expect_status 2
    expect_output "FAIL: root@router.test: critical file hashes changed"
    expect_output "RESULT: MODIFICATION DETECTED"
}

test_added_file_is_reported() {
    generate
    echo payload > "$STUB_SSH_ROOT/etc/init.d/added"

    verify
    expect_status 2
    expect_output "/etc/init.d/added"
}

test_changed_symlink_is_reported() {
    generate
    ln -sf ../init.d/other "$STUB_SSH_ROOT/etc/rc.d/S20network"

    verify
    expect_status 2
    expect_output "+link:../init.d/other  /etc/rc.d/S20network"
}

test_overlay_change_is_reported() {
    generate
    mkdir -p "$STUB_SSH_ROOT/overlay/upper/usr/bin"
    echo payload > "$STUB_SSH_ROOT/overlay/upper/usr/bin/tool"

    verify
    expect_status 2
    expect_output "FAIL: root@router.test: overlay changes changed"
}

test_newline_in_a_file_name_is_reported() {
    generate
    echo payload > "$STUB_SSH_ROOT/etc/rc.d/S99added"$'\n'"x"

    verify
    expect_status 2
    expect_output "could not fully collect critical file hashes"
    expect_output "ERROR  name contains a newline: /etc/rc.d/S99added?x?"
}

test_newline_in_a_directory_name_is_reported() {
    generate
    mkdir "$STUB_SSH_ROOT/etc/added"$'\n'"dir"
    echo payload > "$STUB_SSH_ROOT/etc/added"$'\n'"dir/tool"

    verify
    expect_status 2
    expect_output "ERROR  name contains a newline: /etc/added?dir?"
}

# Both halves of this path match an exclusion: /etc/urandom.seed and
# /etc/luci-uploads/payload.
test_newline_name_made_of_excluded_paths_is_reported() {
    local DIR="$STUB_SSH_ROOT/etc/urandom.seed"$'\n'

    generate
    mkdir -p "$DIR/etc/luci-uploads"
    echo payload > "$DIR/etc/luci-uploads/payload"

    verify
    expect_status 2
    expect_output "ERROR  name contains a newline: /etc/urandom.seed??"
}

test_newline_in_an_overlay_name_is_reported() {
    generate
    echo payload > "$STUB_SSH_ROOT/overlay/upper/etc/added"$'\n'"x"

    verify
    expect_status 2
    expect_output "could not fully collect overlay changes"
    expect_output \
        "ERROR  name contains a newline: /overlay/upper/etc/added?x?"
}

test_newline_name_is_never_saved_in_a_baseline() {
    echo payload > "$STUB_SSH_ROOT/etc/added"$'\n'"x"

    generate
    expect_status 1
    expect_output "ERROR  name contains a newline: /etc/added?x?"
    [[ ! -e "$SANDBOX/known-good" ]] ||
        PROBLEMS+=("a baseline was saved")
}

test_permissions_are_recorded_with_owner_and_group() {
    local OWNER
    OWNER="$(id -u):$(id -g)"

    chmod 644 "$STUB_SSH_ROOT/etc/passwd"
    generate

    grep -qx -- "-rw-r--r-- $OWNER  /etc/passwd" \
        "$SANDBOX/known-good/root@router.test/permissions.txt" ||
        PROBLEMS+=("no permissions line for the file /etc/passwd")
    grep -qx -- "lrwxrwxrwx $OWNER  /etc/rc.d/S20network" \
        "$SANDBOX/known-good/root@router.test/permissions.txt" ||
        PROBLEMS+=("no permissions line for the symlink /etc/rc.d/S20network")
    ! grep -q '^d' "$SANDBOX/known-good/root@router.test/permissions.txt" ||
        PROBLEMS+=("a directory is listed")
}

test_changed_file_mode_is_reported() {
    chmod 644 "$STUB_SSH_ROOT/etc/init.d/network"
    generate
    chmod 4755 "$STUB_SSH_ROOT/etc/init.d/network"

    verify
    expect_status 2
    expect_output "PASS: 8"
    expect_output "FAIL: root@router.test: file permissions and owners changed"
    expect_output "+-rwsr-xr-x"
}

# The first login creates /overlay/upper/root for the shell history,
# and the first LuCI upload creates /etc/luci-uploads.
test_directory_created_for_an_excluded_file_is_not_reported() {
    rm -r "$STUB_SSH_ROOT/overlay/upper/root"
    generate

    mkdir "$STUB_SSH_ROOT/overlay/upper/root" "$STUB_SSH_ROOT/etc/luci-uploads"
    echo history > "$STUB_SSH_ROOT/overlay/upper/root/.ash_history"
    echo upload > "$STUB_SSH_ROOT/etc/luci-uploads/cbid.file"

    verify
    expect_status 0
    expect_output "PASS: 9"
}

test_changed_overlay_file_mode_is_reported() {
    generate
    chmod 600 "$STUB_SSH_ROOT/overlay/upper/etc/config/network"
    chmod 666 "$STUB_SSH_ROOT/etc/urandom.seed"

    verify
    expect_status 2
    expect_output "  /overlay/upper/etc/config/network"
    expect_no_output "urandom.seed"
}

test_baseline_without_permissions_is_a_warning() {
    generate
    rm "$SANDBOX/known-good/root@router.test/permissions.txt"

    verify
    expect_status 1
    expect_output "PASS: 8"
    expect_output "WARN: root@router.test: permissions.txt baseline missing"
}

test_deleted_file_is_reported() {
    generate
    rm "$STUB_SSH_ROOT/etc/config/network"

    verify
    expect_status 2
    expect_output "FAIL: root@router.test: critical file hashes changed"
    expect_output "  /etc/config/network"$'\n'
    expect_output "FAIL: root@router.test: file permissions and owners changed"
}

test_file_name_with_spaces_is_checked() {
    local FILE="$STUB_SSH_ROOT/etc/config/two  spaces here"
    local DIR="$SANDBOX/known-good/root@router.test"

    echo "option one" > "$FILE"

    generate
    expect_status 0
    grep -q '^[0-9a-f]\{64\}  /etc/config/two  spaces here$' "$DIR/files.sha256" ||
        PROBLEMS+=("files.sha256 lacks the file")
    grep -q '^-[rwx-]\{9\} [0-9]*:[0-9]*  /etc/config/two  spaces here$' "$DIR/permissions.txt" ||
        PROBLEMS+=("permissions.txt lacks the file")

    verify
    expect_status 0

    echo "option two" > "$FILE"

    verify
    expect_status 2
    expect_output "FAIL: root@router.test: critical file hashes changed"
    expect_output "  /etc/config/two  spaces here"$'\n'
}

# A command that opened the pipe to hash it would wait forever for
# a writer, so this test also shows that the pipe is never read.
test_named_pipe_is_listed_without_being_read() {
    mkfifo "$STUB_SSH_ROOT/etc/a-pipe"

    generate
    expect_status 0
    grep -qx 'special  /etc/a-pipe' "$SANDBOX/known-good/root@router.test/files.sha256" ||
        PROBLEMS+=("files.sha256 lacks the pipe")

    verify
    expect_status 0

    rm "$STUB_SSH_ROOT/etc/a-pipe"
    echo payload > "$STUB_SSH_ROOT/etc/a-pipe"

    verify
    expect_status 2
    expect_output "-special  /etc/a-pipe"
}

test_changed_system_information_is_reported() {
    generate
    echo "DISTRIB_RELEASE='other'" >> "$STUB_SSH_ROOT/etc/openwrt_release"

    verify
    expect_status 2
    expect_output "FAIL: root@router.test: system information changed"
    expect_output "+DISTRIB_RELEASE='other'"
}

test_router_without_an_overlay_is_checked() {
    rm -rf "$STUB_SSH_ROOT/overlay"

    generate
    expect_status 0
    grep -qx '### /overlay/upper not present' "$SANDBOX/known-good/root@router.test/overlay.sha256" ||
        PROBLEMS+=("overlay.sha256 does not record the missing overlay")

    verify
    expect_status 0
    expect_output "PASS: 9"

    mkdir -p "$STUB_SSH_ROOT/overlay/upper/etc"
    echo payload > "$STUB_SSH_ROOT/overlay/upper/etc/added"

    verify
    expect_status 2
    expect_output "FAIL: root@router.test: overlay changes changed"
    expect_output "/overlay/upper/etc/added"
}

test_routers_that_share_a_baseline_directory_are_rejected() {
    write_config '"root@router+1.test password"' '"root@router%1.test password"'

    generate
    expect_status 1
    expect_output "map to the same"
    expect_output "baseline directory: root@router_1.test"
}

test_new_package_is_reported() {
    generate
    echo 'tcpdump-4.99.5-r1 x86_64 {feeds/base} [installed]' \
        >> "$STUB_SSH_ROOT/installed-packages"

    verify
    expect_status 2
    expect_output "FAIL: root@router.test: installed packages changed"
}

test_new_uid0_account_is_reported() {
    generate
    echo 'toor:x:0:0::/root:/bin/ash' >> "$STUB_SSH_ROOT/etc/passwd"

    verify
    expect_status 2
    expect_output "FAIL: root@router.test: UID 0 accounts changed"
}

test_new_authorized_key_is_reported() {
    generate
    echo 'ssh-ed25519 BBBB other' \
        >> "$STUB_SSH_ROOT/etc/dropbear/authorized_keys"

    verify
    expect_status 2
    expect_output "FAIL: root@router.test: SSH authorized keys changed"
}

test_new_cron_job_is_reported() {
    generate
    echo '* * * * * /tmp/job' >> "$STUB_SSH_ROOT/etc/crontabs/root"

    verify
    expect_status 2
    expect_output "FAIL: root@router.test: cron configuration changed"
}

test_failed_connection_is_an_error_and_shows_why() {
    generate
    export STUB_SSH_CONNECT_ERROR="Host key verification failed."

    verify
    expect_status 3
    expect_output "ERROR: root@router.test: SSH connection failed"
    expect_output "Host key verification failed."
    expect_output "ERROR: 1"
    expect_output "RESULT: CHECK INCOMPLETE"
    expect_no_output "MODIFICATION DETECTED"
}

test_remote_command_that_does_not_run_is_an_error() {
    generate
    export STUB_SSH_COMMAND_STATUS=127

    verify
    expect_status 3
    expect_output "ERROR: root@router.test: could not collect overlay changes"
    expect_output "PASS: 1"
    expect_output "ERROR: 8"
    expect_output "RESULT: CHECK INCOMPLETE"
}

test_lost_connection_skips_the_routers_remaining_checks() {
    write_config '"root@router.test password"' '"root@other.test password"'
    generate
    export STUB_SSH_COMMAND_STATUS=255

    verify
    expect_status 3
    expect_output "ERROR: root@router.test: connection lost, system information and all later checks skipped"
    expect_output "ERROR: root@other.test: connection lost, system information and all later checks skipped"
    expect_no_output "[3/9]"
    expect_output "PASS: 2"
    expect_output "ERROR: 2"
    expect_output "RESULT: CHECK INCOMPLETE"
}

test_router_without_a_baseline_is_a_warning() {
    generate
    write_config '"root@router.test password"' '"root@added.test password"'

    verify
    expect_status 1
    expect_output "WARN: root@added.test: baseline directory missing"
    expect_output "RESULT: BASELINE INCOMPLETE"
}

test_modification_outranks_an_error() {
    write_config '"root@router.test password"' '"root@other.test password"'
    generate
    echo payload > "$STUB_SSH_ROOT/etc/init.d/added"
    export STUB_SSH_CONNECT_ERROR="Connection timed out"
    export STUB_SSH_UNREACHABLE="root@other.test"

    verify
    expect_status 2
    expect_output "ERROR: root@other.test: SSH connection failed"
    expect_output "FAIL: root@router.test: critical file hashes changed"
    expect_output "RESULT: MODIFICATION DETECTED"
}

test_error_outranks_a_warning() {
    generate
    write_config '"root@router.test password"' '"root@added.test password"'
    export STUB_SSH_CONNECT_ERROR="Connection timed out"

    verify
    expect_status 3
    expect_output "WARN: root@added.test: baseline directory missing"
    expect_output "RESULT: CHECK INCOMPLETE"
}

test_data_that_cannot_be_collected_fails_the_check() {
    generate
    rm "$STUB_SSH_ROOT/installed-packages"

    verify
    expect_status 2
    expect_output "could not fully collect installed packages"
    expect_output "ERROR  apk list"
}

test_directory_that_cannot_be_listed_fails_the_check() {
    # root can list every directory, so find would not fail.
    (( EUID != 0 )) || return 0

    generate
    mkdir "$STUB_SSH_ROOT/etc/locked"
    chmod 000 "$STUB_SSH_ROOT/etc/locked"

    verify
    chmod 755 "$STUB_SSH_ROOT/etc/locked"

    expect_status 2
    expect_output "could not fully collect critical file hashes"
    expect_output "ERROR  find /etc"
}

test_failed_sort_or_grep_fails_the_check() {
    local TOOL

    generate

    for TOOL in sort grep; do
        export STUB_SSH_FAILING_TOOL="$TOOL"

        verify
        expect_status 2
        expect_output "could not fully collect critical file hashes"
        expect_output "ERROR  $TOOL /etc"
        expect_output "could not fully collect overlay changes"
        expect_output "ERROR  $TOOL /overlay/upper"
        expect_output "could not fully collect file permissions and owners"
    done
}

# An overlay scan that prints nothing is valid for a router with an
# empty overlay, so only the ERROR line tells a failed scan from it.
# The tool fails in the overlay command alone, which is the only
# command that contains the text given.
test_failed_overlay_scan_is_never_saved_as_an_empty_baseline() {
    local TOOL

    for TOOL in sort grep find; do
        export STUB_SSH_FAILING_TOOL="$TOOL"
        export STUB_SSH_FAILING_IN="/overlay/upper not present"

        generate
        expect_status 1
        expect_output "ERROR  $TOOL /overlay/upper"
        expect_output "Could not fully collect overlay changes"
        [[ ! -e "$SANDBOX/known-good" ]] ||
            PROBLEMS+=("a baseline was saved although $TOOL failed")
    done

    unset STUB_SSH_FAILING_TOOL STUB_SSH_FAILING_IN
    generate
    export STUB_SSH_FAILING_TOOL=sort
    export STUB_SSH_FAILING_IN="/overlay/upper not present"

    verify
    expect_status 2
    expect_output "could not fully collect overlay changes"
    expect_output "PASS: 8"
}

test_empty_overlay_is_not_an_error() {
    rm -rf "$STUB_SSH_ROOT/overlay/upper"
    mkdir "$STUB_SSH_ROOT/overlay/upper"

    generate
    expect_status 0
    [[ -e "$SANDBOX/known-good/root@router.test/overlay.sha256" &&
        ! -s "$SANDBOX/known-good/root@router.test/overlay.sha256" ]] ||
        PROBLEMS+=("overlay.sha256 is not an empty file")

    verify
    expect_status 0
    expect_output "PASS: 9"
}

test_symlink_that_cannot_be_read_fails_the_check() {
    generate
    export STUB_SSH_FAILING_TOOL=readlink

    verify
    expect_status 2
    expect_output "could not fully collect critical file hashes"
    expect_output "ERROR  /etc/rc.d/S20network"
    expect_no_output "link:  "

    generate --force
    expect_status 1
    expect_output "Could not fully collect file hashes"
}

test_file_that_cannot_be_printed_fails_the_check() {
    generate
    export STUB_SSH_FAILING_TOOL=cat

    verify
    expect_status 2
    expect_output "could not fully collect system information"
    expect_output "ERROR  /etc/openwrt_release"
    expect_output "could not fully collect SSH authorized keys"
    expect_output "ERROR  /etc/dropbear/authorized_keys"
    expect_output "could not fully collect cron configuration"
    expect_output "ERROR  /etc/crontabs/root"
}

test_failed_uname_fails_the_check() {
    generate
    export STUB_SSH_FAILING_TOOL=uname

    verify
    expect_status 2
    expect_output "could not fully collect system information"
    expect_output "ERROR  uname"
}

test_remote_command_that_fails_is_an_error() {
    generate
    export STUB_SSH_FAILING_TOOL=awk

    verify
    expect_status 3
    expect_output "ERROR: root@router.test: could not collect UID 0 accounts"
    expect_output "PASS: 8"
    expect_output "ERROR: 1"
}

test_newline_name_fails_the_permissions_check_on_its_own() {
    generate
    echo payload > "$STUB_SSH_ROOT/etc/init.d/two"$'\n'"lines"
    rm "$SANDBOX/known-good/root@router.test/files.sha256"

    verify
    expect_status 2
    expect_output "could not fully collect file permissions and owners"
    expect_output "ERROR  name contains a newline: /etc/init.d/two?lines?"
}

# An escape sequence that a terminal would act on: it erases the
# line and moves the cursor up.
ESCAPES=$'\033[2K\033[1A'

expect_no_escapes() {
    [[ "$OUTPUT" != *$'\033'* ]] ||
        PROBLEMS+=("an escape sequence from the router was printed")
}

test_escape_sequences_in_changed_data_are_not_printed() {
    generate
    echo "* * * * * /tmp/job $ESCAPES" >> "$STUB_SSH_ROOT/etc/crontabs/root"

    verify
    expect_status 2
    expect_output "+* * * * * /tmp/job ?[2K?[1A"
    expect_no_escapes
}

test_escape_sequences_in_an_error_line_are_not_printed() {
    generate
    echo payload > "$STUB_SSH_ROOT/etc/init.d/a${ESCAPES}b"$'\n'"c"

    verify
    expect_status 2
    expect_output "ERROR  name contains a newline: /etc/init.d/a?[2K?[1Ab?c?"
    expect_no_escapes

    generate --force
    expect_status 1
    expect_output "ERROR  name contains a newline: /etc/init.d/a?[2K?[1Ab?c?"
    expect_no_escapes
}

test_escape_sequences_in_ssh_messages_are_not_printed() {
    generate
    export STUB_SSH_COMMAND_STDERR="banner $ESCAPES"
    rm "$STUB_SSH_ROOT/installed-packages"

    verify
    expect_output "banner ?[2K?[1A"
    expect_no_escapes

    generate --force
    expect_status 1
    expect_output "banner ?[2K?[1A"
    expect_no_escapes

    export STUB_SSH_CONNECT_ERROR="refused $ESCAPES"

    verify
    expect_status 3
    expect_output "refused ?[2K?[1A"
    expect_no_escapes

    generate --force
    expect_status 1
    expect_output "refused ?[2K?[1A"
    expect_no_escapes
}

# ssh ends its own messages with a carriage return and a newline.
test_carriage_returns_in_ssh_messages_are_removed() {
    generate
    export STUB_SSH_CONNECT_ERROR=$'Host key verification failed.\r'

    verify
    expect_status 3
    expect_output "Host key verification failed."$'\n'
    expect_no_output $'\r'
}

test_ssh_messages_are_never_saved_in_a_baseline() {
    export STUB_SSH_COMMAND_STDERR="a message from ssh"

    generate
    expect_status 0
    expect_output "a message from ssh"
    ! grep -rq "a message from ssh" "$SANDBOX/known-good" ||
        PROBLEMS+=("a baseline file contains ssh's error output")
    [[ "$(find "$SANDBOX/known-good/root@router.test" -type f | wc -l)" == 8 ]] ||
        PROBLEMS+=("the baseline has a file that is not one of the eight")
}

test_changed_binary_data_is_a_modification() {
    generate
    printf '* * * * * /tmp/job \000\n' >> "$STUB_SSH_ROOT/etc/crontabs/root"

    verify
    expect_status 2
    expect_output "FAIL: root@router.test: cron configuration changed"
    expect_output "+* * * * * /tmp/job ?"
    expect_no_output "Binary files"
}

test_missing_baseline_file_is_a_warning() {
    generate
    rm "$SANDBOX/known-good/root@router.test/crontabs.txt"

    verify
    expect_status 1
    expect_output "WARN: root@router.test: crontabs.txt baseline missing"
    expect_output "RESULT: BASELINE INCOMPLETE"
}

test_baseline_file_that_cannot_be_read_is_an_error() {
    # root can read every file, so diff would not fail.
    (( EUID != 0 )) || return 0

    generate
    chmod 000 "$SANDBOX/known-good/root@router.test/uid0.txt"

    verify
    expect_status 3
    expect_output "ERROR: root@router.test: could not compare UID 0 accounts with the baseline"
    expect_output "Permission denied"
    expect_no_output "UID 0 accounts changed"
    expect_output "RESULT: CHECK INCOMPLETE"
}

test_missing_baseline_stops_the_checker() {
    verify
    expect_status 1
    expect_output "ERROR: Baseline directory not found"
}

test_existing_baseline_needs_force() {
    generate
    echo "config interface 'wan'" >> "$STUB_SSH_ROOT/etc/config/network"

    generate
    expect_status 1
    expect_output "Baseline already exists"

    generate --force
    expect_status 0
    expect_output "Previous baseline moved to: ./known-good.bak-"

    verify
    expect_status 0
}

test_generator_rejects_a_second_directory() {
    generate first-baseline second-baseline
    expect_status 1
    expect_output "Usage:"
    [[ ! -e "$SANDBOX/first-baseline" && ! -e "$SANDBOX/second-baseline" ]] ||
        PROBLEMS+=("a baseline was saved")

    generate --force first-baseline
    expect_status 0
    expect_path "first-baseline/root@router.test/files.sha256"
}

test_checker_rejects_a_second_directory() {
    generate
    verify known-good other-baseline
    expect_status 1
    expect_output "Usage:"
}

test_trailing_slashes_in_the_directory_are_ignored() {
    generate ./known-good//
    expect_status 0
    expect_path "known-good/root@router.test/files.sha256"

    generate --force ./known-good//
    expect_status 0
    expect_output "Previous baseline moved to: ./known-good.bak-"
    [[ -z "$(find "$SANDBOX/known-good" -maxdepth 1 -name '.*' ! -name .)" ]] ||
        PROBLEMS+=("a backup or temporary directory is inside the baseline")

    verify ./known-good//
    expect_status 0
    expect_output "Baseline directory: ./known-good"$'\n'
}

test_empty_directory_argument_is_rejected() {
    generate ""
    expect_status 1
    expect_output "Usage:"

    verify ""
    expect_status 1
    expect_output "Usage:"

    verify /
    expect_status 1
    expect_output "Usage:"
}

test_broken_symlink_counts_as_an_existing_baseline() {
    ln -s nowhere "$SANDBOX/known-good"

    generate
    expect_status 1
    expect_output "Baseline already exists"

    generate --force
    expect_status 0
    expect_path "known-good/root@router.test/files.sha256"
}

# The backup is named after the second in which the run ends, so a
# directory exists for every second of the next minute.
test_baseline_is_never_moved_into_an_existing_backup() {
    local AHEAD

    generate

    for (( AHEAD = 0; AHEAD < 60; AHEAD++ )); do
        mkdir "$SANDBOX/known-good.bak-$(date -d "+$AHEAD sec" +%Y%m%d-%H%M%S)"
    done

    generate --force
    expect_status 1
    expect_output "Backup already exists"
    expect_path "known-good/root@router.test/files.sha256"
    [[ -z "$(find "$SANDBOX"/known-good.bak-* -mindepth 1)" ]] ||
        PROBLEMS+=("the baseline was moved into a backup directory")
    [[ -z "$(find "$SANDBOX" -maxdepth 1 -name 'known-good.new.*')" ]] ||
        PROBLEMS+=("the temporary directory was left behind")
}

# Stands for a second run that saves its baseline while the first
# is still collecting: a wrapper around the stand-in ssh creates the
# baseline directory when the first run connects.
write_ssh_that_saves_a_baseline() {
    mkdir -p "$SANDBOX/bin"
    printf '#!/bin/sh\ncase " $* " in *" -fNM "*) mkdir -p "%s" && echo other > "%s" ;; esac\nexec "%s" "$@"\n' \
        "$SANDBOX/known-good" "$SANDBOX/known-good/from-the-other-run" \
        "$TESTS_DIR/stub-commands/ssh" > "$SANDBOX/bin/ssh"
    chmod +x "$SANDBOX/bin/ssh"
}

expect_no_leftovers() {
    [[ -z "$(find "$SANDBOX" -maxdepth 1 \( -name '*.lock' -o -name '*.new.*' \))" ]] ||
        PROBLEMS+=("a lock or a temporary directory was left behind")
}

test_baseline_saved_by_an_overlapping_run_is_not_replaced() {
    write_ssh_that_saves_a_baseline

    PATH="$SANDBOX/bin:$PATH" generate
    expect_status 1
    expect_output "Baseline already exists: ./known-good"
    expect_output "It was created while this run was collecting"
    expect_path "known-good/from-the-other-run"
    [[ ! -e "$SANDBOX/known-good/root@router.test" ]] ||
        PROBLEMS+=("the other run's baseline was replaced")
    [[ -z "$(find "$SANDBOX" -maxdepth 1 -name 'known-good.bak-*')" ]] ||
        PROBLEMS+=("the other run's baseline was moved to a backup")
    expect_no_leftovers
}

test_overlapping_run_with_force_keeps_the_other_baseline_as_a_backup() {
    write_ssh_that_saves_a_baseline

    PATH="$SANDBOX/bin:$PATH" generate --force
    expect_status 0
    expect_path "known-good/root@router.test/files.sha256"
    [[ -n "$(find "$SANDBOX"/known-good.bak-* -name from-the-other-run)" ]] ||
        PROBLEMS+=("the other run's baseline is not in a backup")
    expect_no_leftovers
}

test_lock_of_another_run_stops_the_save() {
    mkdir "$SANDBOX/known-good.lock"

    generate
    expect_status 1
    expect_output "Another run is saving this baseline"
    expect_output "  ./known-good.lock"$'\n'
    expect_path "known-good.lock"
    [[ ! -e "$SANDBOX/known-good" ]] ||
        PROBLEMS+=("a baseline was saved despite the lock")

    rmdir "$SANDBOX/known-good.lock"

    generate
    expect_status 0
    expect_no_leftovers
}

# The stand-in mv fails only for the move of the new baseline, whose
# source is the temporary directory.
test_previous_baseline_is_put_back_when_the_new_one_cannot_be_saved() {
    local REAL_MV

    REAL_MV="$(command -v mv)"
    generate
    echo original > "$SANDBOX/known-good/marker"
    mkdir "$SANDBOX/bin"
    printf '#!/bin/sh\ncase "$*" in *".new."*) echo "mv: stand-in failure" >&2; exit 1 ;; esac\nexec "%s" "$@"\n' \
        "$REAL_MV" > "$SANDBOX/bin/mv"
    chmod +x "$SANDBOX/bin/mv"

    PATH="$SANDBOX/bin:$PATH" generate --force
    expect_status 1
    expect_output "Could not save the new baseline as ./known-good."
    expect_output "The previous baseline was put back."
    expect_path "known-good/marker"
    [[ -z "$(find "$SANDBOX" -maxdepth 1 -name 'known-good.bak-*')" ]] ||
        PROBLEMS+=("the previous baseline was left in a backup")
    expect_no_leftovers
}

test_incomplete_data_is_never_saved_as_a_baseline() {
    rm "$STUB_SSH_ROOT/installed-packages"

    generate
    expect_status 1
    expect_output "Could not fully collect package list"
    [[ ! -e "$SANDBOX/known-good" ]] ||
        PROBLEMS+=("a baseline was saved")
}

test_failed_connection_stops_the_generator() {
    export STUB_SSH_CONNECT_ERROR="Host key verification failed."

    generate
    expect_status 1
    expect_output "Host key verification failed."
    expect_output "Could not connect to root@router.test."
}

# Counts the logged ssh calls whose arguments lack the given text.
calls_without() {
    grep -cv -- "$1" "$STUB_SSH_LOG"
}

# Counts the logged ssh calls to an address whose arguments lack
# the given text: calls_to_without <address> <text>
calls_to_without() {
    grep -- " $1 " "$STUB_SSH_LOG" | grep -cv -- "$2"
}

# Prints the agent socket that the logged ssh calls to an address
# were given, once per different socket.
agents_given_to() {
    grep -- " $1 " "$STUB_SSH_LOG" | sed 's/^agent=\([^ ]*\) .*/\1/' | sort -u
}

test_key_router_logs_in_with_its_key_from_the_scripts_own_agent() {
    local AGENT

    ssh-keygen -q -t ed25519 -N '' -f "$SANDBOX/router-key"
    write_config "\"root@router.test key $SANDBOX/router-key\""

    generate
    expect_status 0
    expect_output "Identity added: $SANDBOX/router-key"

    verify
    expect_status 0
    expect_output "PASS: 9"

    [[ "$(calls_without "-i $SANDBOX/router-key -o IdentitiesOnly=yes")" == 0 ]] ||
        PROBLEMS+=("an ssh call could offer another key")
    [[ "$(calls_without "PreferredAuthentications=publickey")" == 0 ]] ||
        PROBLEMS+=("an ssh call could fall back to a password")

    # Each run starts an agent, so the two runs log two sockets.
    [[ "$(agents_given_to root@router.test | wc -l)" == 2 ]] ||
        PROBLEMS+=("expected one agent per run: $(agents_given_to root@router.test)")

    for AGENT in $(agents_given_to root@router.test); do
        [[ "$AGENT" != "$CALLER_AUTH_SOCK" ]] ||
            PROBLEMS+=("a key router was given the caller's agent")
        [[ ! -e "$AGENT" ]] ||
            PROBLEMS+=("the script left its agent's socket: $AGENT")
        ! pgrep -f -- "-a $AGENT" > /dev/null ||
            PROBLEMS+=("the script left its agent running: $AGENT")
    done
}

# The stand-in agent fails to start in two ways: with a failure
# status, and with a status of 0 but no agent. The test's own agent
# takes the place of the caller's agent, which the script must not
# load a key into and must not stop.
test_agent_that_does_not_start_stops_the_run() {
    local REAL_AGENT FAILURE

    REAL_AGENT="$(command -v ssh-agent)"
    ssh-keygen -q -t ed25519 -N '' -f "$SANDBOX/router-key"
    write_config "\"root@router.test key $SANDBOX/router-key\""
    start_test_agent
    mkdir "$SANDBOX/bin"

    for FAILURE in "exit 1" "exit 0"; do
        printf '#!/bin/sh\ncase " $* " in *" -s "*) %s ;; esac\nexec "%s" "$@"\n' \
            "$FAILURE" "$REAL_AGENT" > "$SANDBOX/bin/ssh-agent"
        chmod +x "$SANDBOX/bin/ssh-agent"

        PATH="$SANDBOX/bin:$PATH" generate
        expect_status 1
        expect_output "ERROR: Could not start an ssh-agent for the router keys."
        expect_no_output "Identity added"
    done

    [[ -S "$SSH_AUTH_SOCK" ]] ||
        PROBLEMS+=("the script stopped the caller's agent")
    [[ "$(ssh-add -l 2>&1)" == "The agent has no identities." ]] ||
        PROBLEMS+=("the script loaded a key into the caller's agent")
    [[ ! -e "$SANDBOX/known-good" ]] ||
        PROBLEMS+=("a baseline was saved")
}

test_key_is_loaded_when_an_agent_router_names_the_same_file() {
    ssh-keygen -q -t ed25519 -N '' -f "$SANDBOX/router-key"
    start_test_agent
    write_config "\"root@first.test agent $SANDBOX/router-key\"" \
        "\"root@second.test key $SANDBOX/router-key\""

    generate
    expect_status 0
    expect_output "Identity added: $SANDBOX/router-key"

    [[ "$(agents_given_to root@first.test)" == "$SSH_AUTH_SOCK" ]] ||
        PROBLEMS+=("the agent router was not given the caller's agent")
    [[ "$(agents_given_to root@second.test)" != "$SSH_AUTH_SOCK" ]] ||
        PROBLEMS+=("the key router was given the caller's agent")
}

test_agent_router_with_a_public_key_offers_only_that_key() {
    ssh-keygen -q -t ed25519 -N '' -f "$SANDBOX/router-key"
    start_test_agent
    write_config "\"root@router.test agent $SANDBOX/router-key.pub\""

    generate
    verify
    expect_status 0

    [[ "$(calls_without "-i $SANDBOX/router-key.pub -o IdentitiesOnly=yes")" == 0 ]] ||
        PROBLEMS+=("an ssh call could offer another agent key")
    [[ "$(agents_given_to root@router.test)" == "$SSH_AUTH_SOCK" ]] ||
        PROBLEMS+=("a call was not given the caller's agent")
    [[ -S "$SSH_AUTH_SOCK" ]] ||
        PROBLEMS+=("the script stopped the caller's agent")
}

# The stand-in prints STUB_SSH_CONFIG_IDENTITY as "ssh -G" prints
# an IdentityFile from the user's ssh configuration.
test_identity_file_from_the_ssh_config_stops_a_key_router() {
    ssh-keygen -q -t ed25519 -N '' -f "$SANDBOX/router-key"
    write_config "\"root@router.test key $SANDBOX/router-key\""

    # The tilde is meant literally: ssh prints the path unexpanded.
    # shellcheck disable=SC2088
    export STUB_SSH_CONFIG_IDENTITY="~/.ssh/other-key"

    generate
    expect_status 1
    expect_output "ERROR: routers.conf limits root@router.test to the key"
    expect_output "  $HOME/.ssh/other-key"$'\n'
    expect_no_output "Identity added"
    ! grep -q -- " -fNM " "$STUB_SSH_LOG" ||
        PROBLEMS+=("the script connected to the router")
}

test_identity_file_from_the_ssh_config_stops_a_one_key_agent_router() {
    ssh-keygen -q -t ed25519 -N '' -f "$SANDBOX/router-key"
    start_test_agent
    write_config "\"root@router.test agent $SANDBOX/router-key.pub\""
    export STUB_SSH_CONFIG_IDENTITY="/somewhere/other-key"

    generate
    expect_status 1
    expect_output "ERROR: routers.conf limits root@router.test to the key"
    expect_output "  /somewhere/other-key"$'\n'
}

# An agent router without a public key may use any key, and a
# password router offers none, so neither is checked.
test_identity_file_from_the_ssh_config_is_allowed_where_no_key_is_named() {
    start_test_agent
    write_config '"root@router.test agent"' '"root@other.test password"'
    export STUB_SSH_CONFIG_IDENTITY="/somewhere/other-key"

    generate
    expect_status 0
}

test_router_key_named_in_the_ssh_config_too_is_accepted() {
    local HOME="$SANDBOX"
    local SPELLING

    ssh-keygen -q -t ed25519 -N '' -f "$SANDBOX/router-key"
    write_config "\"root@router.test key $SANDBOX/router-key\""

    # The tilde is meant literally: ssh prints the path unexpanded.
    # shellcheck disable=SC2088
    for SPELLING in "~/router-key" "%d/router-key" "$SANDBOX/router-key"; do
        export STUB_SSH_CONFIG_IDENTITY="$SPELLING"
        rm -rf "$SANDBOX/known-good"

        generate
        expect_status 0
    done
}

test_every_ssh_call_names_its_agent() {
    ssh-keygen -q -t ed25519 -N '' -f "$SANDBOX/router-key"
    start_test_agent
    write_config "\"root@key.test key $SANDBOX/router-key\"" \
        '"root@agent.test agent"' '"root@password.test password"'

    generate
    expect_status 0

    [[ "$(calls_to_without root@key.test "-o IdentityAgent=SSH_AUTH_SOCK ")" == 0 ]] ||
        PROBLEMS+=("a call to the key router leaves the agent to the ssh config")
    [[ "$(calls_to_without root@agent.test "-o IdentityAgent=SSH_AUTH_SOCK ")" == 0 ]] ||
        PROBLEMS+=("a call to the agent router leaves the agent to the ssh config")
    [[ "$(calls_to_without root@password.test "-o IdentityAgent=none ")" == 0 ]] ||
        PROBLEMS+=("a call to the password router could use an agent")
    [[ -z "$(agents_given_to root@password.test)" ]] ||
        PROBLEMS+=("a password router was given an agent socket")
}

test_agent_router_needs_a_running_agent() {
    local SSH_AUTH_SOCK=""

    write_config '"root@router.test agent"'

    generate
    expect_status 1
    expect_output "need a running ssh-agent"
}

test_agent_router_is_limited_to_public_keys_on_every_call() {
    start_test_agent
    write_config '"root@router.test agent"'

    generate
    verify

    expect_status 0
    [[ "$(calls_without "PreferredAuthentications=publickey")" == 0 ]] ||
        PROBLEMS+=("an ssh call could fall back to a password")
    [[ "$(wc -l < "$STUB_SSH_LOG")" == 20 ]] ||
        PROBLEMS+=("expected 20 ssh calls: $(wc -l < "$STUB_SSH_LOG")")
}

test_password_router_never_offers_a_key() {
    generate
    verify

    expect_status 0
    [[ "$(calls_without "PubkeyAuthentication=no")" == 0 ]] ||
        PROBLEMS+=("an ssh call could offer a key")
    [[ "$(calls_without "-o PasswordAuthentication=yes -o PreferredAuthentications=keyboard-interactive,password ")" == 0 ]] ||
        PROBLEMS+=("the user's ssh config could stop a password login")
}

test_ssh_calls_turn_off_what_a_user_config_could_turn_on() {
    local OPTION

    generate
    verify
    expect_status 0

    for OPTION in ForwardAgent=no ForwardX11=no ClearAllForwardings=yes \
        RequestTTY=no ControlPersist=no; do
        [[ "$(calls_without "-o $OPTION ")" == 0 ]] ||
            PROBLEMS+=("an ssh call lacks $OPTION")
    done

    # Every call that runs a command has the option: eight in the
    # generator and eight in the checker. The call that opens the
    # master connection must not have it.
    [[ "$(grep -c -- "-o ControlMaster=no root@router.test " "$STUB_SSH_LOG")" == 16 ]] ||
        PROBLEMS+=("expected 16 command calls with ControlMaster=no")
    [[ "$(grep -- " -fNM " "$STUB_SSH_LOG")" != *ControlMaster* ]] ||
        PROBLEMS+=("the master connection is told not to be one")
}

test_usage_is_shown_without_a_config() {
    rm "$SANDBOX/scripts/routers.conf"

    generate --help
    expect_status 1
    expect_output "Usage:"

    verify --help
    expect_status 1
    expect_output "Usage:"
}

test_missing_config_names_the_example_to_copy() {
    rm "$SANDBOX/scripts/routers.conf"

    verify
    expect_status 1
    expect_output "scripts/routers.conf not found."
    expect_output "Copy routers.conf.example to routers.conf"
}

# The example's keys do not exist under the sandbox, so the generator
# stops at the first step that follows a successful read of the list,
# and names every key file that an entry gives.
test_example_config_is_a_valid_router_list() {
    local HOME="$SANDBOX"

    cp "$REPO_DIR/routers.conf.example" "$SANDBOX/scripts/routers.conf"

    generate
    expect_status 1
    expect_output "ERROR: SSH key not found:"
    expect_output "  $SANDBOX/.ssh/openwrt"$'\n'
    expect_output "  $SANDBOX/.ssh/office router"$'\n'
    expect_output "  $SANDBOX/.ssh/openwrt-office.pub"
}

test_config_without_routers_is_rejected() {
    : > "$SANDBOX/scripts/routers.conf"

    verify
    expect_status 1
    expect_output "ERROR: No routers configured in routers.conf"
    expect_no_output "unbound variable"
}

test_invalid_config_entry_is_rejected() {
    write_config '"root@router.test secret"'

    verify
    expect_status 1
    expect_output "Unknown authentication method: secret"
}

# ------------------------------------------------------------
# Main
# ------------------------------------------------------------
FAILED=0
TESTS="$(declare -F | awk '$3 ~ /^test_/ {print $3}')"

for TEST in $TESTS; do
    new_sandbox
    PROBLEMS=()
    "$TEST"
    stop_test_agent

    if (( ${#PROBLEMS[@]} == 0 )); then
        echo "ok    $TEST"
    else
        echo "FAIL  $TEST"
        printf '        %s\n' "${PROBLEMS[@]}"
        printf '        | %s\n' "${OUTPUT//$'\n'/$'\n'        | }"
        FAILED=$((FAILED + 1))
    fi
done

echo
echo "$(wc -w <<< "$TESTS") tests, $FAILED failed"

(( FAILED == 0 ))
