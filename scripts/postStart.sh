#!/bin/bash
#
# FPP boot hook. FPP runs it as root inside fppd.service's ExecStartPost, which
# blocks fppd startup, so all slow work happens in the background.
#

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

(
    log "=== FPP started, checking Tailscale ==="
    # In case an update didn't re-run fpp_install.sh. In the background: it
    # can mean reading FPP's rotated logs.
    redact_old_logs
    migrate_apt_source
    rm -f "$START_ERROR"
    stop_old_userspace

    # A Tailscale update can replace tailscaled's defaults file, dropping the
    # flag that turns off its log upload. Put it back, unless this is a
    # Tailscale from before the plugin that hasn't been connected through it.
    if plugin_manages_ts \
        && disable_log_upload && [ -d /run/systemd/system ] && systemctl is-active --quiet tailscaled; then
        log "Restarting tailscaled to apply it..."
        systemctl restart tailscaled
    fi

    # Stopped by postStop.sh. (Connecting starts it again.)
    /bin/bash "$PLUGIN_DIR/scripts/ts-ctl.sh" watch-routes

    # Without auto-connect, leave Tailscale alone: if it was connected before,
    # its own service brings that back. But if the plugin turned on subnet
    # routes, check them once it has reconnected: a route approved while the
    # FPP was off may cover its own network.
    if ! cfg_true auto_connect; then
        log "Auto-connect disabled"
        # An FPP OS upgrade replaces the system, removing Tailscale. If this
        # player was signed in through the plugin, install Tailscale again
        # with that sign-in, so Connect brings back the same device. It isn't
        # started: that waits for Connect (guideline §4.4).
        if ! ts_installed && kept_state_ours; then
            log "Tailscale was removed, probably by an FPP OS upgrade. Installing it again with this player's sign-in; click Connect to reconnect."
            wait_network
            ensure_installed_at_boot && ! stopping && restore_kept_state
            exit 0
        fi
        late=
        if cfg_true accept_routes && plugin_manages_ts; then
            wait_ready 60
            if [ "$(ts_pref WantRunning)" != false ]; then
                if [ "$(ts_pref RouteAll)" != false ]; then
                    # Often: a route that covers this FPP's own network cuts it off
                    # from the moment Tailscale connects.
                    wait_running 600 2 || late=1
                    /bin/bash "$PLUGIN_DIR/scripts/ts-ctl.sh" check-routes
                else
                    # Turned off earlier, at a start when they couldn't be checked.
                    late=1
                fi
            fi
        fi
        # So the next FPP OS upgrade keeps this sign-in, however it was made.
        # (With auto-connect, connecting does this.)
        if plugin_manages_ts && wait_ready 60; then
            for _ in $(seq 1 30); do
                ts_logged_in && break
                sleep 2
            done
            keep_ts_state_if_signed_in
        fi
        # Tailscale didn't connect in time (no internet after a power cut, say),
        # so routes are off. For a day, check them again once it connects.
        if [ -n "$late" ] && wait_running 86400; then
            /bin/bash "$PLUGIN_DIR/scripts/ts-ctl.sh" apply-routes
        fi
        exit 0
    fi
    log "Auto-connect enabled"

    # Reinstalling (after an FPP OS update removed Tailscale) and
    # `tailscale up` need the network.
    wait_network

    ensure_installed_at_boot || exit 1
    stopping && exit 1
    # Tailscale's sign-in from before an OS upgrade or a Reinstall.
    restore_kept_state
    /bin/bash "$PLUGIN_DIR/scripts/ts-ctl.sh" up
) < /dev/null >> "$LOG_FILE" 2>&1 &

exit 0
