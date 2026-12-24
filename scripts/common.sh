#!/bin/bash
#
# Shared helpers for the fpp-tailscale scripts. Source this file; don't run it.
#

# FPP's own paths (MEDIADIR, LOGDIR, CFGDIR), so a relocated media directory
# works. The defaults are only for when FPP's common can't be sourced.
: "${FPPDIR:=/opt/fpp}"
# shellcheck source=/dev/null
. "${FPPDIR}/scripts/common" 2>/dev/null || true
: "${MEDIADIR:=/home/fpp/media}"
: "${LOGDIR:=${MEDIADIR}/logs}"
: "${CFGDIR:=${MEDIADIR}/config}"

# FPP 8+ runs boot hooks via system(), which may not have sbin on PATH.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="$CFGDIR/plugin.fpp-tailscale"
DATA_DIR="$MEDIADIR/plugindata/fpp-tailscale"
# Present if Tailscale was installed before the plugin was; uninstall then
# leaves Tailscale alone.
PREINSTALLED_MARKER="$DATA_DIR/preinstalled"
# Packages apt installed along with tailscale, one per line.
APT_ADDED="$DATA_DIR/apt-added"
TS_STATE="/var/lib/tailscale/tailscaled.state"
# A copy of tailscaled's state (its sign-in), with this player's machine-id in
# $KEPT_STATE.machine-id, kept across FPP OS upgrades and Reinstalls.
KEPT_STATE="$DATA_DIR/tailscaled.state"
LOG_DIR="$LOGDIR"
# FPP's naming for plugin logs: plugin-<repoName>.log
LOG_FILE="$LOG_DIR/plugin-fpp-tailscale.log"
UP_PIDFILE="/run/fpp-tailscale-up.pid"
# The regular subnet-route check (ts-ctl.sh _watch-routes)
WATCH_PIDFILE="/run/fpp-tailscale-routes.pid"
# Held while installing Tailscale, so only one install runs at a time.
INSTALL_LOCK="/run/fpp-tailscale-install.lock"
# There while uninstalling (and until the next install or boot): background
# work stops instead of installing or starting Tailscale again.
STOP_FILE="/run/fpp-tailscale-stop"
# Why Tailscale couldn't start, for the plugin page. Gone once it runs.
START_ERROR="/run/fpp-tailscale-start-error"
# The boot hook's install runs in this transient systemd unit.
INSTALL_UNIT="fpp-tailscale-install"
# Wait for another package install to finish, as FPP does.
APT_WAIT=(-o DPkg::Lock::Timeout=300)

# Tailscale's apt source. The list keeps the name Tailscale's own updater
# (`tailscale update`, automatic updates) reads and edits.
APT_LIST="/etc/apt/sources.list.d/tailscale.list"
APT_KEYRING="/etc/apt/keyrings/tailscale-archive-keyring.gpg"
APT_PIN="/etc/apt/preferences.d/tailscale"
# Written by tailscale.com/install.sh, which older plugin versions ran.
LEGACY_APT_KEYRING="/usr/share/keyrings/tailscale-archive-keyring.gpg"

# Sign-in links work like a one-time password until they're used, so they're
# kept out of the log. The plugin page shows the current one.
REDACT_SED='s#https://login\.tailscale\.com/a/[A-Za-z0-9]*#[sign-in link, shown on the plugin page]#g'
TS_DEFAULTS="/etc/default/tailscaled"
# Turns off tailscaled's diagnostic log upload to log.tailscale.com, as declared
# in pluginInfo.json's privacy block.
NO_LOGS_FLAG="--no-logs-no-support"
TS_STATE_DIR="/var/lib/tailscale"
TS_SOCKET="/var/run/tailscale/tailscaled.sock"

# Hooks run as root, so this is empty there. (Set after FPP's common, which
# defines its own SUDO.)
if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi

# Set LOG_ECHO=1 to also print log lines to stdout (shown in FPP's plugin
# install/uninstall output).
log() {
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') - $*"
    echo "$line" >> "$LOG_FILE" 2>/dev/null
    [ -n "$LOG_ECHO" ] && echo "$line"
    return 0
}

# split_flags LINE - print each argument of a command line that Tailscale
# printed, one per line, undoing its shell quoting (xargs reads the same
# quotes). Fails unless every argument is a --flag or --flag=value.
split_flags() {
    local out a
    out=$(printf '%s\n' "$1" | xargs -n 1 printf '%s\n' 2>/dev/null) || return 1
    [ -n "$out" ] || return 1
    while IFS= read -r a; do
        [[ "$a" == --[a-z]* ]] || return 1
    done <<< "$out"
    printf '%s\n' "$out"
}

