#!/bin/bash
#
# Every privileged Tailscale action the plugin takes goes through here.
# Run as root (the web UI calls it with `sudo -n /bin/bash ts-ctl.sh <cmd>`).
#
#   up      Start `tailscale up` with the plugin's settings in the background
#           and return immediately. If a login is needed, tailscaled holds the
#           auth URL; callers read it from `tailscale status --json`.
#   down    Disconnect.
#   reauth  Log out, then `up` again to get a fresh login URL.
#   autoupdate-on / autoupdate-off
#           Turn Tailscale's automatic updates on or off.
#   check-routes
#           If Tailscale accepts subnet routes, turn that off when a route
#           covers this FPP's own network, or when that can't be checked.
#   apply-routes
#           If the plugin's subnet-route setting is on, check the routes and
#           have Tailscale accept them if that's safe. Tailscale must be
#           connected.
#   watch-routes
#           If the plugin's subnet-route setting is on, start checking the
#           routes regularly in the background.
#

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
. "$(dirname "$SELF")/common.sh"

# Runs detached (see start_up). `tailscale up` blocks until login completes,
# so it's capped. Only the settings the plugin manages (device name, subnet
# routes) change; anything else set with the tailscale CLI, such as Tailscale
# SSH or an exit node, is kept.
up_worker() {
    local host
    host=$(ts_hostname)
    # Just after it starts (at boot, or after a restart for its flags),
    # tailscaled says NoState until it has read its state, which would look
    # like it isn't signed in.
    for _ in $(seq 1 10); do
        [ "$(ts_backend_state)" != NoState ] && break
        sleep 1
    done
    if ts_logged_in; then
        log "Running: tailscale set --hostname=$host --accept-routes=false"
        timeout 15 tailscale set "--hostname=$host" --accept-routes=false || return
        # A bare `tailscale up` reconnects without changing any setting. Not
        # needed when already connected, and with a self-hosted control server
        # (--login-server) Tailscale refuses it then.
        if [ "$(ts_backend_state)" != Running ]; then
            log "Running: tailscale up"
            timeout --foreground 600 tailscale up 2>&1 | redact
            case ${PIPESTATUS[0]} in
                0) ;;
                124) wait_late_connect || return ;;
                *) return ;;
            esac
        fi
    else
        login_up "$host"
        case $? in
            0) ;;
            # timeout(1)'s code for "timed out"
            124) wait_late_connect || return ;;
            *) return ;;
        esac
    fi
    # So an FPP OS upgrade or a Reinstall keeps this sign-in.
    keep_ts_state || log "WARNING: couldn't keep a copy of Tailscale's sign-in"
    apply_routes
}

# `tailscale up` gave up waiting, but tailscaled still connects by itself: when
# the internet is back (after a power cut, say), or when the sign-in link is
# used. Watch for that for a day, so the sign-in is kept and subnet routes are
# checked and applied then too. Disconnect, another Connect and uninstalling
# all stop it (kill_pending_up).
wait_late_connect() {
    log "Not connected yet. Tailscale connects by itself once it can (or once the sign-in link on the plugin page is used)."
    wait_running 86400 || return
    log "Connected"
}

# login_up HOSTNAME - sign in. Without --reset, `tailscale up` refuses to run
# while settings made outside the plugin differ from their defaults, and prints
# the command that keeps them. Run that instead (each argument passed as is, no
# shell); if it can't be read, stop with an error rather than reset them.
login_up() {
    local out line rc flags
    local -a args=(up "--hostname=$1" --accept-routes=false) keep
    out=$(mktemp) || return
    log "Running: tailscale ${args[*]}"
    timeout --foreground 600 tailscale "${args[@]}" 2>&1 | redact | tee "$out"
    rc=${PIPESTATUS[0]}
    if [ "$rc" -ne 0 ] && grep -q 'requires mentioning all' "$out"; then
        line=$(sed -n 's/^[[:space:]]*tailscale up //p' "$out" | head -n 1)
        if flags=$(split_flags "$line"); then
            mapfile -t keep <<< "$flags"
            log "Keeping Tailscale settings made outside the plugin. Running: tailscale up ${keep[*]}"
            timeout --foreground 600 tailscale up "${keep[@]}" 2>&1 | redact
            rc=${PIPESTATUS[0]}
        else
            # Never fall back to --reset: that would drop those settings.
            log "ERROR: not signing in. Tailscale has settings made outside the plugin that must be repeated to sign in, and the plugin couldn't read them. To keep them, run once from a shell: tailscale up $line"
            log "To drop them instead, run: tailscale up --reset"
            rc=1
        fi
    fi
    rm -f "$out"
    return "$rc"
}

# Subnet routes are only turned on once connected: the routes the tailnet
# advertises aren't known until then, and one that covers this FPP's own LAN
# would cut it off from its local network.
# Fails closed: routes stay off unless the check ran and found no overlap.
apply_routes() {
    cfg_true accept_routes || return 0
    local out rc
    out=$(php "$PLUGIN_DIR/lan-routes.php")
    rc=$?
    case "$rc" in
        0)
            log "Running: tailscale set --accept-routes"
            timeout 15 tailscale set --accept-routes
            ;;
        1)
            log "WARNING: not accepting subnet routes, because accepting them would cut this FPP off from its local network:"
            log "$out"
            ;;
        *)
            log "WARNING: not accepting subnet routes, because the plugin couldn't check they're safe: ${out:-lan-routes.php failed}"
            ;;
    esac
}

