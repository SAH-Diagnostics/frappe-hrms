#!/bin/bash
# Sourced by every script on the runner that opens an SSH session to a box. Without these a session whose far
# end has died waits forever: ServerAlive gives up after four missed probes (about two minutes),
# ConnectTimeout bounds a box that does not answer at all.
# shellcheck disable=SC2034
SSH_LIVENESS_OPTS=(-o ConnectTimeout=20 -o ServerAliveInterval=30 -o ServerAliveCountMax=4)
