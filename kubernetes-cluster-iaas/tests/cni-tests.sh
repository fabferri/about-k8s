#!/usr/bin/env bash
set -euo pipefail
project=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
workspace=$(mktemp -d)
trap 'rm -rf -- "$workspace"' EXIT

env -u HOME -u XDG_CACHE_HOME bash -c '
    source "$1/bootstrap-common.sh"
    [[ $HOME == /root && $XDG_CACHE_HOME == /root/.cache ]]
' _ "$project"

kubectl() {
    printf 'kubectl %s\n' "$*" >>"$MOCK_LOG"
    case "$*" in
        '-n kube-flannel get daemonset kube-flannel-ds --ignore-not-found -o name')
            if [[ $MOCK_EXISTING == flannel || $MOCK_EXISTING == both ]]; then echo daemonset.apps/kube-flannel-ds; fi
            ;;
        '-n kube-system get daemonset cilium --ignore-not-found -o name')
            if [[ $MOCK_EXISTING == cilium || $MOCK_EXISTING == both ]]; then echo daemonset.apps/cilium; fi
            ;;
        '-n kube-system get secrets -l owner=helm,name=cilium -o name')
            if [[ $MOCK_RELEASE == yes ]]; then echo secret/sh.helm.release.v1.cilium.v1; fi
            ;;
        *'get pods -l app=network-check -o jsonpath='*)
            if [[ $* == *metadata.name* ]]; then echo 'check-1 check-2'; else echo '10.244.0.2 10.244.1.2'; fi
            ;;
    esac
}
curl() { printf 'curl %s\n' "$*" >>"$MOCK_LOG"; }
tar() { printf 'tar %s\n' "$*" >>"$MOCK_LOG"; }
sha256sum() {
    printf 'sha256sum %s\n' "$*" >>"$MOCK_LOG"
    [[ $MOCK_BAD_CHECKSUM == no ]]
}
cilium() { printf 'cilium %s\n' "$*" >>"$MOCK_LOG"; }
helm() { printf 'helm %s\n' "$*" >>"$MOCK_LOG"; }
install() { :; }
getent() { printf 'edge:x:1000:1000::%s/home:/bin/bash\n' "$MOCK_ROOT"; }
python3() { :; }
export -f kubectl curl tar sha256sum cilium helm install getent python3

number=0
run_control() {
    local selection=$1 expected=$2 existing=${3:-none} marker=${4:-} release=${5:-no} bad_checksum=${6:-no}
    number=$((number + 1))
    export MOCK_ROOT="$workspace/$number" MOCK_EXISTING="$existing" MOCK_RELEASE="$release"
    export MOCK_LOG="$MOCK_ROOT/commands" MOCK_BAD_CHECKSUM="$bad_checksum"
    mkdir -p "$MOCK_ROOT/state"
    touch "$MOCK_ROOT/admin.conf" "$MOCK_LOG"
    if [[ -n $marker ]]; then printf '%s\n' "$marker" >"$MOCK_ROOT/state/cni"; fi
    cat >"$MOCK_ROOT/bootstrap-common.sh" <<'EOF'
prepare_node() { echo prepare_node >>"$MOCK_LOG"; }
retry() { "$@"; }
EOF
    sed -e "s|/etc/kubernetes/admin.conf|$MOCK_ROOT/admin.conf|g" \
        -e "s|/var/lib/kube-iaas|$MOCK_ROOT/state|g" \
        -e "s|/var/lib/kube-flannel.yaml|$MOCK_ROOT/flannel.yaml|g" \
        -e "s|/usr/local/bin|$MOCK_ROOT/bin|g" \
        "$project/control-plane.sh" >"$MOCK_ROOT/control-plane.sh"
    unset CNI_PLUGIN
    if [[ $selection != default ]]; then export CNI_PLUGIN="$selection"; fi
    export CONTROL_PLANE_IP=10.20.0.10 ADMIN_USER=edge
    local actual=success
    if bash "$MOCK_ROOT/control-plane.sh" >"$MOCK_ROOT/output" 2>&1; then :; else actual=failure; fi
    if [[ $actual != "$expected" ]]; then cat "$MOCK_ROOT/output"; echo "Unexpected result: $selection/$existing/$marker" >&2; exit 1; fi
}

