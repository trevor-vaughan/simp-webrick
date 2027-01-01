# Checks paths that a running stack never takes: an HTTP connection that fails
# before it starts, a reload that leaves the standalone server without a
# listener, and a private key protected by a password file.
#
# Run inside the master container by test/integration.sh:
#   ruby - < test/ruby/failure_paths.rb
# Prints one "ok"/"not ok" line per check, then "done - N checks".
$LOAD_PATH.unshift('/usr/share/puppet_webrick/lib')
require 'puppet'
require 'puppet/network/http'
require 'puppet/network/http/nocache_pool'
require 'puppet/webrick_server/daemon'
require 'simp/puppet_extensions' # as the standalone master loads it; Key needs its Base#ca?
require 'puppet/ssl/host'
require 'tmpdir'

Puppet.initialize_settings([])
Puppet::Util::Log.level = :crit # the code under test logs its failures; keep them out of the check output

checks = 0
check = lambda do |desc, ok|
  puts "#{ok ? 'ok' : 'not ok'} - #{desc}"
  checks += 1
end

# ── NoCachePool#with_connection ──────────────────────────────────────────────
Connection = Struct.new(:started, :finished) do
  def started?
    started
  end

  def finish
    self.finished = true
  end
end

pool_for = lambda do |connection|
  factory = Object.new
  factory.define_singleton_method(:create_connection) { |_site| connection }
  pool = Puppet::Network::HTTP::NoCachePool.new(factory)
  pool.define_singleton_method(:start) { |_site, _verifier, _http| nil }
  pool
end

unstarted = Connection.new(false, false)
raised = begin
  pool_for.call(unstarted).with_connection('site', nil) { |_http| raise IOError, 'no route' }
  nil
rescue IOError => e
  e.message
end
check.call('an error on a connection that never started reaches the caller', raised == 'no route')
check.call('a connection that never started is not closed', !unstarted.finished)

started = Connection.new(true, false)
check.call('the block\'s value is returned', pool_for.call(started).with_connection('site', nil) { |_http| :answer } == :answer)
check.call('a started connection is closed afterwards', started.finished)

failing = Connection.new(true, false)
raised = begin
  pool_for.call(failing).with_connection('site', nil) { |_http| raise IOError, 'reset' }
  nil
rescue IOError => e
  e.message
end
check.call('an error on a started connection reaches the caller and the connection is closed',
           raised == 'reset' && failing.finished)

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

# ── Key#to_s with a password file ────────────────────────────────────────────
Dir.mktmpdir do |dir|
  passfile = File.join(dir, 'pass')
  File.write(passfile, 'correct horse')
  Puppet[:keylength] = 2048
  key = Puppet::SSL::Key.new('roundtrip.example')
  key.password_file = passfile
  key.generate
  pem = key.to_s
  keyfile = File.join(dir, 'key.pem')
  File.write(keyfile, pem)
  check.call('a key with a password file is written encrypted with AES-256', pem.include?('DEK-Info: AES-256-CBC'))

  reread = Puppet::SSL::Key.new('roundtrip.example')
  reread.password_file = passfile
  reread.read(keyfile)
  check.call('it is read back with the same password', reread.content.public_key.to_pem == key.content.public_key.to_pem)

  File.write(passfile, 'wrong')
  wrong = Puppet::SSL::Key.new('roundtrip.example')
  wrong.password_file = passfile
  refused = begin
    wrong.read(keyfile)
    false
  rescue OpenSSL::PKey::PKeyError
    true
  end
  check.call('it is not read back with another password', refused)
end

puts "done - #{checks} checks"
