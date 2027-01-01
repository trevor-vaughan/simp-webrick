# Checks Puppet::Network::RequestAuthorization: the rule semantics of
# OpenVox Server's auth.conf (trapperkeeper-authorization), configuration
# validation, and the decisions the shipped default rules make.
#
# Run inside the master container by test/integration.sh:
#   ruby - < test/ruby/request_authorization.rb
# Prints one "ok"/"not ok" line per check, then "done - N checks".
$LOAD_PATH.unshift('/usr/share/puppet_webrick/lib')
require 'puppet'
require 'puppet/network/request_authorization'

Puppet.initialize_settings([])
Puppet::Util::Log.level = :crit # denials are logged; keep them out of the check output

Auth = Puppet::Network::RequestAuthorization

checks = 0
check = lambda do |desc, ok|
  puts "#{ok ? 'ok' : 'not ok'} - #{desc}"
  checks += 1
end

# A request identity as the web server layer produces it.
def identity(name, extensions = {})
  Auth::Identity.new(true, name, extensions)
end
ANONYMOUS = Auth::Identity.new(false, nil, {})

def rule(name, match, access, sort_order = 500)
  { 'match-request' => match, 'sort-order' => sort_order, 'name' => name }.merge(access)
end

def auth(*rules)
  Auth.from_config('authorization' => { 'version' => 1, 'rules' => rules })
end

def allowed?(auth, method, path, who, query = {})
  auth.decide(method, path, query, who).allowed
end

def rejects?(config, pattern)
  Auth.from_config(config)
  false
rescue Auth::ConfigError => e
  e.message.match?(pattern)
end

# ── Path and method matching ─────────────────────────────────────────────────
a = auth(rule('prefix', { 'path' => '/a/b', 'type' => 'path', 'method' => 'get' }, 'allow' => '*'))
check.call('type path matches the path itself', allowed?(a, 'GET', '/a/b', identity('n1')))
check.call('type path matches anything starting with it', allowed?(a, 'GET', '/a/bc/d', identity('n1')))
check.call('type path does not match elsewhere in the path', !allowed?(a, 'GET', '/x/a/b', identity('n1')))
check.call('type path treats regex characters literally',
           !allowed?(auth(rule('dot', { 'path' => '/a.b', 'type' => 'path' }, 'allow' => '*')), 'GET', '/axb', identity('n1')))
check.call('a method not listed does not match the rule', !allowed?(a, 'PUT', '/a/b', identity('n1')))
check.call('a request no rule matches is denied', !allowed?(a, 'GET', '/other', identity('n1')))

a = auth(rule('re', { 'path' => '^/a/([^/]+)$', 'type' => 'regex', 'method' => %w[get post] }, 'allow' => '*'))
check.call('type regex matches', allowed?(a, 'POST', '/a/x', identity('n1')))
check.call('type regex honours its anchors', !allowed?(a, 'GET', '/a/x/y', identity('n1')))

a = auth(rule('any', { 'path' => '/a', 'type' => 'path' }, 'allow' => '*'))
check.call('no method means every method', %w[GET POST PUT DELETE HEAD].all? { |m| allowed?(a, m, '/a', identity('n1')) })

# ── Query parameters ─────────────────────────────────────────────────────────
a = auth(rule('q', { 'path' => '/a', 'type' => 'path',
                     'query-params' => { 'one' => %w[x y], 'two' => 'z' } }, 'allow' => '*'))
check.call('query-params match when every key has a listed value',
           allowed?(a, 'GET', '/a', identity('n1'), 'one' => 'y', 'two' => 'z', 'three' => 'w'))
check.call('query-params match when one of several request values is listed',
           allowed?(a, 'GET', '/a', identity('n1'), 'one' => %w[q x], 'two' => 'z'))
check.call('query-params do not match with a key missing', !allowed?(a, 'GET', '/a', identity('n1'), 'one' => 'x'))
check.call('query-params do not match with an unlisted value',
           !allowed?(a, 'GET', '/a', identity('n1'), 'one' => 'q', 'two' => 'z'))

