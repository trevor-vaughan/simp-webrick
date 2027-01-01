require 'puppet/daemon'

module Puppet::WebrickServer
  class FakeAgent
    def run(args=nil)
      #noop
    end
  end

  class Daemon < Puppet::Daemon
    # Seconds between checks for signals stored by set_signal_traps.
    SIGNAL_CHECK_INTERVAL = 1

    attr_accessor :server

    def initialize(pidfile, scheduler = Puppet::Scheduler::Scheduler.new())
      super(FakeAgent.new, pidfile, scheduler)
    end

    # SIGUSR1.  A failed reload leaves the current listener in service.
    def reload
      server.reload
      Puppet.notice _("Reloaded the server certificate, key and CRL")
    rescue => detail
      if server.listening?
        Puppet.log_exception(detail, _("Could not reload the server certificate, key and CRL; still using the previous ones: %{detail}") % { detail: detail })
      else
        # The old listener was already closed when the new one failed to start.
        # Exit non-zero so a supervisor restarts the master instead of leaving a
        # process that serves nothing.
        Puppet.log_exception(detail, _("Could not start a new listener after closing the old one; exiting: %{detail}") % { detail: detail })
        exit(1)
      end
    end

    # SIGHUP.  Puppet::Daemon re-executes the process here, but this one may have
    # dropped root since it started and could not read its configuration again.
    def restart
      reload
    end

    def stop(args = {:exit => true})
      Puppet::Application.stop!
      server.stop if server.listening?

      super(args)
    end

    def start
      create_pidfile
      server.start
      until server.wait_for_shutdown(SIGNAL_CHECK_INTERVAL)
        while method = @signals.shift
          Puppet.notice _("Processing %{signal_action}") % { signal_action: method }
          send(method)
        end
      end
    end
  end
end
