#!/bin/bash
# Integration tests for the simp-webrick stack.
#
# Usage (compose — podman-compose or docker compose):
#   ./test/integration.sh              # run against already-running stack
#   ./test/integration.sh --up        # start stack, run tests, tear down
#   ./test/integration.sh --up --keep # start stack, run tests, keep running
#
# Usage (Minikube / Kubernetes):
#   k8s/minikube-deploy.sh                      # deploy the stack (once)
#   ./test/integration.sh --k8s        # run against the deployed k8s stack
#
# Output follows TAP conventions: "ok N - desc" / "not ok N - desc"
# Exit 0 on all-pass, exit 1 if any test failed.
#
# NOTE: Group 6 revokes client.localdomain. Repeated runs against the same
# stack are handled automatically — clean_client_cert() cleans (revokes and
# deletes) any stale client cert or request, wipes the client SSL dir, and refreshes
# the master CRL before Groups 3 and 8.

set -uo pipefail

# ── Container engine / compose detection ──────────────────────────────────────
# Prefer podman; fall back to docker.  Override with CONTAINER_ENGINE=docker.
if [[ -n "${CONTAINER_ENGINE:-}" ]]; then
    _ENGINE="$CONTAINER_ENGINE"
elif command -v podman &>/dev/null; then
    _ENGINE=podman
elif command -v docker &>/dev/null; then
    _ENGINE=docker
else
    printf 'Error: neither podman nor docker found\n' >&2
    exit 1
fi

# Compose command as an array so it works whether it's one word or two.
if [[ "$_ENGINE" == podman ]]; then
    if ! command -v podman-compose &>/dev/null; then
        printf 'Error: podman found but podman-compose not found\n' >&2
        exit 1
    fi
    _COMPOSE=(podman-compose -f docker/docker-compose.yml)
else
    if docker compose version &>/dev/null 2>&1; then
        _COMPOSE=(docker compose -f docker/docker-compose.yml)
    elif command -v docker-compose &>/dev/null; then
        _COMPOSE=(docker-compose -f docker/docker-compose.yml)
    else
        printf 'Error: docker found but neither "docker compose" nor docker-compose available\n' >&2
        exit 1
    fi
fi

# ── Configuration ─────────────────────────────────────────────────────────────
CA_URL="https://localhost:8141"
# The CA as the containers reach it; used for administration (see ca_admin).
CA_INTERNAL_URL="https://puppet-ca:8140"
MASTER_URL="https://puppet.passenger.localdomain:8140"
MASTER_CONTAINER="simp-webrick_puppet-master_1"
CLIENT_CONTAINER="simp-webrick_puppet-client_1"
WEBRICK_URL="https://puppet.webrick.localdomain:8142"
WEBRICK_CONTAINER="simp-webrick_puppet-webrick_1"
PUMA_URL="https://puppet.puma.localdomain:8143"
PUMA_CONTAINER="simp-webrick_puppet-puma_1"
WORK_DIR=$(mktemp -d /tmp/simp-webrick-integ.XXXXXX)
# Unique per-run suffix ensures tests don't collide with previous runs' CA state.
RUN_ID=$(date +%s)

# ── Argument parsing ───────────────────────────────────────────────────────────
DO_UP=false
DO_KEEP=false
DO_K8S=false

for arg in "$@"; do
    case "$arg" in
        --up)   DO_UP=true ;;
        --keep) DO_KEEP=true ;;
        --k8s)  DO_K8S=true ;;
        *) printf 'Unknown argument: %s\n' "$arg" >&2; exit 1 ;;
    esac
done

# k8s mode and --up are mutually exclusive (k8s lifecycle is managed by deploy.sh).
if $DO_K8S && $DO_UP; then
    printf 'Error: --k8s and --up are mutually exclusive.\n' >&2
    printf 'Use k8s/minikube-deploy.sh to bring up the k8s stack, then ./test/integration.sh --k8s.\n' >&2
    exit 1
fi

# ── Container exec wrappers ────────────────────────────────────────────────────
# All container interactions go through these functions so the same test code
# works against both compose and kubectl (k8s mode).

# k8s helper: look up the first pod name for a given app label.
_k8s_pod() { kubectl get pod -l "app=$1" \
                 -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }

OPENVOXDB_CONTAINER="simp-webrick_openvoxdb_1"

if $DO_K8S; then
    exec_client()   { kubectl exec    "$(_k8s_pod puppet-client)" -- "$@"; }
    exec_master()   { kubectl exec    "$(_k8s_pod puppet-master)" -- "$@"; }
    exec_master_i() { kubectl exec -i "$(_k8s_pod puppet-master)" -- "$@"; }
    exec_openvoxdb() { kubectl exec   "$(_k8s_pod openvoxdb)" -- "$@"; }
    exec_openvoxdb_i() { kubectl exec -i "$(_k8s_pod openvoxdb)" -- "$@"; }
    copy_from_client() {  # src-path dest-path
        kubectl cp "$(_k8s_pod puppet-client):$1" "$2"
    }
else
    exec_client()   { "$_ENGINE" exec    "$CLIENT_CONTAINER" "$@"; }
    exec_master()   { "$_ENGINE" exec    "$MASTER_CONTAINER" "$@"; }
    exec_master_i() { "$_ENGINE" exec -i "$MASTER_CONTAINER" "$@"; }
    exec_openvoxdb() { "$_ENGINE" exec   "$OPENVOXDB_CONTAINER" "$@"; }
    exec_openvoxdb_i() { "$_ENGINE" exec -i "$OPENVOXDB_CONTAINER" "$@"; }
    copy_from_client() {  # src-path dest-path
        exec_client cat "$1" > "$2" 2>/dev/null
    }
fi

# Query OpenVoxDB from the master container using the master's mTLS cert.
# Defined early so the $DO_UP wait loop can use it.
pdb_query() {
    local path="$1"
    exec_master curl -sf \
        --cacert /etc/puppetlabs/puppet/ssl/ca/ca_crt.pem \
        --cert   "/etc/puppetlabs/puppet/ssl/certs/puppet.passenger.localdomain.pem" \
        --key    "/etc/puppetlabs/puppet/ssl/private_keys/puppet.passenger.localdomain.pem" \
        "https://openvoxdb:8081${path}" 2>/dev/null
}

openvoxdb_running() {
    [[ "$(pdb_query /status/v1/simple)" == "running" ]]
}

# wait_for DESC ATTEMPTS DELAY CMD...
# Poll CMD until it succeeds.  A timeout is fatal: every later test depends on
# the service, so continuing would only bury the cause under unrelated failures.
wait_for() {
    local desc="$1" attempts="$2" delay="$3"
    shift 3
    printf '# Waiting for %s' "$desc"
    for _i in $(seq 1 "$attempts"); do
        if "$@" >/dev/null 2>&1; then
            printf ' OK\n'
            return 0
        fi
        printf '.'; sleep "$delay"
    done
    printf ' TIMED OUT\n'
    printf 'FATAL: %s not ready after %d attempts (%ds apart).\n' \
        "$desc" "$attempts" "$delay" >&2
    exit 1
}

# ── Stack lifecycle ────────────────────────────────────────────────────────────
# Names of compose-managed containers (used for belt-and-suspenders cleanup).
_COMPOSE_CONTAINERS=(simp-webrick_puppet-ca_1 simp-webrick_puppet-master_1 simp-webrick_puppet-webrick_1 simp-webrick_puppet-puma_1 simp-webrick_puppet-client_1 simp-webrick_postgres_1 simp-webrick_openvoxdb_1)
# PIDs of background kubectl port-forward processes (k8s mode only).
_PF_CA_PID=0
_PF_MASTER_PID=0

cleanup() {
    local _rc=$?
    rm -rf "$WORK_DIR"
    if $DO_K8S; then
        # Stop port-forwards started for this test run.
        kill "$_PF_CA_PID" "$_PF_MASTER_PID" 2>/dev/null || true
    fi
    if $DO_UP && ! $DO_KEEP; then
        # The containers are about to be removed, so this is the last chance
        # to see why a run failed.  stderr keeps the TAP stream on stdout clean.
        if [ "$_rc" -ne 0 ]; then
            for _c in "${_COMPOSE_CONTAINERS[@]}"; do
                printf '\n# ── Last 200 log lines: %s ──\n' "$_c" >&2
                "$_ENGINE" logs --tail 200 "$_c" >&2 2>&1 \
                    || printf '# (no logs: container does not exist)\n' >&2
            done
        fi
        printf '\n# Tearing down compose stack...\n'
        "${_COMPOSE[@]}" down --timeout 5 2>/dev/null || true
        # Belt-and-suspenders: forcefully remove by name in case compose down
        # silently skips them (a known podman-compose 1.5.0 quirk).
        for _c in "${_COMPOSE_CONTAINERS[@]}"; do
            "$_ENGINE" rm -f "$_c" 2>/dev/null || true
        done
    fi
    # Safety net: wipe the client SSL dir so the container is left pristine.
    exec_client rm -rf /etc/puppetlabs/puppet/ssl 2>/dev/null || true
}
trap cleanup EXIT

if $DO_K8S; then
    # Set up port-forwarding so localhost:8141 (CA) and localhost:8140 (master)
    # work identically to the compose setup.
    printf '# Setting up kubectl port-forwards...\n'
    kubectl port-forward svc/puppet-ca     8141:8140 >/dev/null 2>&1 &
    _PF_CA_PID=$!
    kubectl port-forward svc/puppet-master 8140:8140 >/dev/null 2>&1 &
    _PF_MASTER_PID=$!
    sleep 3   # allow port-forwards to establish

    wait_for 'CA (port 8141)' 30 2 \
        curl -sfk "$CA_URL/puppet-ca/v1/certificate/ca"
    wait_for 'master (port 8140)' 30 2 \
        curl -sfk "https://localhost:8140/puppet-ca/v1/certificate/ca"
    wait_for 'OpenVoxDB' 120 3 openvoxdb_running
fi

if $DO_UP; then
    # Ensure a completely clean start: remove any leftover containers from previous runs.
    printf '# Removing any leftover containers from previous runs...\n'
    for _c in "${_COMPOSE_CONTAINERS[@]}"; do
        "$_ENGINE" rm -f "$_c" 2>/dev/null || true
    done

    # The compose file takes the database password from the environment.
    export POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-$(openssl rand -hex 16)}"

    printf '# Starting compose stack...\n'
    # --build: an image left by an earlier run would otherwise be reused and
    # the tests would pass or fail on code that is no longer in the tree.
    if ! "${_COMPOSE[@]}" up -d --build; then
        printf 'FATAL: "%s up -d --build" failed; see its output above.\n' "${_COMPOSE[*]}" >&2
        exit 1
    fi

    wait_for 'CA (port 8141)' 60 2 \
        curl -sfk "$CA_URL/puppet-ca/v1/certificate/ca"
    # Master must download its cert from the CA and start Apache before it can serve.
    # Use -k here (no CA cert yet); real cert validation happens in Group 2 onwards.
    wait_for 'master (port 8140)' 60 2 \
        curl -sfk "https://localhost:8140/puppet-ca/v1/certificate/ca"
    # Every path needs a client cert, so any HTTP response at all means it is up.
    wait_for 'WEBrick master (port 8142)' 60 2 \
        curl -sk "https://localhost:8142/"
    wait_for 'OpenVoxDB' 120 3 openvoxdb_running
