require 'puppet/network/http/api/indirected_routes'
require 'puppet/network/request_authorization'

# Puppet 8 replaced Master::V3 with Server::V3, which calls
# Puppet::Network::Authorization.check_external_authorization on every
# request. That method raises HTTPNotAuthorizedError unless an external
# authconfigloader_class is set (a Puppet Server / JRuby concept that does
# not exist in the pure-Ruby master).
#
# This override does what Puppet Server's authorization service does in front
# of the same routes: every request is checked against auth.conf rules
# (Puppet::Network::RequestAuthorization) and only then routed to
# IndirectedRoutes, which performs no authorization of its own.
#
# The web server only verifies a client certificate; it does not require one,
# so refusing unauthenticated and cross-node requests is this class's job.
class Puppet::Network::HTTP::API::Master::V3
  Authorization = Puppet::Network::RequestAuthorization

  INDIRECTED_ROUTES = Puppet::Network::HTTP::API::IndirectedRoutes.new

  # The rules are loaded once per process.  Loading raises on an unreadable or
  # invalid auth.conf, so both ways of starting the master (application/master.rb
  # and ext/rack/config_master.ru) call this before serving: a broken file then
  # stops the master instead of failing every request.
  def self.authorization
    @authorization ||= Authorization.load_configured
  end

  # Raises HTTPNotAuthorizedError (403) unless the rules allow the request.
  # The response says only that the request was forbidden; which rule refused
  # it, and who asked, goes to the log.
  def self.authorize(request)
    identity = Authorization::Identity.from_request(request)
    # Rules compare query parameters as strings; the handler has already
    # turned some values into booleans and numbers.
    query = request.params.to_h { |name, value| [name.to_s, Array(value).map(&:to_s)] }
    decision = authorization.decide(request.method, request.path, query, identity)
    return if decision.allowed

    # The path and the client's name are the client's own words, and a path
    # with control characters is always refused, so it always ends up here.
    # Written out raw, a newline in either would start a line of the client's
    # choosing in the log.
    printable = ->(text) { text.to_s.gsub(/[[:cntrl:]]/) { |char| char.inspect[1..-2] } }
    path = printable.call(request.path)

    Puppet.err(_("Forbidden request: %{who} access to %{path} (method %{method}) (authenticated: %{authenticated}) denied by %{rule}.") % {
      who: printable.call([identity.name, request.params[:ip]].compact.join('@')),
      path: path,
      method: request.method.downcase,
      authenticated: identity.authenticated,
      rule: decision.rule ? "rule '#{decision.rule.name}'" : 'default: no rule matched',
    })
    raise Puppet::Network::HTTP::Error::HTTPNotAuthorizedError.new(
      _("Forbidden request: %{path} (method %{method}). Please see the server logs for details.") % {
        path: path, method: request.method.downcase
      },
      Puppet::Network::HTTP::Issues::FAILED_AUTHORIZATION
    )
  end

  INDIRECTED = Puppet::Network::HTTP::Route
               .path(/.*/)
               .any(lambda do |request, response|
                 authorize(request)
                 INDIRECTED_ROUTES.call(request, response)
               end)

  def self.routes
    Puppet::Network::HTTP::Route.path(/v3/).any.chain(INDIRECTED)
  end
end
