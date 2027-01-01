# Checks that a master serving a request offers one long-lived TLS context for
# the connections it makes (to PuppetDB, for one), so that those connections
# can be kept open and reused, and that the context follows the files on disk.
# Puppet's default builds a new context, from the files, for every connection.
#
# Works on a copy of the master's own ssl directory.
#
# Run inside the Passenger master container by test/integration.sh:
#   ruby - < test/ruby/server_ssl_context.rb
# Prints one "ok"/"not ok" line per check, then "done - N checks".
$LOAD_PATH.unshift('/usr/share/puppet_webrick/lib')
require 'fileutils'
require 'tmpdir'
require 'puppet'
require 'rack'
require 'rack/mock_request'
require 'puppet/network/http/rack'

checks = 0
check = lambda do |desc, ok|
  puts "#{ok ? 'ok' : 'not ok'} - #{desc}"
  checks += 1
end

scratch = Dir.mktmpdir
at_exit { FileUtils.remove_entry(scratch) }
ssldir = File.join(scratch, 'ssl')
Puppet.initialize_settings(['--confdir', '/etc/puppetlabs/puppet', '--ssldir', ssldir])
Puppet::Util::Log.level = :crit # failed loads are logged; keep them out of the check output

# What a request sees as the context for its outgoing connections.  Looking
# it up without certificates would run Puppet's default, which raises.
during_request = lambda do |look_up: true|
  seen = nil
  rest = Puppet::Network::HTTP::RackREST.new
  rest.register([Puppet::Network::HTTP::Route.path(%r{^/probe$}).get(lambda do |_request, response|
    seen = Puppet.lookup(:ssl_context) if look_up
    response.respond_with(200, 'text/plain', 'ok')
  end)])
  rack_response = Rack::Response.new
  rest.process(Rack::Request.new(Rack::MockRequest.env_for('/probe', input: '')), rack_response)
  [rack_response.status, seen]
end

status, _seen = during_request.call(look_up: false)
check.call('without certificates a request is still served', status == 200)
check.call('without certificates no context is offered', Puppet::Network::HTTP::Handler.ssl_context.nil?)

FileUtils.cp_r('/etc/puppetlabs/puppet/ssl', ssldir, preserve: true)
first = Puppet::Network::HTTP::Handler.ssl_context
check.call('the context is loaded once the certificates are there', first.is_a?(Puppet::SSL::SSLContext))
check.call('it carries the server certificate', first&.client_cert&.subject.to_s.include?(Puppet[:certname]))
check.call('a request sees that context', during_request.call == [200, first])
check.call('the next request sees the same object', during_request.call.last.equal?(first))

# A CRL refresh replaces the file by rename.
crl = Puppet[:hostcrl]
FileUtils.cp(crl, "#{crl}.new", preserve: true)
File.rename("#{crl}.new", crl)
second = Puppet::Network::HTTP::Handler.ssl_context
check.call('a replaced CRL gives a new context', second.is_a?(Puppet::SSL::SSLContext) && !second.equal?(first))
check.call('which is then kept', Puppet::Network::HTTP::Handler.ssl_context.equal?(second))

File.write(crl, 'not a CRL')
check.call('a CRL that cannot be loaded leaves the previous context in use',
           Puppet::Network::HTTP::Handler.ssl_context.equal?(second))

puts "done - #{checks} checks"
