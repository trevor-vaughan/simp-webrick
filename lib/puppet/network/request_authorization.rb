require 'hocon'
require 'puppet'

# Authorizes master API requests with the rule format and semantics of OpenVox
# Server's auth.conf (trapperkeeper-authorization, "version 1" rules), so the
# same file works for both.
#
# A request is checked against the rules in order of sort-order, then name.
# The first rule whose match-request section fits the request decides: it is
# allowed if the rule sets allow-unauthenticated, or if the request is
# authenticated and its name or certificate extensions match an allow entry
# and no deny entry.  A request no rule matches is denied.
#
# Where the reference implementation is looser than its documentation, this
# follows the documentation:
#
# * An exact name matches only that name.  (The reference also matches names
#   that are a parent or a child domain of it.)
# * A backreference is filled in and compared as a literal name.  (The
#   reference re-reads the result as a pattern, so a path segment of "*"
#   becomes a wildcard.)
# * Names are matched against the certificate's CN only.  (The reference also
#   tries its DNS subject alternative names.)
#
# RBAC permissions are a Puppet Enterprise feature and are refused when the
# configuration is loaded.
class Puppet::Network::RequestAuthorization
  class ConfigError < Puppet::Error; end

  # allowed: whether the request may proceed.  rule: the Rule that decided, or
  # nil when none did: no rule matched, or the path was refused outright.
  Decision = Struct.new(:allowed, :rule)

  # The rules used when no auth.conf is installed: OpenVox Server's defaults.
  DEFAULT_CONFIG = File.expand_path('request_authorization/default_auth.conf', __dir__)

  require 'puppet/network/request_authorization/acl'
  require 'puppet/network/request_authorization/rule'
  require 'puppet/network/request_authorization/config'
  require 'puppet/network/request_authorization/identity'

  # Where OpenVox Server keeps the file, relative to this master's confdir:
  # /etc/puppetlabs/puppetserver/conf.d/auth.conf for the default confdir.
  def self.installed_config
    File.expand_path('../puppetserver/conf.d/auth.conf', Puppet[:confdir])
  end

  # The installed auth.conf if there is one, otherwise the shipped defaults.
  # Raises ConfigError if the file is unreadable or invalid: a master must not
  # start with rules other than the ones its operator wrote.
  #
  # Only a file that is not there counts as absent.  One that is there but out
  # of reach (a directory the master may not enter, a dangling link) is an
  # error too, and File.exist? would report it as missing.
  def self.load_configured
    path = installed_config
    begin
      File.lstat(path)
    rescue Errno::ENOENT
      path = DEFAULT_CONFIG
    rescue SystemCallError => e
      raise ConfigError, _("Could not read authorization rules from %{path}: %{detail}") % { path: path, detail: e.message }
    end
    Puppet.notice(_("Loading authorization rules from %{path}") % { path: path })
    load(path)
  end

  def self.load(path)
    from_config(Hocon.load(path))
  rescue Hocon::ConfigError, SystemCallError => e
    raise ConfigError, _("Could not read authorization rules from %{path}: %{detail}") % { path: path, detail: e.message }
  rescue ConfigError => e
    raise ConfigError, _("Invalid authorization rules in %{path}: %{detail}") % { path: path, detail: e.message }
  end

  # config is the parsed file: a Hash with an 'authorization' key.
  def self.from_config(config)
    new(Config.rules(config))
  end

  def initialize(rules)
    @rules = rules
  end

  # method: the HTTP method, in any case.  path: the decoded request path.
  # query: the query parameters, name => value or list of values.
  #
  # A path holding a control character is denied before any rule sees it.
  # auth.conf regexes are written for an engine whose ^ and $ anchor the whole
  # path; Ruby's anchor each line, so after a newline a path could satisfy
  # "^/puppet/v3/catalog/([^/]+)$" with a name of the client's choosing while
  # the request is routed on its first line.
  def decide(method, path, query, identity)
    return Decision.new(false, nil) if path.match?(/[[:cntrl:]]/)

    method = method.downcase
    @rules.each do |rule|
      captures = rule.match(method, path, query)
      return Decision.new(rule.allows?(identity, captures), rule) if captures
    end
    Decision.new(false, nil)
  end
end
