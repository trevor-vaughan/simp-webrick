require 'puppet/network/http'
require 'puppet/network/http/webrick'

#
# @api private
class Puppet::Network::Server
  attr_reader :address, :port

  def initialize(address, port)
    @port = port
    @address = address
    @http_server = Puppet::Network::HTTP::WEBrick.new

    @listening = false

    # Make sure we have all of the directories we need to function.
    Puppet.settings.use(:main, :ssl, :application)
  end

  def listening?
    @listening
  end

  def start
    raise _("Cannot listen -- already listening.") if listening?
    @listening = true
    @http_server.listen(address, port)
  end

  def stop
    raise _("Cannot unlisten -- not currently listening.") unless listening?
    @http_server.unlisten
    @listening = false
  end

  # Pick up the certificate, key and CRL now on disk.
  def reload
    raise _("Cannot reload -- not currently listening.") unless listening?
    begin
      @http_server.reload(address, port)
    ensure
      # A reload that fails after closing the old listener leaves none.
      @listening = @http_server.listening?
    end
  end

  # Returns nil if the server is still running after limit seconds.
  def wait_for_shutdown(limit = nil)
    @http_server.wait_for_shutdown(limit)
  end
end
