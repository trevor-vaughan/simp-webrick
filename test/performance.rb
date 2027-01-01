#!/usr/bin/env ruby
# frozen_string_literal: true

# Repeatable performance comparison of the Passenger and Puma masters.
#
#   ./test/performance.rb            # measure a compose stack that is already up
#   ./test/performance.rb --up       # start the stack, measure, tear it down
#   ruby - --self-test < test/performance.rb   # check the statistics only
#
# Every master is sent the same requests, as the same node, in the same order:
# a node lookup, the plugin file listing and a catalog compile with facts,
# which are the requests an agent run makes.  Each is measured on its own over
# kept-open connections, and then together as an "agent run": a new connection
# for the three in turn.  A measurement is REQUESTS of these from CONCURRENCY
# threads; it is repeated ROUNDS times with the masters interleaved, and the
# reported figure is the median round.  For an agent run, "req/s" is runs.
#
# Tunables (environment): PERF_REQUESTS (200), PERF_CONCURRENCY (8),
# PERF_ROUNDS (3), PERF_SCENARIOS (all; a comma-separated list of node,
# plugins, catalog, agent run).  Results go to stdout as a table and to
# .test-output/performance/<UTC time>.json in full.
#
# Only the Ruby standard library is used, so this runs on the host without the
# gems the masters need.

require 'cgi'
require 'etc'
require 'fileutils'
require 'json'
require 'net/http'
require 'open3'
require 'openssl'
require 'securerandom'
require 'time'

