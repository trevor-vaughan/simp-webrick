namespace :test do
  desc "Run integration tests; starts the compose stack automatically if not already up"
  task :integration do
    # Probe the CA endpoint.  If it answers the stack is already running, so run
    # tests against it without touching its lifecycle.  Otherwise pass --up so
    # integration.sh manages start and tear-down itself.
    stack_up = system(
      'curl', '-sfk', '--max-time', '3',
      'https://localhost:8141/puppet-ca/v1/certificate/ca',
      out: File::NULL, err: File::NULL
    )

    exec 'test/integration.sh', *(stack_up ? [] : ['--up'])
  end

  desc "Force a fresh compose stack: start, run integration tests, tear down"
  task 'integration:full' do
    exec 'test/integration.sh', '--up'
  end

  desc "Compare the Passenger and Puma masters under load; starts the compose stack if not already up"
  task :performance do
    # Same probe as test:integration: an answering CA means the stack is up
    # and its lifecycle is somebody else's.
    stack_up = system(
      'curl', '-sfk', '--max-time', '3',
      'https://localhost:8141/puppet-ca/v1/certificate/ca',
      out: File::NULL, err: File::NULL
    )

    exec 'test/performance.rb', *(stack_up ? [] : ['--up'])
  end

  desc "Run integration tests against Minikube; force-rebuilds the stack for a clean run"
  task 'integration:k8s' do
    sh 'k8s/minikube-deploy.sh', '--force'
    exec 'test/integration.sh', '--k8s'
  end
end

desc "Run all tests (starts compose stack automatically if not already up)"
task test: ['test:integration']
