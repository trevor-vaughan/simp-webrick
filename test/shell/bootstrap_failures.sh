#!/bin/bash
# Checks how bootstrap_certs from docker/master/ca-bootstrap.sh treats a
# private key left behind by an earlier start, using this master's own name
# (the CA already holds its certificate) and a scratch SSL directory:
#   - with the key that certificate was issued to, it picks the certificate up;
#   - with any other key, it stops, says how to recover, and keeps nothing;
#   - with no key, its new request is rejected and it says how to recover;
#   - with no CA answering, it gives up and names the address it tried;
#   - with a CA certificate on disk that is not the CA's, it trusts nothing the
#     CA sends, at enrolment and at a CRL refresh.
#
# Run inside the Passenger master container by test/integration.sh:
#   bash -s < test/shell/bootstrap_failures.sh
# Prints one "ok"/"not ok" line per check, then "done - N checks".
set -u
export PATH=/opt/puppetlabs/puppet/bin:$PATH

# shellcheck source=docker/master/ca-bootstrap.sh
source /usr/local/lib/ca-bootstrap.sh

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

real_ssl=${PUPPET_SSL}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# bootstrap_certs exits its shell on failure, so each run gets its own.
bootstrap_with_key() { # NAME KEYFILE
    PUPPET_SSL="$work/$1"
    CA_CERT="${PUPPET_SSL}/ca/ca_crt.pem"
    mkdir -p "${PUPPET_SSL}/private_keys"
    cp "$2" "${PUPPET_SSL}/private_keys/${FQDN}.pem"
    out="$work/$1.out"
    ( bootstrap_certs ) > "$out" 2>&1
}

rc=0
bootstrap_with_key same "${real_ssl}/private_keys/${FQDN}.pem" || rc=$?
check "a start that finds its own key succeeds" "$rc" "0"
check "it picks up the certificate already issued to that key" \
    "$(grep -c 'requested by an earlier start' "$work/same.out")" "1"
check "the certificate it fetched is this master's" \
    "$(openssl x509 -in "$work/same/certs/${FQDN}.pem" -noout -fingerprint 2>&1)" \
    "$(openssl x509 -in "${real_ssl}/certs/${FQDN}.pem" -noout -fingerprint 2>&1)"

openssl genrsa -out "$work/other.key" 2048 2>/dev/null
rc=0
bootstrap_with_key other "$work/other.key" || rc=$?
check "a certificate issued to another key stops the start" "$rc" "1"
check "the error says how to recover" \
    "$(grep -c "DELETE .*/puppet-ca/v1/certificate_status/${FQDN}" "$work/other.out")" "1"
check "the mismatched certificate is not kept" \
    "$(ls "$work/other/certs")" ""

rc=0
PUPPET_SSL="$work/fresh"
CA_CERT="${PUPPET_SSL}/ca/ca_crt.pem"
out="$work/fresh.out"
( bootstrap_certs ) > "$out" 2>&1 || rc=$?
check "a request for a name the CA has already certified stops the start" "$rc" "1"
check "the rejection says how to recover" \
    "$(grep -c "DELETE .*/puppet-ca/v1/certificate_status/${FQDN}" "$work/fresh.out")" "1"

# Nothing listens on port 1.  The wait is 150 tries two seconds apart; only
# the pause between them is skipped here.
rc=0
PUPPET_SSL="$work/unreachable"
CA_CERT="${PUPPET_SSL}/ca/ca_crt.pem"
out="$work/unreachable.out"
( CA_URL=https://localhost:1; sleep() { :; }; bootstrap_certs ) > "$out" 2>&1 || rc=$?
check "a CA that never answers stops the start" "$rc" "1"
check "the error names the address it tried" \
    "$(grep -c 'Go CA at https://localhost:1 did not answer' "$work/unreachable.out")" "1"

# The CA certificate on disk is the trust anchor.  With one that is not the
# CA's, nothing the CA sends may be accepted, and the file must stay as it is.
rc=0
PUPPET_SSL="$work/impostor"
CA_CERT="${PUPPET_SSL}/ca/ca_crt.pem"
mkdir -p "${PUPPET_SSL}/ca"
openssl req -x509 -newkey rsa:2048 -nodes -subj "/CN=Not the CA" -days 1 \
    -keyout "$work/impostor.key" -out "${CA_CERT}" 2>/dev/null
impostor_sum=$(sha256sum < "${CA_CERT}")
out="$work/impostor.out"
( bootstrap_certs ) > "$out" 2>&1 || rc=$?
check "a CA certificate that is not the CA's stops the start" "$rc" "1"
check "the error says the CRL could not be downloaded" \
    "$(grep -c 'Could not download the CRL' "$out")" "1"
check "the CA certificate on disk is not replaced" "$(sha256sum < "${CA_CERT}")" "$impostor_sum"
check "no CRL, key or certificate is accepted" \
    "$(find "${PUPPET_SSL}" -type f ! -path "${CA_CERT}")" ""

echo "current CRL" > "${PUPPET_SSL}/ca/ca_crl.pem"
rc=0
out="$work/impostor-refresh.out"
refresh_crl > "$out" 2>&1 || rc=$?
check "a CRL refresh against that certificate fails" "$rc" "1"
check "it says it is keeping the current CRL" "$(grep -c 'keeping the current CRL' "$out")" "1"
check "the current CRL is left in place" "$(cat "${PUPPET_SSL}/ca/ca_crl.pem")" "current CRL"
check "the download it refused is not left behind" "$(ls "${PUPPET_SSL}/ca")" "$(printf 'ca_crl.pem\nca_crt.pem')"

# A refresh installs the new CRL with the owner and mode of the current one, so
# with the current one gone it has nothing to install.
PUPPET_SSL="$work/uninstallable"
CA_CERT="${real_ssl}/ca/ca_crt.pem"
mkdir -p "${PUPPET_SSL}/ca"
rc=0
out="$work/uninstallable.out"
refresh_crl > "$out" 2>&1 || rc=$?
check "a CRL refresh that cannot install the new CRL fails" "$rc" "1"
check "it says the new CRL could not be installed" "$(grep -c 'could not install the new CRL' "$out")" "1"
check "the download it could not install is not left behind" "$(ls "${PUPPET_SSL}/ca")" ""

# The web server reads the CRL only when it is told to reload.  kill is
# replaced here because the real one would signal this container's web server.
PUPPET_SSL="$work/unreloadable"
mkdir -p "${PUPPET_SSL}/ca"
echo "current CRL" > "${PUPPET_SSL}/ca/ca_crl.pem"
rc=0
out="$work/unreloadable.out"
( kill() { return 1; }; refresh_crl ) > "$out" 2>&1 || rc=$?
check "a CRL refresh that cannot reload the web server fails" "$rc" "1"
check "it says the CRL is installed but not loaded" \
    "$(grep -c 'new CRL installed but reloading the web server' "$out")" "1"
check "the new CRL is the CA's" \
    "$(crl_signed_by_ca "${PUPPET_SSL}/ca/ca_crl.pem" "${CA_CERT}" && echo signed)" "signed"

echo "done - $checks checks"