# Filter: remove sign-in links from output headed for the log.
redact() {
    sed -u "$REDACT_SED"
}

# Remove sign-in links that older versions wrote to the log, including FPP's
# rotated copies. Rewritten in place, so anything appending keeps working.
redact_old_logs() {
    local f tmp
    for f in "$LOG_FILE" "$LOG_FILE".[0-9]*; do
        [ -f "$f" ] || continue
        tmp="$f.redact"
        case "$f" in
            *.gz)
                zcat "$f" 2>/dev/null | grep -q 'login\.tailscale\.com/a/' || continue
                zcat "$f" | sed "$REDACT_SED" | gzip > "$tmp" && cat "$tmp" > "$f"
                ;;
            *)
                grep -q 'login\.tailscale\.com/a/' "$f" || continue
                sed "$REDACT_SED" "$f" > "$tmp" && cat "$tmp" > "$f"
                ;;
        esac
        rm -f "$tmp"
    done
}

# cfg KEY [DEFAULT] - read a value from the plugin's INI config.
cfg() {
    local v=""
    if [ -f "$CONFIG_FILE" ]; then
        v=$(awk -v k="$1" '
            found || /^[ \t]*[;#]/ { next }
            {
                i = index($0, "="); if (i == 0) next
                key = substr($0, 1, i - 1); gsub(/^[ \t]+|[ \t]+$/, "", key)
                if (key != k) next
                val = substr($0, i + 1); gsub(/^[ \t"]+|[ \t"\r]+$/, "", val)
                print val; found = 1
            }' "$CONFIG_FILE")
    fi
    echo "${v:-$2}"
}

# cfg_true KEY - succeed if the config value is truthy.
cfg_true() {
    case "$(cfg "$1" false)" in
        true|TRUE|True|1|on|ON|yes) return 0 ;;
        *) return 1 ;;
    esac
}

# Hostname to register with Tailscale: config value, else the system hostname.
ts_hostname() {
    local h
    h=$(cfg hostname "")
    [ -z "$h" ] && h=$(tr -d '[:space:]' < /etc/hostname 2>/dev/null)
    [ -z "$h" ] && h=$(hostname 2>/dev/null)
    # Docker gives the container ID as the hostname; that's useless in a tailnet.
    if [ -z "$h" ] || echo "$h" | grep -qE '^[0-9a-f]{12,}$'; then
        h="fpp-player"
    fi
    echo "$h"
}

ts_installed() {
    command -v tailscale >/dev/null 2>&1 && command -v tailscaled >/dev/null 2>&1
}

# The plugin installed this Tailscale: only then is the plugin's own apt pin
# there (setup_apt_source writes it; a Tailscale that was here before the
# plugin keeps its own apt setup).
ts_installed_by_plugin() {
    grep -q 'fpp-tailscale plugin' "$APT_PIN" 2>/dev/null
}

# run_apt CMD... - run an apt command with its output in the log. During
# install (LOG_ECHO set) it also goes to FPP's install window, which shows
# whole lines as they arrive, with a line every 15 seconds so a long, quiet
# download doesn't look stuck.
run_apt() {
    if [ -z "$LOG_ECHO" ]; then
        "$@" >> "$LOG_FILE" 2>&1
        return
    fi
    local hb rc
    (
        s=0
        # sleep's own output goes nowhere, so a sleep left running after the
        # kill below can't hold the install window's pipe open.
        while sleep 15 > /dev/null 2>&1; do
            s=$((s + 15))
            echo "    ...still working (${s}s)"
        done
    ) 8>&- &
    hb=$!
    "$@" 2>&1 | tee -a "$LOG_FILE"
    rc=${PIPESTATUS[0]}
    kill "$hb" 2>/dev/null
    wait "$hb" 2>/dev/null
    return "$rc"
}

# DPkg::Lock::Timeout doesn't cover `apt-get update`, which fails at once if
# another one is running. Wait for that here, up to 5 minutes.
wait_apt_lists() {
    for _ in $(seq 1 60); do
        lslocks -n -o PATH 2>/dev/null | grep -qx '/var/lib/apt/lists/lock' || return 0
        sleep 5
    done
}

