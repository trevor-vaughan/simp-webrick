# Checks what a failed reload leaves behind: whether Puppet::Network::HTTP::WEBrick
# still has a listener, and that Puppet::Network::Server takes its listening
# state from it.  The daemon exits when no listener is left
# (test/ruby/failure_paths.rb); this is where it learns whether one is.
#
# Run inside the WEBrick master container, the image with the webrick gem, by
# test/integration.sh:
#   ruby - < test/ruby/server_reload.rb
# Prints one "ok"/"not ok" line per check, then "done - N checks".
$LOAD_PATH.unshift('/usr/share/puppet_webrick/lib')
require 'puppet'
require 'puppet/network/server'
require 'tmpdir'

# The master's own certificate files and data directory, and scratch log and
# run directories that keep the listener below out of the running master's.
scratch = Dir.mktmpdir
at_exit { FileUtils.remove_entry(scratch) }
Puppet.initialize_settings(['--confdir', '/etc/puppetlabs/puppet',
                            '--vardir', '/opt/puppetlabs/server/data/puppetmaster',
                            '--logdir', File.join(scratch, 'log'), '--rundir', File.join(scratch, 'run')])
require 'puppet/master_defaults' # the listener's own settings; they read others as they load
require 'simp/puppet_extensions' # as the standalone master loads it; Key needs its Base#ca?

checks = 0
check = lambda do |desc, ok|
  puts "#{ok ? 'ok' : 'not ok'} - #{desc}"
  checks += 1
end

# Stands in for Puppet::Network::HTTP::WEBrick after a reload that failed.
FailedReload = Struct.new(:listening) do
  def reload(_address, _port)
    raise 'no CRL'
  end

  def listening?
    listening
  end
end

server_after_failed_reload = lambda do |listener_left|
  server = Puppet::Network::Server.new('127.0.0.1', 0)
  server.instance_variable_set(:@http_server, FailedReload.new(listener_left))
  server.instance_variable_set(:@listening, true)
  begin
    server.reload
  rescue RuntimeError
    # the failure itself is the daemon's to report
  end
  server.listening?
end
check.call('after a failed reload that closed the listener, the server reports none', server_after_failed_reload.call(false) == false)
check.call('after a failed reload that kept the listener, the server reports it', server_after_failed_reload.call(true) == true)

# The real listener, on a port of the kernel's choosing, with this master's own
# certificate, key and CRL.
require 'puppet/network/http/webrick'
reload_failing_in = lambda do |step|
  http = Puppet::Network::HTTP::WEBrick.new
  http.listen('127.0.0.1', 0)
  http.define_singleton_method(step) { |*| raise 'injected failure' }
  raised = begin
    http.reload('127.0.0.1', 0)
    false
  rescue RuntimeError => e
    e.message == 'injected failure'
  end
  left = http.listening?
  http.unlisten if left
  [raised, left]
end
# setup_ssl runs before the old listener is touched; create_server after it has gone.
check.call('a reload that cannot read its TLS files keeps the listener it had', reload_failing_in.call(:setup_ssl) == [true, true])
check.call('a reload that cannot open a new listener reports that none is left', reload_failing_in.call(:create_server) == [true, false])

puts "done - #{checks} checks"