fi

# ── Test counters ──────────────────────────────────────────────────────────────
T=0         # tests run
FAILURES=0  # tests failed

pass() {
    T=$(( T + 1 ))
    printf 'ok %d - %s\n' "$T" "$1"
}

fail() {
    T=$(( T + 1 ))
    FAILURES=$(( FAILURES + 1 ))
    printf 'not ok %d - %s\n' "$T" "$1"
    [ -n "${2:-}" ] && printf '  # %s\n' "$2"
}

# assert_http EXPECTED_CODE DESC [curl-opts...]
assert_http() {
    local exp="$1" desc="$2"
    shift 2
    local got
    got=$(curl -s -o /dev/null -w '%{http_code}' "$@" 2>/dev/null) || true
    if [ "$got" = "$exp" ]; then
        pass "$desc"
    else
        fail "$desc" "expected HTTP $exp, got HTTP $got"
    fi
}

# assert_contains FIXED_STRING DESC [curl-opts...]
assert_contains() {
    local pat="$1" desc="$2"
    shift 2
    local body
    body=$(curl -s "$@" 2>/dev/null) || true
    if grep -qF "$pat" <<< "$body"; then
        pass "$desc"
    else
        fail "$desc" "pattern not found: $pat"
    fi
}

# Run puppet agent --test in the client container; pass extra args (e.g. --waitforcert 30).
# Captures combined stdout+stderr. Call as: OUT=$(run_agent [...]) || EXIT=$?
run_agent() {
    exec_client \
        puppet agent --test \
        --server    puppet.passenger.localdomain \
        --ca_server puppet.passenger.localdomain \
        "$@" 2>&1
}

# Run puppet agent --test on the master container itself (server self-apply).
run_master_agent() {
    exec_master \
        puppet agent --test \
        --server    puppet.passenger.localdomain \
        --ca_server puppet.passenger.localdomain \
        --certname  puppet.passenger.localdomain \
        2>&1
}

# Requests to the CA from the host are verified against the CA certificate the
# pre-flight step downloads.
_CA=(--cacert "$WORK_DIR/ca.pem")

# ca_admin [curl-opts...] PATH
# CA administration (status, sign, revoke, clean) needs a client certificate
# the CA lists as an administrator.  The Passenger master's is
# (docker/ca/config.yaml), so these requests are made from its container.
# PATH is relative to /puppet-ca/v1/.
ca_admin() {
    local path="${*: -1}"
    local ssl=/etc/puppetlabs/puppet/ssl
    exec_master curl -s \
        --cacert "$ssl/ca/ca_crt.pem" \
        --cert   "$ssl/certs/puppet.passenger.localdomain.pem" \
        --key    "$ssl/private_keys/puppet.passenger.localdomain.pem" \
        "${@:1:$#-1}" \
        "$CA_INTERNAL_URL/puppet-ca/v1/$path"
}

# ca_admin_code [curl-opts...] PATH: as ca_admin, printing only the HTTP status.
ca_admin_code() {
    ca_admin -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true
}

# Uses the container's own refresh_crl (what its background timer runs), so
# every revocation test also exercises the fetch, signature check, install and
# reload that production relies on.
refresh_master_crl() {
    exec_master bash -c 'source /usr/local/lib/ca-bootstrap.sh && refresh_crl' \
        >/dev/null || return 1
    sleep 3   # allow Apache graceful reload to complete
}

# run_checks LABEL SCRIPT CMD...
# Feed SCRIPT on stdin to CMD, an interpreter inside a container.  The script
# prints "ok - desc" / "not ok - desc" per check and ends with
# "done - N checks"; each line becomes a test here.  Without that final line,
# or with a different count, the script died part-way and that is a failure:
# its remaining checks never ran.
run_checks() {
    local label="$1" script="$2"
    shift 2
    local out rc=0 seen=0 line
    out=$("$@" < "$script" 2>&1) || rc=$?
    while IFS= read -r line; do
        case "$line" in
            "ok - "*)     pass "$label: ${line#ok - }";     seen=$(( seen + 1 )) ;;
            "not ok - "*) fail "$label: ${line#not ok - }"; seen=$(( seen + 1 )) ;;
            # What the command under test printed, replayed under a failed check.
            "# "*)        printf '  %s\n' "$line" ;;
        esac
    done <<< "$out"
    if grep -qx "done - ${seen} checks" <<< "$out"; then
        pass "$label: every check ran"
    else
        fail "$label: every check ran" \
            "exit $rc after $seen checks; last output: $(tail -n 3 <<< "$out" | tr '\n' ' ')"
    fi
}

# Ensure client.localdomain can bootstrap fresh: clean any existing cert or
# request on the CA, wipe the client's local SSL dir, and refresh the master's
# CRL.  It has to be a clean (revoke and delete), not a revoke: the CA ignores
# a certificate request for a name that still holds a revoked certificate.
clean_client_cert() {
    local _code
    _code=$(ca_admin_code -X DELETE certificate_status/client.localdomain)
    case "$_code" in
        2*)  printf '#   cleaned stale client.localdomain on the CA\n' ;;
        404) ;;   # nothing to clean
        *)   printf '#   WARNING: cleaning client.localdomain on the CA returned HTTP %s\n' "$_code" ;;
    esac
    exec_client rm -rf /etc/puppetlabs/puppet/ssl 2>/dev/null || true
    refresh_master_crl || true
}

# Attempt an mTLS request using the integ-test (revoked) cert; prints HTTP status code.
# Note: _INTEG_HOST is set when Group 1 runs (after RUN_ID is defined).
curl_revoked() {
    curl -s -o /dev/null -w '%{http_code}' \
        --cacert "$WORK_DIR/ca.pem" \
        --cert   "$WORK_DIR/integ-test.crt" \
        --key    "$WORK_DIR/integ-test.key" \
        --resolve puppet.passenger.localdomain:8140:127.0.0.1 \
        "$MASTER_URL/puppet/v3/node/${_INTEG_HOST}?environment=production" \
        2>/dev/null || true
}

# ── Pre-flight: download CA cert ───────────────────────────────────────────────
printf '\n# Downloading CA cert from %s...\n' "$CA_URL"
# -k: this is the certificate every later request is verified against.
if ! curl -sfk "$CA_URL/puppet-ca/v1/certificate/ca" \
          -o "$WORK_DIR/ca.pem" 2>/dev/null; then
    printf 'FATAL: Cannot reach CA at %s — is the stack running?\n' "$CA_URL" >&2
    exit 1
fi
printf '# CA cert downloaded to %s/ca.pem\n' "$WORK_DIR"

# The compose file and the k8s manifests each name the CA and OpenVoxDB images
# by digest, and nothing else keeps the two the same.
_ca_images=$(grep -ho 'ghcr.io/voxpupuli/vx-cadno@sha256:[0-9a-f]*' \
    docker/docker-compose.yml k8s/puppet-ca.yml | sort -u)
if [ "$(grep -c . <<< "$_ca_images")" -eq 1 ]; then
    pass "Compose and k8s pin the same CA image"
else
    fail "Compose and k8s pin the same CA image" "found: $(tr '\n' ' ' <<< "$_ca_images")"
fi
_db_images=$(grep -ho 'ghcr.io/openvoxproject/openvoxdb[@:][0-9a-z:.-]*' \
    docker/docker-compose.yml k8s/openvoxdb.yml | sort -u)
if [ "$(grep -c . <<< "$_db_images")" -eq 1 ] && grep -q '@sha256:[0-9a-f]\{64\}$' <<< "$_db_images"; then
    pass "Compose and k8s pin the same OpenVoxDB image"
else
    fail "Compose and k8s pin the same OpenVoxDB image" "found: $(tr '\n' ' ' <<< "$_db_images")"
fi

# The images install rack and webrick themselves, so each Dockerfile repeats
# the version range the gemspec declares.
for _gem_image in rack:docker/Dockerfile.passenger webrick:docker/Dockerfile \
        rack:docker/Dockerfile.puma puma:docker/Dockerfile.puma; do
    _gem=${_gem_image%%:*}
    _gemspec_range=$(sed -n "s/.*add_runtime_dependency '${_gem}', *//p" simp-webrick.gemspec | tr -d "[]'")
    _image_range=$(sed -n "s/.*gem install ${_gem} --version '\([^']*\)'.*/\1/p" "${_gem_image#*:}")
    if [ -n "$_gemspec_range" ] && [ "$_gemspec_range" = "$_image_range" ]; then
        pass "${_gem_image#*:} installs ${_gem} in the range the gemspec declares"
    else
        fail "${_gem_image#*:} installs ${_gem} in the range the gemspec declares" \
            "gemspec: '$_gemspec_range', ${_gem_image#*:}: '$_image_range'"
    fi
done

# ═════════════════════════════════════════════════════════════════════════════
# Group 1 — Go CA direct (TLS, port 8141)
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Group 1 — Go CA direct\n'

assert_http 200 "CA cert endpoint returns 200 over verified TLS" \
    "${_CA[@]}" "$CA_URL/puppet-ca/v1/certificate/ca"

assert_contains "BEGIN CERTIFICATE" "CA cert contains PEM header" \
    "${_CA[@]}" "$CA_URL/puppet-ca/v1/certificate/ca"

assert_http 200 "CRL endpoint returns 200" \
    "${_CA[@]}" "$CA_URL/puppet-ca/v1/certificate_revocation_list/ca"

assert_contains "BEGIN X509 CRL" "CRL contains PEM header" \
    "${_CA[@]}" "$CA_URL/puppet-ca/v1/certificate_revocation_list/ca"

assert_http 400 "CA refuses plain HTTP" \
    "http://localhost:8141/puppet-ca/v1/certificate/ca"

assert_http 403 "CA refuses certificate status without a client cert" \
    "${_CA[@]}" "$CA_URL/puppet-ca/v1/certificate_status/nonexistent.localdomain"

if [ "$(ca_admin_code certificate_status/nonexistent.localdomain)" = 404 ]; then
    pass "Nonexistent cert status returns 404 to an administrator"
else
    fail "Nonexistent cert status returns 404 to an administrator" \
        "got HTTP $(ca_admin_code certificate_status/nonexistent.localdomain)"
fi

# Use a unique per-run name so this test never conflicts with a previous run's CA state.
_INTEG_HOST="integ-${RUN_ID}.localdomain"
openssl genrsa -out "$WORK_DIR/integ-test.key" 2048 2>/dev/null || true
[ -f "$WORK_DIR/integ-test.key" ] && chmod 600 "$WORK_DIR/integ-test.key"
openssl req -new \
    -key  "$WORK_DIR/integ-test.key" \
    -subj "/CN=${_INTEG_HOST}" \
    -out  "$WORK_DIR/integ-test.csr" 2>/dev/null || true

_csr_st=$(curl -s -o /dev/null -w '%{http_code}' "${_CA[@]}" \
    -X PUT \
    -H "Content-Type: text/plain" \
    --data-binary @"$WORK_DIR/integ-test.csr" \
    "$CA_URL/puppet-ca/v1/certificate_request/${_INTEG_HOST}") || true
if [[ "$_csr_st" =~ ^2 ]]; then
    pass "CSR submission returns 2xx"
else
    fail "CSR submission returns 2xx" "got HTTP $_csr_st"