run_control default success
grep -q '^cilium install --version 1.20.3 ' "$MOCK_LOG"
grep -q '^helm version --short' "$MOCK_LOG"
grep -q '^helm list --all-namespaces --output json' "$MOCK_LOG"
grep -q 'wait --for=condition=Available deployment/coredns' "$MOCK_LOG"
[[ $(cat "$MOCK_ROOT/state/cni") == cilium ]]

run_control flannel success
grep -q 'apply -f .*flannel.yaml' "$MOCK_LOG"
! grep -q '^cilium ' "$MOCK_LOG"
[[ $(cat "$MOCK_ROOT/state/cni") == flannel ]]

run_control cilium success
grep -q '^sha256sum --check ' "$MOCK_LOG"
grep -q '^cilium install --version 1.20.3 ' "$MOCK_LOG"
grep -q -- '--set ipam.mode=kubernetes' "$MOCK_LOG"
grep -q -- '--set kubeProxyReplacement=false --set operator.replicas=1' "$MOCK_LOG"
grep -q -- '--set routingMode=tunnel --set tunnelProtocol=vxlan' "$MOCK_LOG"
grep -q '^cilium status --wait ' "$MOCK_LOG"
! grep -q 'apply -f .*flannel.yaml' "$MOCK_LOG"
[[ $(cat "$MOCK_ROOT/state/cni") == cilium ]]

run_control cilium success cilium cilium yes
grep -q '^cilium upgrade --version 1.20.3 ' "$MOCK_LOG"

run_control cilium failure flannel
! grep -Eq '^(curl|cilium) ' "$MOCK_LOG"
[[ ! -f $MOCK_ROOT/state/cni ]]

run_control flannel failure cilium
! grep -Eq '^(curl|cilium) ' "$MOCK_LOG"

run_control cilium failure none flannel
[[ $(cat "$MOCK_ROOT/state/cni") == flannel ]]
! grep -Eq '^(curl|cilium) ' "$MOCK_LOG"

run_control cilium failure both
! grep -Eq '^(curl|cilium) ' "$MOCK_LOG"

run_control cilium failure none '' no yes
! grep -Eq '^(tar|cilium) ' "$MOCK_LOG"
[[ $(cat "$MOCK_ROOT/state/cni") == cilium ]]

run_control flannel failure none '' no yes
! grep -Eq '^(tar|helm) ' "$MOCK_LOG"
[[ $(cat "$MOCK_ROOT/state/cni") == flannel ]]

run_control invalid failure
[[ ! -s $MOCK_LOG ]]

for plugin in flannel cilium; do
    export CNI_PLUGIN="$plugin" EXPECTED_NODES=2
    : >"$MOCK_LOG"
    bash "$project/verify-cluster.sh" >"$MOCK_ROOT/output" 2>&1
    grep -q 'KUBE_COMMAND_OK' "$MOCK_ROOT/output"
    grep -q '^helm list --all-namespaces --output json' "$MOCK_LOG"
    if [[ $plugin == cilium ]]; then
        grep -q 'rollout status daemonset/cilium ' "$MOCK_LOG"
        grep -q 'rollout status deployment/cilium-operator ' "$MOCK_LOG"
        grep -q '^cilium status --wait ' "$MOCK_LOG"
        ! grep -q 'rollout status daemonset/kube-flannel-ds ' "$MOCK_LOG"
    else
        grep -q 'rollout status daemonset/kube-flannel-ds ' "$MOCK_LOG"
        ! grep -q '^cilium ' "$MOCK_LOG"
    fi
done
echo "Passed: CNI install/upgrade, migration guards, checksum failure, invalid input and both verification paths."