# ── Ordering ─────────────────────────────────────────────────────────────────
a = auth(rule('late allow', { 'path' => '/a', 'type' => 'path' }, { 'allow' => '*' }, 600),
         rule('early deny', { 'path' => '/a', 'type' => 'path' }, { 'deny' => '*' }, 100))
check.call('the lower sort-order is evaluated first', !allowed?(a, 'GET', '/a', identity('n1')))
a = auth(rule('b allow', { 'path' => '/a', 'type' => 'path' }, 'allow' => '*'),
         rule('a deny', { 'path' => '/a', 'type' => 'path' }, 'deny' => '*'))
check.call('equal sort-orders are ordered by name', !allowed?(a, 'GET', '/a', identity('n1')))
a = auth(rule('specific', { 'path' => '/a/b', 'type' => 'path' }, { 'allow' => 'n1' }, 100),
         rule('general', { 'path' => '/a', 'type' => 'path' }, { 'allow' => '*' }, 200))
check.call('only the first matching rule is consulted', !allowed?(a, 'GET', '/a/b', identity('n2')))

# ── Authentication ───────────────────────────────────────────────────────────
a = auth(rule('open', { 'path' => '/open', 'type' => 'path' }, 'allow-unauthenticated' => true),
         rule('closed', { 'path' => '/closed', 'type' => 'path' }, 'allow' => '*'))
check.call('allow-unauthenticated admits an unauthenticated request', allowed?(a, 'GET', '/open', ANONYMOUS))
check.call('allow-unauthenticated admits an authenticated request', allowed?(a, 'GET', '/open', identity('n1')))
check.call('allow * does not admit an unauthenticated request', !allowed?(a, 'GET', '/closed', ANONYMOUS))

# ── Names ────────────────────────────────────────────────────────────────────
name_rule = ->(access) { auth(rule('r', { 'path' => '/a', 'type' => 'path' }, access)) }
check.call('an exact name matches itself', allowed?(name_rule.call('allow' => 'www.domain.org'), 'GET', '/a', identity('www.domain.org')))
check.call('an exact name matches case-insensitively', allowed?(name_rule.call('allow' => 'www.domain.org'), 'GET', '/a', identity('WWW.Domain.org')))
check.call('an exact name does not match a longer name', !allowed?(name_rule.call('allow' => 'domain.org'), 'GET', '/a', identity('www.domain.org')))
check.call('an exact name does not match a shorter name', !allowed?(name_rule.call('allow' => 'www.domain.org'), 'GET', '/a', identity('domain.org')))
check.call('a name without dots matches itself only',
           allowed?(name_rule.call('allow' => 'localhost'), 'GET', '/a', identity('localhost')) &&
           !allowed?(name_rule.call('allow' => 'localhost'), 'GET', '/a', identity('db.localhost')))
check.call('a glob matches names under the domain',
           allowed?(name_rule.call('allow' => '*.domain.org'), 'GET', '/a', identity('www.domain.org')) &&
           allowed?(name_rule.call('allow' => '*.domain.org'), 'GET', '/a', identity('a.b.domain.org')))
check.call('a glob does not match the bare domain or another one',
           !allowed?(name_rule.call('allow' => '*.domain.org'), 'GET', '/a', identity('domain.org')) &&
           !allowed?(name_rule.call('allow' => '*.domain.org'), 'GET', '/a', identity('www.domain.com')))
check.call('a /regex/ name matches by search',
           allowed?(name_rule.call('allow' => '/domain/'), 'GET', '/a', identity('www.domain.com')) &&
           !allowed?(name_rule.call('allow' => '/domain/'), 'GET', '/a', identity('www.other.com')))
check.call('a list of names matches any of them',
           allowed?(name_rule.call('allow' => %w[n1 n2]), 'GET', '/a', identity('n2')) &&
           !allowed?(name_rule.call('allow' => %w[n1 n2]), 'GET', '/a', identity('n3')))
check.call('a certname map behaves as the bare string',
           allowed?(name_rule.call('allow' => { 'certname' => 'n1' }), 'GET', '/a', identity('n1')))
check.call('deny wins over allow for the same name',
           !allowed?(name_rule.call('allow' => '*', 'deny' => 'n1'), 'GET', '/a', identity('n1')) &&
           allowed?(name_rule.call('allow' => '*', 'deny' => 'n1'), 'GET', '/a', identity('n2')))
