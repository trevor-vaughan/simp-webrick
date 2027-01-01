#!/bin/bash
# Checks the default, daemonized start of puppet_server, which every other
# test avoids with --no-daemonize: the command must return while a detached
# server keeps running, the pidfile must name that server, and SIGUSR2 must
# make it reopen its log file, which is how a rotated log gets written again.
#
# Run as root inside the WEBrick container by test/integration.sh:
#   bash -s < test/shell/daemonized_start.sh
# Prints one "ok"/"not ok" line per check, then "done - N checks".
set -u

checks=0
# After a failed check, the end of $out (what the command under test printed)
# follows as "# " lines: the scratch files do not outlive this script.
check() { # DESC GOT WANT
    if [ "$2" = "$3" ]; then
        echo "ok - $1"
    else
        echo "not ok - $1 (got '$2', want '$3')"
        if [ -r "${out:-}" ]; then tail -n 15 "$out" | sed 's/^/# /'; fi
    fi
    checks=$(( checks + 1 ))
}

# A spare port and scratch directories keep this clear of the running master.
port=8998
work=$(mktemp -d)
chmod 755 "$work"
# The server would otherwise outlive a failed run and hold $port.
trap 'pkill -f -- "--serverport $port"; rm -rf "$work"' EXIT
out="$work/out"
pidfile="$work/run/daemon.pid"
# The server creates the new log file itself after a rotation, so the
# directory, not only the file, has to belong to the user it runs as.
mkdir "$work/logs"
chown puppet "$work/logs"
log="$work/logs/master.log"
touch "$log"

# wait_until COMMAND...: retry for up to 30 seconds.
wait_until() {
    for _ in $(seq 1 30); do
        "$@" && return 0
        sleep 1
    done
    return 1
}

rc=0
timeout 40 /usr/share/puppet_webrick/puppet_server \
    --certname puppet.webrick.localdomain \
    --confdir /etc/puppetlabs/puppet --codedir /etc/puppetlabs/code \
    --vardir "$work/var" --logdir "$work/log" --rundir "$work/run" \
    --pidfile "$pidfile" --serverport "$port" --logdest "$log" > "$out" 2>&1 || rc=$?
check "the command returns once the server is in the background" "$rc" "0"

wait_until curl -sk -o /dev/null "https://localhost:${port}/"
# "none" where there is no pidfile, so that the checks below cannot pass by
# comparing one empty string with another.
pid=$(cat "$pidfile" 2>/dev/null) || pid=none
serving=$(pgrep -f -- "--serverport $port" | tr '\n' ' ')
check "the pidfile names the only server process" "$pid " "$serving"
check "the server leads its own session" "$(ps -o sid= -p "$pid" | tr -d ' ')" "$pid"
check "the server runs as the puppet user" "$(ps -o user= -p "$pid")" "puppet"

# Rotate the log the way logrotate does: move it aside, then signal.
mv "$log" "$log.1"
kill -USR2 "$pid"
wait_until test -e "$log"
check "SIGUSR2 creates the log file again" "$(test -f "$log" && echo created)" "created"

kill -TERM "$pid"
server_gone() { ! kill -0 "$pid" 2>/dev/null; }
wait_until server_gone
check "the server stops when told to" "$(pgrep -f -- "--serverport $port" | wc -l)" "0"
check "what it logs after SIGUSR2 goes to the new file" "$(grep -c 'Caught TERM' "$log")" "1"
check "the rotated file gets nothing more" "$(grep -c 'Caught TERM' "$log.1")" "0"
check "the pidfile is removed on the way out" "$(test -e "$pidfile" || echo removed)" "removed"

echo "done - $checks checks"
