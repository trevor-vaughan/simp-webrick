# Rackup for the Puppet master on Puma: the same application the Passenger
# image runs, behind the middleware that takes the client's identity from
# Puma's TLS handshake and checks its certificate against the CRL.
require 'rack'

app = Rack::Builder.parse_file('/usr/share/puppet/server/config_master.ru')

require 'puppet/network/http/rack/peer_certificate'
use Puppet::Network::HTTP::Rack::PeerCertificate
run app