check.call('a name matching neither allow nor deny is denied',
           !allowed?(name_rule.call('deny' => 'n1'), 'GET', '/a', identity('n2')))

# ── Backreferences ───────────────────────────────────────────────────────────
a = auth(rule('own', { 'path' => '^/node/([^/]+)$', 'type' => 'regex' }, 'allow' => '$1'),
         rule('sub', { 'path' => '^/zone/([^/]+)$', 'type' => 'regex' }, 'allow' => '$1.domain.org'))
check.call('a backreference admits the name captured from the path', allowed?(a, 'GET', '/node/n1.example', identity('n1.example')))
check.call('a backreference refuses another name', !allowed?(a, 'GET', '/node/n2.example', identity('n1.example')))
check.call('a backreference can be part of a name', allowed?(a, 'GET', '/zone/www', identity('www.domain.org')))
check.call('a captured * is a literal name, not a wildcard', !allowed?(a, 'GET', '/node/*', identity('n1.example')))
check.call('a captured glob is a literal name, not a pattern', !allowed?(a, 'GET', '/node/*.example', identity('n1.example')))
a = auth(rule('any', { 'path' => '^/node/(.*)$', 'type' => 'regex' }, 'allow' => '$1'))
check.call('an empty capture admits no one, not even a certificate without a name',
           !allowed?(a, 'GET', '/node/', Auth::Identity.new(true, nil, {})) && !allowed?(a, 'GET', '/node/', identity('')))
a = auth(rule('zero', { 'path' => '^/node/([^/]+)$', 'type' => 'regex' }, 'allow' => '$0$1'))
check.call('$0 stands for nothing: the name is what the other groups captured',
           allowed?(a, 'GET', '/node/n1.example', identity('n1.example')) && !allowed?(a, 'GET', '/node/n1.example', identity('/node/n1.example')))
a = auth(rule('map', { 'path' => '^/node/([^/]+)$', 'type' => 'regex' }, 'allow' => { 'certname' => '$1' }))
check.call('a backreference works in a certname map',
           allowed?(a, 'GET', '/node/n1.example', identity('n1.example')) && !allowed?(a, 'GET', '/node/n2.example', identity('n1.example')))
a = auth(rule('deny own', { 'path' => '^/node/([^/]+)$', 'type' => 'regex' }, 'allow' => '*', 'deny' => '$1'))
check.call('a backreference works in deny',
           !allowed?(a, 'GET', '/node/n1.example', identity('n1.example')) && allowed?(a, 'GET', '/node/n2.example', identity('n1.example')))

# ── Extensions ───────────────────────────────────────────────────────────────
cli = { 'pp_cli_auth' => 'true', '1.3.6.1.4.1.34380.1.3.39' => 'true' }
ext_rule = ->(extensions) { auth(rule('r', { 'path' => '/a', 'type' => 'path' }, 'allow' => { 'extensions' => extensions })) }
check.call('an extension matches by short name', allowed?(ext_rule.call('pp_cli_auth' => 'true'), 'GET', '/a', identity('n1', cli)))
check.call('an extension matches by OID', allowed?(ext_rule.call('1.3.6.1.4.1.34380.1.3.39' => 'true'), 'GET', '/a', identity('n1', cli)))
check.call('an extension with another value does not match', !allowed?(ext_rule.call('pp_cli_auth' => 'yes'), 'GET', '/a', identity('n1', cli)))
check.call('a certificate without the extension does not match', !allowed?(ext_rule.call('pp_cli_auth' => 'true'), 'GET', '/a', identity('n1')))
check.call('every listed extension must match',
           !allowed?(ext_rule.call('pp_cli_auth' => 'true', 'pp_role' => 'x'), 'GET', '/a', identity('n1', cli)))
check.call('a list of values matches any of them',
           allowed?(ext_rule.call('pp_role' => %w[a b]), 'GET', '/a', identity('n1', 'pp_role' => 'b')))
san = { 'subject-alt-name' => { 'dns-name' => %w[one.example two.example], 'ip' => ['192.0.2.1'] } }
check.call('subject-alt-name matches a listed DNS name',
           allowed?(ext_rule.call('subject-alt-name' => { 'dns-name' => ['two.example'] }), 'GET', '/a', identity('n1', san)))
