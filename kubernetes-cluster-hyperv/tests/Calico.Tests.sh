#!/usr/bin/env bash
set -euo pipefail

project="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT
export fixture
sed "s|/etc/kubernetes|$fixture|g" "$project/Initialize-KubernetesNode.sh" > "$fixture/initialize.sh"

kubeadm() {
    printf 'kubeadm %s\n' "$*" >> "$fixture/commands"
    if [[ "$1" == version ]]; then echo "$test_version"; fi
}
curl() {
    printf 'curl %s\n' "$*" >> "$fixture/commands"
    if [[ "${fail_download:-0}" == 1 ]]; then
        echo 'Simulated download failure.' >&2
        return 22
    fi
    while [[ $# -gt 0 ]]; do
        if [[ "$1" == -o ]]; then : > "$2"; return; fi
        shift
    done
    echo 'Download destination missing.' >&2
    return 1
}
kubectl() {
    printf 'kubectl %s\n' "$*" >> "$fixture/commands"
    if [[ "$*" == 'get nodes -o name' ]]; then
        printf 'node/lab-cp01\nnode/lab-worker01\n'
    elif [[ "$1" == api-resources && "${missing_admission_api:-0}" != 1 ]]; then
        echo 'mutatingadmissionpolicies.admissionregistration.k8s.io'
    fi
}
export -f kubeadm curl kubectl

for test_version in v1.35.0 v1.36.0; do
    export test_version
    : > "$fixture/commands"
    bash "$fixture/initialize.sh" init 192.168.1.213 10.200.0.0/16 10.96.0.0/12 v3.33.1
    grep -q -- '--pod-network-cidr=10.200.0.0/16' "$fixture/commands"
    grep -q 'cidr: 10.200.0.0/16' "$fixture/calico-installation.yaml"
    grep -q 'bgp: Disabled' "$fixture/calico-installation.yaml"
    grep -q 'encapsulation: VXLAN' "$fixture/calico-installation.yaml"
    if [[ "$test_version" == v1.35.0 ]]; then
        grep -q '/v3.33.1/manifests/v3_projectcalico_org-v1beta1.yaml' "$fixture/commands"
        grep -q -- "--patches $fixture/kubeadm-patches" "$fixture/commands"
        grep -q -- '--feature-gates=MutatingAdmissionPolicy=true' \
            "$fixture/kubeadm-patches/kube-apiserver+json.json"
        grep -q -- '--runtime-config=admissionregistration.k8s.io/v1beta1=true' \
            "$fixture/kubeadm-patches/kube-apiserver+json.json"
    else
        grep -q '/v3.33.1/manifests/v3_projectcalico_org.yaml' "$fixture/commands"
        if grep -q -- '--patches' "$fixture/commands"; then
            echo 'Kubernetes 1.36 received beta API patches.' >&2; exit 1
        fi
    fi
done

: > "$fixture/admin.conf"
: > "$fixture/commands"
bash "$fixture/initialize.sh" calico 192.168.1.213 10.200.0.0/16 10.96.0.0/12 v3.33.1
if grep -q 'kubeadm init' "$fixture/commands"; then
    echo 'Calico recovery reinitialized the control plane.' >&2; exit 1
fi
rm -- "$fixture/admin.conf"

: > "$fixture/commands"
if missing_admission_api=1 bash "$fixture/initialize.sh" init \
    192.168.1.213 10.200.0.0/16 10.96.0.0/12 v3.33.1; then
    echo 'Missing admission API was accepted.' >&2; exit 1
fi
if grep -q 'kubectl apply' "$fixture/commands"; then
    echo 'Resources were applied without the admission API.' >&2; exit 1
fi

: > "$fixture/commands"
bash "$fixture/initialize.sh" verify 2 lab-worker01
grep -q 'calico-system wait --for=create daemonset/calico-node' "$fixture/commands"
grep -q 'calico-system rollout status daemonset/calico-node' "$fixture/commands"
grep -q 'calico-system rollout status deployment/calico-kube-controllers' "$fixture/commands"
grep -q 'kube-system rollout status deployment/coredns' "$fixture/commands"

: > "$fixture/commands"
if fail_download=1 bash "$fixture/initialize.sh" init \
    192.168.1.213 10.200.0.0/16 10.96.0.0/12 v3.33.1; then
    echo 'A failed manifest download was accepted.' >&2
    exit 1
fi
if grep -q 'kubectl apply' "$fixture/commands"; then
    echo 'Resources were applied after a failed download.' >&2
    exit 1
fi
echo 'PASS: Calico configuration, API patches/discovery, recovery, rollouts, download failure.'
