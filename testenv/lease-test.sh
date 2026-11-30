#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd)
workspace=$(dirname "$root")
kind=${KIND:-kind}
for tool in "$kind" kubectl helm docker jq go; do
  command -v "$tool" >/dev/null || { printf 'Missing prerequisite: %s\n' "$tool" >&2; exit 2; }
done
run_id="ror-lease-$(date +%s)-$$"
artifacts="$root/artifacts/$run_id"
mkdir -p "$artifacts/bin"
kubeconfig="$artifacts/kubeconfig"
namespace="lease-test"
deployment=site-ror-auth-v2
lease="$deployment-acl"
node="$run_id-control-plane"
auth_image="ror-lease-auth:$run_id"
fixture_image="ror-lease-fixture:$run_id"
created=false
k() { kubectl --kubeconfig "$kubeconfig" --context "kind-$run_id" -n "$namespace" --request-timeout=10s "$@"; }
cleanup() {
  local status=$?
  if [[ "$created" == true ]]; then
    k get pods,leases -o yaml > "$artifacts/final-state.yaml" 2>&1 || true
    k logs -l app.kubernetes.io/instance=site --all-containers --prefix --tail=-1 > "$artifacts/auth.log" 2>&1 || true
    k logs deployment/producer > "$artifacts/producer.log" 2>&1 || true
    "$kind" delete cluster --name "$run_id" --kubeconfig "$kubeconfig" >/dev/null 2>&1 || true
  fi
  docker image rm "$auth_image" "$fixture_image" >/dev/null 2>&1 || true
  printf '%s\n' "$status" > "$artifacts/exit-code.txt"
  printf 'Lease test exit %s; reports: %s\n' "$status" "$artifacts"
}
trap cleanup EXIT
trap 'printf "Lease test failed at line %s\n" "$LINENO" >&2' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
case "$(docker info --format '{{.Architecture}}')" in
  arm64|aarch64) architecture=arm64 ;;
  amd64|x86_64) architecture=amd64 ;;
  *) printf 'Unsupported Docker architecture\n' >&2; exit 2 ;;
esac
CGO_ENABLED=0 GOOS=linux GOARCH="$architecture" go -C "$workspace/ror-auth/v2" build -o "$artifacts/bin/auth" ./cmd/ror-auth
CGO_ENABLED=0 GOOS=linux GOARCH="$architecture" go -C "$workspace/ror-auth/v2" test -c -o "$artifacts/bin/fixture" ./internal/aclsync
chmod 0555 "$artifacts/bin/auth" "$artifacts/bin/fixture"
docker build -q -f "$root/testenv/Dockerfile" --build-arg BINARY=auth -t "$auth_image" "$artifacts/bin"
docker build -q -f "$root/testenv/Dockerfile" --build-arg BINARY=fixture -t "$fixture_image" "$artifacts/bin"
docker image inspect valkey/valkey:9.1.3-alpine >/dev/null 2>&1 || docker pull valkey/valkey:9.1.3-alpine
# A dedicated kubeconfig is mandatory: never read or mutate the user's context.
created=true
"$kind" create cluster --name "$run_id" --image kindest/node:v1.34.0 --kubeconfig "$kubeconfig" --wait 120s
# Import only the host platform. Docker's containerd store may retain a
# multi-platform index without the other platforms' blobs.
docker save "$auth_image" "$fixture_image" valkey/valkey:9.1.3-alpine \
  | docker exec -i "$node" ctr --namespace=k8s.io images import --platform "linux/$architecture" --digests -
k create namespace "$namespace"
k create secret generic api --from-literal=api-key=snapshot-key
k create secret generic valkey --from-literal=valkey-password=synthetic-only
sed "s@image: ror-lease-fixture:local@image: $fixture_image@" \
  "$root/testenv/lease-fixtures.yaml" > "$artifacts/fixtures.yaml"
k apply -f "$artifacts/fixtures.yaml"
k rollout status deployment/producer --timeout=90s
k rollout status deployment/valkey --timeout=90s
helm template site "$workspace/ror-auth/charts/ror-auth-v2" --namespace "$namespace" \
  --show-only templates/deployment.yaml --show-only templates/service.yaml \
  --show-only templates/leadership.yaml \
  --set replicaCount=2 --set api.endpoint=http://producer:8080 \
  --set api.existingSecret=api --set valkey.auth.usersExistingSecret=valkey \
  --set postgres.existingSecret=unused \
  --set image.repository=ror-lease-auth --set "image.tag=$run_id" --set image.pullPolicy=Never \
  > "$artifacts/app.yaml"