check.call('subject-alt-name does not match an unlisted name',
           !allowed?(ext_rule.call('subject-alt-name' => { 'dns-name' => 'three.example' }), 'GET', '/a', identity('n1', san)))
check.call('a name rule does not match a subject alternative name',
           !allowed?(name_rule.call('allow' => 'one.example'), 'GET', '/a', identity('n1', san)))

# ── Configuration errors ─────────────────────────────────────────────────────
ok_rule = rule('r', { 'path' => '/a', 'type' => 'path' }, 'allow' => '*')
config = ->(rules, extra = {}) { { 'authorization' => { 'version' => 1, 'rules' => rules }.merge(extra) } }
check.call('a missing authorization section is refused', rejects?({}, /authorization/))
check.call('a version other than 1 is refused', rejects?(config.call([ok_rule], 'version' => 2), /version/))
check.call('rules that are not a list are refused', rejects?(config.call({}), /list/))
check.call('duplicate rule names are refused', rejects?(config.call([ok_rule, ok_rule]), /Duplicate/))
check.call('a rule without match-request is refused', rejects?(config.call([ok_rule.reject { |k, _| k == 'match-request' }]), /match-request/))
check.call('a rule without a name is refused', rejects?(config.call([ok_rule.reject { |k, _| k == 'name' }]), /name/))
check.call('a sort-order outside 1-999 is refused', rejects?(config.call([ok_rule.merge('sort-order' => 1000)]), /sort-order/))
first = rule('first', { 'path' => '/a', 'type' => 'path' }, { 'deny' => '*' }, 1)
check.call('a sort-order of 1 is accepted and evaluated before the default 500',
           !allowed?(auth(ok_rule, first), 'GET', '/a', identity('n1')))
check.call('an unknown type is refused', rejects?(config.call([rule('r', { 'path' => '/a', 'type' => 'glob' }, 'allow' => '*')]), /type/))
check.call('an unknown method is refused', rejects?(config.call([rule('r', { 'path' => '/a', 'type' => 'path', 'method' => 'patch' }, 'allow' => '*')]), /method/))
check.call('an invalid regex is refused', rejects?(config.call([rule('r', { 'path' => '^/a/(', 'type' => 'regex' }, 'allow' => '*')]), /regex/))
check.call('a backreference without a capture group is refused',
           rejects?(config.call([rule('r', { 'path' => '^/a/[^/]+$', 'type' => 'regex' }, 'allow' => '$1')]), /back ?reference/))
one_group = ->(access) { config.call([rule('r', { 'path' => '^/a/([^/]+)$', 'type' => 'regex' }, access)]) }
check.call('a backreference past the last capture group is refused', rejects?(one_group.call('allow' => '$2'), /back reference '\$2'.* 1 capture group/))
check.call('a lone $0 is refused', rejects?(one_group.call('allow' => '$0'), /back reference '\$0'/))
check.call('a backreference past the last group is refused in a certname map',
           rejects?(one_group.call('allow' => { 'certname' => '$2' }), /back reference '\$2'/))
check.call('a backreference past the last group is refused in deny',
           rejects?(one_group.call('allow' => '*', 'deny' => '$2'), /its deny uses the back reference '\$2'/))
check.call('a rule with neither allow nor deny is refused',
           rejects?(config.call([rule('r', { 'path' => '/a', 'type' => 'path' }, {})]), /must contain an 'allow'/))
check.call('allow together with allow-unauthenticated is refused',
           rejects?(config.call([rule('r', { 'path' => '/a', 'type' => 'path' }, 'allow' => '*', 'allow-unauthenticated' => true)]),
                    /cannot have allow or deny together/))
check.call('deny together with allow-unauthenticated, which would ignore the deny, is refused',
           rejects?(config.call([rule('r', { 'path' => '/a', 'type' => 'path' }, 'deny' => 'n1', 'allow-unauthenticated' => true)]),
                    /cannot have allow or deny together/))
check.call('an allow-unauthenticated that is not a boolean is refused',
           rejects?(config.call([rule('r', { 'path' => '/a', 'type' => 'path' }, 'allow-unauthenticated' => 'yes')]), /should be true or false/))
