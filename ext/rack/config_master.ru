# Master-specific config.ru

require 'rack'
require 'puppet/util/command_line'

# Set up the load path
$LOAD_PATH.unshift('/usr/share/puppet_webrick/lib')

# Set the process name
$0 = "puppet-master"

# Configure Puppet settings
ARGV.clear
ARGV << "--confdir" << "/etc/puppetlabs/puppet"
ARGV << "--vardir"  << "/opt/puppetlabs/server/data/puppetmaster"
ARGV << "--logdir"  << "/var/log/puppetlabs/puppetmaster"
ARGV << "--rundir"  << "/var/run/puppetlabs/puppetmaster"
ARGV << "--codedir" << "/etc/puppetlabs/code"

ARGV << "--no-daemonize"

# Initialize Puppet
require 'puppet'

# Puppet 8 pre-loads puppet/ssl/certificate and puppet/ssl/certificate_request
# via require_relative (absolute paths), bypassing our $LOAD_PATH prepend.
# Use `load` to force our custom versions to reopen those classes and add
# the Indirector support that the rest of this library depends on.
[
  'puppet/ssl/certificate',
  'puppet/ssl/certificate_request',
].each do |lib|
  load(File.join('/usr/share/puppet_webrick/lib', lib + '.rb'))
end

require 'puppet/ssl/host'
require 'puppet/network/http/rack'

# Initialize settings/logs
Puppet::Util::Log.newdestination(:console)
# Without the arguments Puppet would use the per-user defaults under
# ~/.puppetlabs and ignore /etc/puppetlabs entirely.
Puppet.initialize_settings(ARGV)

if ENV['OPENVOXDB_HOST']
  Puppet[:storeconfigs] = true
  Puppet[:storeconfigs_backend] = 'puppetdb'
  Puppet[:reports] = 'puppetdb'
  # Set facts terminus explicitly — routes.yaml uses the 'master:' section
  # but the Rack app runs in 'user' run_mode so routes.yaml is ignored.
  Puppet[:facts_terminus] = 'puppetdb'

  # Force-load the PuppetDB config now (while Puppet[:confdir] is correct)
  # and set server_urls explicitly via the underlying config hash.
  # Passenger workers inherit the cached config, avoiding the race where the
  # terminus lazily loads and sees the user-mode confdir default instead of
  # our --confdir override.
  require 'puppet/util/puppetdb'
  require 'puppet/util/puppetdb/config'
  _pdb_port = ENV['OPENVOXDB_PORT'] || '8081'
  _pdb_url  = "https://#{ENV['OPENVOXDB_HOST']}:#{_pdb_port}"
  Puppet::Util::Puppetdb.config.config[:server_urls] = [URI(_pdb_url)]
  Puppet.notice("PuppetDB terminus configured: #{_pdb_url}")
else
  # Without PuppetDB, use in-memory facts (the default 'facter' terminus
  # raises on save(); 'yaml' tries to write to unprepared dirs).
  Puppet[:facts_terminus] = 'memory'
end

# Puppet 8's scope.rb deep-freezes the facts hash during catalog compilation
# (scope.rb: setvar('facts', deep_freeze(hash), ...)).  Because the memory
# terminus stores the same Ruby object, the stored facts hash becomes frozen.
# Subsequent requests that call Puppet::Node::Facts#sanitize then fail with
# "can't modify frozen Hash".  Dup the values before sanitizing if frozen.
require 'puppet/node/facts'
Puppet::Node::Facts.prepend(Module.new do
  def sanitize
    @values = @values.dup if @values.frozen?
    super
  end
end)

# Ensure we are NOT a CA
Puppet::SSL::Host.ca_location = :none

# Puppet recognises its certificate extensions (pp_role, pp_cli_auth, ...) only
# once their OIDs are registered.  Unregistered, every client certificate
# appears to carry none: $trusted['extensions'] is empty and auth.conf
# "extensions" rules never match.
Puppet::SSL::Oids.register_puppet_oids
Puppet::SSL::Oids.load_custom_oid_file(Puppet[:trusted_oid_mapping_file])

# Load auth.conf now so that an unreadable or invalid file keeps the
# application from starting, with the reason in the web server's error log.
Puppet::Network::HTTP::API::Master::V3.authorization

run Puppet::Network::HTTP::Rack.new
