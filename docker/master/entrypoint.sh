#!/bin/bash
# Entrypoint for the Puppet master container.
# Bootstraps the master's TLS certificate from the Go CA service,
# then starts Apache + Passenger.

set -euo pipefail

export PATH=/opt/puppetlabs/puppet/bin:$PATH

# shellcheck source=docker/master/ca-bootstrap.sh
source /usr/local/lib/ca-bootstrap.sh

echo "=== Puppet Master Bootstrap ==="
echo "  FQDN : ${FQDN}"
echo "  CA   : ${CA_URL}"

# Ensure puppet.conf certname matches the TLS cert CN.  In compose the
# container hostname is the FQDN so facter gets it right; in k8s the pod
# hostname differs, causing the Rack app to look for the wrong cert file.
puppet config set certname "${FQDN}"

# Ensure the FQDN resolves locally.  In compose the container hostname IS the
# FQDN; in k8s the pod hostname differs, so we add a /etc/hosts entry.
grep -qF "${FQDN}" /etc/hosts || echo "127.0.0.1 ${FQDN}" >> /etc/hosts

bootstrap_certs

# ── PuppetDB configuration (conditional) ─────────────────────────────────────
if [ -n "${OPENVOXDB_HOST:-}" ]; then
    _DB_PORT="${OPENVOXDB_PORT:-8081}"
    cat > /etc/puppetlabs/puppet/puppetdb.conf <<EOF
[main]
server_urls = https://${OPENVOXDB_HOST}:${_DB_PORT}
EOF

    cat > /etc/puppetlabs/puppet/routes.yaml <<EOF
---
master:
  facts:
    terminus: puppetdb
    cache: yaml
EOF

    chown puppet:puppet /etc/puppetlabs/puppet/puppetdb.conf \
                        /etc/puppetlabs/puppet/routes.yaml
    echo "PuppetDB configured: https://${OPENVOXDB_HOST}:${_DB_PORT}"
fi

# ── Configure Apache ──────────────────────────────────────────────────────────
sed -i -e "s/__FQDN__/${FQDN}/g" \
       -e "s/__CA_HOST__/${CA_HOST}/g" \
       -e "s/__CA_PORT__/${CA_PORT}/g" \
       /etc/httpd/conf.d/puppet_apache.conf

refresh_crl_forever &

echo "Starting Apache..."
exec /usr/sbin/httpd -D FOREGROUND
