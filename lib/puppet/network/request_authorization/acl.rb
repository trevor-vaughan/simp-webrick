# The allow and deny entries of one rule.
class Puppet::Network::RequestAuthorization::Acl
  ConfigError = Puppet::Network::RequestAuthorization::ConfigError

  # allow, deny: lists of entries built by Acl.entry.
  def initialize(allow:, deny:)
    @allow = allow
    @deny = deny
  end

  # Deny wins: a request matching both an allow and a deny entry is refused,
  # and so is one matching neither.
  def allows?(identity, captures)
    return false if @deny.any? { |entry| entry.match?(identity, captures) }

    @allow.any? { |entry| entry.match?(identity, captures) }
  end

  # Builds an entry from a validated configuration value: a name String, or a
  # Hash with a 'certname' or an 'extensions' key.
  def self.entry(value)
    return name_entry(value) if value.is_a?(String)
    return name_entry(value['certname']) if value.key?('certname')

    Extensions.new(value['extensions'])
  end

  # The forms a name may take, tried in the reference implementation's order.
  def self.name_entry(name)
    case name
    when '*'                             then Anyone.new
    when /\A(\w[-\w]*\.)+[-\w]+\z/       then Exact.new(name)
    when /\A\*(\.\w[-\w]*)+\z/           then Subdomain.new(name)
    when /\$\d+/                         then Backreference.new(name)
    when /\A\w[-.@\w]*\z/                then Exact.new(name)
    when %r{\A/.*/\z}                    then Pattern.new(name)
    else
      raise ConfigError, _("invalid name '%{name}': expected a name, '*', '*.domain', a /regex/ or a backreference such as '$1'") % { name: name }
    end
  end

  class Anyone
    def match?(_identity, _captures)
      true
    end
  end

  # A full name, compared without regard to case as host names are.
  class Exact
    def initialize(name)
      @name = name.downcase
    end

    def match?(identity, _captures)
      identity.name.to_s.downcase == @name
    end
  end

  # "*.domain.org": any name under domain.org, but not domain.org itself.
  class Subdomain
    def initialize(glob)
      @suffix = glob.delete_prefix('*').downcase
    end

    def match?(identity, _captures)
      name = identity.name.to_s.downcase
      name.end_with?(@suffix) && name.length > @suffix.length
    end
  end

  # "/regex/": searched for anywhere in the name.
  class Pattern
    def initialize(delimited)
      @pattern = Regexp.new(delimited[1..-2])
    rescue RegexpError => e
      raise ConfigError, _("invalid name regex %{regex}: %{detail}") % { regex: delimited, detail: e.message }
    end

    def match?(identity, _captures)
      @pattern.match?(identity.name.to_s)
    end
  end

  # A name containing "$1", "$2", ...: each is replaced by that capture group
  # of the rule's path regex, and the result is compared as a literal name.
  class Backreference
    def initialize(template)
      @template = template
    end

    def match?(identity, captures)
      expected = @template.gsub(/\$(\d+)/) do
        group = Regexp.last_match(1).to_i
        group.zero? ? '' : captures[group - 1].to_s
      end
      !expected.empty? && identity.name.to_s.downcase == expected.downcase
    end
  end

  # Certificate extensions that must all be present with an accepted value.
  # extensions: short name or OID => value or list of values, and optionally
  # 'subject-alt-name' => { kind => value or list of values }.
  class Extensions
    SAN = 'subject-alt-name'.freeze

    def initialize(extensions)
      @extensions = extensions.to_h do |key, accepted|
        [key, key == SAN ? accepted.transform_values { |values| Array(values) } : Array(accepted)]
      end
    end

    def match?(identity, _captures)
      @extensions.all? do |key, accepted|
        presented = identity.extensions[key]
        if presented.nil?
          false
        elsif key == SAN
          presented.any? { |kind, values| !(values & accepted.fetch(kind, [])).empty? }
        else
          accepted.include?(presented)
        end
      end
    end
  end
end
