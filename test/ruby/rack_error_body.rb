# Checks that an unhandled exception in the Rack master is answered with a
# generic 500 that does not repeat the exception message or its backtrace.
#
# Run inside the master container by test/integration.sh:
#   ruby - < test/ruby/rack_error_body.rb
# Prints one "ok"/"not ok" line per check, then "done - N checks".
$LOAD_PATH.unshift('/usr/share/puppet_webrick/lib')
require 'puppet'
require 'rack'
require 'rack/mock_request'
require 'puppet/network/http/rack'

Puppet.initialize_settings([])
Puppet::Util::Log.level = :crit # the handler logs the exception; keep it out of the check output

checks = 0
check = lambda do |desc, ok|
  puts "#{ok ? 'ok' : 'not ok'} - #{desc}"
  checks += 1
end

marker = 'MARKER-do-not-leak'
Puppet::Network::HTTP::RackREST.class_eval do
  define_method(:process) { |_request, _response| raise marker }
end

status, _headers, body = Puppet::Network::HTTP::Rack.new.call(
  Rack::MockRequest.env_for('/puppet/v3/node/x?environment=production')
)
text = +''
body.each { |chunk| text << chunk }

check.call('an unhandled exception is answered with 500', status == 500)
check.call('the body does not repeat the exception message', !text.include?(marker))
check.call('the body carries no backtrace', !text.include?('Backtrace') && !text.include?('.rb:'))
check.call('the body says Internal Server Error', text.include?('Internal Server Error'))

puts "done - #{checks} checks"