fi

sleep 1   # autosign is immediate but give it a moment

_status_body=$(ca_admin "certificate_status/${_INTEG_HOST}" 2>/dev/null) || true
if grep -qF '"state":"signed"' <<< "$_status_body"; then
    pass "Autosigned cert status is 'signed'"
else
    fail "Autosigned cert status is 'signed'" "got: $_status_body"
fi

if curl -sf "${_CA[@]}" "$CA_URL/puppet-ca/v1/certificate/${_INTEG_HOST}" \
        -o "$WORK_DIR/integ-test.crt" 2>/dev/null; then
    pass "Signed cert downloadable"
else
    fail "Signed cert downloadable" "curl failed"
fi

if openssl verify -CAfile "$WORK_DIR/ca.pem" \
                  "$WORK_DIR/integ-test.crt" >/dev/null 2>&1; then
    pass "Signed cert verifies against CA"
else
    fail "Signed cert verifies against CA" "openssl verify failed"
fi

# A certificate the CA issued is not thereby an administrator: only the names
# in its puppet_server list are.
_INTEG_MTLS=("${_CA[@]}" --cert "$WORK_DIR/integ-test.crt" --key "$WORK_DIR/integ-test.key")

assert_http 403 "CA refuses certificate status to a non-administrator cert" \
    "${_INTEG_MTLS[@]}" "$CA_URL/puppet-ca/v1/certificate_status/${_INTEG_HOST}"

assert_http 403 "CA refuses revocation by a non-administrator cert" \
    "${_INTEG_MTLS[@]}" -X PUT -H "Content-Type: application/json" \
    -d '{"desired_state":"revoked"}' \
    "$CA_URL/puppet-ca/v1/certificate_status/${_INTEG_HOST}"

assert_http 403 "CA refuses revocation without a client cert" \
    "${_CA[@]}" -X PUT -H "Content-Type: application/json" \
    -d '{"desired_state":"revoked"}' \
    "$CA_URL/puppet-ca/v1/certificate_status/${_INTEG_HOST}"

_revoke_st=$(ca_admin_code -X PUT -H "Content-Type: application/json" \
    -d '{"desired_state":"revoked"}' \
    "certificate_status/${_INTEG_HOST}")
if [[ "$_revoke_st" =~ ^2 ]]; then
    pass "Cert revocation returns 2xx"
else
    fail "Cert revocation returns 2xx" "got HTTP $_revoke_st"
fi

_revoked_body=$(ca_admin "certificate_status/${_INTEG_HOST}" 2>/dev/null) || true
if grep -qF '"state":"revoked"' <<< "$_revoked_body"; then
    pass "Revoked cert status is 'revoked'"
else
    fail "Revoked cert status is 'revoked'" "got: $_revoked_body"
fi

# ═════════════════════════════════════════════════════════════════════════════
# Group 2 — CA proxy through Puppet master (HTTPS port 8140)
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Group 2 — CA proxy through Puppet master\n'

_PROXY=(--cacert "$WORK_DIR/ca.pem"
        --resolve puppet.passenger.localdomain:8140:127.0.0.1)

assert_http 200 "CA cert via proxy returns 200" \
    "${_PROXY[@]}" "$MASTER_URL/puppet-ca/v1/certificate/ca"

assert_contains "BEGIN CERTIFICATE" "CA cert via proxy contains PEM header" \
    "${_PROXY[@]}" "$MASTER_URL/puppet-ca/v1/certificate/ca"

assert_http 200 "CRL via proxy returns 200" \
    "${_PROXY[@]}" "$MASTER_URL/puppet-ca/v1/certificate_revocation_list/ca"

assert_contains "BEGIN X509 CRL" "CRL via proxy contains PEM header" \
    "${_PROXY[@]}" "$MASTER_URL/puppet-ca/v1/certificate_revocation_list/ca"

# Use a unique per-run name so this test never conflicts with a previous run's CA state.
_PROXY_HOST="proxy-${RUN_ID}.localdomain"
openssl genrsa -out "$WORK_DIR/proxy-test.key" 2048 2>/dev/null || true
[ -f "$WORK_DIR/proxy-test.key" ] && chmod 600 "$WORK_DIR/proxy-test.key"
openssl req -new \
    -key  "$WORK_DIR/proxy-test.key" \
    -subj "/CN=${_PROXY_HOST}" \
    -out  "$WORK_DIR/proxy-test.csr" 2>/dev/null || true

_proxy_st=$(curl -s -o /dev/null -w '%{http_code}' \
    "${_PROXY[@]}" \
    -X PUT \
    -H "Content-Type: text/plain" \
    --data-binary @"$WORK_DIR/proxy-test.csr" \
    "$MASTER_URL/puppet-ca/v1/certificate_request/${_PROXY_HOST}") || true
if [[ "$_proxy_st" =~ ^2 ]]; then
    pass "CSR via proxy returns 2xx"
else
    fail "CSR via proxy returns 2xx" "got HTTP $_proxy_st"
fi

sleep 1

if curl -sf "${_PROXY[@]}" \
        "$MASTER_URL/puppet-ca/v1/certificate/${_PROXY_HOST}" \
        -o "$WORK_DIR/proxy-test.crt" 2>/dev/null; then
    pass "Autosigned cert downloadable via proxy"
else
    fail "Autosigned cert downloadable via proxy" "curl failed"
fi

# The proxy exposes only the bootstrap endpoints.  CA administration must be
# refused on the agent port, where the CA cannot authenticate the caller.
assert_http 403 "Revoke via proxy is refused" \
    "${_PROXY[@]}" -X PUT -H "Content-Type: application/json" \
    -d '{"desired_state":"revoked"}' \
    "$MASTER_URL/puppet-ca/v1/certificate_status/${_PROXY_HOST}"

assert_http 403 "Certificate status via proxy is refused" \
    "${_PROXY[@]}" "$MASTER_URL/puppet-ca/v1/certificate_status/${_PROXY_HOST}"

assert_http 403 "Sign-all via proxy is refused" \
    "${_PROXY[@]}" -X POST "$MASTER_URL/puppet-ca/v1/sign/all"

assert_http 403 "CSR deletion via proxy is refused" \
    "${_PROXY[@]}" -X DELETE \
    "$MASTER_URL/puppet-ca/v1/certificate_request/${_PROXY_HOST}"

assert_http 403 "CRL reissue via proxy is refused" \
    "${_PROXY[@]}" -X PUT "$MASTER_URL/puppet-ca/v1/certificate_revocation_list/ca"

# Refusal must not have reached the CA: the cert is still signed there.
if grep -qF '"state":"signed"' <<< "$(ca_admin "certificate_status/${_PROXY_HOST}" 2>/dev/null)"; then
    pass "Refused revoke left the cert signed"
else
    fail "Refused revoke left the cert signed" "status is not signed"
fi

# ═════════════════════════════════════════════════════════════════════════════
# Group 3 — Full puppet agent end-to-end
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Group 3 — Full puppet agent end-to-end\n'

clean_client_cert

AGENT_EXIT=0
AGENT_OUT=$(run_agent --waitforcert 30) || AGENT_EXIT=$?

if [[ "$AGENT_EXIT" =~ ^(0|2)$ ]]; then
    pass "Puppet agent exits 0 or 2"
else
    fail "Puppet agent exits 0 or 2" "exit code: $AGENT_EXIT"
fi

if grep -qiE "crl|revocation" <<< "$AGENT_OUT"; then
    pass "Agent output references CRL"
else
    fail "Agent output references CRL" "no CRL mention in output"
fi

if grep -qi "certificate" <<< "$AGENT_OUT"; then
    pass "Agent output references certificate"
else
    fail "Agent output references certificate" "no certificate mention in output"
fi

if grep -qi "Applied catalog" <<< "$AGENT_OUT"; then
    pass "Agent output contains 'Applied catalog'"
else
    fail "Agent output contains 'Applied catalog'" "not found in output"
fi

if grep -qiE "SSL_read|certificate revoked" <<< "$AGENT_OUT"; then
    fail "Agent output contains no SSL errors" "found SSL/revocation error in output"
else
    pass "Agent output contains no SSL errors"
fi

# Manifest validation
grep -qF "Smoke test passed" <<< "$AGENT_OUT" \
    && pass "Agent output contains smoke test notify" \
    || fail "Agent output contains smoke test notify" "not found in output"

_client_managed=$(exec_client cat /tmp/puppet_managed 2>/dev/null) || true
if [ -n "$_client_managed" ]; then
    pass "/tmp/puppet_managed exists on client"
else
    fail "/tmp/puppet_managed exists on client" "file not found or empty"
fi

grep -qF "client.localdomain" <<< "$_client_managed" \
    && pass "/tmp/puppet_managed contains certname" \
    || fail "/tmp/puppet_managed contains certname" "certname not found in file content"

# ═════════════════════════════════════════════════════════════════════════════
# Group 4 — Server self-apply
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Group 4 — Server self-apply\n'

MASTER_AGENT_EXIT=0
MASTER_AGENT_OUT=$(run_master_agent) || MASTER_AGENT_EXIT=$?

[[ "$MASTER_AGENT_EXIT" =~ ^(0|2)$ ]] \
    && pass "Master agent exits 0 or 2" \
    || fail "Master agent exits 0 or 2" "exit code: $MASTER_AGENT_EXIT"

grep -qi "Applied catalog" <<< "$MASTER_AGENT_OUT" \
    && pass "Master agent output contains 'Applied catalog'" \
    || fail "Master agent output contains 'Applied catalog'" "not found in output"

grep -qF "Smoke test passed" <<< "$MASTER_AGENT_OUT" \
    && pass "Master agent output contains smoke test notify" \
    || fail "Master agent output contains smoke test notify" "not found in output"

_master_managed=$(exec_master cat /tmp/puppet_managed 2>/dev/null) || true
if [ -n "$_master_managed" ]; then
    pass "/tmp/puppet_managed exists on master"
else
    fail "/tmp/puppet_managed exists on master" "file not found or empty"
fi

# ═════════════════════════════════════════════════════════════════════════════
# Group 5 — Individual master mTLS endpoints
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Group 5 — Individual master mTLS endpoints\n'

copy_from_client \
    /etc/puppetlabs/puppet/ssl/certs/client.localdomain.pem \
    "$WORK_DIR/client.crt" 2>/dev/null || true
copy_from_client \
    /etc/puppetlabs/puppet/ssl/private_keys/client.localdomain.pem \
    "$WORK_DIR/client.key" 2>/dev/null || true
# Private key must not be world-readable
[ -f "$WORK_DIR/client.key" ] && chmod 600 "$WORK_DIR/client.key"