# At boot without auto-connect, tailscaled reconnects by itself, with whatever
# subnet routes the tailnet approved while the FPP was off. Fails closed too.
check_routes() {
    local out rc=2 route_all
    cfg_true accept_routes || return 0
    # Routes already off: nothing to check. Unreadable (tailscaled didn't
    # answer, twice): turned off below, as for any check that can't run.
    route_all=$(ts_pref RouteAll) || { sleep 2; route_all=$(ts_pref RouteAll); }
    [ "$route_all" = false ] && return 0
    if [ "$route_all" != true ]; then
        out="couldn't read Tailscale's subnet-route setting"
    elif [ "$(ts_backend_state)" = Running ]; then
        out=$(php "$PLUGIN_DIR/lan-routes.php")
        rc=$?
    else
        out="Tailscale isn't connected"
    fi
    case "$rc" in
        0)
            log "Subnet routes checked: none covers this FPP's local network"
            return 0
            ;;
        1)
            log "WARNING: turning off subnet routes, because accepting them cuts this FPP off from its local network:"
            log "$out"
            ;;
        *)
            log "WARNING: turning off subnet routes, because the plugin couldn't check they're safe: ${out:-lan-routes.php failed}"
            ;;
    esac
    log "Running: tailscale set --accept-routes=false (the plugin page can check again)"
    timeout 15 tailscale set --accept-routes=false >> "$LOG_FILE" 2>&1
}

# start_route_watch - while subnet routes are on, someone can share a network
# that covers this FPP's own at any time, which cuts it off from its
# controllers at once. Replaces one that's already running. FPP's start hook
# starts it and its stop hook stops it; so do Connect and uninstalling.
start_route_watch() {
    stop_route_watch
    cfg_true accept_routes && plugin_manages_ts && ! stopping || return 0
    # Its output is discarded: log() reopens the log each time, so this doesn't
    # hold on to a log that FPP has rotated.
    setsid nice -n 10 /bin/bash "$SELF" _watch-routes > /dev/null 2>&1 < /dev/null 9>&- &
    echo $! > "$WATCH_PIDFILE"
}

# Ends when the setting is turned off or the plugin is uninstalled. Only acts
# on a route that does cover this FPP's network. A check that can't run isn't a
# reason to turn routes off here: the FPP's cable or Wi-Fi may just be down, and
# the next check is soon.
watch_routes() {
    while nap 30; do
        cfg_true accept_routes || return 0
        [ "$(ts_pref RouteAll)" = true ] || continue
        php "$PLUGIN_DIR/lan-routes.php" > /dev/null 2>&1
        # Checks again, with the action lock held, before turning them off.
        [ $? -eq 1 ] && /bin/bash "$SELF" check-routes
    done
}

start_up() {
    # Tailscale's sign-in from before an OS upgrade or a Reinstall.
    restore_kept_state
    if ! ensure_tailscaled; then
        cat "$START_ERROR"
        exit 1
    fi
    # Tailscale's own settings, if they couldn't be saved before it ran.
    save_preinstalled
    preinstalled_save connected 1
    kill_pending_up
    setsid /bin/bash "$SELF" _up-worker >> "$LOG_FILE" 2>&1 < /dev/null 9>&- &
    echo $! > "$UP_PIDFILE"
    start_route_watch
}

# One lifecycle action at a time. Two Connects at once (or auto-connect at boot
# and a click) could otherwise each start a worker and leave one that
# Disconnect doesn't know about. Processes that outlive this script (the worker,
# a manually started tailscaled) close fd 9, so they don't keep the lock.
lock_actions() {
    exec 9> /run/fpp-tailscale.lock || exit 1
    if ! flock -w 60 9; then
        echo "Another Tailscale action is still running. Try again in a moment."
        exit 1
    fi
}

case "$1" in
    up|down|reauth|autoupdate-on|autoupdate-off|check-routes|apply-routes)
        lock_actions
        # A Tailscale that was here before the plugin: note how it was, so
        # uninstalling can put it back.
        save_preinstalled
        ;;
    watch-routes)
        lock_actions
        ;;
esac

case "$1" in
    up)
        start_up
        ;;
    down)
        kill_pending_up
        log "Running: tailscale down"
        timeout 15 tailscale down >> "$LOG_FILE" 2>&1
        ;;
    reauth)
        # Don't log out if it couldn't connect again.
        if ts_userspace; then
            refuse_userspace
            cat "$START_ERROR"
            exit 1
        fi
        kill_pending_up
        log "Running: tailscale logout"
        timeout 15 tailscale logout >> "$LOG_FILE" 2>&1
        start_up
        ;;
    autoupdate-on|autoupdate-off)
        flag=--auto-update
        [ "$1" = autoupdate-off ] && flag=--auto-update=false
        log "Running: tailscale set $flag"
        out=$(timeout 15 tailscale set "$flag" 2>&1)
        rc=$?
        [ -n "$out" ] && log "$out"
        echo "$out"
        exit "$rc"
        ;;
    check-routes)
        check_routes
        ;;
    apply-routes)
        if [ "$(ts_backend_state)" != Running ]; then
            echo "Tailscale isn't connected"
            exit 1
        fi
        apply_routes
        ;;
    watch-routes)
        start_route_watch
        ;;
    _watch-routes)
        watch_routes
        ;;
    _install)
        # Runs in its own systemd unit; see ensure_installed_at_boot.
        ensure_installed_retry
        exit
        ;;
    _up-worker)
        up_worker
        # Only clear the pidfile if a newer `up` hasn't replaced it.
        [ "$(cat "$UP_PIDFILE" 2>/dev/null)" = "$$" ] && rm -f "$UP_PIDFILE"
        ;;
    *)
        echo "usage: $0 up|down|reauth|autoupdate-on|autoupdate-off|check-routes|apply-routes|watch-routes" >&2
        exit 2
        ;;
esac