# Add Tailscale's apt source, as FPP's plugin guidelines (§14.14) require: the
# signing key ships with the plugin (apt/, fingerprint
# 2596 A99E AAB3 3821 893C  0A79 458C A832 957F 5868, the same for every
# Debian and Raspbian release), and a pin lets the source supply only the
# tailscale package. Safe to run again; it also replaces the source that
# tailscale.com/install.sh set up for older plugin versions.
setup_apt_source() {
    local id codename
    id=$(. /etc/os-release && echo "$ID")
    codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
    case "$id" in
        debian|raspbian|ubuntu) ;;
        *) log "ERROR: Tailscale has no apt packages for this OS ($id)"; return 1 ;;
    esac
    if [ -z "$codename" ]; then
        log "ERROR: can't tell which $id release this is"
        return 1
    fi
    $SUDO mkdir -p "$(dirname "$APT_KEYRING")"
    $SUDO install -m 644 "$PLUGIN_DIR/apt/tailscale-archive-keyring.gpg" "$APT_KEYRING" || return 1
    printf '# Added by the fpp-tailscale plugin.\ndeb [signed-by=%s] https://pkgs.tailscale.com/stable/%s %s main\n' \
        "$APT_KEYRING" "$id" "$codename" | $SUDO tee "$APT_LIST" >/dev/null || return 1
    $SUDO tee "$APT_PIN" >/dev/null <<'EOF' || return 1
# Added by the fpp-tailscale plugin: pkgs.tailscale.com may supply the
# tailscale package and nothing else.
Package: *
Pin: origin pkgs.tailscale.com
Pin-Priority: -1

Package: tailscale
Pin: origin pkgs.tailscale.com
Pin-Priority: 500
EOF
    # tailscale.com/install.sh also installed this package for its own copy of
    # the key. Ours replaces it.
    if dpkg -s tailscale-archive-keyring >/dev/null 2>&1; then
        $SUDO apt-get "${APT_WAIT[@]}" purge -y tailscale-archive-keyring >> "$LOG_FILE" 2>&1
    fi
    $SUDO rm -f "$LEGACY_APT_KEYRING"
}

# Switch an install made by an older plugin version (via tailscale.com/
# install.sh) to the plugin's own apt source. Leaves a Tailscale that was
# installed before the plugin alone.
migrate_apt_source() {
    [ -f "$PREINSTALLED_MARKER" ] && return 0
    ts_installed || return 0
    grep -q "$APT_KEYRING" "$APT_LIST" 2>/dev/null && [ -f "$APT_PIN" ] && return 0
    log "Switching Tailscale to the plugin's apt source"
    setup_apt_source
}

# Install Tailscale if it's missing (first install, or an FPP OS upgrade wiped
# it). It isn't declared in pluginInfo.json's dependencies because it isn't in
# Debian: it comes from Tailscale's own apt source, which the plugin adds
# (guidelines §6.2). Its Debian dependency, iptables, is declared for FPP 10,
# which installs it first; older FPP has apt pull it in here. The package's
# own install script starts tailscaled; a runtime mask stops that, since only
# Connect (or auto-connect) may start it (§4.4). The mask goes away on unmask
# or reboot. Returns 2 if trying again can't help (no packages for this OS, or
# the plugin is being uninstalled).
ensure_installed() {
    ts_installed && return 0
    (
        flock -w 900 8 || { log "ERROR: another install of Tailscale is still running"; exit 1; }
        # The one that was running may have installed it.
        ts_installed && exit 0
        stopping && exit 2
        install_tailscale
    ) 8> "$INSTALL_LOCK"
}

# stopping - true while the plugin is being uninstalled.
stopping() {
    [ -e "$STOP_FILE" ]
}

# nap SECONDS - sleep, but fail as soon as the plugin is being uninstalled.
nap() {
    local left=$1
    while [ "$left" -gt 0 ]; do
        stopping && return 1
        sleep $((left < 5 ? left : 5))
        left=$((left - 5))
    done
    ! stopping
}