if [[ -s "$WORK_DIR/client.crt" && -s "$WORK_DIR/client.key" ]]; then
    _MTLS=(--cacert  "$WORK_DIR/ca.pem"
           --cert    "$WORK_DIR/client.crt"
           --key     "$WORK_DIR/client.key"
           --resolve puppet.passenger.localdomain:8140:127.0.0.1)

    assert_http 200 "Node endpoint returns 200" \
        "${_MTLS[@]}" \
        "$MASTER_URL/puppet/v3/node/client.localdomain?environment=production"

    assert_contains '"name"' "Node endpoint contains 'name'" \
        "${_MTLS[@]}" \
        "$MASTER_URL/puppet/v3/node/client.localdomain?environment=production"

    assert_http 200 "File metadatas endpoint returns 200" \
        "${_MTLS[@]}" \
        "$MASTER_URL/puppet/v3/file_metadatas/plugins?recurse=false&links=manage&checksum_type=sha256&source_permissions=ignore&environment=production"

    # A valid certificate proves identity only: it must not open another
    # node's data.
    assert_http 403 "Another node's node object is refused" \
        "${_MTLS[@]}" \
        "$MASTER_URL/puppet/v3/node/puppet.passenger.localdomain?environment=production"

    assert_http 403 "Another node's catalog is refused" \
        "${_MTLS[@]}" \
        "$MASTER_URL/puppet/v3/catalog/puppet.passenger.localdomain?environment=production"

    assert_http 403 "Deleting a node object is refused" \
        "${_MTLS[@]}" -X DELETE \
        "$MASTER_URL/puppet/v3/node/client.localdomain?environment=production"

    # OpenVox Server's default rules let any node back a file up to the
    # filebucket but reserve reading it for certificates with pp_cli_auth.
    assert_http 403 "Reading the filebucket without pp_cli_auth is refused" \
        "${_MTLS[@]}" \
        "$MASTER_URL/puppet/v3/file_bucket_file/sha256/0000000000000000000000000000000000000000000000000000000000000000?environment=production"

    # Writes: a node must not be able to replace another node's facts, which
    # drive that node's catalog, or file reports in its name.
    assert_http 403 "Saving another node's facts is refused" \
        "${_MTLS[@]}" -X PUT -H "Content-Type: application/json" -d '{}' \
        "$MASTER_URL/puppet/v3/facts/puppet.passenger.localdomain?environment=production"

    assert_http 403 "Saving another node's report is refused" \
        "${_MTLS[@]}" -X PUT -H "Content-Type: application/json" -d '{}' \
        "$MASTER_URL/puppet/v3/report/puppet.passenger.localdomain?environment=production"

    AGENT2_EXIT=0
    _AGENT2_OUT=$(run_agent) || AGENT2_EXIT=$?
    if [[ "$AGENT2_EXIT" =~ ^(0|2)$ ]]; then
        pass "Second agent run (idempotency) exits 0 or 2"
    else
        fail "Second agent run (idempotency) exits 0 or 2" "exit code: $AGENT2_EXIT"
    fi
else
    for _desc in \
        "Node endpoint returns 200" \
        "Node endpoint contains 'name'" \
        "File metadatas endpoint returns 200" \
        "Second agent run (idempotency) exits 0 or 2"
    do
        fail "$_desc" "could not copy client cert from container"
    done
fi

# Apache accepts connections without a client certificate (agents enrol that
# way), so the master API itself must refuse them.
_NOCERT=(--cacert  "$WORK_DIR/ca.pem"
         --resolve puppet.passenger.localdomain:8140:127.0.0.1)

assert_http 403 "Node endpoint without a client cert is refused" \
    "${_NOCERT[@]}" \
    "$MASTER_URL/puppet/v3/node/client.localdomain?environment=production"

assert_http 403 "Catalog endpoint without a client cert is refused" \
    "${_NOCERT[@]}" \
    "$MASTER_URL/puppet/v3/catalog/client.localdomain?environment=production"

assert_http 403 "File metadatas without a client cert is refused" \
    "${_NOCERT[@]}" \
    "$MASTER_URL/puppet/v3/file_metadatas/plugins?recurse=false&links=manage&checksum_type=sha256&source_permissions=ignore&environment=production"

assert_http 403 "Saving facts without a client cert is refused" \
    "${_NOCERT[@]}" -X PUT -H "Content-Type: application/json" -d '{}' \
    "$MASTER_URL/puppet/v3/facts/client.localdomain?environment=production"

assert_http 403 "Saving a report without a client cert is refused" \
    "${_NOCERT[@]}" -X PUT -H "Content-Type: application/json" -d '{}' \
    "$MASTER_URL/puppet/v3/report/client.localdomain?environment=production"

# Query parameters must not be able to supply the identity.
assert_http 403 "Forged identity parameters are ignored" \
    "${_NOCERT[@]}" \
    "$MASTER_URL/puppet/v3/node/client.localdomain?environment=production&authenticated=true&node=client.localdomain"

# Identity must come from the TLS handshake, never from headers a client sends.
# A certificate is public, so anyone can put a real one in X-SSL-Client-Cert.
assert_http 403 "Forged client identity headers are ignored" \
    "${_NOCERT[@]}" \
    -H "X-SSL-Client-Cert: $(tr '\n' ' ' < "$WORK_DIR/client.crt" 2>/dev/null)" \
    -H "X-Client-DN: CN=client.localdomain" \
    -H "X-SSL-Subject: CN=client.localdomain" \
    -H "X-Client-Verify: SUCCESS" \
    "$MASTER_URL/puppet/v3/node/client.localdomain?environment=production"

# The Rack app reads the certificate, and so its extensions, from
# X-SSL-Client-Cert when mod_ssl has none to give it, so Apache must drop the
# client's copy.  No request can show that it does: without a verified
# handshake the request is refused whatever the header says.  Check the
# directive itself in the running master.
if exec_master grep -qE '^[[:space:]]*RequestHeader[[:space:]]+unset[[:space:]]+X-SSL-Client-Cert' \
        /etc/httpd/conf.d/puppet_apache.conf; then
    pass "Apache drops a client's own X-SSL-Client-Cert header"
else
    fail "Apache drops a client's own X-SSL-Client-Cert header" \
        "no such directive in /etc/httpd/conf.d/puppet_apache.conf"
fi

# The Rack application reads a body into memory before the request is
# authorized, so Apache refuses a client without a certificate a large one.
# Clients with a certificate are not held to that: reports and file backups
# are large.
_bucket="$MASTER_URL/puppet/v3/file_bucket_file/sha256"
_put=(-X PUT -H "Content-Type: application/octet-stream")
_with_cert=("${_NOCERT[@]}" --cert "$WORK_DIR/client.crt" --key "$WORK_DIR/client.key")
head -c 2000000 /dev/zero > "$WORK_DIR/large"
head -c 300000 /dev/zero > "$WORK_DIR/small"
_large_sum=$(sha256sum < "$WORK_DIR/large" | cut -d' ' -f1)
_small_sum=$(sha256sum < "$WORK_DIR/small" | cut -d' ' -f1)
assert_http 413 "A large upload without a client cert is refused" \
    --max-time 20 "${_NOCERT[@]}" "${_put[@]}" \
    --data-binary @"$WORK_DIR/large" "$_bucket/$_large_sum?environment=production"
assert_http 413 "A large chunked upload without a client cert is refused" \
    --max-time 20 "${_NOCERT[@]}" "${_put[@]}" -H "Transfer-Encoding: chunked" \
    --data-binary @"$WORK_DIR/large" "$_bucket/$_large_sum?environment=production"
assert_http 403 "A small upload without a client cert reaches authorization" \
    --max-time 20 "${_NOCERT[@]}" "${_put[@]}" \
    --data-binary @"$WORK_DIR/small" "$_bucket/$_small_sum?environment=production"
assert_http 200 "A large upload with a client cert is accepted" \
    --max-time 60 "${_with_cert[@]}" "${_put[@]}" \
    --data-binary @"$WORK_DIR/large" "$_bucket/$_large_sum?environment=production"
assert_http 200 "A large chunked upload with a client cert is accepted" \
    --max-time 60 "${_with_cert[@]}" "${_put[@]}" -H "Transfer-Encoding: chunked" \
    --data-binary @"$WORK_DIR/large" "$_bucket/$_large_sum?environment=production"

# ═════════════════════════════════════════════════════════════════════════════
# Group 6 — Certificate revocation enforcement
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Group 6 — Certificate revocation enforcement\n'

if [[ -f "$WORK_DIR/integ-test.crt" && -f "$WORK_DIR/integ-test.key" ]]; then
    pass "Revoked cert/key available for enforcement tests"

    # Refresh master CRL so it includes the integ-test revocation from Group 1
    refresh_master_crl || true

    _st=$(curl_revoked)
    if [[ "$_st" = "000" ]] || [[ "$_st" =~ ^4 ]]; then
        pass "Revoked cert request is rejected (SSL error or 4xx)"
    else
        fail "Revoked cert request is rejected (SSL error or 4xx)" "got HTTP $_st"
    fi

    # Explicit second refresh, then verify still rejected (plan test 27)
    refresh_master_crl || true
    _st=$(curl_revoked)
    if [[ "$_st" = "000" ]] || [[ "$_st" =~ ^4 ]]; then
        pass "Revoked cert still rejected after explicit CRL refresh"
    else
        fail "Revoked cert still rejected after explicit CRL refresh" "got HTTP $_st"
    fi
else
    fail "Revoked cert/key available for enforcement tests" \
         "integ-test files not found (Group 1 may have failed)"
    fail "Revoked cert request is rejected (SSL error or 4xx)" "integ-test cert unavailable"
    fail "Revoked cert still rejected after explicit CRL refresh" "integ-test cert unavailable"
fi

# Revoke client.localdomain (the cert used by the puppet-client container)
_client_revoke_st=$(ca_admin_code -X PUT -H "Content-Type: application/json" \
    -d '{"desired_state":"revoked"}' \
    certificate_status/client.localdomain)
if [[ "$_client_revoke_st" =~ ^2 ]]; then
    pass "Client cert revocation returns 2xx"
else
    fail "Client cert revocation returns 2xx" "got HTTP $_client_revoke_st"
fi

# Refresh master CRL to include the newly revoked client cert
refresh_master_crl || true

# Run puppet agent — master should reject the revoked client cert
AGENT3_EXIT=0
AGENT3_OUT=$(run_agent) || AGENT3_EXIT=$?

if grep -qiE "revoked|SSL_read|certificate verify" <<< "$AGENT3_OUT"; then
    pass "Agent run with revoked cert shows revocation error"
else
    fail "Agent run with revoked cert shows revocation error" \
         "exit=$AGENT3_EXIT; last lines: $(tail -3 <<< "$AGENT3_OUT" | tr '\n' ' ')"
fi

# ═════════════════════════════════════════════════════════════════════════════
# Group 7 — OpenVoxDB validation
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Group 7 — OpenVoxDB validation\n'

_pdb_nodes=$(pdb_query /pdb/query/v4/nodes 2>/dev/null) || true
grep -qF "client.localdomain" <<< "$_pdb_nodes" \
    && pass "OpenVoxDB knows about client.localdomain" \
    || fail "OpenVoxDB knows about client.localdomain" "not found in nodes response"

grep -qF "puppet.passenger.localdomain" <<< "$_pdb_nodes" \
    && pass "OpenVoxDB knows about puppet.passenger.localdomain" \
    || fail "OpenVoxDB knows about puppet.passenger.localdomain" "not found in nodes response"

_pdb_facts=$(pdb_query '/pdb/query/v4/facts?query=%5B%22%3D%22%2C%22certname%22%2C%22client.localdomain%22%5D' 2>/dev/null) || true
if [[ "$_pdb_facts" =~ ^\[.+\]$ ]]; then
    pass "OpenVoxDB has facts for client.localdomain"
else
    fail "OpenVoxDB has facts for client.localdomain" "response is not a non-empty JSON array"
