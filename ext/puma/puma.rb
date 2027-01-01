# Puma configuration for the Puppet master.
#
# Puma terminates TLS itself and serves agents directly, so instances can sit
# behind a plain TCP load balancer.  PUPPET_FQDN, set by the entrypoint, names
# the certificate to serve with.
require 'etc'

fqdn = ENV.fetch('PUPPET_FQDN')
ssldir = '/etc/puppetlabs/puppet/ssl'

# Puppet's compiler is not thread-safe, so each worker process serves one
# request at a time and concurrency comes from the number of workers.  Idle
# keep-alive connections wait in Puma's reactor, not in a worker.
threads 1, 1

# queue_requests stays at its default, on.  Off, a worker would accept a
# connection only when it is free, which shares long requests out better; but
# a client that connects and sends nothing would then hold a worker, and it
# can do that before it has presented a certificate.
workers Integer(ENV.fetch('PUPPET_SERVER_WORKERS') { Etc.nprocessors })

# Load Puppet and the application once, before forking, so workers share that
# memory and a broken configuration stops the server instead of every worker.
preload_app!

environment 'production'
rackup '/usr/share/puppet/server/config.ru'

# A client must present a certificate issued by the CA to complete the
# handshake; nothing reaches the application without one.  Puma cannot check
# revocation, which the application does for each request
# (Puppet::Network::HTTP::Rack::PeerCertificate).
ssl_bind '0.0.0.0', 8140,
         cert: "#{ssldir}/certs/#{fqdn}.pem",
         key: "#{ssldir}/private_keys/#{fqdn}.pem",
         ca: "#{ssldir}/certs/ca.pem",
         verify_mode: 'force_peer',
         no_tlsv1: true,
         no_tlsv1_1: true