# The install itself: call ensure_installed, which takes the lock.
install_tailscale() {
    log "Tailscale not found, installing it from pkgs.tailscale.com..."
    if [ -f "$PREINSTALLED_MARKER" ]; then
        # The Tailscale that was here before the plugin is gone (an FPP OS
        # upgrade replaces the system): from now on it's the plugin's.
        log "The Tailscale installed before this plugin is gone, so the plugin now manages and uninstalls it."
        rm -f "$PREINSTALLED_MARKER"
    fi
    setup_apt_source || return 2
    local masked="" rc before
    # So a failed download ends soon, whatever the image's own apt settings:
    # the boot hook tries again (ensure_installed_retry).
    local -a net=("${APT_WAIT[@]}" -o Acquire::Retries=2 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)
    before=$(installed_packages)
    if [ -d /run/systemd/system ] && $SUDO systemctl mask --runtime tailscaled >/dev/null 2>&1; then
        masked=1
    fi
    # Refresh only Tailscale's source first: usually enough, and much faster
    # than refreshing everything (Raspbian's lists alone are ~16 MB). If the
    # install still fails, the image's Debian lists are probably too old for
    # the Debian packages Tailscale needs (iptables and its libraries), so
    # refresh all and retry.
    log "Updating Tailscale's package list..."
    wait_apt_lists
    run_apt $SUDO apt-get update "${net[@]}" -o Dir::Etc::SourceList=sources.list.d/tailscale.list \
        -o Dir::Etc::SourceParts=- -o APT::Get::List-Cleanup=0
    log "Downloading and installing Tailscale..."
    run_apt $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "${net[@]}" tailscale
    rc=$?
    if [ "$rc" -ne 0 ]; then
        log "Refreshing all package lists and trying again (this can take a few minutes)..."
        wait_apt_lists
        run_apt $SUDO apt-get update "${net[@]}" \
            && run_apt $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "${net[@]}" tailscale
        rc=$?
    fi
    [ -n "$masked" ] && $SUDO systemctl unmask --runtime tailscaled >/dev/null 2>&1
    if [ "$rc" -ne 0 ] || ! ts_installed; then
        log "ERROR: failed to install Tailscale"
        return 1
    fi
    # What apt brought in with it (iptables, unless FPP 10 already installed
    # it as a declared dependency), so uninstalling can remove that too.
    mkdir -p "$DATA_DIR"
    comm -13 <(echo "$before") <(installed_packages) | grep -vx tailscale >> "$APT_ADDED"
    id fpp >/dev/null 2>&1 && chown fpp:fpp "$DATA_DIR" "$APT_ADDED"
    disable_log_upload >/dev/null
    log "Tailscale installed: $(tailscale version 2>/dev/null | head -n1)"
}

# clock_behind - true if the clock is certainly wrong: earlier than files that
# already exist. A Pi has no battery-backed clock, so it can start with an old
# date until NTP sets it. The log isn't one of these files, because the boot
# hook has just written to it.
clock_behind() {
    local f t now
    now=$(date +%s)
    for f in "$CONFIG_FILE" "$KEPT_STATE" "$PLUGIN_DIR/scripts/common.sh" /etc/os-release; do
        t=$(stat -L -c %Y "$f" 2>/dev/null) || continue
        [ "$t" -gt "$now" ] && return 0
    done
    return 1
}

# ensure_installed_retry - ensure_installed for the boot hook: after an FPP OS
# upgrade, this may be the only way back in, so one failed download mustn't be
# the end of it. First waits up to 2 minutes for a clock that's behind (apt and
# TLS refuse a wrong date), then tries for about 20 minutes.
ensure_installed_retry() {
    local delay
    ts_installed && return 0
    if clock_behind; then
        log "Waiting for the clock to be set ($(date '+%Y-%m-%d') is in the past)..."
        for _ in $(seq 1 24); do
            clock_behind || break
            nap 5 || return 1
        done
    fi
    for delay in 15 30 60 120 300 600 0; do
        ensure_installed
        case $? in
            0) return 0 ;;
            2) return 1 ;;
        esac
        [ "$delay" -gt 0 ] || break
        log "Trying again in $delay seconds..."
        nap "$delay" || return 1
    done
    log "ERROR: giving up on installing Tailscale until FPP next starts, or the plugin is reinstalled"
    return 1
}

# ensure_installed_at_boot - the same, outside fppd's own systemd service.
# systemd kills everything in that service when fppd restarts, and killing
# apt or dpkg partway leaves dpkg broken for FPP and every other plugin. If
# fppd restarts meanwhile, the next boot hook waits for the same unit here.
ensure_installed_at_boot() {
    ts_installed && return 0
    if [ ! -d /run/systemd/system ]; then
        ensure_installed_retry
        return
    fi
    if ! systemctl is-active --quiet "$INSTALL_UNIT"; then
        # Its output is in the plugin's log already, so none goes to the journal.
        systemd-run --quiet --wait --collect --unit="$INSTALL_UNIT" \
            --description="Install Tailscale (fpp-tailscale plugin)" \
            --setenv=FPPDIR="$FPPDIR" \
            --property=StandardOutput=null --property=StandardError=null \
            /bin/bash "$PLUGIN_DIR/scripts/ts-ctl.sh" _install
    fi
    # Started by an earlier boot hook, before fppd restarted.
    while systemctl is-active --quiet "$INSTALL_UNIT"; do
        nap 5 || return 1
    done
    ts_installed
}

# stop_background_work - for uninstalling. Lets a package install that's
# running finish, since killing it would break dpkg, but nothing after it.
stop_background_work() {
    touch "$STOP_FILE"
    (
        flock -n 8 && exit 0
        log "Waiting for an install of Tailscale to finish..."
        flock -w 900 8 || log "WARNING: it's still running"
    ) 8> "$INSTALL_LOCK"
    kill_pending_up
    stop_route_watch
}

