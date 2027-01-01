![](assets/product-demonstration.jpg)
# Recreate the Ruby puppet server

---

> 🤖 LLM/AI WARNING 🤖
>
> This project was partially written by [Claude](https://claude.ai/) using Sonnet
> 4.5. It has been reviewed and tested, but use in production at your own
> discretion.
>
> 🤖 LLM/AI WARNING 🤖

---

#### Table of Contents
<!-- vim-markdown-toc GFM -->

* [Description](#description)
* [Architecture](#architecture)
  * [Authorization](#authorization)
* [Setup](#setup)
  * [Requirements](#requirements)
  * [The Go CA](#the-go-ca)
  * [Pinned images and actions](#pinned-images-and-actions)
  * [Beginning with simp-webrick](#beginning-with-simp-webrick)
    * [Running from Ruby](#running-from-ruby)
    * [Running in podman (recommended)](#running-in-podman-recommended)
      * [Full stack with Go CA](#full-stack-with-go-ca)
      * [Trusting the CA](#trusting-the-ca)
      * [Standalone Compiler](#standalone-compiler)
      * [Scale-out Compiler (Puma)](#scale-out-compiler-puma)
      * [Master only (Behind Passenger)](#master-only-behind-passenger)
    * [Running in minikube](#running-in-minikube)
* [Testing](#testing)
  * [Compose (podman)](#compose-podman)
  * [Minikube](#minikube)
* [Go CA API Reference](#go-ca-api-reference)
* [TODO](#todo)

<!-- vim-markdown-toc -->

## Description

* Want an easy-to-scale Puppet Server that's quick to start and a LOT lighter
  than [Trapperkeeper]?
* Missing the days of running `puppet master --no-daemonize --debug --verbose`
  to debug your janky server-side compiles?
* Good news: **This project is for you!**

Forked from https://github.com/puppetlabs/puppet, commit [`fd4024d`]—the final
commit before the tragic merge of [puppet#6794].

:fire::warning::fire:
WARNING: **MASSIVE WORK IN PROGRESS** _(…but it seems to work :-D)_
:fire::warning::fire:

## Architecture

This project has two components that work together:

```
┌─────────────────────────────────────────────────────────┐
│                     Puppet Agents                        │
└──────────────────────┬──────────────────────────────────┘
                       │ HTTPS :8140
          ┌────────────▼────────────┐
          │   simp-webrick          │
          │   (this repo)           │
          │   Passenger + Apache    │
          │   Puppet 8 master       │
          └────────────┬────────────┘
                       │ HTTPS :8140 (internal)
                       │  proxy CA bootstrap endpoints
          ┌────────────▼────────────┐
          │   puppet-ca             │
          │   (Go CA — see below)   │
          │   Certificate Authority │
          └─────────────────────────┘
```

The **master** (`simp-webrick`) handles catalog compilation, file serving, and
report submission.  All certificate operations (signing CSRs, issuing certs,
managing the CRL) are delegated to the **Go CA** (`puppet-ca`).

On startup the master bootstraps its own TLS certificate from the Go CA via
its HTTP API, then serves agents over HTTPS.  The CRL is refreshed
automatically in the background based on the CRL's own `nextUpdate` field.

### Authorization

The master API (`/puppet/v3`) is authorized the way OpenVox Server authorizes
it: by the rules in `auth.conf`, in the same HOCON format with the same
meaning (`match-request`, `allow`, `deny`, `allow-unauthenticated`,
`sort-order`; see the
[rule reference](https://github.com/puppetlabs/trapperkeeper-authorization/blob/main/doc/authorization-config.md)).
An `auth.conf` written for OpenVox Server works here unchanged.

The file is read from where OpenVox Server keeps it,
`/etc/puppetlabs/puppetserver/conf.d/auth.conf` (`puppetserver/conf.d/auth.conf`
beside the master's `confdir`).  The container images install OpenVox Server's
own default rules there; mount your file over it to change them.  Without a
file the same defaults apply; a file that is there but cannot be reached (a
dangling link, a directory the master may not enter) is an error, not a reason
to use the defaults.  The rules are read once at startup, so restart
the master (or reload Apache) after changing them.  A file that cannot be read
or is invalid keeps the master from starting, with a message naming the rule at
fault: the standalone server exits, and under Passenger the application fails
to start, every request is answered with 500 and the message is in Apache's
error log.

With the default rules, a request without a verified client certificate is
refused, and a certificate only opens its own node's data: a node may fetch
its own catalog and node object and submit its own report and facts.  File
content and metadata are readable by any authenticated node.  Any node may
back a file up to the filebucket, but reading it back requires a certificate
carrying the `pp_cli_auth` extension.

The standalone and Passenger servers hold a request body in memory before the request is authorized,
so a client without a certificate may send no more than 1 MiB.  The standalone
server answers a larger body with 413 and any chunked one with 411, without
reading it; under Passenger, Apache answers 413 (`LimitRequestBody` in
`docker/master/apache.conf`).  Clients with a certificate are not held to
that: reports and file backups have no natural ceiling.  The Puma server needs
no such limit, since it accepts no client without a certificate.

Differences from OpenVox Server:

* Where its implementation is looser than its documentation, the
  documentation is followed.  An exact name matches only that name, not its
  parent or child domains; a backreference such as `$1` is compared as a
  literal name, so a path segment of `*` is not a wildcard; and names are
  matched against the certificate's CN only, not its subject alternative
  names.
* `rbac` permissions (Puppet Enterprise) are rejected when the file is loaded.
* `allow-header-cert-info` has no effect.  The web server decides how clients
  are identified: the TLS handshake under WEBrick, Apache's verified headers
  under Passenger.
* Name regexes (`/.../`) and `type: regex` paths use Ruby's regular expression
  syntax rather than Java's.
* A request whose decoded path contains a control character (a newline, for
  example) is refused before any rule is consulted.  Ruby's `^` and `$` anchor
  each line, where Java's anchor the whole path, so such a path could
  otherwise satisfy a rule like `^/puppet/v3/catalog/([^/]+)$` on its second
  line.
* Only `/puppet/v3` is served, so rules for other endpoints never match.
* The pre-Puppet 7 `auth.conf` format is not supported.

## Setup

### Requirements

For the full stack (recommended):

* [podman] + [podman-compose] ≥ 1.5, **or** [docker] + [docker compose] (v2) / [docker-compose] (v1)
* Network access to `ghcr.io` for the CA image (see [The Go CA](#the-go-ca))

For the Minikube / Kubernetes path:

* All of the above, plus [minikube] and [kubectl]

For running the integration tests (see [Testing](#testing)):

* `curl` and `openssl` on the host

For executing the master directly with Ruby:

* [Ruby], a version `required_ruby_version` in `simp-webrick.gemspec` accepts
  (the `puppet` gem does not load under Bundler on 3.4)
* [Bundler]

### The Go CA

The CA is [vx-cadno](https://github.com/voxpupuli/vx-cadno) (formerly
golang-puppet-ca), run from its published container image.  There is nothing to
clone or build: `docker/docker-compose.yml` and `k8s/puppet-ca.yml` reference
the image by digest, and `docker/ca/config.yaml` is its configuration in both
stacks, with `docker/ca/autosign.conf` as the list of names it signs without
review.

The digest pins one build of upstream's floating `edge` tag, the only tag
published so far.  To move to a newer build, follow "Pinning `edge`" in
vx-cadno's `docs/container-images.md`, replace the digest in both files, and
run the integration tests.

### Pinned images and actions

Nothing moves these pins automatically; each is bumped by hand, and the
integration tests are the check that the new one works.

* The CA image, as described above.
* The OpenVoxDB image, by digest in `docker/docker-compose.yml` and
  `k8s/openvoxdb.yml`.  `docker/openvoxdb/bootstrap-certs.sh` relies on how
  that image starts, so a new build is taken deliberately: read the digest
  of `ghcr.io/openvoxproject/openvoxdb:latest` from the registry and replace it
  in both files.  The integration tests fail if the two differ.
* The gems the images install besides the agent's own: `msgpack`, and `rack`,
  `webrick` or `puma`, each with a version range in `docker/Dockerfile`,
  `docker/Dockerfile.passenger` and `docker/Dockerfile.puma`.  The `rack`,
  `webrick` and `puma` ranges repeat the gemspec's, and the integration tests
  fail if they differ.
* The GitHub Actions in `.github/workflows/ci.yml`, by commit, each with its
  release in a trailing comment.  To bump one, take the commit its release tag
  points at upstream and update both.

### Beginning with simp-webrick

#### Running from Ruby

`puppet_server` runs the master on WEBrick, without Apache or Passenger.

```sh
bundle update

# Compile one node's catalog, print it as JSON and exit.  Needs no certificates.
bundle exec ruby puppet_server --compile <node-name>

# Serve agents on port 8140.
bundle exec ruby puppet_server --no-daemonize --debug
```

`--compile` uses the facts the node last submitted to this master, if any.

The server is not a CA, so before it can serve agents these files must exist in
its `ssldir` (`/etc/puppetlabs/puppet/ssl` as root, otherwise
`~/.puppetlabs/etc/puppet/ssl`):

| File                          | Contents                                            |
|-------------------------------|-----------------------------------------------------|
| `private_keys/<certname>.pem` | The server's private key                            |
| `certs/<certname>.pem`        | Its certificate, issued by the CA                   |
| `certs/ca.pem`                | The CA certificate                                  |
| `crl.pem`                     | The CA's revocation list; the server refuses to start without it unless `certificate_revocation` is `false` |

The server checks them when it starts and when it reloads: the certificate must
match the key and verify against the CA certificate and the CRL, so a server
whose own certificate has been revoked does not start.

A host that is already enrolled as an agent has all four.  Started as root, the
server switches to the `puppet` user (`--user`, `--group`), which must be able to
read them.  Send the process `SIGHUP` after replacing any of them; the
container image below does this for the CRL.  The server accepts TLS 1.2 and
later only.

#### Running in podman (recommended)

##### Full stack with Go CA

The `docker/docker-compose.yml` starts seven services:

| Service         | Role                                                              |
|-----------------|-------------------------------------------------------------------|
| `puppet-ca`     | Go CA; issues and revokes all certificates                        |
| `puppet-master` | Puppet master (Passenger/Apache); proxies agent CA bootstrap      |
| `puppet-webrick`| The same master on standalone WEBrick; no CA proxy, no OpenVoxDB  |
| `puppet-puma`   | The same master on Puma: several workers, TLS in the server, no CA proxy |
| `postgres`      | Database for OpenVoxDB                                            |
| `openvoxdb`     | Stores facts, reports and catalogs; enables exported resources    |
| `puppet-client` | Example agent that bootstraps against the master                  |

> **Development stack only.**  The CA autosigns every certificate request for
> a name on its allowlist (`docker/ca/autosign.conf`: `*.localdomain` and
> `openvoxdb`): anyone who can reach it can obtain a certificate for any such
> name not yet issued.  A request under any other name waits until an
> administrator signs it.  Its administration
> endpoints require an administrator certificate, but with autosigning on that
> is only as strong as the network boundary.  Compose publishes the CA's own
> port on the host's loopback interface only, but the master's port 8140 is
> published on every interface and proxies certificate requests to the CA, so
> any host that can reach the master can enrol.  Run the stack on an isolated
> test network only, and turn autosigning off anywhere else.

```sh
# From the simp-webrick directory (podman or docker — detected automatically).
# The database password is yours to choose; Postgres does not start without one.
export POSTGRES_PASSWORD=$(openssl rand -hex 16)
podman-compose -f docker/docker-compose.yml up --build   # podman
docker compose -f docker/docker-compose.yml up --build   # docker
```

Services and exposed ports:

| Service         | Internal address     | External port          |
|-----------------|----------------------|------------------------|
| `puppet-ca`     | `puppet-ca:8140`     | `8141` (loopback only) |
| `puppet-master` | `puppet-master:8140` | `8140`                 |
| `puppet-webrick`| `puppet-webrick:8140`| `8142`                 |
| `puppet-puma`   | `puppet-puma:8140`   | `8143`                 |

The master proxies the agent bootstrap endpoints to the CA: `GET` of
`certificate/<name>` and `certificate_revocation_list/ca`, and `GET`/`PUT` of
`certificate_request/<name>`, all under `/puppet-ca/v1/`.  Agents only need to
talk to the master on port 8140.  Every other CA request on the master port is
refused with 403; administer the CA (sign, revoke, clean) through its own
listener (see [Go CA API Reference](#go-ca-api-reference)).  Certificate
renewal is authenticated by the agent's client certificate, which does not
pass through the proxy, so an agent that should renew automatically needs
`ca_server` pointed at the CA itself.

Environment variables accepted by the master container:

| Variable          | Default         | Description                              |
|-------------------|-----------------|------------------------------------------|
| `PUPPET_CA_HOST`  | `puppet-ca`     | Hostname of the Go CA service            |
| `PUPPET_CA_PORT`  | `8140`          | Port of the Go CA service                |
| `PUPPET_FQDN`     | `facter fqdn`   | Override the master's SSL cert CN        |
| `OPENVOXDB_HOST`  | unset           | Hostname of OpenVoxDB; see below         |
| `OPENVOXDB_PORT`  | `8081`          | Port of OpenVoxDB                        |

Setting `OPENVOXDB_HOST` enables storeconfigs, PuppetDB report processing and
the PuppetDB facts terminus.  When it is unset the master runs without
OpenVoxDB: facts are held in memory only and exported resources do not work.

##### Trusting the CA

Both master images fetch the CA certificate once, at first start, without
being able to verify it: it is trusted on first use and never fetched again.
To avoid the unverified fetch, mount a known-good copy at
`/etc/puppetlabs/puppet/ssl/ca/ca_crt.pem`, read-only: the masters leave a
read-only CA certificate as it is, and take ownership of a writable one.

If the CA does not autosign the container's name, the first start exits after about a minute with the
request still pending; sign it on the CA and start the container again, which
keeps its key and picks the certificate up.  The OpenVoxDB container waits,
fails and resumes the same way.  The development CA autosigns only the names
in `docker/ca/autosign.conf`, which the bare `puppet` in the examples below is
not.

##### Standalone Compiler

Runs `puppet_server` (WEBrick) as the unprivileged `puppet` user.  Like the
Passenger image it obtains its certificate from the Go CA at startup, so a CA
must be reachable from the container, and it exits with an error if the CA has
not answered in 150 tries: five minutes while the CA's address refuses
connections, up to about 18 while it accepts them without answering.

```sh
podman build --tag "puppet_webrick" --file docker/Dockerfile .
podman run --hostname puppet -p 8140:8140 -d \
    -e PUPPET_CA_HOST=<ca-host> -e PUPPET_CA_PORT=<ca-port> \
    -v /path/to/environments:/etc/puppetlabs/code/environments:ro,z \
    puppet_webrick
```

`PUPPET_CA_HOST`, `PUPPET_CA_PORT` and `PUPPET_FQDN` work as described above; the
`OPENVOXDB_*` variables have no effect.  Arguments after the image name are
passed to `puppet_server`, for example `--debug`.

This master does not proxy `/puppet-ca` requests.  Agents must enrol elsewhere,
so give them a `--ca_server` that does:

```sh
puppet agent --test --server <this-master> --ca_server <passenger-master>
```

##### Scale-out Compiler (Puma)

Runs the master on [Puma] as the unprivileged `puppet` user, with nothing in
front of it: Puma terminates TLS itself.  It is a compiler and nothing else.
The CA and OpenVoxDB are separate services it is a client of, and it proxies
neither.

* **Concurrency.**  Puppet's compiler is not thread-safe, so each worker
  process serves one request at a time and the number of workers is the number
  of requests served at once.  `PUPPET_SERVER_WORKERS` sets it; the default is
  one per processor.  Puppet is loaded once, before the workers are forked, so
  they share that memory.
* **Clients.**  A client must present a certificate issued by the CA to complete
  the TLS handshake (TLS 1.2 or later); without one it gets no HTTP answer at
  all.  Puma checks the certificate chain but cannot check revocation, so the
  application verifies every request's certificate against the CA certificate
  and the CRL, and answers 403 for one that is revoked.
* **CRL.**  Each worker reads the CRL again when the file changes, so the
  background refresh needs no reload and no restart.  A new CRL that cannot be
  read leaves the previous one in force.
* **Scaling out.**  Because the client's certificate is checked where the
  request is served, instances need only a TCP load balancer in front of them.
  Nothing passes a client's identity along in headers, and headers that claim
  one are discarded.
* **Queueing.**  Each worker has its own queue, and a busy worker still
  accepts new connections, so a request can wait behind a compile while
  another worker is free.  Passenger queues centrally and hands each request
  to a free process; under load that gives it a shorter tail on long requests
  (see [Performance](#performance)).  Puma's `queue_requests false` would make
  a worker accept only when it is free, but it also turns off the buffering of
  slow clients: anyone who can reach the port could then hold every worker by
  opening connections and sending nothing, before presenting a certificate.
  It is left on for that reason.  Turn it off only behind a proxy that buffers
  connections itself.

```sh
podman build --tag "puppet_puma" --file docker/Dockerfile.puma .
podman run --hostname puppet -p 8140:8140 -d \
    -e PUPPET_CA_HOST=<ca-host> -e PUPPET_CA_PORT=<ca-port> \
    -v /path/to/environments:/etc/puppetlabs/code/environments:ro,z \
    puppet_puma
```

`PUPPET_CA_HOST`, `PUPPET_CA_PORT`, `PUPPET_FQDN` and the `OPENVOXDB_*`
variables work as described above.  Arguments after the image name are passed
to `puma`.

Like the standalone compiler, this master answers `/puppet-ca` requests with
503, so agents need a `--ca_server`.  It also has no unauthenticated endpoint,
`/status/v1/simple` included: a health check must present a certificate, as the
one in `docker/docker-compose.yml` does, or settle for a TCP connection.  The
Kubernetes manifests do not deploy it.

##### Master only (Behind Passenger)

The master obtains its own certificate from the Go CA at startup, so a CA must
be reachable from the container.  It exits with an error if the CA has not
answered in 150 tries: five minutes while the CA's address refuses connections,
up to about 18 while it accepts them without answering.

```sh
podman build --tag "puppet_passenger" --file docker/Dockerfile.passenger .
podman run --hostname puppet -p 8140:8140 -d \
    -e PUPPET_CA_HOST=<ca-host> -e PUPPET_CA_PORT=<ca-port> \
    puppet_passenger
```

#### Running in minikube

The k8s manifests in `k8s/` reference locally-built images;
`k8s/minikube-deploy.sh` builds them and loads them into minikube.

```sh
# Build the master and client images and apply manifests in one step.
# Starts minikube automatically if not already running.  The cluster pulls
# the CA image itself.
k8s/minikube-deploy.sh
```


Exposed node ports:

| Service         | NodePort |
|-----------------|----------|
| `puppet-master` | `30140`  |

The CA has no node port.  As in the compose stack it autosigns, so it is
reachable only inside the cluster.  To reach it from the host:

```sh
kubectl port-forward svc/puppet-ca 8141:8140
```

## Testing

Integration tests cover the full stack: Go CA, Puppet master proxy, agent
bootstrap, mTLS endpoints, certificate revocation enforcement, the standalone
WEBrick master, and OpenVoxDB (stored facts, reports and exported resources).  Tests
follow TAP conventions (`ok N - desc` / `not ok N - desc`) and exit non-zero
if any test fails.

### Compose (podman)

```sh
rake test:integration        # auto-start stack if needed, run tests
rake test:integration:full   # always start a fresh stack, run tests, tear down
```

`rake test:integration` probes the CA endpoint on port 8141 to detect
whether the compose stack is already running:

* **Stack not running** — rebuilds the images and starts it with
  `podman-compose -f docker/docker-compose.yml up -d --build`, runs the tests,
  then tears it down on exit.
* **Stack already running** — runs the tests against it and leaves it up.

To run the test script directly:

```sh
./test/integration.sh        # against an already-running stack
./test/integration.sh --up   # build → start → test → tear down
./test/integration.sh --up --keep  # build → start → test → leave running
```

### Performance

```sh
rake test:performance   # auto-start stack if needed, compare Passenger and Puma
```

`test/performance.rb` sends the same requests to the Passenger and the Puma
master, as one enrolled node (`perf.localdomain`): a node lookup, the plugin
file listing and a catalog compile with facts.  Each is measured on its own
over kept-open connections, and then together as an `agent run`: a new
connection for the three in turn, which is the only measurement that includes
TLS handshakes and the way a master shares new connections among its workers
(its `req/s` is runs per second).  Each measurement is a fixed number of
requests from a fixed number of threads, repeated in rounds with the two
masters interleaved; the table shows the median round and the spread of the
throughput, and the full figures are written to `.test-output/performance/`
with the commit, processor count and worker counts they were measured on.

| Variable | Default | Meaning |
|----------|---------|---------|
| `PERF_REQUESTS` | 200 | requests per run |
| `PERF_CONCURRENCY` | 8 | connections sending them |
| `PERF_ROUNDS` | 3 | runs per request type and master |
| `PERF_SCENARIOS` | all | comma-separated subset of `node`, `plugins`, `catalog`, `agent run` |

When the task starts the stack itself it gives Puma as many workers as
Passenger's pool (`PassengerMaxPoolSize`).  Against a stack that is already
up it measures what is there and warns if the two differ.  It exits non-zero
if any request fails, because the figures are then not a measurement.  Compare
results only between runs on the same machine with the same settings; it sets
no pass or fail threshold.

Catalog and agent-run figures in this stack mostly measure OpenVoxDB: the test
catalog collects exported resources, and a master spends about three quarters
of such a request waiting for the database.  Passenger also replaces each
application process after 1000 requests (`PassengerMaxRequests`), which shows
as dips in the short requests.

### Minikube

```sh
rake test:integration:k8s   # force-rebuilds and redeploys the stack, then tests
```

The Minikube stack does not deploy the standalone WEBrick master, so its test
groups, and the one that starts extra containers with a mounted CA
certificate, run only in the compose mode.  CI runs the compose mode only:
the Kubernetes manifests are tested when someone runs this by hand.

`rake test:integration:k8s` always runs `k8s/minikube-deploy.sh --force`.
`--force` rebuilds the images, then **deletes the deployed stack** and applies
the manifests again.  The CA's state lives in an `emptyDir`, so this discards
the CA and every certificate it issued; anything enrolled against the old
stack has to enrol again.  Run on its own,
`k8s/minikube-deploy.sh` is idempotent: it skips the build/load/apply cycle
when every deployment is already healthy.  To test a stack that is already
deployed without rebuilding it:

```sh
./test/integration.sh --k8s
```

## Go CA API Reference

The Go CA exposes the Puppet CA HTTP API at both bare paths and the
`/puppet-ca/v1/` prefix, over TLS only: it presents a certificate it issued to
itself, which verifies against the CA certificate for the names `puppet-ca`,
`puppet-ca.localdomain` and `localhost`.

Enrolment is open to any client: fetching the CA certificate, a signed
certificate or the CRL, and submitting a certificate request.  Everything else
(status, signing, revoking, cleaning) requires a TLS client certificate whose
name is listed under `puppet_server` in `docker/ca/config.yaml`; in these
stacks that is the Passenger master, `puppet.passenger.localdomain`.  The
table lists the endpoints this project uses; vx-cadno's `docs/api.md` is the
full reference.

| Method   | Path                                              | Description                          |
|----------|---------------------------------------------------|--------------------------------------|
| `GET`    | `/puppet-ca/v1/certificate/ca`                    | Fetch the CA certificate             |
| `GET`    | `/puppet-ca/v1/certificate/<name>`                | Fetch a signed certificate           |
| `GET`    | `/puppet-ca/v1/certificate_revocation_list/ca`    | Fetch the CRL                        |
| `GET`    | `/puppet-ca/v1/certificate_request/<name>`        | Fetch a pending CSR                  |
| `PUT`    | `/puppet-ca/v1/certificate_request/<name>`        | Submit a CSR (body: PEM text)        |
| `DELETE` | `/puppet-ca/v1/certificate_request/<name>`        | Delete a pending CSR                 |
| `GET`    | `/puppet-ca/v1/certificate_status/<name>`         | Get cert status                      |
| `PUT`    | `/puppet-ca/v1/certificate_status/<name>`         | Update cert status (sign/revoke)     |
| `DELETE` | `/puppet-ca/v1/certificate_status/<name>`         | Delete a certificate/request         |
| `GET`    | `/puppet-ca/v1/certificate_statuses/all`          | List all cert statuses (`?state=` filter supported) |
| `GET`    | `/puppet-ca/v1/expirations`                       | CA certificate and CRL expiry info   |
| `POST`   | `/puppet-ca/v1/sign`                              | Sign a pending CSR (subject in body) |
| `POST`   | `/puppet-ca/v1/sign/all`                          | Sign all pending CSRs                |
| `POST`   | `/puppet-ca/v1/generate/<name>`                   | Generate and sign a cert server-side |

Example: revoke a certificate

Run it where an administrator certificate is, here the Passenger master's
container:

```sh
podman exec simp-webrick_puppet-master_1 sh -c '
  ssl=/etc/puppetlabs/puppet/ssl
  curl -X PUT \
       --cacert $ssl/ca/ca_crt.pem \
       --cert   $ssl/certs/puppet.passenger.localdomain.pem \
       --key    $ssl/private_keys/puppet.passenger.localdomain.pem \
       -H "Content-Type: application/json" \
       -d "{\"desired_state\":\"revoked\"}" \
       https://puppet-ca:8140/puppet-ca/v1/certificate_status/client.localdomain'
```

A name that holds a revoked certificate cannot enrol again until it is
cleaned (`DELETE /puppet-ca/v1/certificate_status/<name>`).

## TODO

* [x] Autoscale puppetmaster compilers as a cluster
* [x] Delegate all CA operations to a lightweight Go CA
* [x] Full agent bootstrap: CSR → signed cert → catalog compile → apply
* [x] CRL revocation and automatic CRL refresh on master
* [x] Publish the Go puppet-ca to GitHub → [voxpupuli/vx-cadno](https://github.com/voxpupuli/vx-cadno)
* [ ] Persistent volumes for CA state and environment code (currently `emptyDir`)
* [ ] Attach and document real Puppet clients (non-container)
* [ ] Compare and contrast to the "real thing" (openvox-server / Trapperkeeper)
* [ ] Ingress / TLS termination docs for the minikube cluster

[ruby]: https://www.ruby-lang.org
[bundler]: https://bundler.io
[podman]: https://podman.io
[Puma]: https://puma.io
[podman-compose]: https://github.com/containers/podman-compose
[docker]: https://docs.docker.com/engine/install/
[docker compose]: https://docs.docker.com/compose/
[docker-compose]: https://docs.docker.com/compose/install/standalone/
[minikube]: https://minikube.sigs.k8s.io/docs/start/
[kubectl]: https://kubernetes.io/docs/tasks/tools/
[`fd4024d`]: https://github.com/puppetlabs/puppet/tree/fd4024d
[trapperkeeper]: https://github.com/puppetlabs/trapperkeeper
[puppet#6794]: https://github.com/puppetlabs/puppet/pull/6794
