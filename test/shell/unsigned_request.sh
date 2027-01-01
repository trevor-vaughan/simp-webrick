#!/bin/bash
# Checks what a container's certificate bootstrap does with a request the CA
# does not sign by itself: docker/master/ca-bootstrap.sh in a master
# container, docker/openvoxdb/bootstrap-certs.sh in the OpenVoxDB container.
# The request is made under $UNSIGNED_NAME, a name off the CA's autosign
# allowlist, in a scratch certificate directory that survives between phases.
#
# test/integration.sh runs it as each $PHASE in turn:
#   waiting  the first start gives up, says how to sign the request, and keeps
#            its key;
#   pending  a restart before anyone has signed does the same, with that key;
#   signed   a restart after an administrator has signed (the caller does that
#            in between) picks the certificate up with that key.
# and once more, under another name, as:
#   midwait  a start whose request is signed while it waits (the caller does
#            that meanwhile) finishes without a restart.
#
#   PHASE=<phase> UNSIGNED_NAME=<name> bash -s < test/shell/unsigned_request.sh
# Prints one "ok"/"not ok" line per check, then "done - N checks".
set -u
export PATH=/opt/puppetlabs/puppet/bin:$PATH

name=${UNSIGNED_NAME:?}
dir=/tmp/unsigned-request-$name
key=$dir/private_keys/$name.pem
cert=$dir/certs/$name.pem
out=$dir.out

checks=0
# After a failed check, the end of $out (what the command under test printed)
# follows as "# " lines: the next phase overwrites that file.
check() { # DESC GOT WANT
    if [ "$2" = "$3" ]; then
        echo "ok - $1"
    else
        echo "not ok - $1 (got '$2', want '$3')"
        if [ -r "${out:-}" ]; then tail -n 15 "$out" | sed 's/^/# /'; fi
    fi
    checks=$(( checks + 1 ))
}

# Both scripts wait 60 seconds for a signature, in 30 tries two seconds apart.
# Except in the midwait phase, which needs the time, only the pause between
# tries is skipped here; every try reaches the CA.
pause() { if [ "$PHASE" = midwait ]; then command sleep "$@"; fi; }
if [ -r /usr/local/lib/ca-bootstrap.sh ]; then
    # shellcheck source=docker/master/ca-bootstrap.sh
    source /usr/local/lib/ca-bootstrap.sh
    start() {
        (
            sleep() { pause "$@"; }
            FQDN=$name
            PUPPET_SSL=$dir
            CA_CERT=$dir/ca/ca_crt.pem
            bootstrap_certs
        )
    }
else
    start() {
        (
            # shellcheck disable=SC2317  # called by the script, through export -f
            sleep() { pause "$@"; }
            export -f sleep pause
            export PHASE
            SSLDIR=$dir CERTNAME=$name bash /container-entrypoint.d/15-bootstrap-certs.sh
        )
    }
fi

gives_up() { # PHASE
    local rc=0
    start > "$dir.out" 2>&1 || rc=$?
    check "$1: an unsigned request stops the start" "$rc" "1"
    check "$1: the error says which request to sign and how" \
        "$(grep -cF "{\"certnames\":[\"$name\"]}" "$dir.out")" "1"
    check "$1: no certificate file is left behind" \
        "$(test -e "$cert" || echo absent)" "absent"
    check "$1: the key the request was made with is kept" \
        "$(test -s "$key" && echo kept)" "kept"
}

case ${PHASE:?} in
    waiting)
        rm -rf "$dir" "$dir.out" "$dir.key"
        gives_up waiting
        sha256sum < "$key" > "$dir.key"
        ;;
    pending)
        gives_up pending
        check "pending: it kept the key the request was made with" \
            "$(sha256sum < "$key")" "$(cat "$dir.key")"
        ;;
    signed)
        rc=0
        start > "$dir.out" 2>&1 || rc=$?
        check "signed: the start succeeds" "$rc" "0"
        check "signed: it picks the certificate up instead of asking again" \
            "$(grep -c 'requested by an earlier' "$dir.out")" "1"
        check "signed: it kept the key the request was made with" \
            "$(sha256sum < "$key")" "$(cat "$dir.key")"
        check "signed: the certificate belongs to that key" \
            "$(openssl x509 -in "$cert" -noout -pubkey 2>&1)" \
            "$(openssl pkey -in "$key" -pubout 2>&1)"
        rm -rf "$dir" "$dir.out" "$dir.key"
        ;;
    midwait)
        rm -rf "$dir" "$dir.out"
        rc=0
        start > "$dir.out" 2>&1 || rc=$?
        check "midwait: the start succeeds" "$rc" "0"
        check "midwait: it got the certificate while waiting, not from an earlier start" \
            "$(grep -c "cert obtained for $name\.\$" "$dir.out")" "1"
        check "midwait: the certificate belongs to its key" \
            "$(openssl x509 -in "$cert" -noout -pubkey 2>&1)" \
            "$(openssl pkey -in "$key" -pubout 2>&1)"
        rm -rf "$dir" "$dir.out"
        ;;
    *)
        check "PHASE names a phase of this script" "$PHASE" "waiting, pending, signed or midwait"
        ;;
esac

echo "done - $checks checks"
