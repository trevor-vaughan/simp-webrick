require 'puppet/util/platform'

module Puppet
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
end
