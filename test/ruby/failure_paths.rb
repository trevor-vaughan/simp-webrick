# Checks a path that a running stack never takes: a reload that leaves the
# standalone server without a listener.
#
# Run inside the master container by test/integration.sh:
#   ruby - < test/ruby/failure_paths.rb
# Prints one "ok"/"not ok" line per check, then "done - N checks".
$LOAD_PATH.unshift('/usr/share/puppet_webrick/lib')
require 'puppet'
require 'puppet/network/http'
require 'puppet/webrick_server/daemon'

Puppet.initialize_settings([])
Puppet::Util::Log.level = :crit # the code under test logs its failures; keep them out of the check output

checks = 0
check = lambda do |desc, ok|
  puts "#{ok ? 'ok' : 'not ok'} - #{desc}"
  checks += 1
end

# ── Daemon#reload ────────────────────────────────────────────────────────────
Server = Struct.new(:listening) do
  def reload
    raise 'no CRL'
  end

  def listening?
    listening
  end
end

pidfile = Object.new
daemon = Puppet::WebrickServer::Daemon.new(pidfile)

daemon.server = Server.new(true)
survived = begin
  daemon.reload
  true
rescue SystemExit
  false
end
check.call('a failed reload that left the old listener up does not exit', survived)

daemon.server = Server.new(false)
status = begin
  daemon.reload
  nil
rescue SystemExit => e
  e.status
end
check.call('a failed reload that left no listener exits 1', status == 1)

puts "done - #{checks} checks"
