#!/bin/bash
# common_xauth.sh - shared X-cookie setup for the container launchers.
# Sourced, not executed:   . "$HOME/bin/common_xauth.sh" || exit 1
#
# Every launcher needs the same cookie dance, and it is security-sensitive:
# the cookie must live in a private directory. A fixed, predictable path in the
# world-writable /tmp can be pre-created as a symlink by another uid, which
# would (a) write the X cookie through to a file of their choosing, or (b)
# bind-mount an arbitrary host path into the container.
#
#   common_xauth_init <name> [--readable]
#
# Sets XAUTHDIR and XAUTH and arms the EXIT trap that removes the directory.
# The cookie's mode only has to satisfy the container user - host-side
# isolation comes from the 0700 dir (and $XDG_RUNTIME_DIR, also 0700):
#   (default)   0600, owned by the invoking user. Correct for every local
#               image: they run as root or as uid 1000, which is the invoking
#               user (covert/fasting/fasting-mv/fasting-mv-tor all have
#               user:1000, and that is not going to change).
#   --readable  0644, only for launchers whose image is not present locally
#               (chromium*, fasting-mium*, kodi*), so their container uid
#               cannot be verified; it is the mode those scripts used before.
#
#   common_xauth_disarm   drop the EXIT trap, for a launcher that backgrounds
#                         the container: the bind source is resolved after the
#                         script exits, so the dir must outlive it - remove it
#                         after the container ends instead (see tory.sh).
common_xauth_init() {
    local name=${1:?common_xauth_init: name required}
    local mode=600
    if [ "${2:-}" = --readable ]; then
        mode=644
    fi
    XAUTHDIR=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/${name}-xauth.XXXXXXXX") || exit 1
    trap 'rm -rf "$XAUTHDIR"' EXIT
    XAUTH=$XAUTHDIR/.docker.xauth
    : > "$XAUTH"   # xauth nmerge needs the file to exist; the dir is 0700, so no symlink risk
    xauth nlist :0 | sed -e 's/^..../ffff/' | xauth -f "$XAUTH" nmerge -
    chmod "$mode" "$XAUTH"
}

common_xauth_disarm() {
    trap - EXIT
}

# Pulse socket directory, with the fallback the fasting scripts used: some login
# paths leave $XDG_RUNTIME_DIR unset.
PULSEDIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

# common_pulse_bridge_sync
#
# module-tunnel-sink-new binds to the main server's default sink at load time
# and does not follow later default changes (e.g. headphones plugged in after
# login). Worse, if the sink it was bound to disappears when the card profile
# changes, the module unloads itself and the bridge loses its only sink.
# Re-point (or recreate) the tunnel before a browser starts, otherwise browser
# audio keeps going to the boot-time sink. Silent no-op when the stack is down
# or already correct.
common_pulse_bridge_sync() {
    local mainsock="${PULSEDIR}/pulse/native" brsock=/run/audiobridge/native
    [ -S "$mainsock" ] && [ -S "$brsock" ] || return 0

    local def cur idx args
    def=$(PULSE_SERVER="unix:$mainsock" XDG_RUNTIME_DIR=/nonexistent \
          pactl info 2>/dev/null | sed -n 's/^Default Sink: //p')
    [ -n "$def" ] || return 0

    # Which main-server sink is the bridge tunnel currently feeding?
    idx=$(PULSE_SERVER="unix:$mainsock" XDG_RUNTIME_DIR=/nonexistent \
          pactl list sink-inputs 2>/dev/null | awk '
            /^Sink Input #/ { sink=""; next }
            /^[[:space:]]*Sink: / { sink=$2 }
            /media.name = "Tunnel for / { print sink; exit }')
    if [ -n "$idx" ]; then
        cur=$(PULSE_SERVER="unix:$mainsock" XDG_RUNTIME_DIR=/nonexistent \
              pactl list sinks short 2>/dev/null | awk -v i="$idx" '$1 == i { print $2; exit }')
    fi
    [ "${cur:-}" = "$def" ] && return 0

    # Do not cut a bridge stream that is already playing: reloading the tunnel
    # destroys the sink it sits on. The new browser will share the current
    # output; a later launch (after that stream stops) will re-point it.
    if PULSE_SERVER="unix:$brsock" XDG_RUNTIME_DIR=/nonexistent \
         pactl list sink-inputs 2>/dev/null | grep -q 'Corked: no'; then
        printf '%s\n' "common_xauth: bridge is in use; not re-pointing audio" >&2
        return 0
    fi

    # Prefer the live module's own arguments; if the tunnel already died (its
    # remote sink vanished with the old card profile), take the load line from
    # bridge.pa and recreate it. Either way it re-resolves the main default.
    local had=0
    args=$(PULSE_SERVER="unix:$brsock" XDG_RUNTIME_DIR=/nonexistent \
           pactl list modules short 2>/dev/null | awk '
             $2 == "module-tunnel-sink-new" { $1=""; $2=""; sub(/^  /, ""); print; exit }')
    if [ -n "$args" ]; then
        had=1
    else
        args=$(sed -n 's/^[[:space:]]*load-module[[:space:]]\+module-tunnel-sink-new[[:space:]]\+//p' \
                    "$HOME/.pulse/bridge.pa" 2>/dev/null | head -1)
    fi
    [ -n "$args" ] || return 0
    if [ "$had" = 1 ]; then
        PULSE_SERVER="unix:$brsock" XDG_RUNTIME_DIR=/nonexistent \
            pactl unload-module module-tunnel-sink-new >/dev/null 2>&1 || return 0
    fi
    PULSE_SERVER="unix:$brsock" XDG_RUNTIME_DIR=/nonexistent \
        pactl load-module module-tunnel-sink-new $args >/dev/null 2>&1 || return 0
    printf '%s\n' "common_xauth: bridge audio re-pointed at $def" >&2
}

# common_docker_args <array-name> [--pulse session|bridge|none] [--no-dri] [--no-shm]
#
# Fills <array-name> with the plumbing every launcher shares, so a script only
# lists what is specific to its container. Defaults: session pulse, /dev/dri/card0
# and /dev/shm mounted.
#   session - the session's own pulse socket (microphone included)
#   bridge  - the playback-only audiobridge, no capture
#   none    - no audio at all
common_docker_args() {
    local -n _cda_out=$1
    shift
    local pulse=session dri=1 shm=1
    while [ $# -gt 0 ]; do
        case $1 in
            --pulse)  pulse=${2:?--pulse needs session, bridge or none}; shift 2 ;;
            --no-dri) dri=0; shift ;;
            --no-shm) shm=0; shift ;;
            *) echo "common_docker_args: unknown option: $1" >&2; return 2 ;;
        esac
    done
    _cda_out=( -e DISPLAY -e XAUTHORITY="$XAUTH"
               -v "${XAUTH}:${XAUTH}" -v /tmp/.X11-unix:/tmp/.X11-unix )
    if [ "$dri" = 1 ]; then _cda_out+=( -v /dev/dri/card0:/dev/dri/card0 ); fi
    if [ "$shm" = 1 ]; then _cda_out+=( -v /dev/shm:/dev/shm ); fi
    case $pulse in
        session) _cda_out+=( -v "${PULSEDIR}/pulse:${PULSEDIR}/pulse"
                             -e PULSE_SERVER=unix:"${PULSEDIR}/pulse/native" ) ;;
        bridge)  common_pulse_bridge_sync
                 _cda_out+=( -v /run/audiobridge:/run/audiobridge
                             -e PULSE_SERVER=unix:/run/audiobridge/native ) ;;
        none) ;;
    esac
}