check.call('a rule that is not a map is refused', rejects?(config.call(['allow everything']), /should be a map/))
check.call('a path that is not a string is refused',
           rejects?(config.call([rule('r', { 'path' => 1, 'type' => 'path' }, 'allow' => '*')]), /path should be a string/))
check.call('an unknown match-request key, which would widen the rule, is refused',
           rejects?(config.call([rule('r', { 'path' => '/a', 'type' => 'path', 'methd' => 'get' }, 'allow' => '*')]), /unknown key 'methd' in match-request/))
check.call('an invalid name is refused',
           rejects?(config.call([rule('r', { 'path' => '/a', 'type' => 'path' }, 'allow' => 'bad name!')]), /invalid name 'bad name!'/))
check.call('an RBAC permission is refused as unsupported',
           rejects?(config.call([rule('r', { 'path' => '/a', 'type' => 'path' }, 'allow' => { 'rbac' => { 'permission' => 'a:b:c' } })]), /rbac/i))
check.call('an unknown rule key is refused', rejects?(config.call([ok_rule.merge('alow' => '*')]), /alow/))
allow_rule = ->(allow) { config.call([rule('r', { 'path' => '/a', 'type' => 'path' }, 'allow' => allow)]) }
check.call('an empty extensions map, which would match every certificate, is refused',
           rejects?(allow_rule.call('extensions' => {}), /extensions/))
check.call('an extension with no accepted values is refused', rejects?(allow_rule.call('extensions' => { 'pp_role' => [] }), /extensions/))
check.call('an extension with a non-string value is refused', rejects?(allow_rule.call('extensions' => { 'pp_role' => 1 }), /extensions/))
check.call('a subject-alt-name that is not a map of name lists is refused',
           rejects?(allow_rule.call('extensions' => { Auth::Acl::Extensions::SAN => 'n1.example' }), /extensions should map/))
check.call('extensions that are not a map are refused', rejects?(allow_rule.call('extensions' => 'pp_role'), /extensions/))
check.call('an entry map with two keys is refused',
           rejects?(allow_rule.call('certname' => 'n1', 'extensions' => { 'pp_role' => 'a' }), /exactly one/))
check.call('a certname that is not a string is refused', rejects?(allow_rule.call('certname' => 1), /certname/))
check.call('an entry that is neither a string nor a map is refused', rejects?(allow_rule.call(1), /strings or maps/))
check.call('an invalid /regex/ name is refused', rejects?(allow_rule.call('/(/'), /regex/))
check.call('a sort-order of 0 is refused', rejects?(config.call([ok_rule.merge('sort-order' => 0)]), /sort-order/))
check.call('a missing sort-order is refused', rejects?(config.call([ok_rule.reject { |k, _| k == 'sort-order' }]), /sort-order/))
check.call('query-params that are not a map are refused',
           rejects?(config.call([rule('r', { 'path' => '/a', 'type' => 'path', 'query-params' => 'x' }, 'allow' => '*')]), /query-params/))
check.call('a query-params value that is not a string is refused',
           rejects?(config.call([rule('r', { 'path' => '/a', 'type' => 'path', 'query-params' => { 'x' => 1 } }, 'allow' => '*')]), /query-params/))
check.call('an allow-header-cert-info that is not a boolean is refused',
           rejects?(config.call([ok_rule], 'allow-header-cert-info' => 'yes'), /allow-header-cert-info/))
check.call('an unknown key in the authorization section is refused', rejects?(config.call([ok_rule], 'rulez' => []), /rulez/))

# ── The shipped default rules ────────────────────────────────────────────────
# The file claims to be OpenVox Server's own rules below its header.  This is
# the SHA-256 of upstream's ezbake/config/conf.d/auth.conf at commit ff56608,
# from its "authorization: {" line to the end; an edit to the copy changes it.
require 'digest'
UPSTREAM_RULES_SHA256 = 'b1130df33caf96991c1f4171f90e99a1d847d0802573e5f358c6711e6c89f062'.freeze
shipped_rules = File.read(Auth::DEFAULT_CONFIG)
check.call('default: the rules are the pinned copy of OpenVox Server\'s',
           Digest::SHA256.hexdigest(shipped_rules[shipped_rules.index("authorization: {\n")..]) == UPSTREAM_RULES_SHA256)