# Names of the installed packages, sorted.
installed_packages() {
    dpkg-query -W -f='${Status} ${Package}\n' 2>/dev/null | awk '$3 == "installed" { print $4 }' | sort
}

# Succeeds once tailscaled answers on its socket.
ts_ready() {
    timeout 5 tailscale status --json 2>/dev/null | grep -q '"BackendState"'
}

# tailscaled's BackendState: Running, Stopped, NeedsLogin, NeedsMachineAuth, ...
ts_backend_state() {
    timeout 5 tailscale status --json 2>/dev/null \
        | sed -n 's/^[[:space:]]*"BackendState": "\([A-Za-z]*\)".*/\1/p' | head -n 1
}

# Succeeds if this device is signed in to a tailnet, connected or not.
ts_logged_in() {
    case "$(ts_backend_state)" in
        Running|Starting|Stopped|NeedsMachineAuth) return 0 ;;
        *) return 1 ;;
    esac
}

# ts_pref NAME - print one of Tailscale's own top-level settings (a bool as
# true/false); fails if tailscaled isn't running.
ts_pref() {
    # shellcheck disable=SC2016 # PHP code, not shell
    timeout 10 tailscale debug prefs 2>/dev/null | php -r '
        $p = json_decode(stream_get_contents(STDIN), true);
        if (!is_array($p) || !array_key_exists($argv[1], $p)) {
            exit(1);
        }
        $v = $p[$argv[1]];
        echo is_bool($v) ? ($v ? "true" : "false") : $v, "\n";
    ' "$1"
}

# wait_network - up to a minute for a default route (apt and tailscale need it)
wait_network() {
    for _ in $(seq 1 60); do
        ip route show default 2>/dev/null | grep -q . && break
        sleep 1
    done
}

# wait_running SECONDS [INTERVAL] - wait for Tailscale to be connected,
# checking every INTERVAL seconds.
wait_running() {
    local end=$((SECONDS + $1))
    while [ "$SECONDS" -lt "$end" ]; do
        [ "$(ts_backend_state)" = Running ] && return 0
        nap "${2:-15}" || return 1
    done
    return 1
}

# wait_ready SECONDS
wait_ready() {
    for _ in $(seq 1 "${1:-10}"); do
        ts_ready && return 0
        sleep 1
    done
    return 1
}

# Succeeds if the running tailscaled uses userspace networking. It then passes
# connections from the tailnet on to 127.0.0.1, so FPP takes every visitor for
# a local one and doesn't ask for its UI password. The plugin never connects
# that way. (Tailscale before 1.40 may not report TUN, hence the second check.)
ts_userspace() {
    timeout 5 tailscale status --json 2>/dev/null | grep -q '^[[:space:]]*"TUN": false' \
        || pgrep -ax tailscaled | grep -q 'userspace-networking'
}

# Older versions of the plugin fell back to userspace networking where there's
# no /dev/net/tun. Stop a tailscaled they started that way (the pattern is
# their command line; one that the user set up is left alone).
stop_old_userspace() {
    local cmd="^tailscaled $NO_LOGS_FLAG --tun=userspace-networking "
    pgrep -f -- "$cmd" >/dev/null || return 0
    log "Stopping tailscaled: an older version of the plugin started it with userspace networking, where FPP's UI password doesn't apply to visitors from the tailnet"
    $SUDO pkill -f -- "$cmd"
    for _ in $(seq 1 10); do
        pgrep -f -- "$cmd" >/dev/null || return 0
        sleep 1
    done
    $SUDO pkill -KILL -f -- "$cmd"
}

# start_failed REASON - log why Tailscale can't be used, and keep it for the
# plugin page.
start_failed() {
    log "ERROR: $*"
    echo "$*" > "$START_ERROR"
    chmod 644 "$START_ERROR"
    return 1
}

# Why tailscaled didn't start, as far as the plugin can tell.
start_failure_reason() {
    local why="Tailscale couldn't start"
    [ -e /dev/net/tun ] || why="$why, because this system has no /dev/net/tun device"
    if [ -f /.dockerenv ] || [ -f /run/.containerenv ]; then
        echo "$why. In Docker, FPP's container has to be started with: --device /dev/net/tun --cap-add NET_ADMIN"
    else
        echo "$why. The plugin log has the details."
    fi
}

