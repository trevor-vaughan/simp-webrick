#!/bin/bash
# Checks how docker/openvoxdb/bootstrap-certs.sh resumes and fails, using this
# container's own name (the CA already holds its certificate) and scratch
# certificate directories:
#   - a run interrupted after the certificate arrived is finished;
#   - a finished bootstrap is left alone;
#   - a key left by a run that timed out picks up the certificate signed since;
#   - a certificate issued to another key stops it, and nothing marks it done;
#   - with no key, its new request is rejected and it says how to recover;
#   - with no CA answering, it gives up and names the address it tried.
#
# Run inside the OpenVoxDB container by test/integration.sh:
#   bash -s < test/shell/openvoxdb_bootstrap.sh
# Prints one "ok"/"not ok" line per check, then "done - N checks".
set -u

script=/container-entrypoint.d/15-bootstrap-certs.sh
real=${SSLDIR:-/opt/puppetlabs/server/data/puppetdb/certs}
name=${CERTNAME:-${HOSTNAME}}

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

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

bootstrap() { # NAME
    out="$work/$1.out"
    SSLDIR="$work/$1" bash "$script" > "$out" 2>&1
}

mkdir -p "$work/interrupted/certs" "$work/interrupted/private_keys"
cp "$real/certs/$name.pem" "$work/interrupted/certs/"
cp "$real/private_keys/$name.pem" "$work/interrupted/private_keys/"
rc=0
bootstrap interrupted || rc=$?
check "a run interrupted after the certificate arrived succeeds" "$rc" "0"
check "it says it is finishing an interrupted bootstrap" \
    "$(grep -c 'finishing an interrupted bootstrap' "$work/interrupted.out")" "1"
check "it links server.crt to the certificate" \
    "$(readlink "$work/interrupted/certs/server.crt")" "$name.pem"
check "it links server.key to the key" \
    "$(readlink "$work/interrupted/private_keys/server.key")" "$name.pem"
check "it writes the PKCS8 key" \
    "$(test -s "$work/interrupted/private_keys/server.private_key.pk8" && echo yes)" "yes"

rc=0
bootstrap interrupted || rc=$?
check "a second run succeeds" "$rc" "0"
check "it finds the bootstrap already complete" \
    "$(grep -c 'Bootstrap already complete' "$work/interrupted.out")" "1"

mkdir -p "$work/resumed/private_keys"
cp "$real/private_keys/$name.pem" "$work/resumed/private_keys/"
rc=0
bootstrap resumed || rc=$?
check "a run that finds its own key succeeds" "$rc" "0"
check "it picks up the certificate already issued to that key" \
    "$(grep -c 'requested by an earlier start' "$work/resumed.out")" "1"
check "the certificate it fetched is this container's" \
    "$(openssl x509 -in "$work/resumed/certs/$name.pem" -noout -fingerprint 2>&1)" \
    "$(openssl x509 -in "$real/certs/$name.pem" -noout -fingerprint 2>&1)"

mkdir -p "$work/other/private_keys"
openssl genrsa -out "$work/other/private_keys/$name.pem" 2048 2>/dev/null
rc=0
bootstrap other || rc=$?
check "a certificate issued to another key stops the bootstrap" "$rc" "1"
check "the error says how to recover" \
    "$(grep -c "DELETE .*/puppet-ca/v1/certificate_status/$name" "$work/other.out")" "1"
check "the mismatched certificate is not kept" \
    "$(test -e "$work/other/certs/$name.pem" || echo gone)" "gone"
check "nothing marks the bootstrap as complete" \
    "$(test -e "$work/other/private_keys/server.private_key.pk8" || echo absent)" "absent"

rc=0
bootstrap fresh || rc=$?
check "a request for a name the CA has already certified stops the bootstrap" "$rc" "1"
check "the rejection says how to recover" \
    "$(grep -c "DELETE .*/puppet-ca/v1/certificate_status/$name" "$work/fresh.out")" "1"

# Nothing listens on port 1.  The wait is 150 tries two seconds apart; only
# the pause between them is skipped here, through a function the script's
# shell inherits.
rc=0
out="$work/unreachable.out"
(
    # shellcheck disable=SC2317  # called by the script, through export -f
    sleep() { :; }
    export -f sleep
    PUPPET_CA_URL=localhost:1 bootstrap unreachable
) || rc=$?
check "a CA that never answers stops the bootstrap" "$rc" "1"
check "the error names the address it tried" \
    "$(grep -c 'Go CA at https://localhost:1 did not answer' "$work/unreachable.out")" "1"

echo "done - $checks checks"
