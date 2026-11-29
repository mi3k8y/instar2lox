#!/bin/bash
# instar2lox - Tailscale helper (runs as root via sudo, see sudoers/sudoers).
# postroot.sh installs this file as /usr/local/sbin/instar2lox-tailscale (root-owned),
# so the web UI (user loxberry) can only run these fixed actions.
#
# Actions:
#   info                      key=value lines: installed, version, installing, forwarding
#   status                    tailscale status --json (or {} if not installed)
#   install                   install Tailscale from the official repository (background)
#   up ROUTES [AUTHKEY]       connect and advertise ROUTES (e.g. 192.168.0.0/24)
#   down                      disconnect (stays logged in)
#   logout                    disconnect and log out of the tailnet
#   log                       last lines of the install / connect log
#
# All arguments are validated strictly; nothing else can be executed.

set -u
LOG="@@LOGDIR@@/tailscale.log"
PIDF="/run/instar2lox-tailscale-install.pid"
TS=/usr/bin/tailscale
SYSCTL_FILE=/etc/sysctl.d/99-instar2lox-tailscale.conf

logline() { echo "$(date '+%F %T') $*" >> "$LOG"; chmod 644 "$LOG" 2>/dev/null; }

installed() { [ -x "$TS" ]; }

installing() {
    [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null
}

enable_forwarding() {
    # Needed for a subnet router (Tailscale documentation).
    printf 'net.ipv4.ip_forward = 1\nnet.ipv6.conf.all.forwarding = 1\n' > "$SYSCTL_FILE"
    sysctl -p "$SYSCTL_FILE" > /dev/null 2>&1
}

case "${1:-}" in
    info)
        if installed; then echo "installed=1"; echo "version=$($TS version 2>/dev/null | head -1)"; else echo "installed=0"; fi
        if installing; then echo "installing=1"; else echo "installing=0"; fi
        echo "forwarding=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)"
        ;;
    status)
        if installed; then $TS status --json 2>/dev/null || echo '{}'; else echo '{}'; fi
        ;;
    install)
        if installed; then echo "already installed"; exit 0; fi
        if installing; then echo "installation already running"; exit 0; fi
        logline "Installing Tailscale from https://tailscale.com/install.sh"
        (
            curl -fsSL https://tailscale.com/install.sh | sh >> "$LOG" 2>&1
            rc=$?
            # The official script stops when "apt-get update" fails because of an
            # unrelated broken repository (e.g. an expired nodesource/yarn source).
            # The Tailscale repository is set up by then, so update only that
            # source and install the package.
            if [ ! -x "$TS" ] && [ -f /etc/apt/sources.list.d/tailscale.list ]; then
                logline "Retrying with the Tailscale repository only (other apt sources are broken)"
                apt-get update -o Dir::Etc::sourcelist="sources.list.d/tailscale.list" \
                    -o Dir::Etc::sourceparts="-" -o APT::Get::List-Cleanup="0" >> "$LOG" 2>&1
                DEBIAN_FRONTEND=noninteractive apt-get install -y tailscale >> "$LOG" 2>&1
                rc=$?
            fi
            if [ -x "$TS" ]; then
                enable_forwarding
                systemctl enable --now tailscaled >> "$LOG" 2>&1
                logline "Tailscale installed: $($TS version 2>/dev/null | head -1)"
            else
                logline "Installation failed (exit code $rc)"
            fi
            rm -f "$PIDF"
        ) > /dev/null 2>&1 &
        echo $! > "$PIDF"
        echo "installation started"
        ;;
    up)
        installed || { echo "Tailscale is not installed"; exit 1; }
        ROUTES="${2:-}"
        KEY="${3:-}"
        # Comma separated IPv4 CIDR list, e.g. 192.168.0.0/24
        if ! [[ "$ROUTES" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}(,([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2})*$ ]]; then
            echo "invalid routes: $ROUTES"; exit 1
        fi
        if [ -n "$KEY" ] && ! [[ "$KEY" =~ ^tskey-[A-Za-z0-9_-]+$ ]]; then
            echo "invalid auth key"; exit 1
        fi
        enable_forwarding
        systemctl enable --now tailscaled > /dev/null 2>&1
        logline "Connecting, advertising routes $ROUTES"
        ARGS=(up --advertise-routes="$ROUTES" --accept-dns=false --hostname=loxberry --reset)
        [ -n "$KEY" ] && ARGS+=(--auth-key="$KEY")
        # Without a key, "tailscale up" waits for the browser login; the login
        # URL is shown by "status" (AuthURL), so it runs in the background.
        ( $TS "${ARGS[@]}" >> "$LOG" 2>&1; logline "tailscale up finished (exit code $?)" ) > /dev/null 2>&1 &
        sleep 4
        echo "connect started"
        ;;
    down)
        installed || exit 1
        $TS down >> "$LOG" 2>&1 && logline "Disconnected" && echo "disconnected"
        ;;
    logout)
        installed || exit 1
        $TS logout >> "$LOG" 2>&1; logline "Logged out"; echo "logged out"
        ;;
    log)
        [ -f "$LOG" ] && tail -n 40 "$LOG"
        ;;
    *)
        echo "usage: $0 info|status|install|up ROUTES [AUTHKEY]|down|logout|log"; exit 2
        ;;
esac
exit 0
