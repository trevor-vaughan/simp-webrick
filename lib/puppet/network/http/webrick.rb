require 'webrick'
require 'webrick/https'
require 'puppet/network/http/webrick/rest'
require 'thread'

require 'puppet/ssl/certificate'
require 'puppet/ssl/certificate_revocation_list'
require 'puppet/ssl/configuration'

class Puppet::Network::HTTP::WEBrick
  CIPHERS = "EDH+CAMELLIA:EDH+aRSA:EECDH+aRSA+AESGCM:EECDH+aRSA+SHA384:EECDH+aRSA+SHA256:EECDH:+CAMELLIA256:+AES256:+CAMELLIA128:+AES128:+SSLv3:!aNULL:!eNULL:!LOW:!3DES:!MD5:!EXP:!PSK:!DSS:!RC4:!SEED:!IDEA:!ECDSA:kEDH:CAMELLIA256-SHA:AES256-SHA:CAMELLIA128-SHA:AES128-SHA"

  def initialize
    @listening = false
  end

  def listen(address, port)
    @server = create_server(address, port)

    @server.mount('/', Puppet::Network::HTTP::WEBrickREST)

    raise _("WEBrick server is already listening") if @listening
    @listening = true
    @thread = Thread.new do
      @server.start do |sock|
        timeout = 10.0
        if ! IO.select([sock],nil,nil,timeout)
          raise _("Client did not send data within %{timeout} seconds of connecting") % { timeout: ("%.1f") % timeout }
        end
        sock.accept
        @server.run(sock)
      end
    end
    sleep 0.1 until @server.status == :Running
  end

  def unlisten
    raise _("WEBrick server is not listening") unless @listening
    @server.shutdown
    wait_for_shutdown
    @server = nil
    @listening = false
  end

  # Replace the listener with one built from the certificate, key and CRL now on
  # disk.  A running SSL context cannot be changed, and it would keep accepting
  # certificates revoked since it was built.
  def reload(address, port)
    raise _("WEBrick server is not listening") unless @listening

    # Raises while the current listener is still untouched if the files on disk
    # are unusable.
    Puppet::SSL::Host.reset
    setup_ssl

    # The old server drains on its own thread: waiting for it here would let one
    # stalled client keep the port closed.
    retiring = @server
    retiring.shutdown
    sleep 0.01 until retiring.listeners.empty?
    @listening = false
    listen(address, port)
  end

  def listening?
    @listening
  end

  # Returns nil if the server is still running after limit seconds.
  def wait_for_shutdown(limit = nil)
    @thread.join(limit)
  end

  # @api private
  def create_server(address, port)
    arguments = {:BindAddress => address, :Port => port, :DoNotReverseLookup => true}
    arguments.merge!(setup_logger)
    arguments.merge!(setup_ssl)

    BasicSocket.do_not_reverse_lookup = true

    server = WEBrick::HTTPServer.new(arguments)
    server.ssl_context.ciphers = CIPHERS
    server.ssl_context.min_version = OpenSSL::SSL::TLS1_2_VERSION
    server
  end

  # Configure our http log file.
  def setup_logger
    # Make sure the settings are all ready for us.
    Puppet.settings.use(:main, :ssl, :application)

    file = Puppet[:serverhttplog]

    # open the log manually to prevent file descriptor leak
    # webrick logged strings may contain UTF-8
    file_io = ::File.open(file, "a+:UTF-8")
    file_io.sync = true
    if defined?(Fcntl::FD_CLOEXEC)
      file_io.fcntl(Fcntl::F_SETFD, Fcntl::FD_CLOEXEC)
    end

    args = [file_io]
    args << WEBrick::Log::DEBUG if Puppet::Util::Log.level == :debug

    logger = WEBrick::Log.new(*args)
    return :Logger => logger, :AccessLog => [
      [logger, WEBrick::AccessLog::COMMON_LOG_FORMAT ],
      [logger, WEBrick::AccessLog::REFERER_LOG_FORMAT ]
    ]
  end

  # Add all of the ssl cert information.
  def setup_ssl
    results = {}

    host = Puppet::SSL::Host.localhost

    raise Puppet::Error, _("Could not find a certificate for %{host} in %{certdir}, or the CA certificate at %{localcacert}. This server is not a certificate authority: obtain both from the CA service before starting it.") % { host: host.name, certdir: Puppet[:certdir], localcacert: Puppet[:localcacert] } unless host.certificate

    results[:SSLPrivateKey] = host.key.content
    results[:SSLCertificate] = host.certificate.content
    results[:SSLStartImmediately] = false
    results[:SSLEnable] = true

    results[:SSLCACertificateFile] = ssl_configuration.ca_auth_file
    results[:SSLVerifyClient] = OpenSSL::SSL::VERIFY_PEER

    results[:SSLCertificateStore] = host.ssl_store

    results
  end

  private

  def ssl_configuration
    @ssl_configuration ||= Puppet::SSL::Configuration.new(
      Puppet[:localcacert],
      :ca_auth_file  => Puppet[:ssl_server_ca_auth])
  end
end
