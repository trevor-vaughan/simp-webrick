#!/bin/bash
# Bootstrap OpenVoxDB TLS certificates from the Go CA via HTTP.
#
# The stock OpenVoxDB ssl.sh uses openssl s_client to submit CSRs, but
# our Go CA returns HTTP 201 (not 200) for PUT certificate_request.
# ssl.sh only accepts 200, so it loops forever.  This script provisions
# the certs via curl directly against the Go CA's HTTPS port, then ssl.sh
# (20-configure-ssl.sh) sees they already exist and skips.

set -euo pipefail

# The enrolment itself is shared with the master images.
# shellcheck source=docker/ca-enrol.sh
source /usr/local/lib/ca-enrol.sh

# Use the same env vars that ssl.sh expects
CERTNAME="${CERTNAME:-${HOSTNAME}}"
SSLDIR="${SSLDIR:-/opt/puppetlabs/server/data/puppetdb/certs}"

# PUPPET_CA_URL is the Go CA's host:port; it serves TLS.
# Set via docker-compose environment or default to puppet-ca:8140.
CA_URL="https://${PUPPET_CA_URL:-puppet-ca:8140}"

CERTDIR="${SSLDIR}/certs"
PRIVKEYDIR="${SSLDIR}/private_keys"
CSRDIR="${SSLDIR}/certificate_requests"
CERTFILE="${CERTDIR}/${CERTNAME}.pem"
PRIVKEYFILE="${PRIVKEYDIR}/${CERTNAME}.pem"
PK8FILE="${PRIVKEYDIR}/server.private_key.pk8"

# The PKCS8 key is the last artifact this script writes, so its presence is the
# only proof that an earlier run finished.  A signed cert alone is not: a run
# interrupted after the download still owes the symlinks and the PKCS8 key.
if [ -s "${PK8FILE}" ]; then
    echo "($0) Bootstrap already complete (${PK8FILE} exists) — skipping."
    exit 0
fi

echo "($0) Bootstrapping TLS certs for ${CERTNAME} from ${CA_URL}"

mkdir -p "${CERTDIR}" "${PRIVKEYDIR}" "${CSRDIR}"

if [ -s "${CERTFILE}" ]; then
    echo "($0) Signed cert already present at ${CERTFILE}; finishing an interrupted bootstrap."
fi

# Fetch the CA certificate and CRL, and get this container a signed certificate.
ca_enrol "${CA_URL}" "${CERTNAME}" "${PRIVKEYFILE}" "${CERTFILE}" \
    "${CERTDIR}/ca.pem" "${SSLDIR}/crl.pem" "${CSRDIR}/${CERTNAME}.pem"

# Create canonical symlinks expected by jetty.ini
(cd "${CERTDIR}" && ln -sf "${CERTNAME}.pem" server.crt)
(cd "${PRIVKEYDIR}" && ln -sf "${CERTNAME}.pem" server.key)

# Fix permissions (match what ssl.sh does).  The image runs as an unprivileged
# user and ships ${SSLDIR} owned by root, so only touch what this user owns:
# chmod on anything else fails and would abort the bootstrap.
find "${SSLDIR}/." -user "$(id -u)" -type d -exec chmod u=rwx,g=,o= -- {} +
find "${SSLDIR}/." -user "$(id -u)" -type f -exec chmod u=rw,g=,o= -- {} +

# Convert private key to PKCS8 DER for Java
openssl pkcs8 -topk8 -nocrypt -inform PEM -outform DER \
    -in "${PRIVKEYFILE}" \
    -out "${PK8FILE}"
chmod u=rw,g=,o= "${PK8FILE}"

echo "($0) Certificate bootstrap complete."
