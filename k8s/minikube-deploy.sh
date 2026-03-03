#!/bin/bash
# Deploy the simp-webrick stack to Minikube.  Idempotent: skips the build and
# apply steps if the stack is already healthy.
#
# Usage:
#   k8s/minikube-deploy.sh          # deploy (or no-op if already healthy)
#   k8s/minikube-deploy.sh --down   # delete all deployed resources
#   k8s/minikube-deploy.sh --force  # rebuild and reapply even if already healthy
#
# PUPPET_CA_SRC=/path/to/puppet-ca k8s/minikube-deploy.sh

set -euo pipefail

# Route all kubectl calls through minikube's bundled kubectl so they always
# target the running minikube cluster, regardless of the system kubeconfig.
kubectl() { minikube kubectl -- "$@"; }

# ── Container engine detection ─────────────────────────────────────────────────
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
printf '# Using container engine: %s\n' "$_ENGINE"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Path to the puppet-ca source tree.  Override via environment variable:
#   PUPPET_CA_SRC=/path/to/puppet-ca k8s/minikube-deploy.sh
PUPPET_CA_SRC="${PUPPET_CA_SRC:-$REPO_ROOT/../puppet-ca}"

# All deployments managed by this script.
_ALL_DEPLOYMENTS=(puppet-ca postgres puppet-master openvoxdb puppet-client)

# ── Argument handling ──────────────────────────────────────────────────────────
DO_FORCE=false
DO_DOWN=false

for _arg in "$@"; do
    case "$_arg" in
        --force) DO_FORCE=true ;;
        --down)  DO_DOWN=true ;;
        *) printf 'Unknown argument: %s\n' "$_arg" >&2; exit 1 ;;
    esac
done

if $DO_DOWN; then
    if ! minikube status &>/dev/null; then
        printf '# Minikube is not running; nothing to remove.\n'
        exit 0
    fi
    printf '# Removing simp-webrick k8s resources...\n'
    kubectl delete -f "$SCRIPT_DIR/puppet-client.yml" --ignore-not-found
    kubectl delete -f "$SCRIPT_DIR/openvoxdb.yml"     --ignore-not-found
    kubectl delete -f "$SCRIPT_DIR/puppet-master.yml"  --ignore-not-found
    kubectl delete -f "$SCRIPT_DIR/postgres.yml"       --ignore-not-found
    kubectl delete -f "$SCRIPT_DIR/puppet-ca.yml"      --ignore-not-found
    kubectl delete configmap openvoxdb-scripts --ignore-not-found
    printf '# Done.\n'
    exit 0
fi

# ── Ensure minikube is running ─────────────────────────────────────────────────
if ! minikube status &>/dev/null; then
    printf '# Starting minikube...\n'
    minikube start --driver="$_ENGINE" --container-runtime=containerd
fi

# ── Idempotency check ──────────────────────────────────────────────────────────
# If all deployments are already healthy and --force was not given, skip the
# expensive build / image-load / apply cycle.
if ! $DO_FORCE; then
    _healthy=true
    for _d in "${_ALL_DEPLOYMENTS[@]}"; do
        kubectl rollout status "deployment/$_d" --timeout=10s &>/dev/null \
            || { _healthy=false; break; }
    done
    if $_healthy; then
        printf '# Stack is already healthy; nothing to do (use --force to rebuild).\n'
        exit 0
    fi
fi

# ── Build images ───────────────────────────────────────────────────────────────
printf '# Building puppet-ca image from %s...\n' "$PUPPET_CA_SRC"
"$_ENGINE" build -t puppet-ca:latest "$PUPPET_CA_SRC"

printf '# Building puppet-master image...\n'
"$_ENGINE" build -t puppet-master:latest -f "$REPO_ROOT/docker/Dockerfile.passenger" "$REPO_ROOT"