fi

_pdb_reports=$(pdb_query /pdb/query/v4/reports 2>/dev/null) || true
if [[ "$_pdb_reports" =~ "certname" ]]; then
    pass "OpenVoxDB has at least one report"
else
    fail "OpenVoxDB has at least one report" "no reports found"
fi

# ═════════════════════════════════════════════════════════════════════════════
# Group 8 — Exported resources (second client run)
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Group 8 — Exported resources (second client run)\n'

clean_client_cert

AGENT4_EXIT=0
AGENT4_OUT=$(run_agent --waitforcert 30) || AGENT4_EXIT=$?

[[ "$AGENT4_EXIT" =~ ^(0|2)$ ]] \
    && pass "Client re-bootstrap after revocation exits 0 or 2" \
    || fail "Client re-bootstrap after revocation exits 0 or 2" \
         "exit=$AGENT4_EXIT; last lines: $(tail -3 <<< "$AGENT4_OUT" | tr '\n' ' ')"

# After both master and client exported their resources into PuppetDB,
# the client should have collected the master's exported file.
_exported_master=$(exec_client cat /tmp/exported_from_puppet.passenger.localdomain 2>/dev/null) || true
if [ -n "$_exported_master" ]; then
    pass "Client has exported file from puppet.passenger.localdomain"
else
    fail "Client has exported file from puppet.passenger.localdomain" "file not found or empty"
fi

# ═════════════════════════════════════════════════════════════════════════════
# Standalone WEBrick master (port 8142)
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Standalone WEBrick master\n'

if $DO_K8S; then
    printf '# skipped: the k8s stack does not deploy the WEBrick master\n'
else
    _WR_NOCERT=(--cacert  "$WORK_DIR/ca.pem"
                --resolve puppet.webrick.localdomain:8142:127.0.0.1)
    _WR_NODE="$WEBRICK_URL/puppet/v3/node"

    # Group 8 gave the client a new certificate; the Group 5 copy is revoked.
    copy_from_client \
        /etc/puppetlabs/puppet/ssl/certs/client.localdomain.pem \
        "$WORK_DIR/wr-client.crt" || true
    copy_from_client \
        /etc/puppetlabs/puppet/ssl/private_keys/client.localdomain.pem \
        "$WORK_DIR/wr-client.key" || true
    chmod 600 "$WORK_DIR/wr-client.key"
    _WR_MTLS=("${_WR_NOCERT[@]}"
              --cert "$WORK_DIR/wr-client.crt"
              --key  "$WORK_DIR/wr-client.key")

    assert_http 200 "WEBrick: own node object returns 200" \
        "${_WR_MTLS[@]}" "$_WR_NODE/client.localdomain?environment=production"

    assert_http 403 "WEBrick: another node's node object is refused" \
        "${_WR_MTLS[@]}" "$_WR_NODE/puppet.passenger.localdomain?environment=production"

    assert_http 403 "WEBrick: another node's catalog is refused" \
        "${_WR_MTLS[@]}" \
        "$WEBRICK_URL/puppet/v3/catalog/puppet.passenger.localdomain?environment=production"

    assert_http 403 "WEBrick: saving another node's facts is refused" \
        "${_WR_MTLS[@]}" -X PUT -H "Content-Type: application/json" -d '{}' \
        "$WEBRICK_URL/puppet/v3/facts/puppet.passenger.localdomain?environment=production"

    assert_http 403 "WEBrick: saving another node's report is refused" \
        "${_WR_MTLS[@]}" -X PUT -H "Content-Type: application/json" -d '{}' \
        "$WEBRICK_URL/puppet/v3/report/puppet.passenger.localdomain?environment=production"

    assert_http 403 "WEBrick: node endpoint without a client cert is refused" \
        "${_WR_NOCERT[@]}" "$_WR_NODE/client.localdomain?environment=production"

    # Query parameters must not be able to supply the identity either.
    assert_http 403 "WEBrick: forged identity parameters are ignored" \
        "${_WR_NOCERT[@]}" \
        "$_WR_NODE/client.localdomain?environment=production&authenticated=true&node=client.localdomain"

    # The standalone server is not a CA and has no proxy in front of it: it
    # says so instead of answering a CA request itself.
    assert_http 503 "WEBrick: a CA request is turned away, not served" \
        "${_WR_NOCERT[@]}" "$WEBRICK_URL/puppet-ca/v1/certificate/ca"

    # Requests are handled one at a time.  A client without a certificate that
    # trickles an upload must not hold everyone else up while it does.
    head -c 300000 /dev/zero > "$WORK_DIR/wr-upload"
    curl -s -o /dev/null "${_WR_NOCERT[@]}" --limit-rate 10k -X PUT \
        -H "Content-Type: application/octet-stream" \
        --data-binary @"$WORK_DIR/wr-upload" \
        "$WEBRICK_URL/puppet/v3/file_bucket_file/sha256/0000000000000000000000000000000000000000000000000000000000000000?environment=production" &
    _wr_upload_pid=$!
    sleep 3
    if kill -0 "$_wr_upload_pid" 2>/dev/null; then
        assert_http 200 "WEBrick: a slow upload does not block other requests" \
            --max-time 8 "${_WR_MTLS[@]}" \
            "$_WR_NODE/client.localdomain?environment=production"
    else
        fail "WEBrick: a slow upload does not block other requests" \
            "the upload ended within 3 seconds, so nothing was tested"
    fi
    kill "$_wr_upload_pid" 2>/dev/null || true
    wait "$_wr_upload_pid" 2>/dev/null || true

    # The body is held in memory before the request is authorized, so a client
    # without a certificate is refused a large or unbounded one unread.  Clients
    # with a certificate are not limited: reports and file backups are large.
    _wr_bucket="$WEBRICK_URL/puppet/v3/file_bucket_file/sha256"
    _wr_put=(-X PUT -H "Content-Type: application/octet-stream")
    head -c 2000000 /dev/zero > "$WORK_DIR/wr-large"
    _wr_large_sum=$(sha256sum < "$WORK_DIR/wr-large" | cut -d' ' -f1)
    _wr_upload_sum=$(sha256sum < "$WORK_DIR/wr-upload" | cut -d' ' -f1)
    assert_http 413 "WEBrick: a large upload without a client cert is refused unread" \
        --max-time 20 "${_WR_NOCERT[@]}" "${_wr_put[@]}" \
        --data-binary @"$WORK_DIR/wr-large" "$_wr_bucket/$_wr_large_sum?environment=production"
    # A body small enough to be sent whole before the refusal closes the
    # connection, so that curl always gets to read the answer.
    assert_http 411 "WEBrick: a chunked upload without a client cert is refused unread" \
        --max-time 20 "${_WR_NOCERT[@]}" "${_wr_put[@]}" -H "Transfer-Encoding: chunked" \
        --data-binary "a chunked body" "$_wr_bucket/$_wr_upload_sum?environment=production"
    assert_http 403 "WEBrick: a small upload without a client cert reaches authorization" \
        --max-time 20 "${_WR_NOCERT[@]}" "${_wr_put[@]}" \
        --data-binary @"$WORK_DIR/wr-upload" "$_wr_bucket/$_wr_upload_sum?environment=production"
    assert_http 200 "WEBrick: a large upload with a client cert is accepted" \
        --max-time 60 "${_WR_MTLS[@]}" "${_wr_put[@]}" \
        --data-binary @"$WORK_DIR/wr-large" "$_wr_bucket/$_wr_large_sum?environment=production"
    assert_http 200 "WEBrick: a chunked upload with a client cert is accepted" \
        --max-time 60 "${_WR_MTLS[@]}" "${_wr_put[@]}" -H "Transfer-Encoding: chunked" \
        --data-binary @"$WORK_DIR/wr-upload" "$_wr_bucket/$_wr_upload_sum?environment=production"

    # TLS 1.2 is the floor.  curl refuses to offer 1.1 at all, so ask with
    # openssl; "protocol version" is the server's alert for a version it will
    # not speak, as opposed to a handshake that failed for some other reason.
    _wr_tls11_out=$(openssl s_client -connect 127.0.0.1:8142 -tls1_1 \
        -cipher 'DEFAULT@SECLEVEL=0' < /dev/null 2>&1) || true
    if grep -qF "alert protocol version" <<< "$_wr_tls11_out"; then
        pass "WEBrick: TLS 1.1 is refused"
    else
        fail "WEBrick: TLS 1.1 is refused" \
            "no protocol version alert; got: $(grep -i 'alert\|error' <<< "$_wr_tls11_out" | head -n 2 | tr '\n' ' ')"
    fi

    # This master has no CA proxy, so the agent uses the other one for that.
    WR_AGENT_EXIT=0
    WR_AGENT_OUT=$(exec_client puppet agent --test \
        --server    puppet.webrick.localdomain \
        --ca_server puppet.passenger.localdomain 2>&1) || WR_AGENT_EXIT=$?
    if [[ "$WR_AGENT_EXIT" =~ ^(0|2)$ ]] \
            && grep -qF "Smoke test passed" <<< "$WR_AGENT_OUT"; then
        pass "WEBrick: puppet agent applies its catalog"
    else
        fail "WEBrick: puppet agent applies its catalog" \
             "exit=$WR_AGENT_EXIT; last lines: $(tail -3 <<< "$WR_AGENT_OUT" | tr '\n' ' ')"
    fi

    # Revocation: the same certificate must work before it is revoked and fail
    # after, or the rejection could have any other cause.
    _WR_HOST="webrick-${RUN_ID}.localdomain"
    openssl req -new -newkey rsa:2048 -nodes \
        -keyout "$WORK_DIR/wr-revoked.key" \
        -subj "/CN=${_WR_HOST}" \
        -out "$WORK_DIR/wr-revoked.csr" 2>/dev/null || true
    curl -s -o /dev/null "${_CA[@]}" -X PUT -H "Content-Type: text/plain" \
        --data-binary @"$WORK_DIR/wr-revoked.csr" \
        "$CA_URL/puppet-ca/v1/certificate_request/${_WR_HOST}" || true
    sleep 1   # autosign is immediate but give it a moment
    curl -sf "${_CA[@]}" "$CA_URL/puppet-ca/v1/certificate/${_WR_HOST}" \
        -o "$WORK_DIR/wr-revoked.crt" || true
    _WR_REVOKED=("${_WR_NOCERT[@]}"
                 --cert "$WORK_DIR/wr-revoked.crt"
                 --key  "$WORK_DIR/wr-revoked.key")

    assert_http 200 "WEBrick: cert is accepted before revocation" \
        "${_WR_REVOKED[@]}" "$_WR_NODE/${_WR_HOST}?environment=production"

    ca_admin_code -X PUT -H "Content-Type: application/json" \
        -d '{"desired_state":"revoked"}' \
        "certificate_status/${_WR_HOST}" >/dev/null
    # wr_log_count TEXT: how many lines of the container's log hold TEXT.
    wr_log_count() {
        "$_ENGINE" logs "$WEBRICK_CONTAINER" 2>&1 | grep -cF "$1" || true
    }
    # wr_log_grows TEXT BEFORE
    # The master looks for signals once a second and then has a listener to
    # rebuild.  Wait for it to say what it did, up to 20 seconds, instead of
    # guessing how long that takes.
    wr_log_grows() {
        for _ in $(seq 1 20); do
            [ "$(wr_log_count "$1")" -gt "$2" ] && return 0
            sleep 1
        done
        return 1
    }
    _wr_reloaded="Reloaded the server certificate"

    # The container's own CRL refresh, without waiting for its timer.
    _wr_reloads_before=$(wr_log_count "$_wr_reloaded")
    "$_ENGINE" exec "$WEBRICK_CONTAINER" \
        bash -c 'source /usr/local/lib/ca-bootstrap.sh && refresh_crl' >/dev/null || true
    if wr_log_grows "$_wr_reloaded" "$_wr_reloads_before"; then
        pass "WEBrick: a CRL refresh reloads the listener"
    else
        fail "WEBrick: a CRL refresh reloads the listener" "reload count stayed at $_wr_reloads_before"
    fi

    # wr_still_refuses_revoked WHEN
    # A listener that came out of a reload without its CRL would serve the
    # revoked certificate again, so ask with it after every reload.
    # TLS 1.2 rejects a client certificate inside the handshake, so curl reliably
    # sees the server's reason; under 1.3 the alert can lose a race with the close.
    wr_still_refuses_revoked() {
        local out
        out=$(curl -sS -o /dev/null -w 'HTTP %{http_code}' --tls-max 1.2 \
            "${_WR_REVOKED[@]}" \
            "$_WR_NODE/${_WR_HOST}?environment=production" 2>&1) || true
        # The alert's own words: "revoked" alone is also in the certificate's file name.
        if grep -qi "certificate revoked" <<< "$out"; then
            pass "WEBrick: revoked cert is rejected $1"
        else
            fail "WEBrick: revoked cert is rejected $1" "got: $out"
        fi
    }
    wr_still_refuses_revoked "after the CRL refresh"

    assert_http 200 "WEBrick: valid cert still works after the CRL reload" \
        "${_WR_MTLS[@]}" "$_WR_NODE/client.localdomain?environment=production"

    # A reload that finds no CRL must be refused, not answered by a listener
    # that has silently stopped checking revocation, and the listener already
    # running must keep serving.  crl.pem is Puppet's hostcrl, a link to the
    # CA's CRL; taking the link away leaves the CRL itself untouched.
    _wr_ssl=/etc/puppetlabs/puppet/ssl
    _wr_refusals_before=$(wr_log_count "The CRL is missing from")
    "$_ENGINE" exec "$WEBRICK_CONTAINER" \
        sh -c "mv $_wr_ssl/crl.pem /tmp/crl.pem.aside && kill -USR1 1" || true
    if wr_log_grows "The CRL is missing from" "$_wr_refusals_before"; then
        pass "WEBrick: reload without a CRL is refused"
    else
        fail "WEBrick: reload without a CRL is refused" \
            "refusal count in the container log stayed at $_wr_refusals_before"
    fi
    assert_http 200 "WEBrick: still serving after the refused reload" \
        "${_WR_MTLS[@]}" "$_WR_NODE/client.localdomain?environment=production"
    wr_still_refuses_revoked "after the refused reload"

    # SIGHUP is the documented way to pick up replaced certificates.
    _wr_reloads_before=$(wr_log_count "$_wr_reloaded")
    "$_ENGINE" exec "$WEBRICK_CONTAINER" \
        sh -c "mv /tmp/crl.pem.aside $_wr_ssl/crl.pem && kill -HUP 1" || true
    if wr_log_grows "$_wr_reloaded" "$_wr_reloads_before"; then
        pass "WEBrick: SIGHUP reloads the listener"
    else
        fail "WEBrick: SIGHUP reloads the listener" \
            "reload count stayed at $_wr_reloads_before"
    fi
    assert_http 200 "WEBrick: still serving after SIGHUP" \
        "${_WR_MTLS[@]}" "$_WR_NODE/client.localdomain?environment=production"
    wr_still_refuses_revoked "after SIGHUP"

    # A reload retires the old listener without waiting for its clients, so
    # one that is still sending must not keep the new listener from opening.
    curl -s -o /dev/null "${_WR_NOCERT[@]}" --limit-rate 10k -X PUT \
        -H "Content-Type: application/octet-stream" \
        --data-binary @"$WORK_DIR/wr-upload" \
        "$WEBRICK_URL/puppet/v3/file_bucket_file/sha256/0000000000000000000000000000000000000000000000000000000000000000?environment=production" &
    _wr_upload_pid=$!
    sleep 3   # let the upload get under way
    _wr_reloads_before=$(wr_log_count "$_wr_reloaded")
    "$_ENGINE" exec "$WEBRICK_CONTAINER" sh -c "kill -HUP 1" || true
    if wr_log_grows "$_wr_reloaded" "$_wr_reloads_before" && kill -0 "$_wr_upload_pid" 2>/dev/null; then
        pass "WEBrick: the listener reloads while a client is still uploading"
    else
        fail "WEBrick: the listener reloads while a client is still uploading" \
            "reload count was $_wr_reloads_before, now $(wr_log_count "$_wr_reloaded"); upload $(kill -0 "$_wr_upload_pid" 2>/dev/null && echo running || echo ended)"
    fi
    assert_http 200 "WEBrick: the new listener serves during that upload" \
        --max-time 8 "${_WR_MTLS[@]}" \
        "$_WR_NODE/client.localdomain?environment=production"
    kill "$_wr_upload_pid" 2>/dev/null || true
    wait "$_wr_upload_pid" 2>/dev/null || true

    # --compile prints a node's catalog without serving anything.
    _wr_compile_rc=0
    _wr_compile_out=$("$_ENGINE" exec "$WEBRICK_CONTAINER" \
        /usr/share/puppet_webrick/puppet_server \
        --compile client.localdomain \
        --certname puppet.webrick.localdomain \
        --confdir /etc/puppetlabs/puppet \
        --codedir /etc/puppetlabs/code \
        --vardir  /opt/puppetlabs/server/data/puppetmaster \
        --logdir  /var/log/puppetlabs/puppetmaster \
        --rundir  /var/run/puppetlabs/puppetmaster 2>&1) || _wr_compile_rc=$?
    if [ "$_wr_compile_rc" -eq 0 ] && grep -qF '"smoke_test"' <<< "$_wr_compile_out"; then
        pass "WEBrick: --compile prints the node's catalog"
    else
        fail "WEBrick: --compile prints the node's catalog" \
            "exit=$_wr_compile_rc; last lines: $(tail -n 3 <<< "$_wr_compile_out" | tr '\n' ' ')"
    fi

    # A catalog that cannot be compiled is an error exit, not an empty catalog.
    _wr_compile_rc=0
    "$_ENGINE" exec "$WEBRICK_CONTAINER" \
        /usr/share/puppet_webrick/puppet_server \
        --compile client.localdomain \
        --code 'fail("cannot compile this")' \
        --certname puppet.webrick.localdomain \
        --confdir /etc/puppetlabs/puppet \
        --codedir /etc/puppetlabs/code \
        --vardir  /opt/puppetlabs/server/data/puppetmaster \
        --logdir  /var/log/puppetlabs/puppetmaster \
        --rundir  /var/run/puppetlabs/puppetmaster >/dev/null 2>&1 || _wr_compile_rc=$?
    if [ "$_wr_compile_rc" -eq 30 ]; then
        pass "WEBrick: --compile exits 30 when the catalog cannot be compiled"
    else
        fail "WEBrick: --compile exits 30 when the catalog cannot be compiled" "exit=$_wr_compile_rc"
    fi

    run_checks "WEBrick as root" test/shell/root_startup.sh \
        "$_ENGINE" exec -u 0 -i "$WEBRICK_CONTAINER" bash -s

    run_checks "WEBrick daemonized" test/shell/daemonized_start.sh \
        "$_ENGINE" exec -u 0 -i "$WEBRICK_CONTAINER" bash -s

    run_checks "Reload state" test/ruby/server_reload.rb \
        "$_ENGINE" exec -i "$WEBRICK_CONTAINER" /opt/puppetlabs/puppet/bin/ruby -
