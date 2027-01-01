# Validates a parsed auth.conf and turns it into Rules, in evaluation order.
# Every problem raises ConfigError naming the rule and what is wrong with it.
module Puppet::Network::RequestAuthorization::Config
  ConfigError = Puppet::Network::RequestAuthorization::ConfigError
  Rule = Puppet::Network::RequestAuthorization::Rule
  Acl = Puppet::Network::RequestAuthorization::Acl

  SETTINGS = %w[version rules allow-header-cert-info].freeze
  RULE_KEYS = %w[match-request allow deny allow-unauthenticated sort-order name].freeze
  MATCH_KEYS = %w[path type method query-params].freeze
  METHODS = %w[get post put delete head].freeze
  ENTRY_KEYS = %w[certname extensions rbac].freeze

  # config: the parsed file, a Hash with an 'authorization' section.
  def self.rules(config)
    settings = config.is_a?(Hash) ? config['authorization'] : nil
    raise ConfigError, _("Missing 'authorization' section.") unless settings.is_a?(Hash)

    reject_unknown_keys(settings, SETTINGS, _("the authorization section"))
    unless settings['version'] == 1
      raise ConfigError, _("Unsupported or missing version. Supported versions are: 1")
    end
    raise ConfigError, _("The authorization rules are not a list.") unless settings['rules'].is_a?(Array)

    header_cert_info = settings['allow-header-cert-info']
    unless header_cert_info.nil?
      raise ConfigError, _("allow-header-cert-info is not a boolean.") unless [true, false].include?(header_cert_info)

      # The web server in front of this master fixes where identity comes from:
      # the TLS handshake under WEBrick, Apache's verified headers under
      # Passenger.  The setting cannot change that, so say so instead of
      # appearing to honour it.
      Puppet.notice(_("allow-header-cert-info has no effect: the web server decides how clients are identified"))
    end

    rules = settings['rules'].map { |rule| build(rule) }
    duplicate = rules.map(&:name).tally.find { |_name, count| count > 1 }
    if duplicate
      raise ConfigError, _("Duplicate rules named '%{name}'. Rules must be uniquely named.") % { name: duplicate.first }
    end

    rules.sort_by { |rule| [rule.sort_order, rule.name] }
  end

  def self.build(rule)
    raise ConfigError, _("An authorization rule should be a map; got %{rule}") % { rule: rule.inspect } unless rule.is_a?(Hash)

    name = rule['name']
    unless name.is_a?(String) && !name.empty?
      raise ConfigError, _("The rule %{rule} does not have a 'name'.") % { rule: rule.inspect }
    end

    in_rule(name) do
      reject_unknown_keys(rule, RULE_KEYS, _("the rule"))

      match = rule['match-request']
      raise ConfigError, _("it must contain a 'match-request' section") unless match.is_a?(Hash)

      reject_unknown_keys(match, MATCH_KEYS, _("match-request"))

      sort_order = rule['sort-order']
      unless sort_order.is_a?(Integer) && sort_order.between?(1, 999)
        raise ConfigError, _("its sort-order should be a number from 1 to 999; got %{value}") % { value: sort_order.inspect }
      end

      unauthenticated = rule['allow-unauthenticated']
      unless [nil, true, false].include?(unauthenticated)
        raise ConfigError, _("its allow-unauthenticated should be true or false")
      end
      if unauthenticated && (rule.key?('allow') || rule.key?('deny'))
        raise ConfigError, _("it cannot have allow or deny together with allow-unauthenticated")
      end
      if !unauthenticated && !rule.key?('allow') && !rule.key?('deny')
        raise ConfigError, _("it must contain an 'allow', a 'deny' or 'allow-unauthenticated: true'")
      end

      pattern = path_pattern(match)
      allow = entries(rule['allow'], 'allow', pattern)
      deny = entries(rule['deny'], 'deny', pattern)

      Rule.new(name: name,
               sort_order: sort_order,
               pattern: pattern,
               methods: methods(match['method']),
               query_params: query_params(match['query-params']),
               allow_unauthenticated: unauthenticated == true,
               acl: Acl.new(allow: allow, deny: deny))
    end
  end

  # Prefixes any ConfigError raised in the block with the rule it is about.
  def self.in_rule(name)
    yield
  rescue ConfigError => e
    raise ConfigError, _("Rule '%{name}': %{detail}") % { name: name, detail: e.message }
  end

  def self.reject_unknown_keys(map, known, where)
    unknown = map.keys - known
    return if unknown.empty?

    raise ConfigError, _("unknown key '%{key}' in %{where}; expected one of: %{known}") %
                       { key: unknown.first, where: where, known: known.join(', ') }
  end

  def self.path_pattern(match)
    path = match['path']
    type = match['type']
    raise ConfigError, _("its path should be a string; got %{value}") % { value: path.inspect } unless path.is_a?(String)

    case type.is_a?(String) ? type.downcase : type
    when 'path'
      # A literal prefix of the request path.
      Regexp.new('\A' + Regexp.escape(path))
    when 'regex'
      begin
        Regexp.new(path)
      rescue RegexpError => e
        raise ConfigError, _("its path regex is invalid: %{detail}") % { detail: e.message }
      end
    else
      raise ConfigError, _("its type should be either 'path' or 'regex'; got %{value}") % { value: type.inspect }
    end
  end

  # Returns the lower-case methods the rule applies to, or nil for all.
  def self.methods(configured)
    return nil if configured.nil?

    methods = Array(configured)
    unless methods.all? { |method| method.is_a?(String) && METHODS.include?(method.downcase) }
      raise ConfigError, _("its method should be one or a list of: %{methods}; got %{value}") %
                         { methods: METHODS.join(', '), value: configured.inspect }
    end
    methods.map(&:downcase)
  end

  # Returns parameter name => accepted values.
  def self.query_params(configured)
    return {} if configured.nil?
    raise ConfigError, _("its query-params must be a map") unless configured.is_a?(Hash)

    configured.transform_values do |values|
      accepted = Array(values)
      unless accepted.all? { |value| value.is_a?(String) }
        raise ConfigError, _("its query-params values should be strings or lists of strings")
      end
      accepted
    end
  end

  # Builds the entries of an allow or deny setting: one value or a list.
  def self.entries(configured, field, pattern)
    return [] if configured.nil?

    values = configured.is_a?(Array) ? configured : [configured]
    values.map do |value|
      validate_entry(value, field)
      validate_backreferences(value, field, pattern)
      Acl.entry(value)
    end
  end

  def self.validate_entry(value, field)
    return if value.is_a?(String)

    unless value.is_a?(Hash)
      raise ConfigError, _("its %{field} entries should be strings or maps; got %{value}") % { field: field, value: value.inspect }
    end

    given = value.keys & ENTRY_KEYS
    unless given.size == 1 && value.size == 1
      raise ConfigError, _("a %{field} map must contain exactly one of 'certname' or 'extensions'; got %{value}") %
                         { field: field, value: value.inspect }
    end

    case given.first
    when 'rbac'
      raise ConfigError, _("RBAC permissions are a Puppet Enterprise feature and are not supported by this master")
    when 'certname'
      unless value['certname'].is_a?(String)
        raise ConfigError, _("a certname should be a string; got %{value}") % { value: value['certname'].inspect }
      end
    when 'extensions'
      validate_extensions(value['extensions'])
    end
  end

  def self.validate_extensions(extensions)
    strings = ->(values) { Array(values).all? { |value| value.is_a?(String) } && !Array(values).empty? }
    valid = extensions.is_a?(Hash) && !extensions.empty? && extensions.all? do |key, accepted|
      if key == Acl::Extensions::SAN
        accepted.is_a?(Hash) && accepted.values.all?(&strings)
      else
        !accepted.is_a?(Hash) && strings.call(accepted)
      end
    end
    return if valid

    raise ConfigError, _("extensions should map each extension to a value or list of values; got %{value}") %
                       { value: extensions.inspect }
  end

  # A backreference must refer to a capture group the path regex has.
  def self.validate_backreferences(value, field, pattern)
    name = value.is_a?(Hash) ? value['certname'] : value
    return unless name.is_a?(String)

    highest = name.scan(/\$(\d+)/).flatten.map(&:to_i).max
    return if highest.nil?

    # Matching the empty alternative yields one (nil) capture per group.
    groups = Regexp.new("#{pattern.source}|").match('').captures.size
    return if highest.between?(1, groups)

    raise ConfigError, _("its %{field} uses the back reference '$%{group}', but its path has %{groups} capture group(s)") %
                       { field: field, group: highest, groups: groups }
  end
end
