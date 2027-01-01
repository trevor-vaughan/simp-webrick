#!/bin/bash
# Entrypoint for the Puma Puppet master container.
# Bootstraps the master's TLS certificate from the Go CA service, then starts
# Puma.  Runs entirely as the puppet user.  Arguments are passed on to puma.

set -euo pipefail

export PATH=/opt/puppetlabs/puppet/bin:$PATH

# shellcheck source=docker/master/ca-bootstrap.sh
source /usr/local/lib/ca-bootstrap.sh

echo "=== Puppet Master (Puma) Bootstrap ==="
echo "  FQDN : ${FQDN}"
echo "  CA   : ${CA_URL}"

# The application reads its certificate name from puppet.conf.
puppet config set certname "${FQDN}" --section main --confdir /etc/puppetlabs/puppet

bootstrap_certs

refresh_crl_forever &

echo "Starting Puma..."
export PUPPET_FQDN="${FQDN}"
exec puma --config /usr/share/puppet/server/puma.rb "$@"
