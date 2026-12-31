#!/usr/bin/env bash
#
# Run erp-slots.sh on the box so that a lost SSH session cannot stop it half way (VC-891).
#
# The runner pipes this in; erp-slots.sh is already installed as $ERP_SLOTS.
#
#   make-room <MB>                    remove old release images; fail when a new one of this size does not fit
#   start <domain> <command> [image]  start one erp-slots.sh command as a systemd unit, and return
#   poll <line>                       what it printed from that line on, then "@status running|lost|<exit status>"
#
# sudo and systemd errors can carry the host name and this output is public, so they are not shown.
set -uo pipefail

ERP_SLOTS="${ERP_SLOTS:-/usr/local/sbin/erp-slots}"
STATE_DIR="${STATE_DIR:-/var/lib/erp-slots}"
BOOT_UNIT="${BOOT_UNIT:-/etc/systemd/system/erp-slots-reconcile.service}"
DOCKER_ROOT="${DOCKER_ROOT:-/var/lib/docker}"
SPARE_DISK_MB="${SPARE_DISK_MB:-4000}"   # erp-slots.sh wants this much free after the image has arrived
UNIT=erp-slots-run

fail() { echo "FATAL: $*" >&2; exit 1; }
# </dev/null: this script arrives on stdin, and a command that reads it would eat the rest.
as_root() { sudo "$@" < /dev/null 2> /dev/null; }
active() { as_root systemctl is-active --quiet "$UNIT"; }

case "${1:-}" in
    make-room)
        needed="$((${2:?size in MB is required} + SPARE_DISK_MB))"
        ! active || fail "an earlier run is still changing the slots on this server"
        kept="$(as_root sh -c 'cat "$0"/blue/image "$0"/green/image' "$STATE_DIR")"
        # Without --force Docker also keeps every image a container uses, so a rollback stays possible.
        while read -r image; do
            [ -n "$image" ] || continue
            grep -qxF "$image" <<< "$kept" || as_root docker image rm "$image" > /dev/null || true
        done <<< "$(as_root docker image ls --format '{{.Repository}}:{{.Tag}}' sah-erp)"
        free="$(as_root df -Pm "$DOCKER_ROOT" | awk 'NR == 2 { print $4 }')"
        [ "${free:-0}" -ge "$needed" ] || fail "${free:-0} MB of disk free, $needed needed for the release image. Nothing was changed."
        echo "✓ ${free} MB of disk free, $needed needed"
        ;;
    start)
        domain="${2:?domain is required}"
        shift 2
        ! active || fail "an earlier run is still changing the slots on this server"
        as_root install -d -m 700 "$STATE_DIR" || fail "$STATE_DIR could not be created"
        as_root rm -f "$STATE_DIR/run.log" "$STATE_DIR/run.status"

        # A reboot in the middle of a switch must not leave the site without background jobs.
        unit_file="$(mktemp)"
        cat > "$unit_file" <<UNIT_FILE
[Unit]
Description=Repair the ERP slots after a reboot
Requires=docker.service
After=docker.service nginx.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment=PUBLIC_DOMAIN=$domain
ExecStart=$ERP_SLOTS reconcile

[Install]
WantedBy=multi-user.target
UNIT_FILE
        as_root install -m 644 "$unit_file" "$BOOT_UNIT" && as_root systemctl daemon-reload \
            && as_root systemctl enable --quiet "$(basename "$BOOT_UNIT")" || fail "the repair at boot could not be set up. Nothing was changed."
        rm -f "$unit_file"

        # The status is written last, so a run that was killed has none.
        # shellcheck disable=SC2016
        as_root systemd-run --quiet --collect --unit="$UNIT" --setenv=PUBLIC_DOMAIN="$domain" \
            bash -c 'dir="$1"; shift; "$@" > "$dir/run.log" 2>&1; echo "$?" > "$dir/run.status"' _ "$STATE_DIR" "$ERP_SLOTS" "$@" \
            || fail "the run could not be started. Nothing was changed."
        ;;
    poll)
        # Asked first: a run that ends in between has its status by the time that is read.
        active && state=running || state=lost
        status="$(as_root cat "$STATE_DIR/run.status")"
        as_root tail -n "+${2:?line is required}" "$STATE_DIR/run.log"
        echo "@status ${status:-$state}"
        ;;
    *) fail "usage: $0 make-room|start|poll" ;;
esac
