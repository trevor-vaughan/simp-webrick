# Checks Puppet::Network::HTTP::Rack::PeerCertificate, the middleware that
# gives the Rack application its client identity when the application server
# terminates TLS itself: the identity comes from the handshake only, a
# certificate must verify against the CA and the CRL now on disk, and a CRL
# that changes is picked up without a restart.
#
# Run inside the master container by test/integration.sh:
#   ruby - < test/ruby/peer_certificate.rb
# Prints one "ok"/"not ok" line per check, then "done - N checks".
$LOAD_PATH.unshift('/usr/share/puppet_webrick/lib')
require 'puppet'
require 'puppet/network/http/rack'
require 'puppet/network/http/rack/peer_certificate'
require 'tmpdir'

scratch = Dir.mktmpdir
at_exit { FileUtils.remove_entry(scratch) }
Puppet.initialize_settings(['--confdir', File.join(scratch, 'conf'), '--vardir', File.join(scratch, 'var')])
Puppet::Util::Log.level = :crit # the code under test logs its refusals; keep them out of the check output
Puppet[:localcacert] = File.join(scratch, 'ca.pem')
Puppet[:hostcrl] = File.join(scratch, 'crl.pem')

checks = 0
check = lambda do |desc, ok|
  puts "#{ok ? 'ok' : 'not ok'} - #{desc}"
  checks += 1
end

# ── A CA, certificates it issued, and its CRL ────────────────────────────────
serial = 0
issue = lambda do |cn, issuer_cert = nil, issuer_key = nil|
  key = OpenSSL::PKey::RSA.new(3072)
  cert = OpenSSL::X509::Certificate.new
  cert.version = 2
  cert.serial = (serial += 1)
  cert.subject = OpenSSL::X509::Name.new([['CN', cn]])
  cert.issuer = issuer_cert ? issuer_cert.subject : cert.subject
  cert.public_key = key.public_key
  cert.not_before = Time.now - 60
  cert.not_after = Time.now + 3600
  if issuer_cert.nil?
    extensions = OpenSSL::X509::ExtensionFactory.new(cert, cert)
    cert.add_extension(extensions.create_extension('basicConstraints', 'CA:TRUE', true))
    cert.add_extension(extensions.create_extension('keyUsage', 'keyCertSign,cRLSign', true))
  end
  cert.sign(issuer_key || key, OpenSSL::Digest.new('SHA256'))
  [cert, key]
end

crl_number = 0
# Replaces the CRL on disk, by rename as the CRL refresh does.
publish_crl = lambda do |ca_cert, ca_key, revoked|
  crl = OpenSSL::X509::CRL.new
  crl.version = 1
  crl.issuer = ca_cert.subject
  crl.last_update = Time.now - 60
  crl.next_update = Time.now + 3600
  revoked.each do |cert|
    entry = OpenSSL::X509::Revoked.new
    entry.serial = cert.serial
    entry.time = Time.now - 30
    crl.add_revoked(entry)
  end
  crl.add_extension(OpenSSL::X509::Extension.new('crlNumber', OpenSSL::ASN1::Integer(crl_number += 1)))
  crl.sign(ca_key, OpenSSL::Digest.new('SHA256'))
  File.write("#{Puppet[:hostcrl]}.new", crl.to_pem)
  File.rename("#{Puppet[:hostcrl]}.new", Puppet[:hostcrl])
end

ca_cert, ca_key = issue.call('Test CA')
node, = issue.call('node.example', ca_cert, ca_key)
other, = issue.call('other.example', ca_cert, ca_key)
revoked, = issue.call('revoked.example', ca_cert, ca_key)
stranger_ca, stranger_ca_key = issue.call('Test CA') # the same name, another key
stranger, = issue.call('node.example', stranger_ca, stranger_ca_key)
File.write(Puppet[:localcacert], ca_cert.to_pem)
publish_crl.call(ca_cert, ca_key, [revoked])

# The application records what it was given and answers 200.
seen = nil
app = lambda do |env|
  seen = env
  [200, {}, ['served']]
end
dn_header = Puppet[:ssl_client_header]
verify_header = Puppet[:ssl_client_verify_header]
request = lambda do |middleware, certificate, extra = {}|
  seen = nil
  env = { 'REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/' }.merge(extra)
  env['puma.peercert'] = certificate if certificate
  status, = middleware.call(env)
  status
end

middleware = Puppet::Network::HTTP::Rack::PeerCertificate.new(app)

# ── Identity comes from the handshake ────────────────────────────────────────
status = request.call(middleware, node)
check.call('a certificate the CA issued reaches the application', status == 200 && !seen.nil?)
check.call('the application is given that certificate',
           seen && OpenSSL::X509::Certificate.new(seen['SSL_CLIENT_CERT']).to_der == node.to_der)
check.call('it is given the certificate\'s subject', seen && seen[dn_header] == 'CN=node.example')
check.call('it is told the certificate verified', seen && seen[verify_header] == 'SUCCESS')

forged = { dn_header => 'CN=admin.example', verify_header => 'SUCCESS',
           'HTTP_X_SSL_CLIENT_CERT' => other.to_pem, 'SSL_CLIENT_CERT' => other.to_pem }
status = request.call(middleware, nil, forged)
check.call('without a certificate the request still reaches the application, to be refused there',
           status == 200 && !seen.nil?)
check.call('identity a client sent in headers is removed',
           seen && forged.keys.none? { |key| seen.key?(key) })

request.call(middleware, node, forged)
check.call('with a certificate, identity sent in headers is replaced by the certificate\'s',
           seen && seen[dn_header] == 'CN=node.example' &&
           OpenSSL::X509::Certificate.new(seen['SSL_CLIENT_CERT']).to_der == node.to_der &&
           !seen.key?('HTTP_X_SSL_CLIENT_CERT'))

# ── Verification against the CA and the CRL ──────────────────────────────────
status = request.call(middleware, revoked)
check.call('a revoked certificate is refused with 403', status == 403)
check.call('the application never sees that request', seen.nil?)

status = request.call(middleware, stranger)
check.call('a certificate from another CA of the same name is refused', status == 403 && seen.nil?)

# ── A CRL that changes on disk ───────────────────────────────────────────────
publish_crl.call(ca_cert, ca_key, [revoked, other])
check.call('a certificate revoked since the server started is refused', request.call(middleware, other) == 403)
check.call('one that is not revoked is still served', request.call(middleware, node) == 200)

File.write("#{Puppet[:hostcrl]}.new", 'not a CRL')
File.rename("#{Puppet[:hostcrl]}.new", Puppet[:hostcrl])
check.call('with an unreadable CRL on disk, the last good one stays in force: revoked is refused',
           request.call(middleware, other) == 403)
check.call('and a valid certificate is served', request.call(middleware, node) == 200)

publish_crl.call(ca_cert, ca_key, [node])
check.call('the next readable CRL is picked up', request.call(middleware, node) == 403)

# ── Starting ─────────────────────────────────────────────────────────────────
File.delete(Puppet[:hostcrl])
refused = begin
  Puppet::Network::HTTP::Rack::PeerCertificate.new(app)
  nil
rescue Puppet::Error => e
  e.message
end
check.call('it does not start without a CRL', refused.to_s.include?('The CRL is missing from'))

Puppet[:certificate_revocation] = false
unchecked = Puppet::Network::HTTP::Rack::PeerCertificate.new(app)
check.call('with certificate_revocation off it starts without one and serves a certificate the CA issued',
           request.call(unchecked, node) == 200)
check.call('and still refuses another CA\'s', request.call(unchecked, stranger) == 403)

puts "done - #{checks} checks"