start_tailscaled_manually() {
    if pgrep -x tailscaled >/dev/null && wait_ready 10; then
        return 0
    fi
    $SUDO mkdir -p "$TS_STATE_DIR" "$(dirname "$TS_SOCKET")"
    local pid
    log "Starting tailscaled manually..."
    # exec, so the filter is the only process left and holds nothing but
    # the log: a subshell would keep the caller's pipe (the web UI's exec)
    # open for as long as tailscaled runs.
    $SUDO setsid nohup tailscaled "$NO_LOGS_FLAG" \
        --state="$TS_STATE_DIR/tailscaled.state" \
        --socket="$TS_SOCKET" > >(exec sed -u "$REDACT_SED" >> "$LOG_FILE" 2>&1 9>&-) 2>&1 < /dev/null 9>&- &
    pid=$!
    for _ in $(seq 1 10); do
        if ts_ready; then
            log "tailscaled running"
            return 0
        fi
        # Stop waiting if it already exited (e.g. no /dev/net/tun).
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    # No falling back to --tun=userspace-networking: see ts_userspace.
    $SUDO pkill -x tailscaled 2>/dev/null
    return 1
}

# Add NO_LOGS_FLAG to the FLAGS tailscaled's systemd unit reads. Succeeds only
# if it changed the file.
disable_log_upload() {
    [ -f "$TS_DEFAULTS" ] || return 1
    grep -q -- "$NO_LOGS_FLAG" "$TS_DEFAULTS" && return 1
    local flags
    flags=$(sed -n 's/^FLAGS=//p' "$TS_DEFAULTS" | tail -n 1 | sed 's/^"\(.*\)"$/\1/')
    flags="${flags:+$flags }$NO_LOGS_FLAG"
    $SUDO sed -i '/^FLAGS=/d' "$TS_DEFAULTS"
    echo "FLAGS=\"$flags\"" | $SUDO tee -a "$TS_DEFAULTS" >/dev/null
    log "Turned off Tailscale's diagnostic log upload ($NO_LOGS_FLAG)"
    return 0
}

# Make sure tailscaled is running with the plugin's flags, and not in userspace
# networking. Leaves a daemon that is already up and configured alone.
ensure_tailscaled() {
    local was_enabled=''
    stop_old_userspace
    # Set up that way outside the plugin, and running: leave it as it is.
    if ts_userspace; then
        refuse_userspace
        return 1
    fi
    systemctl is-enabled --quiet tailscaled 2>/dev/null && was_enabled=1
    if ! start_tailscaled; then
        start_failed "$(start_failure_reason)"
        return 1
    fi
    if ts_userspace; then
        # The same, but it wasn't running: don't leave it running, because it
        # connects by itself if it's signed in.
        if [ -d /run/systemd/system ]; then
            $SUDO systemctl stop tailscaled
            [ -n "$was_enabled" ] || $SUDO systemctl disable tailscaled >> "$LOG_FILE" 2>&1
        fi
        refuse_userspace
        return 1
    fi
    rm -f "$START_ERROR"
}

refuse_userspace() {
    start_failed "Not connecting: Tailscale is set to userspace networking on this system, where FPP's UI password doesn't apply to visitors from your tailnet. Remove --tun=userspace-networking from tailscaled's options (usually in $TS_DEFAULTS), restart tailscaled, then click Connect."
}

start_tailscaled() {
    if [ -d /run/systemd/system ] && disable_log_upload && systemctl is-active --quiet tailscaled; then
        log "Restarting tailscaled to apply it..."
        $SUDO systemctl restart tailscaled
        wait_ready 15
    fi
    ts_ready && return 0
    if [ -d /run/systemd/system ]; then
        log "Starting tailscaled via systemd..."
        $SUDO systemctl enable --now tailscaled >> "$LOG_FILE" 2>&1
        if wait_ready 10; then
            log "tailscaled running (systemd)"
            return 0
        fi
        log "systemd could not start tailscaled, trying a manual start..."
    fi
    start_tailscaled_manually
}

# Stop a background `tailscale up` still waiting on a login, if any.
kill_pending_up() {
    kill_background "$UP_PIDFILE" _up-worker
}

# stop_route_watch - stop the regular subnet-route check, if it's running
stop_route_watch() {
    kill_background "$WATCH_PIDFILE" _watch-routes
}

# kill_background PIDFILE COMMAND - stop a background `ts-ctl.sh COMMAND`
kill_background() {
    [ -f "$1" ] || return 0
    local pid
    pid=$(cat "$1" 2>/dev/null)
    # Only kill it if the PID is still ours (PIDs get reused). It was started
    # with setsid, so killing its process group also stops what it's waiting
    # on, such as `tailscale up`.
    if [ -n "$pid" ] && ps -p "$pid" -o args= 2>/dev/null | grep -q "ts-ctl.sh $2"; then
        $SUDO kill -- -"$pid" 2>/dev/null
    fi
    $SUDO rm -f "$1"
}

