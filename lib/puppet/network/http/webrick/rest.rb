require 'puppet/network/http/handler'
require 'resolv'
require 'webrick'
require 'webrick/httputils'
require 'puppet/util/ssl'

class Puppet::Network::HTTP::WEBrickREST < WEBrick::HTTPServlet::AbstractServlet

  include Puppet::Network::HTTP::Handler

  # The most a client without a certificate may upload, in bytes.  Nothing such
  # a client is allowed to send comes close: its largest is a certificate request.
  UNAUTHENTICATED_BODY_LIMIT = 1024 * 1024

  def self.mutex
    @mutex ||= Mutex.new
  end

  def initialize(server)
    raise ArgumentError, _("server is required") unless server
    register([Puppet::Network::HTTP::API.master_routes,
              Puppet::Network::HTTP::API.ca_routes,
              Puppet::Network::HTTP::API.not_found_upgrade])
    super(server)
  end

  # Retrieve the request parameters, including authentication information.
  def params(request)
    query = request.query || {}
    params =
        if request.request_method == "PUT"
          # webrick doesn't look at the query string for PUT requests, it only
          # looks at the body, and then only if the body has a content type that
          # looks like url-encoded form data.  We need the query string data as well.
          WEBrick::HTTPUtils.parse_query(request.query_string).merge(query)
        else
          query
        end

    params = Hash[params.collect do |key, value|
      all_values = value.list
      [key, all_values.length == 1 ? value : all_values]
    end]

    params = decode_params(params)
    params.merge(client_information(request))
  end

  # WEBrick uses a service method to respond to requests.  Simply delegate to
  # the handler response method.
  def service(request, response)
    # The body is held in memory, and it is read before the request is
    # authorized.  Clients with a certificate are known and revocable nodes, and
    # their reports and file backups have no natural ceiling, so only a client
    # without one is held to a limit, and it is refused before anything is read.
    unless request.client_cert
      # WEBrick reads as many bytes as Content-Length declares, and a chunked
      # upload declares no total at all.
      raise WEBrick::HTTPStatus::LengthRequired if request['transfer-encoding']
      raise WEBrick::HTTPStatus::RequestEntityTooLarge if request['content-length'].to_i > UNAUTHENTICATED_BODY_LIMIT
    end

    # WEBrick reads the body from the socket on first use and caches it.  Read
    # it before taking the lock: the handshake does not require a certificate,
    # so otherwise any client could hold the lock every other request waits on
    # for as long as it cared to trickle an upload.
    request.body

    self.class.mutex.synchronize do
      process(request, response)
    end
  end

  def headers(request)
    result = {}
    request.each do |k, v|
      result[k.downcase] = v
    end
    result
  end

  def http_method(request)
    request.request_method
  end

  def path(request)
    request.path
  end

  def body(request)
    request.body
  end

  def client_cert(request)
    if cert = request.client_cert
      Puppet::SSL::Certificate.from_instance(cert)
    else
      nil
    end
  end

  # Set the specified format as the content type of the response.
  def set_content_type(response, format)
    response["content-type"] = format
  end

  def set_response(response, result, status = 200)
    response.status = status
    if status >= 200 and status != 304
      response.body = result
      response["content-length"] = result.stat.size if result.is_a?(File)
    end
  end

  # Retrieve node/cert/ip information from the request object.
  def client_information(request)
    result = {}
    if peer = request.peeraddr and ip = peer[3]
      result[:ip] = ip
    end

    # A client certificate seen here has been verified: the listener uses
    # VERIFY_PEER, so OpenSSL aborts the handshake for one that is untrusted,
    # expired or revoked.  VERIFY_PEER does not require a certificate, though, so
    # a client without one gets this far and is unauthenticated.
    result[:authenticated] = false
    if cert = request.client_cert and cn = Puppet::Util::SSL.cn_from_subject(cert.subject)
      result[:node] = cn
      result[:authenticated] = true
    else
      result[:node] = resolve_node(result)
    end

    result
  end
end
