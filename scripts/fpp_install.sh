#!/bin/bash
#
# FPP install script for the Tailscale plugin. FPP 10 also re-runs this after
# every plugin update, so a re-run must be quick and change nothing.
#
# It installs Tailscale but doesn't start it: nothing connects to Tailscale
# until the user clicks Connect (or turns on auto-connect).
#

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
LOG_ECHO=1

mkdir -p "$LOG_DIR"

redact_old_logs
touch "$LOG_FILE"
chmod 644 "$LOG_FILE"
id fpp >/dev/null 2>&1 && chown fpp:fpp "$LOG_FILE"

log "=== Installing Tailscale plugin ==="

# On a first install (no config yet), note whether Tailscale was already here,
# so uninstalling the plugin leaves it alone. Later runs are plugin updates.
if [ ! -f "$CONFIG_FILE" ] && ts_installed; then
    mkdir -p "$DATA_DIR"
    touch "$PREINSTALLED_MARKER"
    save_preinstalled
    id fpp >/dev/null 2>&1 && chown -R fpp:fpp "$DATA_DIR"
    log "Tailscale was already installed. Uninstalling the plugin will leave it installed and put back what the plugin changed."
fi

if [ ! -f "$CONFIG_FILE" ]; then
    cat > "$CONFIG_FILE" <<EOF
auto_connect = "false"
accept_routes = "false"
hostname = "$(ts_hostname)"
EOF
    log "Created default configuration (hostname: $(ts_hostname))"
fi
# The web UI (running as fpp) must be able to rewrite the config.
chmod 644 "$CONFIG_FILE"
id fpp >/dev/null 2>&1 && chown fpp:fpp "$CONFIG_FILE"

# Left by an uninstall just before (a Reinstall).
rm -f "$STOP_FILE"

migrate_apt_source
stop_old_userspace
ensure_installed || exit 1

# After a Reinstall (FPP 10.4+), or an FPP OS upgrade followed by Reinstall All
# Plugins, put Tailscale's sign-in back, so the player stays the same Tailscale
# device. tailscaled isn't started here; the next Connect, or auto-connect at
# boot, uses it (guideline §4.4).
restore_kept_state

# On an update, Tailscale may be running already, signed in before the plugin
# kept a copy: keep one now, since an FPP OS upgrade can come before the next
# Connect or boot. Does nothing unless it's running and signed in.
keep_ts_state_if_signed_in
# And start checking subnet routes regularly, if they're on, rather than
# waiting for the next Connect or boot.
ts_ready && /bin/bash "$PLUGIN_DIR/scripts/ts-ctl.sh" watch-routes

log "Tailscale $(tailscale version 2>/dev/null | head -n1) is installed"
log "=== Install complete. Open Content Setup -> Tailscale VPN to connect ==="
exit 0