defaults = Auth.load(Auth::DEFAULT_CONFIG)
node = identity('n1.example')
admin = identity('admin.example', cli)
env = { 'environment' => 'production' }
check.call('default: a node gets its own catalog', allowed?(defaults, 'POST', '/puppet/v3/catalog/n1.example', node, env))
check.call('default: a node is refused another catalog', !allowed?(defaults, 'POST', '/puppet/v3/catalog/n2.example', node, env))
check.call('default: a node gets its own node object', allowed?(defaults, 'GET', '/puppet/v3/node/n1.example', node, env))
check.call('default: a node is refused another node object', !allowed?(defaults, 'GET', '/puppet/v3/node/n2.example', node, env))
check.call('default: a node saves its own report and facts',
           allowed?(defaults, 'PUT', '/puppet/v3/report/n1.example', node, env) &&
           allowed?(defaults, 'PUT', '/puppet/v3/facts/n1.example', node, env))
check.call('default: a node is refused another report and facts',
           !allowed?(defaults, 'PUT', '/puppet/v3/report/n2.example', node, env) &&
           !allowed?(defaults, 'PUT', '/puppet/v3/facts/n2.example', node, env))
check.call('default: any node reads file content and metadata',
           allowed?(defaults, 'GET', '/puppet/v3/file_content/modules/m/f', node, env) &&
           allowed?(defaults, 'GET', '/puppet/v3/file_metadatas/plugins', node, env))
check.call('default: any node backs a file up to the filebucket', allowed?(defaults, 'PUT', '/puppet/v3/file_bucket_file/sha256/abc', node, env))
check.call('default: reading the filebucket needs pp_cli_auth',
           !allowed?(defaults, 'GET', '/puppet/v3/file_bucket_file/sha256/abc', node, env) &&
           allowed?(defaults, 'GET', '/puppet/v3/file_bucket_file/sha256/abc', admin, env))
check.call('default: nothing under /puppet/v3 is open without a certificate',
           ['/puppet/v3/catalog/n1.example', '/puppet/v3/node/n1.example', '/puppet/v3/file_content/modules/m/f',
            '/puppet/v3/file_metadatas/plugins', '/puppet/v3/file_bucket_file/sha256/abc',
            '/puppet/v3/environments', '/puppet/v3/tasks'].none? { |p| allowed?(defaults, 'GET', p, ANONYMOUS, env) })
check.call('default: deleting a node object is refused', !allowed?(defaults, 'DELETE', '/puppet/v3/node/n1.example', node, env))
check.call('default: an unlisted endpoint is refused', !allowed?(defaults, 'GET', '/puppet/v3/resource/user', node, env))
# The rules were written for a regex engine whose ^ and $ anchor the whole
# path.  Ruby's anchor each line, so a path with a newline in it must never
# reach them: its second line would satisfy an own-name rule.
smuggled = ->(endpoint) { "/puppet/v3/#{endpoint}/n2.example/\n/puppet/v3/#{endpoint}/n1.example" }
check.call('default: a newline in the path does not satisfy the own-name rules',
           !allowed?(defaults, 'POST', smuggled.call('catalog'), node, env) &&
           !allowed?(defaults, 'GET', smuggled.call('node'), node, env) &&
           !allowed?(defaults, 'PUT', smuggled.call('report'), node, env) &&
           !allowed?(defaults, 'PUT', smuggled.call('facts'), node, env))
check.call('default: a trailing newline after the name is refused',
           !allowed?(defaults, 'GET', "/puppet/v3/node/n1.example\n", node, env))
check.call('a path with a control character is refused even by an allow-all rule',
           ["/a/b\n", "/a/\rb", "/a/b\0", "/a/\tb"].none? do |path|
             allowed?(auth(rule('all', { 'path' => '/', 'type' => 'path' }, 'allow-unauthenticated' => true)), 'GET', path, node)
           end)

