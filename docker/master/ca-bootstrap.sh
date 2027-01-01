#!/bin/bash
# Sourced by the master entrypoints (entrypoint.sh, entrypoint-webrick.sh,
# entrypoint-puma.sh).
# Gets this master's TLS certificate, the CA certificate and the CRL from the
# Go CA service, and keeps the CRL fresh.
#
# The masters run the web server as PID 1.  Apache and the standalone server
# reload on SIGUSR1, the default of CRL_RELOAD_SIGNAL; a server that reads a
# new CRL by itself sets it empty.

# shellcheck source=docker/ca-enrol.sh
source /usr/local/lib/ca-enrol.sh

CA_HOST="${PUPPET_CA_HOST:-puppet-ca}"
CA_PORT="${PUPPET_CA_PORT:-8140}"
CA_URL="https://${CA_HOST}:${CA_PORT}"

PUPPET_SSL=/etc/puppetlabs/puppet/ssl

# Every request to the CA is verified against this once it has been fetched.
CA_CERT="${PUPPET_SSL}/ca/ca_crt.pem"

# PUPPET_FQDN may be injected by Kubernetes deployments where the pod's
# kernel hostname (facter fqdn) differs from the desired SSL cert CN.
FQDN=${PUPPET_FQDN:-$(facter fqdn 2>/dev/null || hostname -f)}

# Fill PUPPET_SSL.  Exits the calling script with an explanation on failure.
bootstrap_certs() {
    # ── Directory structure ──────────────────────────────────────────────────────
    mkdir -p "${PUPPET_SSL}/ca" \
             "${PUPPET_SSL}/certs" \
             "${PUPPET_SSL}/private_keys" \
             "${PUPPET_SSL}/certificate_requests" \
             "${PUPPET_SSL}/public_keys"

    # Fetch the CA certificate and CRL, and get this master a signed certificate.
    ca_enrol "${CA_URL}" "${FQDN}" \
        "${PUPPET_SSL}/private_keys/${FQDN}.pem" \
        "${PUPPET_SSL}/certs/${FQDN}.pem" \
        "${CA_CERT}" \
        "${PUPPET_SSL}/ca/ca_crl.pem" \
        "${PUPPET_SSL}/certificate_requests/${FQDN}.pem" || exit 1

    # ── Permissions ──────────────────────────────────────────────────────────────
    # The puppet user needs to read the private key for PuppetDB mTLS connections
    # and manage the SSL directory structure.
    # A CA certificate the operator mounted read-only is theirs: it cannot be
    # given to the puppet user, and need not be, since it is only ever read.
    if [ -w "${CA_CERT}" ]; then
        chown -R puppet:puppet "${PUPPET_SSL}"
        chmod 644 "${CA_CERT}"
    else
        find "${PUPPET_SSL}" ! -path "${CA_CERT}" -exec chown puppet:puppet {} +
    fi
    chmod 750 "${PUPPET_SSL}/private_keys"
    chmod 640 "${PUPPET_SSL}/private_keys/${FQDN}.pem"
    chmod 644 "${PUPPET_SSL}/certs/${FQDN}.pem" \
               "${PUPPET_SSL}/ca/ca_crl.pem"

    # ── CA cert/CRL symlinks for puppet-agent and PuppetDB terminus ──────────────
    # puppet agent expects $ssldir/certs/ca.pem; PuppetDB terminus expects $ssldir/crl.pem
    ln -sf "${CA_CERT}" "${PUPPET_SSL}/certs/ca.pem"
    ln -sf "${PUPPET_SSL}/ca/ca_crl.pem" "${PUPPET_SSL}/crl.pem"
}

