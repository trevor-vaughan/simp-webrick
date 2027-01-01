require 'puppet/util/ssl'

# Who is making a request, as far as authorization is concerned.
#
# authenticated: whether the web server verified a client certificate.
# name: the certificate's CN (meaningful only when authenticated).
# extensions: the certificate's Puppet extensions, each under both its short
#   name and its OID, plus 'subject-alt-name' => { 'dns-name' => [...],
#   'ip' => [...] } when the certificate has alternative names.
Puppet::Network::RequestAuthorization::Identity = Struct.new(:authenticated, :name, :extensions) do
  # request: a Puppet::Network::HTTP::Request.  Its :authenticated and :node
  # parameters come from the TLS layer (rack/rest.rb, webrick/rest.rb), never
  # from the client's query string.
  #
  # The name and the certificate can reach the application separately: under
  # Rack the name is the DN the web server verified, while the certificate may
  # arrive in a header.  Extensions count only from the certificate issued to
  # that name, so that nobody gains another certificate's by presenting it.
  def self.from_request(request)
    name = request.params[:node]
    certificate = request.client_cert
    issued_to_name = certificate && Puppet::Util::SSL.cn_from_subject(certificate.content.subject) == name
    new(request.params[:authenticated] == true,
        name,
        issued_to_name ? extensions_of(certificate) : {})
  end

  # certificate: a Puppet::SSL::Certificate, or nil if the client sent none.
  def self.extensions_of(certificate)
    return {} unless certificate

    extensions = {}
    certificate.custom_extensions.each do |extension|
      extensions[extension['oid']] = extension['value']
      extensions[OpenSSL::ASN1::ObjectId.new(extension['oid']).oid] = extension['value']
    end

    alt_names = { 'dns-name' => [], 'ip' => [] }
    certificate.subject_alt_names.each do |alt_name|
      kind, value = alt_name.split(':', 2)
      alt_names['dns-name'] << value if kind == 'DNS'
      alt_names['ip'] << value if kind == 'IP Address'
    end
    alt_names.reject! { |_kind, values| values.empty? }
    extensions['subject-alt-name'] = alt_names unless alt_names.empty?

    extensions
  end
end
