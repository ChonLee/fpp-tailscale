#!/bin/bash
#
# FPP stop hook: stops what postStart.sh leaves running, the regular
# subnet-route check. Tailscale itself stays connected, so FPP can still be
# opened remotely while fppd is stopped.
#

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

stop_route_watch
exit 0