fi

# ═════════════════════════════════════════════════════════════════════════════
# Group 9 — The master on Puma (TLS in the application server, port 8143)
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Group 9 — The master on Puma\n'

run_checks "Peer certificate" test/ruby/peer_certificate.rb \
    exec_master_i /opt/puppetlabs/puppet/bin/ruby -

if $DO_K8S; then
    printf '# skipped: the k8s stack does not deploy the Puma master\n'
else
    _PU_NOCERT=(--cacert  "$WORK_DIR/ca.pem"
                --resolve puppet.puma.localdomain:8143:127.0.0.1)
    _PU_MTLS=("${_PU_NOCERT[@]}"
              --cert "$WORK_DIR/wr-client.crt"
              --key  "$WORK_DIR/wr-client.key")
    _PU_NODE="$PUMA_URL/puppet/v3/node"

    assert_http 200 "Puma: own node object returns 200" \
        "${_PU_MTLS[@]}" "$_PU_NODE/client.localdomain?environment=production"

    assert_http 403 "Puma: another node's node object is refused" \
        "${_PU_MTLS[@]}" "$_PU_NODE/puppet.passenger.localdomain?environment=production"

    # The application reads the client's name from where Apache would put it.
    # Here nothing a client sends may end up there, only its certificate.
    assert_http 403 "Puma: identity headers do not replace the certificate's" \
        "${_PU_MTLS[@]}" \
        -H "X-Client-DN: CN=puppet.passenger.localdomain" \
        -H "X-Client-Verify: SUCCESS" \
        "$_PU_NODE/puppet.passenger.localdomain?environment=production"

    # A client certificate is part of the handshake, so a client without one
    # gets no HTTP answer at all.
    assert_http 000 "Puma: a client without a certificate does not get past the handshake" \
        --max-time 20 "${_PU_NOCERT[@]}" "$_PU_NODE/client.localdomain?environment=production"

    _pu_tls11_out=$(openssl s_client -connect 127.0.0.1:8143 -tls1_1 \
        -cipher 'DEFAULT@SECLEVEL=0' < /dev/null 2>&1) || true
    if grep -q "CONNECTED" <<< "$_pu_tls11_out" && ! grep -q "Cipher is [A-Z0-9]" <<< "$_pu_tls11_out"; then
        pass "Puma: TLS 1.1 is refused"
    else
        fail "Puma: TLS 1.1 is refused" \
            "got: $(grep -i 'alert\|error\|cipher is' <<< "$_pu_tls11_out" | head -n 2 | tr '\n' ' ')"
    fi

    # This master has no CA proxy, so the agent uses the other one for that.
    PU_AGENT_EXIT=0
    PU_AGENT_OUT=$(exec_client puppet agent --test \
        --server    puppet.puma.localdomain \
        --ca_server puppet.passenger.localdomain 2>&1) || PU_AGENT_EXIT=$?
    if [[ "$PU_AGENT_EXIT" =~ ^(0|2)$ ]] \
            && grep -qF "Smoke test passed" <<< "$PU_AGENT_OUT"; then
        pass "Puma: puppet agent applies its catalog"
    else
        fail "Puma: puppet agent applies its catalog" \
             "exit=$PU_AGENT_EXIT; last lines: $(tail -3 <<< "$PU_AGENT_OUT" | tr '\n' ' ')"
    fi

    # Each worker serves one request at a time, so a second worker is what
    # answers while the first is held by a slow upload.
    head -c 2000000 /dev/zero > "$WORK_DIR/pu-large"
    _pu_large_sum=$(sha256sum < "$WORK_DIR/pu-large" | cut -d' ' -f1)
    _pu_bucket="$PUMA_URL/puppet/v3/file_bucket_file/sha256/$_pu_large_sum?environment=production"
    curl -s -o /dev/null "${_PU_MTLS[@]}" --limit-rate 100k -X PUT \
        -H "Content-Type: application/octet-stream" \
        --data-binary @"$WORK_DIR/pu-large" "$_pu_bucket" &
    _pu_upload_pid=$!
    sleep 3
    if kill -0 "$_pu_upload_pid" 2>/dev/null; then
        assert_http 200 "Puma: a slow upload does not block other requests" \
            --max-time 8 "${_PU_MTLS[@]}" "$_PU_NODE/client.localdomain?environment=production"
    else
        fail "Puma: a slow upload does not block other requests" \
            "the upload ended within 3 seconds, so nothing was tested"
    fi
    kill "$_pu_upload_pid" 2>/dev/null || true
    wait "$_pu_upload_pid" 2>/dev/null || true

    assert_http 200 "Puma: a large upload is accepted" \
        --max-time 60 "${_PU_MTLS[@]}" -X PUT -H "Content-Type: application/octet-stream" \
        --data-binary @"$WORK_DIR/pu-large" "$_pu_bucket"

    # Revocation: the same certificate must work before it is revoked and fail
    # after, or the rejection could have any other cause.  Puma checks only the
    # chain, so the refusal comes from the application, as a 403.
    _PU_HOST="puma-${RUN_ID}.localdomain"
    openssl req -new -newkey rsa:2048 -nodes \
        -keyout "$WORK_DIR/pu-revoked.key" \
        -subj "/CN=${_PU_HOST}" \
        -out "$WORK_DIR/pu-revoked.csr" 2>/dev/null || true
    curl -s -o /dev/null "${_CA[@]}" -X PUT -H "Content-Type: text/plain" \
        --data-binary @"$WORK_DIR/pu-revoked.csr" \
        "$CA_URL/puppet-ca/v1/certificate_request/${_PU_HOST}" || true
    sleep 1   # autosign is immediate but give it a moment
    curl -sf "${_CA[@]}" "$CA_URL/puppet-ca/v1/certificate/${_PU_HOST}" \
        -o "$WORK_DIR/pu-revoked.crt" || true
    _PU_REVOKED=("${_PU_NOCERT[@]}"
                 --cert "$WORK_DIR/pu-revoked.crt"
                 --key  "$WORK_DIR/pu-revoked.key")

    assert_http 200 "Puma: cert is accepted before revocation" \
        "${_PU_REVOKED[@]}" "$_PU_NODE/${_PU_HOST}?environment=production"

    ca_admin_code -X PUT -H "Content-Type: application/json" \
        -d '{"desired_state":"revoked"}' \
        "certificate_status/${_PU_HOST}" >/dev/null
    # The container's own CRL refresh, without waiting for its timer.  It
    # signals nothing: every worker has to notice the new file by itself.
    # Puma logs each worker it boots; a restart would boot new ones.
    pu_worker_boots() {
        "$_ENGINE" logs "$PUMA_CONTAINER" 2>&1 | grep -c "Worker [0-9]* (PID: [0-9]*) booted" || true
    }
    _pu_boots_before=$(pu_worker_boots)
    "$_ENGINE" exec "$PUMA_CONTAINER" \
        bash -c 'source /usr/local/lib/ca-bootstrap.sh && refresh_crl' >/dev/null || true

    # Several requests on separate connections, so that both workers answer.
    _pu_served=0
    for _ in 1 2 3 4 5 6; do
        _pu_code=$(curl -s -o "$WORK_DIR/pu-revoked.body" -w '%{http_code}' \
            "${_PU_REVOKED[@]}" "$_PU_NODE/${_PU_HOST}?environment=production") || true
        if [ "$_pu_code" != 403 ] || ! grep -q "certificate revoked" "$WORK_DIR/pu-revoked.body"; then
            _pu_served=$(( _pu_served + 1 ))
        fi
    done
    if [ "$_pu_served" -eq 0 ]; then
        pass "Puma: revoked cert is refused by every worker after the CRL refresh"
    else
        fail "Puma: revoked cert is refused by every worker after the CRL refresh" \
            "$_pu_served of 6 requests were not refused as revoked; last: HTTP $_pu_code"
    fi

    assert_http 200 "Puma: valid cert still works after the CRL refresh" \
        "${_PU_MTLS[@]}" "$_PU_NODE/client.localdomain?environment=production"

    if [ "$_pu_boots_before" -eq 2 ] && [ "$(pu_worker_boots)" -eq 2 ]; then
        pass "Puma: the two workers that started are the ones still serving"
    else
        fail "Puma: the two workers that started are the ones still serving" \
            "worker boots in the container log: $_pu_boots_before before the CRL refresh, $(pu_worker_boots) after"
    fi
