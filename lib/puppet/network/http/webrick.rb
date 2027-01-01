require 'webrick'
require 'webrick/https'
require 'puppet/network/http/webrick/rest'
require 'thread'

require 'puppet/ssl'
require 'puppet/x509'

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

  # The listener's TLS settings, from the key, certificate, CA certificate and
  # CRL on disk.  Puppet loads and checks them: all must be present (the CRL
  # unless certificate_revocation is false), the certificate must match the
  # key, and it must verify against the CA and the CRL.
  def setup_ssl
    begin
      context = Puppet::SSL::SSLProvider.new.load_context(
        password: Puppet::X509::CertProvider.new.load_private_key_password)
    rescue Puppet::Error => detail
      raise Puppet::Error, _("%{detail}. This server is not a certificate authority: obtain its key and certificate, the CA certificate and the CRL from the CA service before starting it.") % { detail: detail }
    end

    {
      :SSLEnable => true,
      :SSLStartImmediately => false,
      :SSLPrivateKey => context.private_key,
      :SSLCertificate => context.client_cert,
      :SSLCACertificateFile => Puppet[:localcacert],
      :SSLCertificateStore => context.store,
      # A client need not present a certificate, but one it does present must
      # verify against the store.
      :SSLVerifyClient => OpenSSL::SSL::VERIFY_PEER,
    }
  end
end