# ── Background CRL refresh ────────────────────────────────────────────────────
# Refresh the CRL from the Go CA based on the CRL's own nextUpdate field:
# sleep for half the remaining validity period so we always have a fresh CRL
# well before expiry, then gracefully reload the web server to pick up the new file.
crl_sleep_secs() {
    local NEXT_UPDATE NEXT_TS NOW_TS SECS_UNTIL HALF_LIFE
    NEXT_UPDATE=$(openssl crl -in "${PUPPET_SSL}/ca/ca_crl.pem" \
        -noout -nextupdate 2>/dev/null | sed 's/nextUpdate=//')
    if [ -z "${NEXT_UPDATE}" ]; then
        echo 3600; return
    fi
    NEXT_TS=$(date -d "${NEXT_UPDATE}" +%s 2>/dev/null) || { echo 3600; return; }
    NOW_TS=$(date +%s)
    SECS_UNTIL=$(( NEXT_TS - NOW_TS ))
    if [ "${SECS_UNTIL}" -le 0 ]; then
        echo 60; return   # Already expired – retry quickly
    fi
    HALF_LIFE=$(( SECS_UNTIL / 2 ))
    # Clamp: at least 60 s, at most 86400 s (1 day)
    if   [ "${HALF_LIFE}" -lt 60    ]; then echo 60
    elif [ "${HALF_LIFE}" -gt 86400 ]; then echo 86400
    else echo "${HALF_LIFE}"
    fi
}
# crl_signed_by_ca CRL_FILE CA_CERT_FILE
# Succeeds only if CRL_FILE is a CRL whose signature verifies against
# CA_CERT_FILE.  The exit status of "openssl crl -CAfile" cannot be used: before
# OpenSSL 3.3 it is 0 for a bad signature, and the openssl bundled with the
# agent, which is first on PATH here, is 3.0.  Only the "verify OK" line is
# reliable on every version.
crl_signed_by_ca() {
    openssl crl -in "$1" -CAfile "$2" -noout 2>&1 | grep -qx 'verify OK'
}

# Fetch a fresh CRL, check that the CA signed it, install it atomically and
# tell the web server to reload if it needs telling.  On any failure the current CRL stays in place and the reason
# goes to stderr, so stale revocation data is never silent.
refresh_crl() {
    local url="${CA_URL}/puppet-ca/v1/certificate_revocation_list/ca"
    local crl="${PUPPET_SSL}/ca/ca_crl.pem"
    local tmp
    if ! tmp=$(mktemp "${crl}.XXXXXX"); then
        echo "ERROR: CRL refresh: cannot create a temporary file next to ${crl}." >&2
        return 1
    fi
    if ! curl -sSf --max-time 30 --cacert "${CA_CERT}" "${url}" -o "${tmp}"; then
        echo "ERROR: CRL refresh: fetching ${url} failed; keeping the current CRL." >&2
        rm -f "${tmp}"
        return 1
    fi
    if ! crl_signed_by_ca "${tmp}" "${CA_CERT}"; then
        echo "ERROR: CRL refresh: ${url} did not return a CRL signed by the CA; keeping the current CRL." >&2
        rm -f "${tmp}"
        return 1
    fi
    # Checked explicitly: this function runs as an "until" condition, where
    # "set -e" does not apply.
    if ! { chown --reference="${crl}" "${tmp}" &&
           chmod --reference="${crl}" "${tmp}" &&
           mv -f "${tmp}" "${crl}"; }; then
        echo "ERROR: CRL refresh: could not install the new CRL at ${crl}; keeping the current CRL." >&2
        rm -f "${tmp}"
        return 1
    fi
    # USR1 is a graceful reload in both servers: active requests finish first.
    # (apachectl requires systemd, which is not available inside a container.)
    local signal=${CRL_RELOAD_SIGNAL-USR1}
    if [ -n "${signal}" ] && ! kill "-${signal}" 1; then
        echo "ERROR: CRL refresh: new CRL installed but reloading the web server (${signal} to PID 1) failed." >&2
        return 1
    fi
    echo "CRL refreshed at $(date -u +%FT%TZ)"
}
# Never returns; run it in the background.
refresh_crl_forever() {
    while true; do
        sleep "$(crl_sleep_secs)"
        # Retry quickly on failure rather than waiting out another half-life.
        until refresh_crl; do
            sleep 60
        done
    done
}