module Performance
  NODE = 'perf.localdomain'
  # The client container's own identity belongs to the integration suite,
  # which wipes and re-issues it; the load is sent under a separate one.
  NODE_SSLDIR = '/var/tmp/performance-ssl'
  CLIENT_CONTAINER = 'simp-webrick_puppet-client_1'
  COMPOSE_FILE = 'docker/docker-compose.yml'
  RESULTS_DIR = '.test-output/performance'

  Target = Struct.new(:name, :host, :port, :container)
  TARGETS = [
    Target.new('passenger', 'puppet.passenger.localdomain', 8140, 'simp-webrick_puppet-master_1'),
    Target.new('puma', 'puppet.puma.localdomain', 8143, 'simp-webrick_puppet-puma_1')
  ].freeze

  # ── Statistics ──────────────────────────────────────────────────────────────

  # Nearest-rank percentile of an ascending list; nil when the list is empty.
  def self.percentile(sorted, percent)
    return nil if sorted.empty?

    sorted[[(percent / 100.0 * sorted.size).ceil - 1, 0].max]
  end

  def self.median(values)
    present = values.compact.sort
    return nil if present.empty?

    middle = present.size / 2
    present.size.odd? ? present[middle] : ((present[middle - 1] + present[middle]) / 2.0).round(2)
  end

  # One run: latencies (seconds) of the requests that succeeded, how many
  # failed, and the wall-clock time the whole run took.
  def self.summarize(latencies, failures, wall)
    sorted = latencies.sort
    in_ms = ->(seconds) { seconds && (seconds * 1000).round(1) }
    {
      'requests' => latencies.size + failures,
      'failures' => failures,
      'requests_per_second' => wall.positive? ? (latencies.size / wall).round(2) : nil,
      'p50_ms' => in_ms.call(percentile(sorted, 50)),
      'p95_ms' => in_ms.call(percentile(sorted, 95)),
      'p99_ms' => in_ms.call(percentile(sorted, 99)),
      'max_ms' => in_ms.call(sorted.last)
    }
  end

  # The median of each figure across rounds, with failures added up and the
  # spread of the throughput kept so that a noisy run is visible as one.
  def self.combine(rounds)
    rates = rounds.map { |round| round['requests_per_second'] }.compact
    combined = %w[requests_per_second p50_ms p95_ms p99_ms max_ms].to_h do |key|
      [key, median(rounds.map { |round| round[key] })]
    end
    combined.merge(
      'failures' => rounds.sum { |round| round['failures'] },
      'requests_per_second_min' => rates.min,
      'requests_per_second_max' => rates.max
    )
  end

  # ── Containers ──────────────────────────────────────────────────────────────

  def self.engine
    @engine ||= %w[podman docker].find { |name| system('sh', '-c', "command -v #{name}", out: File::NULL) } ||
                abort('Error: neither podman nor docker found')
  end

  def self.compose
    engine == 'podman' ? ['podman-compose', '-f', COMPOSE_FILE] : ['docker', 'compose', '-f', COMPOSE_FILE]
  end

  def self.container_exec(container, *command)
    Open3.capture2e(engine, 'exec', container, *command)
  end

  def self.passenger_pool_size
    File.read('docker/master/apache.conf')[/^PassengerMaxPoolSize\s+(\d+)/, 1]
  end

  def self.stack_up
    env = {
      'POSTGRES_PASSWORD' => ENV.fetch('POSTGRES_PASSWORD') { SecureRandom.hex(16) },
      # Both masters get the same number of compilers.
      'PUPPET_SERVER_WORKERS' => passenger_pool_size
    }
    system(env, *compose, 'up', '-d', '--build') || abort("FATAL: #{compose.join(' ')} up failed")
  end

  def self.stack_down
    system(*compose, 'down', '--timeout', '5', out: File::NULL, err: File::NULL)
    # podman-compose can leave containers behind; remove what is left by name.
    names, = Open3.capture2(engine, 'ps', '-a', '--filter', 'name=simp-webrick_', '--format', '{{.Names}}')
    names.split.each { |name| system(engine, 'rm', '-f', name, out: File::NULL, err: File::NULL) }
  end

  # Proportional set size of every process in the container, in MiB.  Unlike
  # RSS it counts a page shared by forked workers once, not once per worker.
  def self.memory_mib(container)
    # Privileged and as root: the processes belong to several users, and those
    # that dropped root can otherwise be read by nobody.  cat's exit status is
    # not checked, because a process may end while it is being read.
    out, = Open3.capture2(engine, 'exec', '--privileged', '--user', '0', container,
                          'sh', '-c', 'cat /proc/[0-9]*/smaps_rollup 2>/dev/null')
    kib = out.scan(/^Pss:\s+(\d+) kB/).sum { |(value)| value.to_i }
    kib.zero? ? nil : (kib / 1024.0).round(1)
  end

  # ── The node the load is sent as ────────────────────────────────────────────

  AGENT = ['puppet', 'agent', '--test', '--certname', NODE, '--ssldir', NODE_SSLDIR,
           '--server', TARGETS.first.host, '--ca_server', TARGETS.first.host, '--waitforcert', '30'].freeze

  # An agent run enrols the node and stores its facts.  It is retried because
  # on a stack that has just started the master or OpenVoxDB may not be ready.
  def self.enrol_node(attempts)
    out = nil
    attempts.times do
      out, status = container_exec(CLIENT_CONTAINER, *AGENT)
      return if [0, 2].include?(status.exitstatus)

      sleep 5
    end
    abort("FATAL: the agent run for #{NODE} did not succeed:\n#{out}")
  end

  def self.read_from_client(path)
    out, status = container_exec(CLIENT_CONTAINER, 'cat', path)
    abort("FATAL: cannot read #{path} from #{CLIENT_CONTAINER}: #{out}") unless status.success?
    out
  end

  def self.node_facts
    out, status = Open3.capture2(engine, 'exec', CLIENT_CONTAINER, 'puppet', 'facts', 'find', NODE,
                                 '--certname', NODE, '--ssldir', NODE_SSLDIR, '--render-as', 'json')
    abort("FATAL: cannot read the facts of #{NODE}") unless status.success?
    JSON.parse(out) # fails loudly here rather than as 200 requests refused by the master
    out
  end

  # ── Requests ────────────────────────────────────────────────────────────────

  # Puppet's own encoding (Puppet::Util.uri_query_encode): the master does not
  # read "+" as a space when it decodes the facts.
  def self.encode(text)
    CGI.escape(text).gsub('+', '%20')
  end

  # The catalog request an agent sends: the facts are encoded once as a value
  # and again as part of the form.
  def self.catalog_body(facts_json)
    { 'environment' => 'production', 'facts_format' => 'application/json',
      'facts' => encode(facts_json) }.map { |key, value| "#{key}=#{encode(value)}" }.join('&')
  end

  # What one unit of load is: the requests it sends, in order, and whether it
  # opens a connection of its own for them or shares a kept-open one.
  Scenario = Struct.new(:requests, :own_connection)

  def self.scenarios(facts_json)
    body = catalog_body(facts_json)
    node = lambda { Net::HTTP::Get.new("/puppet/v3/node/#{NODE}?environment=production") }
    plugins = lambda {
      Net::HTTP::Get.new('/puppet/v3/file_metadatas/plugins?recurse=true&links=follow' \
                         '&checksum_type=sha256&source_permissions=ignore&environment=production')
    }
    catalog = lambda {
      request = Net::HTTP::Post.new("/puppet/v3/catalog/#{NODE}?environment=production")
      request['Content-Type'] = 'application/x-www-form-urlencoded'
      request.body = body
      request
    }
    {
      'node' => Scenario.new([node], false),
      'plugins' => Scenario.new([plugins], false),
      'catalog' => Scenario.new([catalog], false),
      # As an agent does it: connect, ask for each in turn, disconnect.  This
      # is the only one that pays for TLS handshakes and that depends on how a
      # master shares new connections out among its workers.
      'agent run' => Scenario.new([node, plugins, catalog], true)
    }
  end

  def self.connection(target, identity)
    http = Net::HTTP.new(target.host, target.port)
    http.ipaddr = '127.0.0.1' # the published port; the name is still what TLS verifies
    http.use_ssl = true
    http.verify_mode = OpenSSL::SSL::VERIFY_PEER
    http.cert_store = identity[:store]
    http.cert = identity[:cert]
    http.key = identity[:key]
    http.read_timeout = 120
    http
  end

  # Run the scenario COUNT times from CONCURRENCY threads and time each one.
  # A thread keeps one connection open for all of its turns unless the
  # scenario asks for a connection of its own, which is then part of its time.
  def self.run(target, identity, scenario, count, concurrency)
    tickets = Queue.new
    count.times { tickets << true }
    tickets.close
    latencies = Queue.new
    failures = Queue.new

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Array.new(concurrency) do
      Thread.new do
        http = connection(target, identity)
        while tickets.pop
          sent = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          begin
            http.start unless http.started?
            refused = scenario.requests.lazy.map do |build|
              request = build.call
              request['Accept'] = 'application/json'
              http.request(request).code
            end.find { |code| code != '200' }
            if refused
              failures << "HTTP #{refused}"
            else
              latencies << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - sent)
            end
          rescue IOError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError => e
            failures << "#{e.class}: #{e.message}"
            http.finish if http.started?
          end
          if scenario.own_connection
            http.finish if http.started?
            http = connection(target, identity) # a new object: an agent does not resume a TLS session
          end
        end
      ensure
        http.finish if http&.started?
      end
    end.each(&:join)
    wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    reasons = Array.new(failures.size) { failures.pop }
    summary = summarize(Array.new(latencies.size) { latencies.pop }, reasons.size, wall)
    summary['failure_reasons'] = reasons.tally unless reasons.empty?
    summary
  end

  # ── Main ────────────────────────────────────────────────────────────────────

  def self.workers
    puma, = container_exec(TARGETS.last.container, 'printenv', 'PUPPET_SERVER_WORKERS')
    { 'passenger' => passenger_pool_size.to_i, 'puma' => puma.to_i }
  end

  def self.metadata(settings)
    revision, = Open3.capture2('git', 'rev-parse', '--short', 'HEAD')
    dirty, = Open3.capture2('git', 'status', '--porcelain')
    {
      'time' => Time.now.utc.iso8601,
      'revision' => revision.strip + (dirty.empty? ? '' : '-dirty'),
      'processors' => Etc.nprocessors,
      'workers' => workers,
      'node' => NODE
    }.merge(settings)
  end

  def self.report(results)
    puts format('%-9s %-10s %9s %14s %9s %9s %9s %9s', 'request', 'master', 'req/s',
                '(min-max)', 'p50 ms', 'p95 ms', 'p99 ms', 'failures')
    results['scenarios'].each do |scenario, targets|
      targets.each do |target, row|
        puts format('%-9s %-10s %9s %14s %9s %9s %9s %9s', scenario, target, row['requests_per_second'],
                    "#{row['requests_per_second_min']}-#{row['requests_per_second_max']}",
                    row['p50_ms'], row['p95_ms'], row['p99_ms'], row['failures'])
      end
    end
    results['memory_mib'].each { |target, mib| puts "memory after the run: #{target} #{mib || 'unknown'} MiB" }
  end

  def self.main(arguments)
    unknown = arguments - ['--up']
    abort("Usage: #{$PROGRAM_NAME} [--up]") unless unknown.empty?
    settings = { 'requests' => Integer(ENV.fetch('PERF_REQUESTS', '200')),
                 'concurrency' => Integer(ENV.fetch('PERF_CONCURRENCY', '8')),
                 'rounds' => Integer(ENV.fetch('PERF_ROUNDS', '3')) }
    abort('Error: PERF_REQUESTS, PERF_CONCURRENCY and PERF_ROUNDS must be 1 or more') unless settings.values.all?(&:positive?)

    started_here = arguments.include?('--up')
    stack_up if started_here
    begin
      measure(settings, started_here ? 60 : 1)
    ensure
      stack_down if started_here
    end
  end

  def self.measure(settings, enrol_attempts)
    enrol_node(enrol_attempts)
    store = OpenSSL::X509::Store.new
    read_from_client("#{NODE_SSLDIR}/certs/ca.pem")
      .scan(/-----BEGIN CERTIFICATE-----.+?-----END CERTIFICATE-----/m)
      .each { |pem| store.add_cert(OpenSSL::X509::Certificate.new(pem)) }
    identity = {
      store: store,
      cert: OpenSSL::X509::Certificate.new(read_from_client("#{NODE_SSLDIR}/certs/#{NODE}.pem")),
      key: OpenSSL::PKey.read(read_from_client("#{NODE_SSLDIR}/private_keys/#{NODE}.pem"))
    }
    builders = scenarios(node_facts)
    if (wanted = ENV['PERF_SCENARIOS'])
      names = wanted.split(',').map(&:strip)
      unknown = names - builders.keys
      abort("Error: PERF_SCENARIOS names #{unknown.join(', ')}; there are #{builders.keys.join(', ')}") unless unknown.empty?
      builders = builders.slice(*names)
    end
    info = metadata(settings)
    unless info['workers'].values.uniq.size == 1
      warn "WARNING: the masters have different numbers of workers (#{info['workers']}); " \
           'the comparison is not like for like.'
    end

    # Warm every worker of every master: Passenger starts its pool on demand.
    builders.each_value do |scenario|
      TARGETS.each { |target| run(target, identity, scenario, settings['concurrency'] * 5, settings['concurrency']) }
    end

    rounds = Hash.new { |hash, key| hash[key] = Hash.new { |inner, name| inner[name] = [] } }
    settings['rounds'].times do |round|
      builders.each do |name, scenario|
        TARGETS.each do |target|
          warn "round #{round + 1}/#{settings['rounds']}: #{name} on #{target.name}"
          rounds[name][target.name] << run(target, identity, scenario, settings['requests'], settings['concurrency'])
        end
      end
    end

    results = info.merge(
      'scenarios' => rounds.transform_values do |targets|
        targets.transform_values { |runs| combine(runs).merge('rounds' => runs) }
      end,
      'memory_mib' => TARGETS.to_h { |target| [target.name, memory_mib(target.container)] }
    )
    FileUtils.mkdir_p(RESULTS_DIR)
    path = File.join(RESULTS_DIR, "#{info['time'].delete(':')}.json")
    File.write(path, JSON.pretty_generate(results))
    report(results)
    puts "full results: #{path}"

    failed = results['scenarios'].values.flat_map(&:values).sum { |row| row['failures'] }
    abort("FAILED: #{failed} requests did not return 200; the figures above are not a valid measurement.") if failed.positive?
  end

  # ── Self-test ───────────────────────────────────────────────────────────────

  # Prints one "ok"/"not ok" line per check, then "done - N checks", which is
  # the form test/integration.sh reads.
  def self.self_test
    checks = 0
    check = lambda do |description, ok|
      puts "#{ok ? 'ok' : 'not ok'} - #{description}"
      checks += 1
    end
    hundred = (1..100).map(&:to_f)

    check.call('the 50th percentile of 1..100 is 50', percentile(hundred, 50) == 50.0)
    check.call('the 95th percentile of 1..100 is 95', percentile(hundred, 95) == 95.0)
    check.call('the 99th percentile of a short list is its largest value', percentile([1.0, 2.0, 3.0], 99) == 3.0)
    check.call('a single value is every percentile', percentile([7.0], 50) == 7.0 && percentile([7.0], 99) == 7.0)
    check.call('an empty list has no percentile', percentile([], 95).nil?)
    check.call('the median of an odd count is the middle value', median([3, 1, 2]) == 2)
    check.call('the median of an even count is the mean of the middle two', median([4, 1, 3, 2]) == 2.5)
    check.call('the median ignores missing values', median([nil, 5, nil]) == 5)
    check.call('the median of nothing is nothing', median([nil]).nil?)

    summary = summarize([0.2, 0.1, 0.4, 0.3], 1, 2.0)
    check.call('a summary counts failed requests as requests', summary['requests'] == 5 && summary['failures'] == 1)
    check.call('throughput counts only the requests that succeeded', summary['requests_per_second'] == 2.0)
    check.call('latencies are reported in milliseconds, unsorted input or not',
               summary['p50_ms'] == 200.0 && summary['max_ms'] == 400.0)
    failed = summarize([], 3, 1.0)
    check.call('a run in which every request failed has no latency figures',
               failed['p50_ms'].nil? && failed['max_ms'].nil? && failed['requests_per_second'] == 0.0)

    combined = combine([summarize([0.1], 0, 1.0), summarize([0.3], 2, 1.0), summarize([0.2], 0, 0.5)])
    check.call('rounds combine to the median round', combined['p50_ms'] == 200.0)
    check.call('rounds keep the spread of the throughput',
               combined['requests_per_second_min'] == 1.0 && combined['requests_per_second_max'] == 2.0)
    check.call('failures add up across rounds', combined['failures'] == 2)

    body = catalog_body('{"a b":"c+d"}')
    facts = CGI.unescape(body[/facts=([^&]*)/, 1]) # the form layer, as the master removes it
    check.call('facts survive the two layers of encoding',
               !facts.include?('+') && !facts.include?(' ') && CGI.unescape(facts) == '{"a b":"c+d"}')

    puts "done - #{checks} checks"
  end
end

if ARGV == ['--self-test']
  Performance.self_test
else
  Performance.main(ARGV)
end