k apply -f "$artifacts/app.yaml"
# Substitute only the test storage Service; election/RBAC/token wiring is the
# actual chart output, with production 15s/10s/2s timing.
k set env "deployment/$deployment" KV_HOST=valkey
k rollout status "deployment/$deployment" --timeout=120s
control() { k get --raw "/api/v1/namespaces/$namespace/services/producer:8080/proxy/control"; }
configure() { k create --raw "/api/v1/namespaces/$namespace/services/producer:8080/proxy/control?$1" -f /dev/null >/dev/null; }
holder() { k get lease "$lease" -o jsonpath='{.spec.holderIdentity}'; }
pods() { k get pods -l app.kubernetes.io/instance=site -o json; }
pod_for_uid() { pods | jq -er --arg uid "$1" '.items[] | select(.metadata.uid == $uid) | .metadata.name'; }
report() { printf '%s\n' "$*" | tee -a "$artifacts/results.txt"; }
wait_until() {
  local timeout=$1 description=$2
  shift 2
  local deadline=$((SECONDS + timeout))
  until "$@"; do
    if (( SECONDS >= deadline )); then
      printf 'Timed out: %s\n' "$description" >&2
      return 1
    fi
    sleep 1
  done
}
all_revision() {
  local revision=$1 names name result
  names=$(pods | jq -r '.items[] | select(.metadata.deletionTimestamp == null) | .metadata.name') || return 1
  [[ $(printf '%s\n' "$names" | wc -l | tr -d ' ') == 2 ]] || return 1
  for name in $names; do
    result=$(k get --raw "/api/v1/namespaces/$namespace/pods/$name:8998/proxy/health/ready") || return 1
    jq -e --arg output "ACL snapshot revision $revision accepted" \
      '.status == "pass" and .checks["acl-snapshot"][0].output == $output' <<< "$result" >/dev/null || return 1
  done
}
one_poller() {
  local leader_ip
  leader_ip=$(pods | jq -er --arg uid "$(holder)" '.items[] | select(.metadata.uid == $uid) | .status.podIP') || return 1
  control | jq -e --arg ip "$leader_ip" '.counts | keys == [$ip]' >/dev/null
}
wait_until 30 'both replicas accept initial revision' all_revision 1
# Cover at least one full periodic upstream refresh.
sleep 65
one_poller
report 'PASS: only the Lease holder fetched snapshots/JWKS over a full refresh interval'
old_uid=$(holder)
old_pod=$(pod_for_uid "$old_uid")
old_ip=$(pods | jq -er --arg uid "$old_uid" '.items[] | select(.metadata.uid == $uid) | .status.podIP')
configure 'revision=2&hold=true'
blocked() { control | jq -e --arg ip "$old_ip" '.blocked == $ip' >/dev/null; }
wait_until 70 'leader enters an in-flight upstream request' blocked
started=$SECONDS
k delete pod "$old_pod" --grace-period=5 --wait=false
canceled() { control | jq -e '.canceled >= 1' >/dev/null; }
wait_until 10 'terminated leader cancels upstream request' canceled
new_leader() { local uid; uid=$(holder) && [[ -n "$uid" && "$uid" != "$old_uid" ]]; }
wait_until 35 'successor acquires Lease' new_leader
failover=$((SECONDS - started))
wait_until 20 'both replicas converge after failover' all_revision 2
report "PASS: leader cancellation and takeover in ${failover}s; both replicas converged to revision 2"
# Block the Kubernetes service in each application's network namespace, not
# the host API connection used to observe the test. No CNI policy assumptions.
api_ip=$(k get service kubernetes -n default -o jsonpath='{.spec.clusterIP}')
blocked_pids=()
while IFS= read -r container; do
  id=${container#containerd://}
  pid=$(docker exec "$node" crictl inspect "$id" | jq -er '.info.pid')
  docker exec "$node" nsenter -t "$pid" -n iptables -I OUTPUT -d "$api_ip" -p tcp --dport 443 -j REJECT
  blocked_pids+=("$pid")
done < <(pods | jq -r '.items[].status.containerStatuses[] | select(.name == "ror-auth-v2") | .containerID')
[[ ${#blocked_pids[@]} == 2 ]]
sleep 20
before=$(control | jq '.counts | add')
configure 'revision=3'
sleep 65
after=$(control | jq '.counts | add')
[[ "$before" == "$after" ]] || { printf 'Upstream polling continued without Kubernetes API access\n' >&2; exit 1; }
all_revision 2
for name in $(pods | jq -r '.items[].metadata.name'); do
  if k logs "$name" | grep 'Lease leader work stopped' >/dev/null; then
    stopped=true
  fi
done
[[ "${stopped:-false}" == true ]]
report 'PASS: Kubernetes API loss drained leader work; both replicas stayed ready at revision 2 without upstream polling'
for pid in "${blocked_pids[@]}"; do
  docker exec "$node" nsenter -t "$pid" -n iptables -D OUTPUT -d "$api_ip" -p tcp --dport 443 -j REJECT
done
wait_until 40 'election recovery and revision 3 convergence' all_revision 3
report 'PASS: restored Kubernetes connectivity resumed election and refresh; both replicas reached revision 3 without rollback'
# Observe another full refresh window: no silent duplicate poller after recovery.
baseline=$(control)
sleep 65
latest=$(control)
leader_ip=$(pods | jq -er --arg uid "$(holder)" '.items[] | select(.metadata.uid == $uid) | .status.podIP')
jq -en --argjson before "$baseline" --argjson after "$latest" --arg ip "$leader_ip" \
  '[$after.counts | to_entries[] | select(.value > ($before.counts[.key] // 0)) | .key] == [$ip]' >/dev/null
all_revision 3
report 'PASS: only the recovered Lease holder polled upstream over a full refresh interval'