# Tailscale's sign-in (its machine key) is in tailscaled's state, under /var.
# An FPP OS upgrade replaces /var, and a Reinstall (FPP 10.4+) removes
# Tailscale, so without a copy the player signs in again as a new device,
# which Tailscale names "fpp-1", "fpp-2", ... keep_ts_state copies it into the
# plugin's data folder (guideline §14.11), mode 0600, with this player's
# machine-id. FPP keeps that across OS upgrades, so a copy that reached another
# player (FPP's Plugins storage copy) is never used there.
this_machine() {
    # Empty without one (some Docker images); every real FPP has one.
    cat /etc/machine-id 2>/dev/null || true
}

keep_ts_state() {
    [ -s "$TS_STATE" ] || return 0
    mkdir -p "$DATA_DIR"
    # The web UI keeps its config lock in there.
    id fpp >/dev/null 2>&1 && chown fpp:fpp "$DATA_DIR"
    # tailscaled replaces its state file atomically, so a copy is consistent
    # even while it runs.
    if (umask 077 && cp "$TS_STATE" "$KEPT_STATE.tmp" && this_machine > "$KEPT_STATE.id.tmp"); then
        # Mode 0600, owned by fpp: FPP chowns its whole media folder to fpp at
        # every boot (setFileOwnership() in fppinit), so it would be anyway.
        id fpp >/dev/null 2>&1 && chown fpp:fpp "$KEPT_STATE.tmp" "$KEPT_STATE.id.tmp"
        mv "$KEPT_STATE.id.tmp" "$KEPT_STATE.machine-id" && mv "$KEPT_STATE.tmp" "$KEPT_STATE"
    else
        rm -f "$KEPT_STATE.tmp" "$KEPT_STATE.id.tmp"
        return 1
    fi
}

# plugin_manages_ts - false for a Tailscale from before the plugin that hasn't
# been connected through it: the plugin leaves that one alone.
plugin_manages_ts() {
    ts_installed && { [ ! -f "$PREINSTALLED_MARKER" ] || preinstalled_get connected >/dev/null; }
}

# keep_ts_state_if_signed_in - refresh the copy outside of Connect. Only while
# signed in: a signed-out state must not replace a good copy.
keep_ts_state_if_signed_in() {
    plugin_manages_ts && ts_logged_in || return 0
    keep_ts_state || log "WARNING: couldn't keep a copy of Tailscale's sign-in"
}

# kept_state_ours - true if there's a copy, and it's this player's.
kept_state_ours() {
    [ -f "$KEPT_STATE" ] && [ "$(cat "$KEPT_STATE.machine-id" 2>/dev/null)" = "$(this_machine)" ]
}

# restore_kept_state - after an OS upgrade or a Reinstall, Tailscale is new and
# has no state: put the copy back. tailscaled isn't started here; the next
# Connect, or auto-connect at boot, uses it (guideline §4.4).
restore_kept_state() {
    [ -f "$KEPT_STATE" ] || return 0
    if ! kept_state_ours; then
        log "Ignoring a Tailscale sign-in copied from another player"
        rm -f "$KEPT_STATE" "$KEPT_STATE.machine-id"
        return 0
    fi
    [ -s "$TS_STATE" ] && return 0
    # A running tailscaled would overwrite it.
    pgrep -x tailscaled >/dev/null && return 0
    mkdir -p "$TS_STATE_DIR" && chmod 700 "$TS_STATE_DIR"
    (umask 077 && cp "$KEPT_STATE" "$TS_STATE.tmp") && mv "$TS_STATE.tmp" "$TS_STATE" \
        && log "Put back Tailscale's sign-in from before, so this player stays the same Tailscale device"
}

# A Tailscale that was installed before the plugin is put back as it was when
# the plugin is uninstalled. PREINSTALLED_MARKER holds what the plugin may
# change, as key=value lines, each saved before the plugin first changes it.

# preinstalled_get KEY - print a saved value; fails if it wasn't saved.
preinstalled_get() {
    grep -q "^$1=" "$PREINSTALLED_MARKER" 2>/dev/null || return 1
    sed -n "s/^$1=//p" "$PREINSTALLED_MARKER" | head -n 1
}

# preinstalled_save KEY VALUE - save it, unless it's already saved.
preinstalled_save() {
    [ -f "$PREINSTALLED_MARKER" ] || return 0
    grep -q "^$1=" "$PREINSTALLED_MARKER" || printf '%s=%s\n' "$1" "$2" >> "$PREINSTALLED_MARKER"
}

