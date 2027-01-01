# Checks that the Rack application refuses to load with an invalid auth.conf,
# so that Passenger reports the reason at startup instead of the master
# answering every request with an error.
#
# Loads a copy of the installed config.ru that differs only in its confdir, a
# scratch one holding an auth.conf with a misspelt key.
#
# Run inside the Passenger master container by test/integration.sh:
#   ruby - < test/ruby/rack_startup.rb
# Prints one "ok"/"not ok" line per check, then "done - N checks".
Encoding.default_external = 'UTF-8' # config.ru is UTF-8; an exec'd Ruby may default to US-ASCII
require 'fileutils'
require 'rack'
require 'tmpdir'

checks = 0
check = lambda do |desc, ok|
  puts "#{ok ? 'ok' : 'not ok'} - #{desc}"
  checks += 1
end

error = nil
Dir.mktmpdir do |dir|
  FileUtils.mkdir_p(["#{dir}/puppet", "#{dir}/puppetserver/conf.d"])
  File.write("#{dir}/puppetserver/conf.d/auth.conf", <<~CONF)
    authorization: { version: 1, rules: [
      { match-request: { path: "/", type: path }, alow: "*", sort-order: 500, name: "typo" }
    ] }
  CONF
  installed = File.read('/usr/share/puppet/server/config.ru')
  scratch = installed.sub('"/etc/puppetlabs/puppet"', "\"#{dir}/puppet\"")
  check.call('the copy of config.ru points at the scratch confdir', scratch != installed)
  File.write("#{dir}/config.ru", scratch)

  begin
    $stdout = File.open(File::NULL, 'w') # the application logs to the console as it loads
    Rack::Builder.parse_file("#{dir}/config.ru")
  rescue StandardError => e
    error = e
  ensure
    $stdout = STDOUT
  end
  check.call('an invalid auth.conf keeps the Rack application from loading', !error.nil?)
  check.call('the error names the file', error.to_s.include?("#{dir}/puppetserver/conf.d/auth.conf"))
  check.call('the error names the misspelt key', error.to_s.include?("unknown key 'alow'"))
end

puts "done - #{checks} checks"