fi

# ═════════════════════════════════════════════════════════════════════════════
# Group 10 — Error responses and CRL validation in the master image
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Group 10 — Error responses and CRL validation in the master image\n'

# Passenger keeps its whole pool of application processes running, so that no
# agent waits for the application to load.  Left alone it starts one process
# for the first request and lets idle ones go.
_pool=$(exec_master passenger-status 2>&1) || true
_pool_max=$(sed -n 's/^Max pool size *: *//p' <<< "$_pool")
_pool_now=$(sed -n 's/^Processes *: *//p' <<< "$_pool")
if [ -n "$_pool_max" ] && [ "$_pool_now" = "$_pool_max" ]; then
    pass "Passenger runs its whole pool of application processes"
else
    fail "Passenger runs its whole pool of application processes" \
        "pool size '${_pool_max}', processes '${_pool_now}'"
fi

run_checks "Rack 500" test/ruby/rack_error_body.rb \
    exec_master_i /opt/puppetlabs/puppet/bin/ruby -

# Both applications are in the Passenger image; the Puma master loads the same
# config.ru as the Rack one.
run_checks "Feature cache (Rack)" test/ruby/feature_cache.rb \
    exec_master_i /opt/puppetlabs/puppet/bin/ruby - rack
run_checks "Feature cache (WEBrick)" test/ruby/feature_cache.rb \
    exec_master_i /opt/puppetlabs/puppet/bin/ruby - webrick

run_checks "Server TLS context" test/ruby/server_ssl_context.rb \
    exec_master_i /opt/puppetlabs/puppet/bin/ruby -

# The arithmetic behind test/performance.rb; the load itself is not run here.
run_checks "Performance statistics" test/performance.rb \
    exec_master_i /opt/puppetlabs/puppet/bin/ruby - --self-test

run_checks "auth.conf" test/ruby/request_authorization.rb \
    exec_master_i /opt/puppetlabs/puppet/bin/ruby -

run_checks "Failure paths" test/ruby/failure_paths.rb \
    exec_master_i /opt/puppetlabs/puppet/bin/ruby -

run_checks "CRL signature" test/shell/crl_signature.sh \
    exec_master_i bash -s

run_checks "Bootstrap" test/shell/bootstrap_failures.sh \
    exec_master_i bash -s

run_checks "OpenVoxDB bootstrap" test/shell/openvoxdb_bootstrap.sh \
    exec_openvoxdb_i bash -s

# A request the CA does not sign by itself: these names are off its autosign
# allowlist (docker/ca/autosign.conf).  Each bootstrap must give up, do the
# same when restarted before anyone has signed, and pick its certificate up
# when restarted after an administrator has.  The teardown removes the names.
_BOOT_HOST="bootstrap-${RUN_ID}.unsigned.test"
_BOOT_DB_HOST="bootstrap-db-${RUN_ID}.unsigned.test"

unsigned_request() { # PHASE
    run_checks "Unsigned request, master" test/shell/unsigned_request.sh \
        exec_master_i env "PHASE=$1" "UNSIGNED_NAME=${_BOOT_HOST}" bash -s
    run_checks "Unsigned request, OpenVoxDB" test/shell/unsigned_request.sh \
        exec_openvoxdb_i env "PHASE=$1" "UNSIGNED_NAME=${_BOOT_DB_HOST}" bash -s
}

unsigned_request waiting
unsigned_request pending

_boot_signed=$(ca_admin -X POST -H "Content-Type: application/json" \
    -d "{\"certnames\":[\"${_BOOT_HOST}\",\"${_BOOT_DB_HOST}\"]}" sign 2>/dev/null) || true
if grep -qF "\"${_BOOT_HOST}\"" <<< "${_boot_signed%%\"no-csr\"*}" \
        && grep -qF "\"${_BOOT_DB_HOST}\"" <<< "${_boot_signed%%\"no-csr\"*}"; then
    pass "An administrator signs both waiting requests"
else
    fail "An administrator signs both waiting requests" "got: $_boot_signed"
fi

unsigned_request signed

# The same, signed while the first start is still waiting: no restart needed.
_BOOT_MID_HOST="bootstrap-mid-${RUN_ID}.unsigned.test"
_BOOT_MID_DB_HOST="bootstrap-mid-db-${RUN_ID}.unsigned.test"

# sign_when_requested NAME
# Wait for NAME's request to reach the CA, give its bootstrap time to ask for
# the certificate at least once and be turned away, then sign it.
sign_when_requested() {
    local _
    for _ in $(seq 1 60); do
        if grep -qF '"state":"requested"' <<< "$(ca_admin "certificate_status/$1" 2>/dev/null)"; then
            sleep 3
            ca_admin_code -X POST -H "Content-Type: application/json" \
                -d "{\"certnames\":[\"$1\"]}" sign >/dev/null
            return
        fi
        sleep 1
    done
}

sign_when_requested "$_BOOT_MID_HOST" &
run_checks "Unsigned request, master" test/shell/unsigned_request.sh \
    exec_master_i env PHASE=midwait "UNSIGNED_NAME=${_BOOT_MID_HOST}" bash -s
wait $!

sign_when_requested "$_BOOT_MID_DB_HOST" &
run_checks "Unsigned request, OpenVoxDB" test/shell/unsigned_request.sh \
    exec_openvoxdb_i env PHASE=midwait "UNSIGNED_NAME=${_BOOT_MID_DB_HOST}" bash -s
wait $!

# A refresh that is handed something other than a CRL must fail and leave the
# installed CRL alone.  The query string turns the CRL URL into a request for
# the CA certificate: a 200 response that is not a CRL.
_crl_path=/etc/puppetlabs/puppet/ssl/ca/ca_crl.pem
_crl_sum_before=$(exec_master sha256sum "$_crl_path") || true
if exec_master bash -c 'source /usr/local/lib/ca-bootstrap.sh &&
        CA_URL="${CA_URL}/puppet-ca/v1/certificate/ca?ignored=" refresh_crl' \
        >/dev/null 2>&1; then
    fail "CRL refresh rejects a response that is not a CRL" "refresh_crl reported success"
else
    pass "CRL refresh rejects a response that is not a CRL"
fi
_crl_sum_after=$(exec_master sha256sum "$_crl_path") || true
if [ -n "$_crl_sum_before" ] && [ "$_crl_sum_before" = "$_crl_sum_after" ]; then
    pass "Rejected CRL refresh leaves the installed CRL in place"
