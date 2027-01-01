# -*- encoding: utf-8 -*-
$LOAD_PATH.unshift File.expand_path('../lib', __FILE__)
require 'simp/webrick/version'

Gem::Specification.new do |s|
  s.name        = 'simp-webrick'
  s.summary     = 'Adding webrick back to Puppet'
  s.description = <<-EOF
    We missed you webrick
  EOF
  s.version     = Simp::Webrick::VERSION
  s.license     = 'Apache-2.0'
  s.authors     = ['Trevor Vaughan']
  s.email       = 'simp@simp-project.org'
  s.homepage    = 'https://github.com/simp/rubygem-simp-webrick'
  s.metadata = {
                 'issue_tracker' => 'https://simp-project.atlassian.net'
               }
  s.required_ruby_version = ['>= 3.1', '< 3.4']
  s.add_runtime_dependency 'puppet', ['>= 7.0', '< 9.0']
  s.add_runtime_dependency 'hocon', '~> 1.4'
  s.add_runtime_dependency 'puma', '~> 8.2'
  s.add_runtime_dependency 'rack', '~> 3.0'
  s.add_runtime_dependency 'webrick', ['>= 1.8.2', '< 2']

  ### s.files = Dir['Rakefile', '{bin,lib,spec}/**/*', 'README*', 'LICENSE*'] & `git ls-files -z .`.split("\0")
  s.files       = `git ls-files`.split("\n")
  s.test_files  = `git ls-files -- {test,spec,features}/*`.split("\n")
  s.executables = `git ls-files -- bin/*`.split("\n").map{ |f| File.basename(f) }
end
