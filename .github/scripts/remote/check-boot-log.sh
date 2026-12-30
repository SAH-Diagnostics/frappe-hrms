#!/usr/bin/env bash
#
# Refuse a deploy to a host whose frappe boot log would not survive a reboot (VC-891).
#
# deploy-docker-app.sh pipes this to the target box before it touches the checkout, the
# installed .env or the running stack, so a host that fails keeps all three.
#
# The frappe container logs to journald. Two things can make that useless or harmful:
#   * no journald socket: Docker will not start a container whose log driver it cannot reach;
#   * a volatile journal: it lives in memory, and a reboot erases it.
#
# The second is tested by writing an entry and reading it back from the on-disk journal. Testing
# for /var/log/journal is not enough: a host switched to Storage=volatile keeps the directory and
# its old files.
#
# The output lands in a public Actions log, and sudo and journalctl errors can carry the host
# name, so a failure names the command that failed and never prints its error.
#
# $1 is the uploaded env file of the release being deployed. It holds secrets, so a refused deploy
# deletes it instead of leaving it in the deploy user's home. JOURNAL_SOCKET, JOURNAL_DIR and
# MARKER_INTERVAL are overridable for the tests.
set -uo pipefail

ENV_FILE="${1:?ENV_FILE is required}"
JOURNAL_SOCKET="${JOURNAL_SOCKET:-/run/systemd/journal/socket}"
JOURNAL_DIR="${JOURNAL_DIR:-/var/log/journal}"
MARKER_INTERVAL="${MARKER_INTERVAL:-2}"

trap '[ "$?" -eq 0 ] || rm -f -- "$ENV_FILE"' EXIT

# </dev/null: this script arrives on stdin, and a command that reads it would eat the rest.
as_root() { timeout 30 sudo "$@" < /dev/null 2> /dev/null; }

if [ ! -r "$ENV_FILE" ]; then
    echo "FATAL: $ENV_FILE is not readable, so the log driver is unknown." >&2
    echo "The running stack, its checkout and its .env were left as they were." >&2
    exit 1
fi

if ! grep -qx 'FRAPPE_LOG_DRIVER=journald' "$ENV_FILE"; then
    echo "The frappe container does not log to journald; no journal to check."
    exit 0
fi

if [ ! -S "$JOURNAL_SOCKET" ]; then
    echo "FATAL: .env sets FRAPPE_LOG_DRIVER=journald but this host has no journald socket." >&2
    echo "The running stack, its checkout and its .env were left as they were." >&2
    exit 1
fi

marker="boot-log-check-$(date +%s)-$$-$RANDOM"
if [ ! -d "$JOURNAL_DIR" ]; then
    reason="$JOURNAL_DIR does not exist, so the journal is only in memory"
elif ! as_root logger -t erp-deploy "$marker"; then
    reason="'sudo logger' failed, so no test entry could be written"
else
    for _ in 1 2 3; do
        as_root journalctl --sync
        if entries="$(as_root journalctl -D "$JOURNAL_DIR" -t erp-deploy --since "-10min" -o cat --no-pager)"; then
            reason="a test entry did not reach $JOURNAL_DIR, so the journal looks to be only in memory"
        else
            reason="'sudo journalctl -D $JOURNAL_DIR' failed or found nothing"
        fi
        if grep -qxF "$marker" <<< "$entries"; then
            echo "✓ the journal is stored on disk; the frappe boot log survives a reboot"
            exit 0
        fi
        sleep "$MARKER_INTERVAL"
    done
fi

echo "FATAL: could not confirm that the frappe boot log would survive a reboot of this host:" >&2
echo "$reason." >&2
echo "If the journal is only in memory, fix it on the box, then deploy again:" >&2
echo "  sudo mkdir -p /var/log/journal" >&2
echo "  sudo systemd-tmpfiles --create --prefix /var/log/journal" >&2
echo "  sudo systemctl restart systemd-journald" >&2
echo "  sudo journalctl --flush" >&2
echo "If it still fails, check for a full disk, and for Storage=volatile or Storage=none in:" >&2
echo "  systemd-analyze cat-config systemd/journald.conf" >&2
echo "The running stack, its checkout and its .env were left as they were." >&2
exit 1