else
    fail "Rejected CRL refresh leaves the installed CRL in place" \
        "before: $_crl_sum_before after: $_crl_sum_after"
fi

# ═════════════════════════════════════════════════════════════════════════════
# Group 11 — Certificate extensions and auth.conf loading
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Group 11 — Certificate extensions and auth.conf loading\n'

# A certificate's Puppet extensions must reach the catalog as
# $trusted['extensions']; the smoke class prints pp_role.  auth.conf
# "extensions" rules rely on the same reading of the certificate.
_EXT_HOST="ext-${RUN_ID}.localdomain"
_EXT_ROLE='role_from_certificate: integ-role'
openssl req -new -newkey rsa:2048 -nodes \
    -keyout "$WORK_DIR/ext.key" \
    -subj   "/CN=${_EXT_HOST}" \
    -addext '1.3.6.1.4.1.34380.1.1.13=ASN1:UTF8String:integ-role' \
    -out    "$WORK_DIR/ext.csr" 2>/dev/null || true
[ -f "$WORK_DIR/ext.key" ] && chmod 600 "$WORK_DIR/ext.key"
curl -s -o /dev/null "${_CA[@]}" -X PUT -H "Content-Type: text/plain" \
    --data-binary @"$WORK_DIR/ext.csr" \
    "$CA_URL/puppet-ca/v1/certificate_request/${_EXT_HOST}" || true
sleep 1
if curl -sf "${_CA[@]}" "$CA_URL/puppet-ca/v1/certificate/${_EXT_HOST}" \
        -o "$WORK_DIR/ext.crt" 2>/dev/null; then
    pass "Certificate with a pp_role extension is issued"
else
    fail "Certificate with a pp_role extension is issued" "could not download it"
fi
_EXT_CERT=(--cert "$WORK_DIR/ext.crt" --key "$WORK_DIR/ext.key")

assert_contains "$_EXT_ROLE" "Catalog carries the certificate's pp_role extension" \
    "${_NOCERT[@]}" "${_EXT_CERT[@]}" \
    "$MASTER_URL/puppet/v3/catalog/${_EXT_HOST}?environment=production"

# The Rack app must run on /etc/puppetlabs, not on the per-user defaults under
# ~/.puppetlabs: otherwise it never sees the installed auth.conf.
if exec_master grep -qF \
        'Loading authorization rules from /etc/puppetlabs/puppetserver/conf.d/auth.conf' \
        /var/log/httpd/error_log; then
    pass "Passenger master loads the installed auth.conf"
else
    fail "Passenger master loads the installed auth.conf" \
        "no such line in /var/log/httpd/error_log"
fi

# The same file, broken, must keep the Rack application from loading at all.
run_checks "Rack startup" test/ruby/rack_startup.rb \
    exec_master_i /opt/puppetlabs/puppet/bin/ruby -

if $DO_K8S; then
    printf '# skipped: the k8s stack does not deploy the WEBrick master\n'
else
    assert_contains "$_EXT_ROLE" "WEBrick: catalog carries the certificate's pp_role extension" \
        "${_WR_NOCERT[@]}" "${_EXT_CERT[@]}" \
        "$WEBRICK_URL/puppet/v3/catalog/${_EXT_HOST}?environment=production"

    # A second server in the same container, on its own port and directories,
    # with an auth.conf holding a misspelt key: it must exit, not listen.
    _bad_auth_rc=0
    _bad_auth_out=$("$_ENGINE" exec "$WEBRICK_CONTAINER" bash -c '
        d=$(mktemp -d) && mkdir -p "$d/puppet" "$d/puppetserver/conf.d" &&
        printf "%s\n" "authorization: { version: 1, rules: [ { match-request: { path: \"/\", type: path }, alow: \"*\", sort-order: 500, name: \"typo\" } ] }" \
            > "$d/puppetserver/conf.d/auth.conf" &&
        timeout 60 /usr/share/puppet_webrick/puppet_server --no-daemonize \
            --confdir "$d/puppet" --vardir "$d/var" --logdir "$d/log" \
            --rundir "$d/run" --serverport 8999' 2>&1) || _bad_auth_rc=$?
    if [ "$_bad_auth_rc" -eq 1 ] && grep -qF "unknown key 'alow'" <<< "$_bad_auth_out" \
            && grep -qF "puppetserver/conf.d/auth.conf" <<< "$_bad_auth_out"; then
        pass "WEBrick: an invalid auth.conf stops the server at startup"
    else
        fail "WEBrick: an invalid auth.conf stops the server at startup" \
            "exit=$_bad_auth_rc; last lines: $(tail -n 2 <<< "$_bad_auth_out" | tr '\n' ' ')"
    fi

    # The same again with an empty ssldir: no key, no certificate and no CA
    # certificate.  It must exit and say where they come from.
    _no_cert_rc=0
    _no_cert_out=$("$_ENGINE" exec "$WEBRICK_CONTAINER" bash -c '
        d=$(mktemp -d) &&
        timeout 60 /usr/share/puppet_webrick/puppet_server --no-daemonize \
            --certname puppet.webrick.localdomain \
            --confdir /etc/puppetlabs/puppet --ssldir "$d/ssl" --vardir "$d/var" \
            --logdir "$d/log" --rundir "$d/run" --serverport 8999' 2>&1) || _no_cert_rc=$?
    if [ "$_no_cert_rc" -eq 1 ] \
            && grep -qF "The CA certificates are missing from" <<< "$_no_cert_out" \
            && grep -qF "from the CA service before starting it" <<< "$_no_cert_out"; then
        pass "WEBrick: a missing certificate stops the server at startup"
    else
        fail "WEBrick: a missing certificate stops the server at startup" \
            "exit=$_no_cert_rc; last lines: $(tail -n 2 <<< "$_no_cert_out" | tr '\n' ' ')"
    fi
fi

# ═════════════════════════════════════════════════════════════════════════════
# Group 12 — A CA certificate supplied by the operator
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Group 12 — A CA certificate supplied by the operator\n'

# README "Trusting the CA" says to mount a known-good CA certificate read-only
# to avoid the unverified first fetch.  Start a fresh container of each master
# image that way, on the stack's network, and run its bootstrap: it must enrol
# and leave the mounted file as it found it.
if $DO_K8S; then
    printf '# skipped: needs a container beside the stack, which only the compose mode starts\n'
else
    _PREMOUNT_HOSTS=()
    cp "$WORK_DIR/ca.pem" "$WORK_DIR/mounted-ca.pem"
    _mounted_before=$(stat -c '%u %g %a' "$WORK_DIR/mounted-ca.pem"; sha256sum < "$WORK_DIR/mounted-ca.pem")
    for _pm_container in "$MASTER_CONTAINER" "$WEBRICK_CONTAINER"; do
        _pm_host="premount-${#_PREMOUNT_HOSTS[@]}-${RUN_ID}.localdomain"
        _PREMOUNT_HOSTS+=("$_pm_host")
        _pm_image=$("$_ENGINE" inspect "$_pm_container" --format '{{.Image}}')
        _pm_network=$("$_ENGINE" inspect "$_pm_container" \
            --format '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}}{{end}}')
        _pm_rc=0
        _pm_out=$("$_ENGINE" run --rm --network "$_pm_network" \
            -e "PUPPET_FQDN=$_pm_host" -e PUPPET_CA_HOST=puppet-ca \
            -v "$WORK_DIR/mounted-ca.pem:/etc/puppetlabs/puppet/ssl/ca/ca_crt.pem:ro,z" \
            --entrypoint bash "$_pm_image" \
            -c 'source /usr/local/lib/ca-bootstrap.sh && bootstrap_certs &&
                stat -c "owner %U mode %a" "$PUPPET_SSL/private_keys/$FQDN.pem" "$PUPPET_SSL/certs/$FQDN.pem"' 2>&1) || _pm_rc=$?
        if [ "$_pm_rc" -eq 0 ] && grep -qF "CA cert already present." <<< "$_pm_out" \
                && grep -qF "Signed cert obtained for $_pm_host." <<< "$_pm_out"; then
            pass "$_pm_container image enrols with a read-only mounted CA certificate"
        else
            fail "$_pm_container image enrols with a read-only mounted CA certificate" \
                "exit=$_pm_rc; last lines: $(tail -n 2 <<< "$_pm_out" | tr '\n' ' ')"
        fi
        # What that branch of the bootstrap is for: the master runs as puppet.
        if [ "$(tail -n 2 <<< "$_pm_out" | tr '\n' ';')" = "owner puppet mode 640;owner puppet mode 644;" ]; then
            pass "$_pm_container image hands its key and certificate to the puppet user"
        else
            fail "$_pm_container image hands its key and certificate to the puppet user" \
                "last lines: $(tail -n 2 <<< "$_pm_out" | tr '\n' ' ')"
        fi
    done
    if [ "$(stat -c '%u %g %a' "$WORK_DIR/mounted-ca.pem"; sha256sum < "$WORK_DIR/mounted-ca.pem")" = "$_mounted_before" ]; then
        pass "The mounted CA certificate is left as it was"
    else
        fail "The mounted CA certificate is left as it was" "owner, mode or content changed"
    fi
fi

# ═════════════════════════════════════════════════════════════════════════════
# Teardown: restore stack to a clean state for re-use
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Teardown\n'

# Revoke the per-run test certs still in "signed" state.
# (integ-${RUN_ID} is already revoked by Group 1; proxy-${RUN_ID} is not.)
# Only names this run created: the stack's own certificates, OpenVoxDB's
# included, belong to containers that keep running when the stack is kept.
for _td_host in "${_PROXY_HOST:-}" "${_INTEG_HOST:-}" "${_EXT_HOST:-}" \
        "${_BOOT_HOST:-}" "${_BOOT_DB_HOST:-}" \
        "${_BOOT_MID_HOST:-}" "${_BOOT_MID_DB_HOST:-}" "${_PREMOUNT_HOSTS[@]:-}"; do
    [[ -z "$_td_host" ]] && continue
    if grep -qF '"state":"signed"' <<< "$(ca_admin "certificate_status/${_td_host}" 2>/dev/null)"; then
        _td_code=$(ca_admin_code -X PUT -H "Content-Type: application/json" \
            -d '{"desired_state":"revoked"}' \
            "certificate_status/${_td_host}")
        case "$_td_code" in
            2*) printf '#   revoked stale cert: %s\n' "$_td_host" ;;
            *)  printf '#   WARNING: revoking %s returned HTTP %s\n' "$_td_host" "$_td_code" ;;
        esac
    fi
done

# Wipe the client SSL dir so the container can bootstrap fresh on next use.
# The test suite leaves it with a revoked cert after Group 6.
if exec_client rm -rf /etc/puppetlabs/puppet/ssl 2>/dev/null; then
    printf '#   client SSL dir cleaned\n'
fi

# Push the final CRL to the master so its revocation list is current.
if refresh_master_crl 2>/dev/null; then
    printf '#   master CRL refreshed\n'
fi

# ═════════════════════════════════════════════════════════════════════════════
# Results
# ═════════════════════════════════════════════════════════════════════════════
printf '\n# Results: %d/%d passed, %d failed\n' \
    $(( T - FAILURES )) "$T" "$FAILURES"

[ "$FAILURES" -eq 0 ]
