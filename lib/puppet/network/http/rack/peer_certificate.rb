require 'openssl'
require 'puppet/ssl'
require 'puppet/x509'

# Rack middleware for an application server that terminates TLS itself and
# hands over the peer's certificate from the handshake, as Puma does in
# env['puma.peercert'].
#
# It is the only source of client identity in that setup: whatever identity a
# client sent in headers is removed, and the certificate's is put where
# Puppet::Network::HTTP::RackREST reads it.  Before that the certificate is
# verified against the CA certificate and CRL on disk, because such a server
# checks the chain during the handshake but cannot check revocation.  The files
# are read again when they change, so a refreshed CRL needs no restart.
class Puppet::Network::HTTP::Rack::PeerCertificate
  PEER_CERTIFICATE = 'puma.peercert'.freeze

  # Raises Puppet::Error if the CA certificate or the CRL cannot be loaded: a
  # server that cannot check its clients must not start.
  def initialize(app)
    @app = app
    @files = [Puppet[:localcacert], Puppet[:hostcrl]]
    @loaded_from = file_states
    @store = load_store
  end

  def call(env)
    identity_keys.each { |key| env.delete(key) }

    if (certificate = env[PEER_CERTIFICATE])
      store = current_store
      unless store.verify(certificate)
        Puppet.warning _("Refused the client certificate of %{subject}: %{reason}") % { subject: certificate.subject.to_utf8, reason: store.error_string }
        return [403, { 'content-type' => 'text/plain' }, [_("Forbidden: the client certificate did not verify: %{reason}") % { reason: store.error_string }]]
      end

      env['SSL_CLIENT_CERT'] = certificate.to_pem
      env[Puppet[:ssl_client_header]] = certificate.subject.to_s(OpenSSL::X509::Name::RFC2253)
      env[Puppet[:ssl_client_verify_header]] = 'SUCCESS'
    end

    @app.call(env)
  end

  private

  # Everything RackREST would take a client's identity from.
  def identity_keys
    ['SSL_CLIENT_CERT', 'HTTP_X_SSL_CLIENT_CERT', Puppet[:ssl_client_header], Puppet[:ssl_client_verify_header]]
  end

  # The store for the files now on disk.  Files that changed but cannot be
  # loaded leave the previous store in force, the way a failed reload leaves the
  # standalone server's listener: revocations already known keep being honoured.
  def current_store
    states = file_states
    unless states == @loaded_from
      @loaded_from = states
      begin
        @store = load_store
        Puppet.notice _("Loaded the CA certificate and CRL again after a change on disk")
      rescue Puppet::Error, OpenSSL::OpenSSLError => detail
        Puppet.log_exception(detail, _("Could not load the changed CA certificate and CRL; still using the previous ones: %{detail}") % { detail: detail })
      end
    end
    @store
  end

  def load_store
    provider = Puppet::X509::CertProvider.new
    revocation = Puppet[:certificate_revocation]
    Puppet::SSL::SSLProvider.new.create_root_context(
      cacerts: provider.load_cacerts(required: true),
      crls: revocation ? provider.load_crls(required: true) : [],
      revocation: revocation
    ).store
  end

  # What identifies a file's contents without reading them; the CRL refresh
  # replaces its file by rename, which changes the inode.
  def file_states
    @files.map do |file|
      stat = File.stat(file)
      [stat.ino, stat.mtime, stat.size]
    rescue SystemCallError
      nil
    end
  end
end
