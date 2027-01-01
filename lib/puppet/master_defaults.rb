require 'puppet/util/platform'

module Puppet

  # Overrides for compatibility with Puppet 7+
  settings[:cadir] = File.join(settings[:ssldir], 'ca')

  # Default binding setup from the puppet 6 puppet.rb
  default_bindings = @context
    .instance_variable_get('@stack')
    .instance_variable_get('@default')
    .instance_variable_get('@bindings')

  default_bindings[:http_pool] = proc {
    require 'puppet/network/http'
    Puppet::Network::HTTP::NoCachePool.new
  }

  default_bindings[:ssl_host] = proc { Puppet::SSL::Host.localhost }

  default_bindings[:certificate_revocation] = proc { Puppet[:certificate_revocation] }

  settings.preferred_run_mode = 'server'

  settings.define_settings(:server,
    :serverhttplog => {
      :default => "$logdir/serverhttp.log",
      :type => :file,
      :owner => "service",
      :group => "service",
      :mode => "0660",
      :desc => "Where the puppet server web server saves its access log. This is
        only used when running a WEBrick puppet server. When puppet server is
        running under a Rack server like Passenger, that web server will have
        its own logging behavior."
    }
  )

  settings.define_settings(:ca,
    :caprivatedir => {
      :default => "$cadir/private",
      :type => :directory,
      :owner => "service",
      :group => "service",
      :mode => "0750",
      :desc => "Where the CA stores private certificate information."
    },
    :capass => {
      :default => "$caprivatedir/ca.pass",
      :type => :file,
      :owner => "service",
      :group => "service",
      :mode => "0640",
      :desc => "Where the CA stores the password for the private key."
    }
  )

  # Work around deprecation notices
  deprecated_settings_to_ignore = [
    :ssl_server_ca_auth
  ]

  deprecated_settings_to_ignore.each do |setting|
    settings.instance_variable_get('@deprecated_setting_names').delete(setting)
  end
end
