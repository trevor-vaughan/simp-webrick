# Checks that Puppet::SSL::CertificateRequest, as loaded by the Rack master,
# still honours everything Puppet::SSL::Host passes to #generate.
#
# Run inside the master container by test/integration.sh:
#   ruby - < test/ruby/csr_generation.rb
# Prints one "ok"/"not ok" line per check, then "done - N checks".
# Same load path and load order as ext/rack/config_master.ru.
$LOAD_PATH.unshift('/usr/share/puppet_webrick/lib')
require 'puppet'

%w[puppet/ssl/certificate puppet/ssl/certificate_request].each do |lib|
  load(File.join('/usr/share/puppet_webrick/lib', "#{lib}.rb"))
end

Puppet.initialize_settings([])

checks = 0
check = lambda do |desc, ok|
  puts "#{ok ? 'ok' : 'not ok'} - #{desc}"
  checks += 1
end

key = OpenSSL::PKey::RSA.new(2048)
uuid_oid = '1.3.6.1.4.1.34380.1.1.1' # pp_uuid
challenge_oid = '1.2.840.113549.1.9.7' # challengePassword

csr = Puppet::SSL::CertificateRequest.new('csr-test.example')
csr.generate(key,
             dns_alt_names: 'alt1.example, alt2.example',
             extension_requests: { uuid_oid => 'ED803750-E3C7-44F5-BB08-41A04433FE2E' },
             csr_attributes: { challenge_oid => 'sekrit' })

check.call('CSR is signed by the supplied key', csr.content.verify(key.public_key))
check.call('subject is the requested name', csr.content.subject.to_s == '/CN=csr-test.example')
check.call('bare dns_alt_names become DNS: entries',
           csr.subject_alt_names.sort == %w[DNS:alt1.example DNS:alt2.example DNS:csr-test.example])
check.call('extension_requests are carried in the CSR',
           csr.request_extensions.any? { |e| e['oid'] == uuid_oid && e['value'] == 'ED803750-E3C7-44F5-BB08-41A04433FE2E' })
check.call('csr_attributes are carried in the CSR',
           csr.custom_attributes.any? { |a| a['oid'] == 'challengePassword' && a['value'] == 'sekrit' })

plain = Puppet::SSL::CertificateRequest.new('plain.example')
plain.generate(key)
check.call('a CSR without options has no extension request', plain.request_extensions.empty?)

check.call('the class is still indirected', Puppet::SSL::CertificateRequest.respond_to?(:indirection))

puts "done - #{checks} checks"
