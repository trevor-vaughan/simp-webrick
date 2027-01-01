# Checks that a master remembers that a library is not installed instead of
# searching every installed gem for it again on each request.  Puppet asks for
# optional libraries (the PSON format's, for one) while it picks a response
# format, so without this every request pays for a failed `require`.
#
# Run inside the Passenger master container by test/integration.sh, once for
# the Rack application and once for the WEBrick application's defaults:
#   ruby - rack    < test/ruby/feature_cache.rb
#   ruby - webrick < test/ruby/feature_cache.rb
# Prints one "ok"/"not ok" line per check, then "done - N checks".
Encoding.default_external = 'UTF-8' # config.ru is UTF-8; an exec'd Ruby may default to US-ASCII
$LOAD_PATH.unshift('/usr/share/puppet_webrick/lib')
require 'puppet'

checks = 0
check = lambda do |desc, ok|
  puts "#{ok ? 'ok' : 'not ok'} - #{desc}"
  checks += 1
end

case ARGV.fetch(0)
when 'rack'
  require 'rack'
  begin
    $stdout = File.open(File::NULL, 'w') # the application logs to the console as it loads
    Rack::Builder.parse_file('/usr/share/puppet/server/config.ru')
  ensure
    $stdout = STDOUT
  end
when 'webrick'
  require 'puppet/application/master'
  Puppet.initialize_settings([])
  Puppet::Application::Master.new(Puppet::Util::CommandLine.new('puppet', ['master'])).initialize_app_defaults
end

attempts = 0
Kernel.prepend(Module.new do
  define_method(:require) do |name|
    attempts += 1 if name == 'no_such_library_for_feature_cache'
    super(name)
  end
end)
Puppet.features.add(:feature_cache_probe, libs: ['no_such_library_for_feature_cache'])

results = Array.new(3) { Puppet.features.feature_cache_probe? }
check.call('a feature whose library is missing is reported as unavailable', results == [false, false, false])
check.call('the missing library is looked for once, not on every use', attempts == 1)

puts "done - #{checks} checks"
