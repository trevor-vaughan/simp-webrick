#!/bin/bash
# Entrypoint for the standalone WEBrick Puppet master container.
# Bootstraps the master's TLS certificate from the Go CA service, then starts
# puppet_server.  Runs entirely as the puppet user.  Arguments are passed on to
# puppet_server.

set -euo pipefail

export PATH=/opt/puppetlabs/puppet/bin:$PATH

# shellcheck source=docker/master/ca-bootstrap.sh
source /usr/local/lib/ca-bootstrap.sh

echo "=== Puppet Master (WEBrick) Bootstrap ==="
echo "  FQDN : ${FQDN}"
echo "  CA   : ${CA_URL}"

bootstrap_certs

refresh_crl_forever &

# Puppet defaults to paths under ~/.puppetlabs when it is not root.
echo "Starting puppet_server..."
exec /usr/share/puppet_webrick/puppet_server \
    --no-daemonize \
    --certname "${FQDN}" \
    --confdir /etc/puppetlabs/puppet \
    --codedir /etc/puppetlabs/code \
    --vardir  /opt/puppetlabs/server/data/puppetmaster \
    --logdir  /var/log/puppetlabs/puppetmaster \
    --rundir  /var/run/puppetlabs/puppetmaster \
    "$@"
