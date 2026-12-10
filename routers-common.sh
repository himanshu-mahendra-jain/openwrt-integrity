# ------------------------------------------------------------
# Shared code for routers-generate-baseline.sh and
# routers-integrity-checker.sh. Both scripts run the same remote
# commands, so a baseline and a later check compare byte for byte.
# ------------------------------------------------------------

# This file is only sourced and has no shebang, so the directive
# names its shell. The variables it sets look unused to the linter,
# because the two scripts that source this file read them.
# shellcheck shell=bash disable=SC2034

CONFIG="$(dirname "${BASH_SOURCE[0]}")/routers.conf"

[[ -f "$CONFIG" ]] || {
    echo "ERROR: $CONFIG not found."
    echo "Copy routers.conf.example to routers.conf and list your routers in it."
    exit 1
}

# Without this, a routers.conf that never sets ROUTERS would stop
# the script with bash's "unbound variable" message.
ROUTERS=()

# shellcheck source=routers.conf.example
source "$CONFIG"

(( ${#ROUTERS[@]} > 0 )) || {
    echo "ERROR: No routers configured in routers.conf"
    exit 1
}

config_error() {
    echo "ERROR: routers.conf entry $1: \"$2\""
    echo "$3"
    echo "Expected \"<user@address> key <private key>\","
    echo "\"<user@address> agent [public key]\", or \"<user@address> password\"."
    exit 1
}

# The key path is everything after the second word of an entry,
# so it may contain spaces. An agent router may leave it out.
ROUTER_ADDRS=()
declare -A ROUTER_AUTH=()
declare -A ROUTER_KEY=()
declare -A ROUTER_NUM=()

for I in "${!ROUTERS[@]}"; do
    read -r ADDR AUTH KEY <<< "${ROUTERS[$I]}"

    case "${AUTH:-}" in
        key)
            [[ -n "$KEY" ]] ||
                config_error "$((I + 1))" "${ROUTERS[$I]}" "No private key given."
            ;;
        agent) ;;
        password)
            [[ -z "$KEY" ]] ||
                config_error "$((I + 1))" "${ROUTERS[$I]}" "Password entries take no key."
            ;;
        "")
            config_error "$((I + 1))" "${ROUTERS[$I]}" "No authentication method given."
            ;;
        *)
            config_error "$((I + 1))" "${ROUTERS[$I]}" "Unknown authentication method: $AUTH"
            ;;
    esac

    ROUTER_ADDRS+=("$ADDR")
    ROUTER_AUTH["$ADDR"]="$AUTH"
    ROUTER_KEY["$ADDR"]="$KEY"
    ROUTER_NUM["$ADDR"]="$I"
done

unset I ADDR AUTH KEY

# The keepalive options end a session that stops responding
# mid-command, which would otherwise hang forever.
#
# The remaining options are given on every call, so that settings
# in the user's ~/.ssh/config cannot turn these features on. A
# router that is being checked for tampering must not receive the
# user's agent, X11 display or forwarded ports. A terminal on the
# router would add carriage returns to every line of output. A
# master connection that persists would outlive the run.
SSH_OPTS=(
    -o ConnectTimeout=10
    -o ServerAliveInterval=5
    -o ServerAliveCountMax=3
    -o ForwardAgent=no
    -o ForwardX11=no
    -o ClearAllForwardings=yes
    -o RequestTTY=no
    -o ControlPersist=no
)

# Prints the baseline directory name for a router, e.g.
# root@192.168.1.1. The name comes from the address, so adding,
# removing or reordering routers never moves one onto another
# router's baseline.
router_name() {
    echo "${1//[^A-Za-z0-9@._-]/_}"
}

DUPLICATE_NAMES="$(
    for ROUTER in "${ROUTER_ADDRS[@]}"; do
        router_name "$ROUTER"
    done | sort | uniq -d
)"

[[ -z "$DUPLICATE_NAMES" ]] || {
    echo "ERROR: Several routers in routers.conf map to the same"
    echo "baseline directory: $DUPLICATE_NAMES"
    exit 1
}

# ------------------------------------------------------------
# SSH agent and master connections
# ------------------------------------------------------------
SSH_SOCKETS=""