# ── Which file is loaded ─────────────────────────────────────────────────────
require 'tmpdir'
Dir.mktmpdir do |dir|
  Puppet[:confdir] = File.join(dir, 'puppet')
  installed = File.join(dir, 'puppetserver', 'conf.d', 'auth.conf')
  check.call('auth.conf is looked for in puppetserver/conf.d beside the confdir', Auth.installed_config == installed)

  check.call('without an installed auth.conf the default rules apply',
             allowed?(Auth.load_configured, 'GET', '/puppet/v3/node/n1.example', node, env))

  FileUtils.mkdir_p(File.dirname(installed))
  File.write(installed, <<~HOCON)
    authorization: {
        version: 1
        rules: [
            {
                match-request: { path: "/puppet/v3/node", type: path, method: get }
                allow: "monitor.example"
                sort-order: 300
                name: "monitoring reads every node"
            }
        ]
    }
  HOCON
  configured = Auth.load_configured
  check.call('an installed auth.conf replaces the default rules',
             allowed?(configured, 'GET', '/puppet/v3/node/n1.example', identity('monitor.example'), env) &&
             !allowed?(configured, 'GET', '/puppet/v3/node/n1.example', node, env))

  File.write(installed, 'authorization: { version: 1, rules: [ { name: "broken" } ] }')
  broken = begin
    Auth.load_configured
    nil
  rescue Auth::ConfigError => e
    e.message
  end
  check.call('an invalid installed auth.conf is an error naming the file and the rule',
             broken.to_s.include?(installed) && broken.to_s.include?("'broken'"))

  File.write(installed, 'authorization: { version: 1, rules: [')
  unparsable = begin
    Auth.load_configured
    false
  rescue Auth::ConfigError
    true
  end
  check.call('an unparsable installed auth.conf is an error, not a fallback to the defaults', unparsable)

  # Only a file that is not there falls back to the defaults.  One that is
  # there but cannot be reached must stop the master: its rules may be
  # stricter than the defaults.
  refuses_to_load = lambda do
    Auth.load_configured
    false
  rescue Auth::ConfigError => e
    e.message.include?(installed)
  end
  File.delete(installed)
  File.symlink(File.join(dir, 'nowhere'), installed)
  check.call('an auth.conf that is a dangling link is an error, not a fallback', refuses_to_load.call)

  FileUtils.rm_rf(File.join(dir, 'puppetserver'))
  FileUtils.mkdir_p(File.join(dir, 'puppetserver'))
  File.write(File.join(dir, 'puppetserver', 'conf.d'), 'not a directory')
  check.call('an auth.conf path through something that is not a directory is an error', refuses_to_load.call)
end

# ── Identity taken from a real certificate ───────────────────────────────────
# Everything above hands the rules a hand-built identity.  These build a
# certificate and check what the master reads from it.
require 'puppet/ssl/oids'
require 'puppet/network/http'
Puppet::SSL::Oids.register_puppet_oids # as both ways of starting the master do

key = OpenSSL::PKey::RSA.new(2048)
x509 = OpenSSL::X509::Certificate.new
x509.version = 2
x509.serial = 1
x509.subject = x509.issuer = OpenSSL::X509::Name.parse('/CN=admin.example')
x509.public_key = key.public_key
x509.not_before = Time.now - 60
x509.not_after = Time.now + 600
factory = OpenSSL::X509::ExtensionFactory.new(x509, x509)
x509.add_extension(factory.create_extension('subjectAltName', 'DNS:one.example,DNS:two.example,IP:192.0.2.1'))
x509.add_extension(OpenSSL::X509::Extension.new('1.3.6.1.4.1.34380.1.3.39', OpenSSL::ASN1::UTF8String.new('true').to_der))
x509.add_extension(OpenSSL::X509::Extension.new('1.3.6.1.4.1.34380.1.1.13', OpenSSL::ASN1::UTF8String.new('db').to_der))
x509.sign(key, OpenSSL::Digest.new('SHA256'))
certificate = Puppet::SSL::Certificate.from_instance(x509)

read = Auth::Identity.extensions_of(certificate)
check.call('a certificate extension is read under its short name and its OID',
           read['pp_cli_auth'] == 'true' && read['1.3.6.1.4.1.34380.1.3.39'] == 'true' &&
           read['pp_role'] == 'db' && read['1.3.6.1.4.1.34380.1.1.13'] == 'db')
