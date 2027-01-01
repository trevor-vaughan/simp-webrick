#!/bin/bash
# Checks what puppet_server does when it is started as root: it must end up
# running as the puppet user, hand that user a regular log file, refuse a
# --logdest that is a symbolic or hard link, since following one would give
# the puppet user a file of root's choosing, and refuse to run at all when the
# user it should become does not exist.
#
# Run as root inside the WEBrick container by test/integration.sh:
#   bash -s < test/shell/root_startup.sh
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
port=8999
work=$(mktemp -d)
chmod 755 "$work"
trap 'rm -rf "$work"' EXIT
out="$work/out"

server() { # LOGDEST [OPTION...]
    timeout 40 /usr/share/puppet_webrick/puppet_server --no-daemonize \
        --certname puppet.webrick.localdomain \
        --confdir /etc/puppetlabs/puppet --codedir /etc/puppetlabs/code \
        --vardir "$work/var" --logdir "$work/log" --rundir "$work/run" \
        --serverport "$port" --logdest "$1" "${@:2}"
}

touch "$work/master.log"
server "$work/master.log" > "$work/out" 2>&1 &
pid=$!
for _ in $(seq 1 30); do
    curl -sk -o /dev/null "https://localhost:${port}/" && break
    sleep 1
done
users=$(ps -eo user=,args= | awk -v p="--serverport $port" 'index($0, p) && !/timeout/ { print $1 }' | sort -u | tr '\n' ' ')
check "the server runs as the puppet user" "$users" "puppet "
check "a regular log file is handed to the puppet user" "$(stat -c %U "$work/master.log")" "puppet"
# $pid is the shell running server(), which does not pass a signal on to the
# server; stop the server itself, or it would outlive this script on $port.
pkill -f -- "--serverport $port"
wait "$pid"
for _ in $(seq 1 10); do
    pgrep -f -- "--serverport $port" > /dev/null || break
    sleep 1
done
check "the server stops when told to" "$(pgrep -f -- "--serverport $port" | wc -l)" "0"

echo secret > "$work/target"
ln -s "$work/target" "$work/link.log"
rc=0
server "$work/link.log" > "$work/out" 2>&1 || rc=$?
check "a symbolic link as --logdest stops the server" "$rc" "39"
check "the link's target still belongs to root" "$(stat -c %U "$work/target")" "root"

echo secret > "$work/target2"
ln "$work/target2" "$work/hard.log"
rc=0
server "$work/hard.log" > "$work/out" 2>&1 || rc=$?
check "a hard link as --logdest stops the server" "$rc" "39"
check "the hard-linked file still belongs to root" "$(stat -c %U "$work/target2")" "root"

rc=0
server "$work/nouser.log" --user nosuchuser > "$work/out" 2>&1 || rc=$?
check "a service user that does not exist stops the server" "$rc" "74"
check "nothing is left serving as root" "$(pgrep -f -- "--serverport $port" | wc -l)" "0"

echo "done - $checks checks"