# USER_AGENT is the agent of the user's session, which agent
# routers use. OWN_AGENT is the socket of the agent that this
# script starts for key routers, and OWN_AGENT_PID its process.
# The socket path is set before the agent starts, because the
# options of a key router are needed earlier, to check them.
# The script keeps both in its own variables and never reads
# SSH_AUTH_SOCK or SSH_AGENT_PID again: if its agent did not
# start, those two would still name the user's agent, and the
# script would load keys into that agent and stop it.
USER_AGENT="${SSH_AUTH_SOCK:-}"
OWN_AGENT=""
OWN_AGENT_PID=""

# Each key is loaded once, so its passphrase is asked for once
# per run even when several routers use it.
start_ssh() {
    local ROUTER KEY STARTED
    local KEYS=() MISSING=()
    local USES_AGENT=0
    declare -A REPORTED=() LOADED=()

    # A file is reported as missing once and loaded once, however
    # many routers name it. The two are tracked apart, because an
    # agent router only names a key file: it must not keep a key
    # router that names the same file from loading it.
    for ROUTER in "${ROUTER_ADDRS[@]}"; do
        KEY="${ROUTER_KEY[$ROUTER]}"

        [[ "${ROUTER_AUTH[$ROUTER]}" == agent ]] && USES_AGENT=1

        [[ -n "$KEY" ]] || continue

        if [[ ! -f "$KEY" ]]; then
            [[ -n "${REPORTED[$KEY]:-}" ]] || MISSING+=("$KEY")
            REPORTED["$KEY"]=1
        elif [[ "${ROUTER_AUTH[$ROUTER]}" == key && -z "${LOADED[$KEY]:-}" ]]; then
            KEYS+=("$KEY")
            LOADED["$KEY"]=1
        fi
    done

    (( ${#MISSING[@]} == 0 )) || {
        echo "ERROR: SSH key not found:"
        printf '  %s\n' "${MISSING[@]}"
        exit 1
    }

    if (( USES_AGENT )) && [[ ! -S "$USER_AGENT" ]]; then
        echo "ERROR: Routers set to \"agent\" need a running ssh-agent,"
        echo "but SSH_AUTH_SOCK does not point to one."
        exit 1
    fi

    # The sockets are created in the system temp directory, because
    # a socket path may be at most about 100 characters long.
    SSH_SOCKETS="$(mktemp -d)"
    OWN_AGENT="$SSH_SOCKETS/agent"

    # This check comes before any passphrase is asked for.
    for ROUTER in "${ROUTER_ADDRS[@]}"; do
        [[ "${ROUTER_AUTH[$ROUTER]}" == password ]] ||
            [[ -z "${ROUTER_KEY[$ROUTER]}" ]] ||
            check_router_identities "$ROUTER"
    done

    (( ${#KEYS[@]} > 0 )) || return 0

    # The agent is told where to create its socket, so the path
    # does not have to be taken from its output. A status of 0 is
    # not enough: the socket must exist and the output must give
    # the process to stop afterwards.
    if STARTED="$(ssh-agent -s -a "$OWN_AGENT")" &&
        [[ -S "$OWN_AGENT" && "$STARTED" =~ SSH_AGENT_PID=([0-9]+) ]]; then

        OWN_AGENT_PID="${BASH_REMATCH[1]}"
    else
        echo "ERROR: Could not start an ssh-agent for the router keys."
        exit 1
    fi

    for KEY in "${KEYS[@]}"; do
        SSH_AUTH_SOCK="$OWN_AGENT" ssh-add "$KEY"
    done
}

# Closes the master connections and stops the agent. Only an
# agent started by this script is stopped, never one inherited
# from the user's environment.
stop_ssh() {
    local ROUTER

    if [[ -n "$SSH_SOCKETS" ]]; then
        for ROUTER in "${ROUTER_ADDRS[@]}"; do
            set_router_opts "$ROUTER"
            SSH_AUTH_SOCK="$ROUTER_AGENT" \
                ssh "${SSH_OPTS[@]}" "${ROUTER_OPTS[@]}" -O exit "$ROUTER" \
                > /dev/null 2>&1 || true
        done

    fi

    if [[ -n "$OWN_AGENT_PID" ]]; then
        SSH_AGENT_PID="$OWN_AGENT_PID" ssh-agent -k > /dev/null 2>&1 || true
        OWN_AGENT_PID=""
    fi

    if [[ -n "$SSH_SOCKETS" ]]; then
        rm -rf -- "$SSH_SOCKETS"
        SSH_SOCKETS=""
    fi
}

# Sets ROUTER_OPTS to the router's own options and ROUTER_AGENT
# to its agent socket. ControlPath lets every command reuse one
# master connection per router, so a password is asked for only
# once. Each router has its own socket, even when ~/.ssh/config
# aliases point several entries at one host. The authentication
# options are passed on every call, so if the master connection
# is lost a new connection still authenticates the right way.
#
# Key and agent routers are limited to public key authentication,
# so ssh never falls back to asking for a password. Batch mode is
# not used for this, because it also stops ssh from asking whether
# to trust the host key of a router it has not connected to before.
# Password routers are limited to the two methods that ask for a
# password, so a ~/.ssh/config that prefers public keys or turns
# password authentication off does not stop the login.
#
# Every ssh call sets SSH_AUTH_SOCK to ROUTER_AGENT, and the value
# IdentityAgent=SSH_AUTH_SOCK makes ssh use that variable. Without
# the option, an IdentityAgent setting in ~/.ssh/config would
# replace the agent chosen here. A password router is given no
# agent.
set_router_opts() {
    local KEY="${ROUTER_KEY[$1]}"

    ROUTER_OPTS=(-o ControlPath="$SSH_SOCKETS/${ROUTER_NUM[$1]}")
    ROUTER_AGENT=""

    case "${ROUTER_AUTH[$1]}" in
        key)
            ROUTER_OPTS+=(-i "$KEY" -o IdentitiesOnly=yes)
            ROUTER_OPTS+=(-o PreferredAuthentications=publickey)
            ROUTER_AGENT="$OWN_AGENT"
            ;;
        agent)
            # A public key limits ssh to that one agent key.
            if [[ -n "$KEY" ]]; then
                ROUTER_OPTS+=(-i "$KEY" -o IdentitiesOnly=yes)
            fi
            ROUTER_OPTS+=(-o PreferredAuthentications=publickey)
            ROUTER_AGENT="$USER_AGENT"
            ;;
        password)
            ROUTER_OPTS+=(-o PubkeyAuthentication=no)
            ROUTER_OPTS+=(-o PasswordAuthentication=yes)
            ROUTER_OPTS+=(-o "PreferredAuthentications=keyboard-interactive,password")
            ;;
    esac

    if [[ -n "$ROUTER_AGENT" ]]; then
        ROUTER_OPTS+=(-o IdentityAgent=SSH_AUTH_SOCK)
    else
        ROUTER_OPTS+=(-o IdentityAgent=none)
    fi
}

# Stops the script unless ssh would offer the router only the key
# that its routers.conf entry names. IdentitiesOnly=yes limits ssh
# to the identity files it was given, but every IdentityFile that
# ~/.ssh/config sets for the host counts as given too, and the
# command line cannot remove one. "ssh -G" prints the options that
# ssh would use, without connecting.
check_router_identities() {
    local ROUTER="$1"
    local KEY="${ROUTER_KEY[$1]}"
    local RESOLVED LINE FILE
    local OTHERS=()

    set_router_opts "$ROUTER"

    RESOLVED="$(
        SSH_AUTH_SOCK="$ROUTER_AGENT" \
            ssh -G "${SSH_OPTS[@]}" "${ROUTER_OPTS[@]}" "$ROUTER"
    )" || {
        echo "ERROR: ssh could not work out its options for $ROUTER."
        exit 1
    }

    while IFS= read -r LINE; do
        [[ "$LINE" == "identityfile "* ]] || continue
        FILE="${LINE#identityfile }"

        # ssh prints a path from its configuration as it is written
        # there, so the two usual spellings of the home directory
        # are expanded before the path is compared.
        case "$FILE" in
            \~/*) FILE="$HOME/${FILE#\~/}" ;;
            %d/*) FILE="$HOME/${FILE#%d/}" ;;
        esac

        [[ "$FILE" == "$KEY" ]] || OTHERS+=("$FILE")
    done <<< "$RESOLVED"

    (( ${#OTHERS[@]} > 0 )) || return 0

    echo "ERROR: routers.conf limits $ROUTER to the key"
    echo "  $KEY"
    echo "but the ssh configuration also sets these identity files for it:"
    printf '  %s\n' "${OTHERS[@]}"
    echo "Remove that IdentityFile setting for this host, for example by"
    echo "leaving the host out of the Host pattern the setting is under."
    exit 1
}

# Runs a command on a router: router_ssh <router> <command>
#
# ControlMaster=no is OpenSSH's default: the call uses the master
# connection if it is open and connects on its own otherwise. With
# "ControlMaster auto" from ~/.ssh/config, the call would become a
# master connection itself when the first one is lost.
router_ssh() {
    local ROUTER="$1"
    shift

    set_router_opts "$ROUTER"
    SSH_AUTH_SOCK="$ROUTER_AGENT" \
        ssh "${SSH_OPTS[@]}" "${ROUTER_OPTS[@]}" -o ControlMaster=no \
        "$ROUTER" "$@"
}

# Prints stdin with every byte other than printable ASCII, tab and
# newline replaced by "?". Text that comes from a router goes
# through this function before it is printed, because a terminal
# acts on escape sequences, and a tampered router could send some
# that erase or rewrite lines of the report. Carriage returns are
# removed and not shown as "?", because ssh ends each of its own
# messages with one. Data that is saved or compared never goes
# through this function.
print_router_text() {
    LC_ALL=C tr -d '\15' | LC_ALL=C tr -c '\11\12\40-\176' '?'
}

# Opens the master connection that later commands to the router
# reuse. ssh asks for a password, or whether to trust a host key
# it has not seen before, on the terminal even when its output is
# redirected. Without a terminal it cannot ask, and the connection
# fails.
open_ssh_master() {
    set_router_opts "$1"

    SSH_AUTH_SOCK="$ROUTER_AGENT" \
        ssh "${SSH_OPTS[@]}" "${ROUTER_OPTS[@]}" -fNM "$1"
}

# ------------------------------------------------------------
# Remote commands
#
# A command that fails partway through prints an "ERROR  <what>"
# line instead of silently leaving data out. The baseline script
# refuses to save such output and the checker reports it.
# ------------------------------------------------------------

# list_paths prints the sorted paths of everything below a
# directory that is not a directory itself, without the paths
# that match a pattern: list_paths <directory> <pattern>
#
# A pipeline has the status of its last command only, so a tool
# that fails earlier in it would go unseen, and its missing output
# would read as an empty directory. Each stage therefore prints an
# ERROR line of its own when its tool fails, and the later stages
# pass that line on like a path. grep exits with 1 when it prints
# no line, which it does for an empty directory, so only a higher
# status is a failure.
REMOTE_LIST_PATHS='
list_paths() {
    { find "$1" ! -type d -print || echo "ERROR  find $1"; } |
    { grep -Evx "$2"; [ "$?" -le 1 ] || echo "ERROR  grep $1"; } |
    { sort || echo "ERROR  sort $1"; }
}
'

# hash_paths reads paths on stdin and prints one line per path:
# the SHA-256 for regular files, the target for symlinks (e.g.
# /etc/rc.d), and a marker for other entries (e.g. overlay
# whiteouts). Paths that do not exist are skipped, so a file
# appearing or disappearing later shows up as a difference. An
# ERROR line from the command that lists the paths is printed
# unchanged, because as a path it would not exist and be skipped.
# A symlink that cannot be read is an ERROR line as well, because
# an empty target would read as a changed link.
REMOTE_HASH_PATHS='
hash_paths() {
    while IFS= read -r f; do
        [ -n "$f" ] || continue

        case "$f" in
            "ERROR  "*)
                printf "%s\n" "$f"
                continue
                ;;
        esac

        if [ -L "$f" ]; then
            if target="$(readlink "$f")"; then
                printf "link:%s  %s\n" "$target" "$f"
            else
                printf "ERROR  %s\n" "$f"
            fi
        elif [ -f "$f" ]; then
            sha256sum -- "$f" || printf "ERROR  %s\n" "$f"
        elif [ -e "$f" ]; then
            printf "special  %s\n" "$f"
        fi
    done
}
'

# The commands below read one path per line, so a name that
# contains a newline reaches them as two paths that do not exist
# and is skipped. report_newline_names therefore prints an ERROR
# line listing every such name in a directory tree, with each
# newline shown as "?". A find that fails is an ERROR line too,
# because it may have missed such a name. The "x" printed after
# find keeps the newlines at the end of its output, which a
# command substitution removes, so a name that ends in a newline
# is shown in full.
REMOTE_NEWLINE_NAMES='
report_newline_names() {
    names="$(
        find "$1" -name "*
*" -print
        status="$?"
        printf x
        exit "$status"
    )" || printf "ERROR  find %s\n" "$1"

    names="${names%x}"

    [ -z "$names" ] ||
        printf "ERROR  name contains a newline: %s\n" \
            "$(printf "%s" "$names" | tr "\n" "?")"
}
'

# In the commands that print file contents, the ERROR line for a
# file that cannot be read starts with a newline. A file may end
# without one, and the ERROR line must start a line of its own to
# be recognised.
REMOTE_SYSTEM='
echo "### /etc/openwrt_release"
if [ -e /etc/openwrt_release ]; then
    cat /etc/openwrt_release || printf "\nERROR  /etc/openwrt_release\n"
fi
echo
echo "### uname"
uname -a || echo "ERROR  uname"
'

# These paths change during normal operation, so the checks leave
# them out: the entropy seed is rewritten on every boot, and
# /etc/luci-uploads receives the files uploaded through LuCI.
REMOTE_EXCLUDE='(etc/urandom\.seed|etc/luci-uploads/.*)'

# All of /etc is listed on every run, so files added after the
# baseline was generated are detected.
REMOTE_FILES="$REMOTE_LIST_PATHS$REMOTE_HASH_PATHS$REMOTE_NEWLINE_NAMES"'
list_paths /etc "/'"$REMOTE_EXCLUDE"'" |
hash_paths
report_newline_names /etc
'

# On squashfs installs, every file changed since flashing is
# stored in /overlay/upper, including modified binaries outside
# /etc. The shell history is left out because every interactive
# login changes it.
REMOTE_OVERLAY="$REMOTE_LIST_PATHS$REMOTE_HASH_PATHS$REMOTE_NEWLINE_NAMES"'
if [ -d /overlay/upper ]; then
    list_paths /overlay/upper "/overlay/upper/(root/\.ash_history|'"$REMOTE_EXCLUDE"')" |
    hash_paths
    report_newline_names /overlay/upper
else
    echo "### /overlay/upper not present"
fi
'

# The hashes cover content only, so a file made setuid or
# world-writable keeps its hash. This command prints the mode,
# owner and group of the paths that the two hash commands list.
# Directories are not listed: a directory that appears only
# because an excluded file was created in it, such as
# /overlay/upper/root on the first login, would be reported as a
# modification. The values come from ls, because OpenWrt builds
# busybox without stat. As in hash_paths, an ERROR line from the
# command that lists the paths is printed unchanged.
REMOTE_PERMISSIONS="$REMOTE_LIST_PATHS$REMOTE_NEWLINE_NAMES"'
list_permissions() {
    while IFS= read -r f; do
        [ -n "$f" ] || continue

        case "$f" in
            "ERROR  "*)
                printf "%s\n" "$f"
                continue
                ;;
        esac

        if [ -L "$f" ] || [ -e "$f" ]; then
            if line="$(ls -lnd -- "$f")"; then
                set -f
                set -- $line
                set +f
                printf "%s %s:%s  %s\n" "$1" "$3" "$4" "$f"
            else
                printf "ERROR  %s\n" "$f"
            fi
        fi
    done
}

list_paths /etc "/'"$REMOTE_EXCLUDE"'" |
list_permissions
report_newline_names /etc

if [ -d /overlay/upper ]; then
    list_paths /overlay/upper "/overlay/upper/(root/\.ash_history|'"$REMOTE_EXCLUDE"')" |
    list_permissions
    report_newline_names /overlay/upper
fi
'

REMOTE_PACKAGES='{ apk list --installed || echo "ERROR  apk list"; } | sort'

REMOTE_UID0="awk -F: '\$3 == 0 {print \$1}' /etc/passwd"

REMOTE_KEYS='
for f in \
    /root/.ssh/authorized_keys \
    /etc/dropbear/authorized_keys
do
    if [ -f "$f" ]; then
        echo "### $f"
        cat "$f" || printf "\nERROR  %s\n" "$f"
    fi
done
'

REMOTE_CRON='
for f in /etc/crontabs/*; do
    [ -f "$f" ] || continue

    echo "### $f"
    cat "$f" || printf "\nERROR  %s\n" "$f"
done
'