# Layer test environments into the master image so k8s has the same manifests
# that compose mounts via a bind-mount volume.
printf '# Layering test environments into puppet-master image...\n'
cat <<'DOCKERFILE' | "$_ENGINE" build -t puppet-master:latest -f - "$REPO_ROOT"
FROM puppet-master:latest
COPY test/code /etc/puppetlabs/code
RUN chown -R puppet:puppet /etc/puppetlabs/code
DOCKERFILE

printf '# Building puppet-client image...\n'
"$_ENGINE" build -t puppet-client:latest -f "$REPO_ROOT/docker/Dockerfile.client" "$REPO_ROOT"

# ── Load images into minikube ──────────────────────────────────────────────────
# minikube image load <name> may require a Docker daemon for some drivers.
# Work-around: save each image to a private temp directory and load from there.
# mktemp -d creates the directory with mode 700, avoiding TOCTOU races in /tmp.
_tmpdir=$(mktemp -d)
trap 'rm -rf "$_tmpdir"' EXIT

printf '# Loading images into minikube (via tar)...\n'
for img in puppet-ca puppet-master puppet-client; do
    printf '#   loading %s:latest...\n' "$img"
    "$_ENGINE" save "${img}:latest" -o "$_tmpdir/${img}.tar"
    minikube image load "$_tmpdir/${img}.tar"
done
printf '# Images loaded.\n'

# ── Create ConfigMaps ─────────────────────────────────────────────────────────
# OpenVoxDB entrypoint scripts: hosts-entry setup + cert bootstrap from Go CA.
printf '# Creating openvoxdb-scripts ConfigMap...\n'
kubectl create configmap openvoxdb-scripts \
    --from-literal=05-setup-hosts.sh="$(cat <<'SCRIPT'
#!/bin/bash
# Resolve the puppet-master k8s Service and add a /etc/hosts entry so
# OpenVoxDB can reach the master as puppet.passenger.localdomain (the CN
# on the master's TLS cert).
MASTER_IP=""
until [ -n "$MASTER_IP" ]; do
    MASTER_IP=$(getent hosts puppet-master | awk '{print $1}')
    [ -z "$MASTER_IP" ] && sleep 2
done
echo "${MASTER_IP} puppet.passenger.localdomain" >> /etc/hosts
SCRIPT
)" \
    --from-file=15-bootstrap-certs.sh="$REPO_ROOT/docker/openvoxdb/bootstrap-certs.sh" \
    --dry-run=client -o yaml | kubectl apply -f -

# ── Apply manifests ────────────────────────────────────────────────────────────
# Deploy in dependency order: infrastructure first, then services that depend
# on them, so pods don't crash-loop waiting for their dependencies.
printf '# Applying manifests...\n'

kubectl apply -f "$SCRIPT_DIR/puppet-ca.yml"
kubectl apply -f "$SCRIPT_DIR/postgres.yml"

printf '# Waiting for puppet-ca to be ready'
kubectl rollout status deployment/puppet-ca --timeout=120s
printf '\n'

printf '# Waiting for postgres to be ready'
kubectl rollout status deployment/postgres --timeout=120s
printf '\n'

kubectl apply -f "$SCRIPT_DIR/puppet-master.yml"

printf '# Waiting for puppet-master to be ready (bootstraps TLS cert from CA)'
kubectl rollout status deployment/puppet-master --timeout=180s
printf '\n'

kubectl apply -f "$SCRIPT_DIR/openvoxdb.yml"

printf '# Waiting for openvoxdb to be ready (bootstraps certs, connects to postgres)'
kubectl rollout status deployment/openvoxdb --timeout=300s
printf '\n'

kubectl apply -f "$SCRIPT_DIR/puppet-client.yml"

printf '# Waiting for puppet-client to be ready'
kubectl rollout status deployment/puppet-client --timeout=60s
printf '\n'

printf '# Stack deployed.\n'
printf '#\n'
printf '# To run integration tests:\n'
printf '#   ./test/integration.sh --k8s\n'
printf '#\n'
printf '# To tear down:\n'
printf '#   k8s/minikube-deploy.sh --down\n'
