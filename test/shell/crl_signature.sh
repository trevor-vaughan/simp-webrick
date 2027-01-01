#!/bin/bash
# Checks three functions of docker/master/ca-bootstrap.sh:
#   crl_signed_by_ca, against a CRL signed by the CA, one signed by a
#     different key under the same issuer name, and a file that is not a CRL;
#   crl_sleep_secs, the wait before the next CRL refresh, against CRLs with
#     different lifetimes;
#   refresh_crl_forever, the loop the entrypoints leave running, against
#     refreshes that fail.
#
# Run inside a master container by test/integration.sh:
#   bash -s < test/shell/crl_signature.sh
# Prints one "ok"/"not ok" line per check, then "done - N checks".
set -u
export PATH=/opt/puppetlabs/puppet/bin:$PATH

# shellcheck source=docker/master/ca-bootstrap.sh
source /usr/local/lib/ca-bootstrap.sh

checks=0
check() { # DESC EXPECTED_STATUS CMD...
    local desc="$1" want="$2" got=0
    shift 2
    "$@" || got=$?
    if [ "$got" -eq "$want" ]; then echo "ok - $desc"; else echo "not ok - $desc (status $got, want $want)"; fi
    checks=$(( checks + 1 ))
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work" || exit 2

# Two CAs with the same subject and different keys: issuer-name matching
# cannot tell their CRLs apart, only the signature can.
for ca in real impostor; do
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=Test CA" \
        -keyout "$ca.key" -out "$ca.crt" 2>/dev/null
done
: > index.txt
echo 01 > crlnumber
printf '[ca]\ndefault_ca=x\n[x]\ndatabase=index.txt\ncrlnumber=crlnumber\ndefault_md=sha256\ndefault_crl_days=1\n' > ca.cnf
openssl ca -config ca.cnf -gencrl -keyfile real.key -cert real.crt -out real.crl 2>/dev/null
openssl ca -config ca.cnf -gencrl -keyfile impostor.key -cert impostor.crt -out impostor.crl 2>/dev/null
echo "not a CRL" > garbage.crl

check "a CRL signed by the CA is accepted"                    0 crl_signed_by_ca real.crl real.crt
check "a CRL signed by another key under the CA's name is refused" 1 crl_signed_by_ca impostor.crl real.crt
check "that CRL is refused for its signer, not for being malformed" 0 crl_signed_by_ca impostor.crl impostor.crt
check "a file that is not a CRL is refused"                   1 crl_signed_by_ca garbage.crl real.crt
check "a missing file is refused"                             1 crl_signed_by_ca absent.crl real.crt

# crl_sleep_secs reads the installed CRL: half its remaining life, kept between
# a minute and a day, and an hour when it cannot tell.
PUPPET_SSL="$work/ssl"
mkdir -p "$PUPPET_SSL/ca"
install_crl() { # OPENSSL_CA_LIFETIME_OPTION...
    openssl ca -config ca.cnf -gencrl -keyfile real.key -cert real.crt "$@" \
        -out "$PUPPET_SSL/ca/ca_crl.pem" 2>/dev/null
}
sleep_between() { # LOW HIGH
    local secs
    secs=$(crl_sleep_secs)
    [ "$secs" -ge "$1" ] && [ "$secs" -le "$2" ]
}

check "with no CRL installed the next refresh is in an hour"        0 sleep_between 3600 3600
cp garbage.crl "$PUPPET_SSL/ca/ca_crl.pem"
check "with an unreadable CRL the next refresh is in an hour"       0 sleep_between 3600 3600
install_crl -crlhours 4
check "a CRL is refreshed after half its remaining life"            0 sleep_between 7190 7200
install_crl -crldays 30
check "a long-lived CRL is refreshed within a day"                  0 sleep_between 86400 86400
install_crl -crlsec 90
check "a CRL about to expire is refreshed no sooner than a minute"  0 sleep_between 60 60
install_crl -crlsec 1
sleep 2
check "an expired CRL is retried in a minute"                       0 sleep_between 60 60

# refresh_crl_forever under the entrypoints' shell options, with the waits and
# the refresh itself replaced: two refreshes fail, the third succeeds, and the
# fourth ends the loop so that this script can go on.
trace=$(
    set -euo pipefail
    calls=0
    sleep() { printf 'sleep %s,' "$1"; }
    crl_sleep_secs() { echo 1800; }
    refresh_crl() {
        calls=$(( calls + 1 ))
        printf 'refresh,'
        if [ "$calls" -eq 4 ]; then exit 0; fi
        [ "$calls" -eq 3 ]
    }
    refresh_crl_forever
)
check "a failed refresh is retried every minute, and a good one waits for the next CRL" 0 \
    test "$trace" = "sleep 1800,refresh,sleep 60,refresh,sleep 60,refresh,sleep 1800,refresh,"

echo "done - $checks checks"
