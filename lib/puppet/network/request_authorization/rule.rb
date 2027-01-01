# One auth.conf rule: what requests it applies to and who it lets through.
class Puppet::Network::RequestAuthorization::Rule
  attr_reader :name, :sort_order

  # pattern: Regexp searched for in the request path.
  # methods: lower-case HTTP methods the rule applies to, or nil for all.
  # query_params: parameter name => list of accepted values.
  def initialize(name:, sort_order:, pattern:, methods:, query_params:, allow_unauthenticated:, acl:)
    @name = name
    @sort_order = sort_order
    @pattern = pattern
    @methods = methods
    @query_params = query_params
    @allow_unauthenticated = allow_unauthenticated
    @acl = acl
  end

  # Returns the path pattern's capture groups (possibly none) if the rule
  # applies to the request, or nil if it does not.
  def match(method, path, query)
    return nil unless @methods.nil? || @methods.include?(method)

    every_param_accepted = @query_params.all? do |param, accepted|
      Array(query[param]).any? { |value| accepted.include?(value) }
    end
    return nil unless every_param_accepted

    matched = @pattern.match(path)
    matched && matched.captures.map(&:to_s)
  end

  def allows?(identity, captures)
    return true if @allow_unauthenticated

    identity.authenticated && @acl.allows?(identity, captures)
  end
end