# Save what isn't saved yet: the service state and tailscaled's FLAGS always,
# and Tailscale's own settings once tailscaled is running.
save_preinstalled() {
    [ -f "$PREINSTALLED_MARKER" ] || return 0
    if [ -d /run/systemd/system ]; then
        preinstalled_save service_enabled "$(systemctl is-enabled tailscaled 2>/dev/null)"
        preinstalled_save service_active "$(systemctl is-active tailscaled 2>/dev/null)"
    fi
    [ -f "$TS_DEFAULTS" ] && preinstalled_save flags "$(grep '^FLAGS=' "$TS_DEFAULTS" | tail -n 1)"
    preinstalled_get hostname >/dev/null && return 0
    ts_ready || return 0
    local prefs k v
    # shellcheck disable=SC2016 # PHP code, not shell
    prefs=$(timeout 10 tailscale debug prefs 2>/dev/null | php -r '
        $p = json_decode(stream_get_contents(STDIN), true);
        if (!is_array($p)) {
            exit(1);
        }
        $apply = isset($p["AutoUpdate"]["Apply"]) ? $p["AutoUpdate"]["Apply"] : null;
        echo "hostname=", isset($p["Hostname"]) ? $p["Hostname"] : "", "\n",
            "accept_routes=", empty($p["RouteAll"]) ? "false" : "true", "\n",
            "auto_update=", $apply === null ? "" : ($apply ? "true" : "false"), "\n",
            "want_running=", empty($p["WantRunning"]) ? "false" : "true", "\n";
    ') || return 0
    while IFS='=' read -r k v; do
        preinstalled_save "$k" "$v"
    done <<< "$prefs"
}

# Put back what save_preinstalled saved. Anything not saved is left as it is.
restore_preinstalled() {
    local v flags_changed="" have_systemd=""
    local -a args=()
    [ -d /run/systemd/system ] && have_systemd=1
    if preinstalled_get hostname >/dev/null; then
        # Tailscale's settings can only be changed while it runs.
        if ! ts_ready && [ -n "$have_systemd" ]; then
            $SUDO systemctl start tailscaled >/dev/null 2>&1
            wait_ready 15
        fi
        if ts_ready; then
            log "Putting back Tailscale's own settings..."
            args=("--hostname=$(preinstalled_get hostname)" "--accept-routes=$(preinstalled_get accept_routes)")
            v=$(preinstalled_get auto_update)
            # It was unset (Tailscale's default), which the CLI can't set
            # again. If the plugin turned it on, turn it off.
            # shellcheck disable=SC2016 # PHP code, not shell
            if [ -z "$v" ] && timeout 10 tailscale debug prefs 2>/dev/null \
                | php -r '$p = json_decode(stream_get_contents(STDIN), true); exit(empty($p["AutoUpdate"]["Apply"]) ? 1 : 0);'; then
                v=false
            fi
            [ -n "$v" ] && args+=("--auto-update=$v")
            timeout 15 $SUDO tailscale set "${args[@]}" >> "$LOG_FILE" 2>&1
            if [ "$(preinstalled_get want_running)" = true ]; then
                ts_logged_in && timeout 15 $SUDO tailscale up >> "$LOG_FILE" 2>&1
            else
                timeout 15 $SUDO tailscale down >> "$LOG_FILE" 2>&1
            fi
        else
            log "WARNING: tailscaled isn't running, so its own settings weren't put back"
        fi
    fi
    if v=$(preinstalled_get flags) && [ -f "$TS_DEFAULTS" ] \
        && [ "$(grep '^FLAGS=' "$TS_DEFAULTS" | tail -n 1)" != "$v" ]; then
        log "Putting back tailscaled's FLAGS in $TS_DEFAULTS"
        $SUDO sed -i '/^FLAGS=/d' "$TS_DEFAULTS"
        [ -n "$v" ] && echo "$v" | $SUDO tee -a "$TS_DEFAULTS" >/dev/null
        flags_changed=1
    fi
    [ -n "$have_systemd" ] || return 0
    case "$(preinstalled_get service_enabled)" in
        enabled) $SUDO systemctl enable tailscaled >/dev/null 2>&1 ;;
        disabled) $SUDO systemctl disable tailscaled >/dev/null 2>&1 ;;
    esac
    case "$(preinstalled_get service_active)" in
        active)
            if [ -n "$flags_changed" ]; then
                $SUDO systemctl restart tailscaled
            else
                $SUDO systemctl start tailscaled
            fi
            ;;
        inactive|failed) $SUDO systemctl stop tailscaled ;;
    esac
}