check.call('subject alternative names are read as DNS names and IP addresses',
           read['subject-alt-name'] == { 'dns-name' => %w[one.example two.example], 'ip' => ['192.0.2.1'] })
check.call('no certificate means no extensions', Auth::Identity.extensions_of(nil) == {})

request_with = lambda do |params, cert|
  Puppet::Network::HTTP::Request.new({}, params, 'GET', '/puppet/v3/file_bucket_file/sha256/abc', '/puppet/v3/file_bucket_file/sha256/abc', cert, nil)
end
from_cert = Auth::Identity.from_request(request_with.call({ authenticated: true, node: 'admin.example' }, certificate))
check.call('a request identity carries the verified name and the certificate extensions',
           from_cert.authenticated && from_cert.name == 'admin.example' && from_cert.extensions['pp_cli_auth'] == 'true')
check.call('default: the identity read from a pp_cli_auth certificate may read the filebucket',
           allowed?(defaults, 'GET', '/puppet/v3/file_bucket_file/sha256/abc', from_cert, env))
unverified = Auth::Identity.from_request(request_with.call({ authenticated: false, node: 'admin.example' }, certificate))
check.call('default: the same certificate, not verified by the web server, may not',
           !unverified.authenticated && !allowed?(defaults, 'GET', '/puppet/v3/file_bucket_file/sha256/abc', unverified, env))
borrowed = Auth::Identity.from_request(request_with.call({ authenticated: true, node: 'n1.example' }, certificate))
check.call('a certificate issued to another name lends its extensions to nobody',
           borrowed.authenticated && borrowed.name == 'n1.example' && borrowed.extensions == {})
check.call('default: a verified client presenting an administrator certificate may not read the filebucket',
           !allowed?(defaults, 'GET', '/puppet/v3/file_bucket_file/sha256/abc', borrowed, env))

# ── The request handler's use of the rules ───────────────────────────────────
V3 = Puppet::Network::HTTP::API::Master::V3
V3.instance_variable_set(:@authorization, auth(
  rule('recursive listings', { 'path' => '/puppet/v3/file_metadatas', 'type' => 'path', 'query-params' => { 'recurse' => 'true', 'depth' => %w[1 2] } },
       'allow' => '*')
))
authorized = lambda do |params|
  request = Puppet::Network::HTTP::Request.new({}, { authenticated: true, node: 'n1.example' }.merge(params), 'GET',
                                               '/puppet/v3/file_metadatas/plugins', '/puppet/v3/file_metadatas/plugins', nil, nil)
  V3.authorize(request)
  true
rescue Puppet::Network::HTTP::Error::HTTPNotAuthorizedError
  false
end
check.call('query-params rules match the handler\'s typed parameters', authorized.call(recurse: true, depth: 2))
check.call('query-params rules refuse another typed value', !authorized.call(recurse: false, depth: 2))
check.call('query-params rules refuse a missing parameter', !authorized.call(recurse: true))

# A refused path with a newline in it must not start a line of its own in the
# log, nor in the error that the handler logs again.
logged = []
Puppet::Util::Log.newdestination(Puppet::Test::LogCollector.new(logged))
Puppet::Util::Log.level = :err
forged = "/puppet/v3/catalog/x\nError: forged line"
request = Puppet::Network::HTTP::Request.new({}, { authenticated: true, node: "n1\nError: forged name" }, 'GET', forged, forged, nil, nil)
refusal = begin
  V3.authorize(request)
  nil
rescue Puppet::Network::HTTP::Error::HTTPNotAuthorizedError => e
  e.message
end
denial = logged.map(&:message).grep(/Forbidden request/)
check.call('a refused path with a newline is logged on one line',
           denial.size == 1 && !denial.first.include?("\n") && denial.first.include?('x\\nError: forged line'))
check.call('a client name with a newline is logged on one line', denial.size == 1 && denial.first.include?('n1\\nError: forged name'))
check.call('the error for a refused path with a newline is one line',
           !refusal.nil? && !refusal.include?("\n") && refusal.include?('x\\nError: forged line'))

puts "done - #{checks} checks"
