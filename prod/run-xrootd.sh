#!/bin/sh
# Container entrypoint for the xrootd proxy (Dockerfile.prod).
#
# xrootd writes its main log to a file on the host bind mount, because fail2ban
# and logrotate read it there and it outlives the container. That left
# `podman logs xrootd-proxy` nearly empty (issue #14). So this script also
# copies that file, from the point this container started, to the container's
# stdout, where `podman logs` reads.

# xrootd puts the instance name (-n rohan) into the -l path, so the log it
# writes is /var/log/xrootd/rohan/xrootd.log, not /var/log/xrootd/xrootd.log.
LOG_ARG=/var/log/xrootd/xrootd.log
LOG_FILE=/var/log/xrootd/rohan/xrootd.log

# Note how long the log is now, so podman logs starts at this container's first
# line instead of replaying old runs. 0 if the file doesn't exist yet.
START_SIZE=$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)

# Follow the log in the background:
#   -c +N  start at byte N (1-based), i.e. just past what was already there
#   -F     keep following by name, and reopen it if it is missing at first or
#          truncated by logrotate (copytruncate in logrotate-dtn.conf)
tail -c "+$((START_SIZE + 1))" -F "$LOG_FILE" &

# Replace this shell with xrootd, so xrootd is PID 1 and gets podman's stop
# signal directly, as before. tail stays running beside it and ends with the
# container. -k fifo: xrootd doesn't rotate the log itself; logrotate does.
exec /usr/bin/xrootd \
    -l "$LOG_ARG" \
    -c /etc/xrootd/xrootd-rohan.cfg \
    -k fifo \
    -s /var/run/xrootd/xrootd-rohan.pid \
    -n rohan
