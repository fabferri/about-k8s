#!/usr/bin/env bash
# Bootstrap the Ubuntu 24.04 Kubernetes control-plane VM via Custom Script.
# Run as root with KUBERNETES_VERSION, CONTROL_PLANE_IP (private IP), and
# ADMIN_USER set; bootstrap-common.sh must be in the same directory.
# Shared preparation disables swap and configures Kubernetes and containerd.
# Initialize the cluster with kubeadm, configure the administrator's kubeconfig,
# and remove the control-plane NoSchedule taint so this node can run pods.
# Install the selected CNI (CNI_PLUGIN=cilium by default, or flannel) and Helm,
# then verify node readiness and CoreDNS rollout. Existing clusters are reused;
# partial initialization and in-place CNI changes are rejected.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/bootstrap-common.sh"
CNI_PLUGIN=${CNI_PLUGIN:-cilium}
case "$CNI_PLUGIN" in
    flannel|cilium) ;;
    *) echo "Unsupported CNI plugin: $CNI_PLUGIN" >&2; exit 1 ;;
esac
prepare_node
: "${CONTROL_PLANE_IP:?Private control-plane IP is required}"
: "${ADMIN_USER:?Administrator username is required}"
export KUBECONFIG=/etc/kubernetes/admin.conf

if [[ ! -f $KUBECONFIG ]]; then
    if [[ -f /etc/kubernetes/manifests/kube-apiserver.yaml ]]; then
        echo "Partial kubeadm init detected; inspect logs before a manual reset" >&2
        exit 1
    fi
    kubeadm init --kubernetes-version "v$KUBERNETES_VERSION" \
        --apiserver-advertise-address "$CONTROL_PLANE_IP" \
        --control-plane-endpoint "$CONTROL_PLANE_IP:6443" \
        --pod-network-cidr 10.244.0.0/16 \
        --service-cidr 10.96.0.0/12 \
        --cri-socket unix:///run/containerd/containerd.sock \
        > /var/log/kubeadm-init.log 2>&1
fi
retry kubectl get --raw=/readyz

# Detect legacy clusters too: the initial Flannel deployment has no selection file.
cni_file=/var/lib/kube-iaas/cni
if [[ -f $cni_file && $(cat "$cni_file") != "$CNI_PLUGIN" ]]; then
    echo "Refusing to change the existing CNI. Use a fresh cluster for $CNI_PLUGIN." >&2
    exit 1
fi
flannel=$(kubectl -n kube-flannel get daemonset kube-flannel-ds --ignore-not-found -o name)
cilium=$(kubectl -n kube-system get daemonset cilium --ignore-not-found -o name)
if [[ ( -n $flannel && $CNI_PLUGIN != flannel ) || ( -n $cilium && $CNI_PLUGIN != cilium ) ]]; then
    echo "A different CNI is already installed. In-place CNI migration is not supported." >&2
    exit 1
fi
mkdir -p /var/lib/kube-iaas
# Reserve the selection before installation so partial failures cannot mix CNIs.
printf '%s\n' "$CNI_PLUGIN" >"$cni_file"

admin_home=$(getent passwd "$ADMIN_USER" | cut -d: -f6)
[[ -n $admin_home ]]
install -d -m 0700 -o "$ADMIN_USER" -g "$ADMIN_USER" "$admin_home/.kube"
install -m 0600 -o "$ADMIN_USER" -g "$ADMIN_USER" "$KUBECONFIG" "$admin_home/.kube/config"

if kubectl get node "$(hostname)" -o jsonpath='{.spec.taints}' | grep -q 'node-role.kubernetes.io/control-plane'; then
    kubectl taint node "$(hostname)" node-role.kubernetes.io/control-plane:NoSchedule-
fi
case "$CNI_PLUGIN" in
    flannel)
        curl --retry 5 -fsSL \
            https://raw.githubusercontent.com/flannel-io/flannel/v0.27.4/Documentation/kube-flannel.yml \
            -o /var/lib/kube-flannel.yaml
        kubectl apply -f /var/lib/kube-flannel.yaml
        kubectl -n kube-flannel rollout status daemonset/kube-flannel-ds --timeout=600s
        ;;
    cilium)
        (
            cd /var/lib/kube-iaas
            cli_archive=cilium-linux-amd64.tar.gz
            cli_url=https://github.com/cilium/cilium-cli/releases/download/v0.20.1
            curl --retry 5 -fsSL "$cli_url/$cli_archive" -o "$cli_archive"
            curl --retry 5 -fsSL "$cli_url/$cli_archive.sha256sum" -o "$cli_archive.sha256sum"
            sha256sum --check "$cli_archive.sha256sum"
            tar -xzf "$cli_archive" -C /usr/local/bin cilium
            rm -f "$cli_archive" "$cli_archive.sha256sum"
        )
        release=$(kubectl -n kube-system get secrets -l owner=helm,name=cilium -o name)
        action=install
        if [[ -n $release ]]; then action=upgrade; fi
        cilium "$action" --version 1.20.3 --datapath-mode tunnel \
            --set ipam.mode=kubernetes \
            --set routingMode=tunnel --set tunnelProtocol=vxlan \
            --set kubeProxyReplacement=false --set operator.replicas=1 \
            --set "k8sServiceHost=$CONTROL_PLANE_IP" --set k8sServicePort=6443
        cilium status --wait --wait-duration 10m --interactive=false
        ;;
esac
(
    cd /var/lib/kube-iaas
    helm_archive=helm-v4.3.1-linux-amd64.tar.gz
    curl --retry 5 -fsSL "https://get.helm.sh/$helm_archive" -o "$helm_archive"
    curl --retry 5 -fsSL "https://get.helm.sh/$helm_archive.sha256sum" -o "$helm_archive.sha256sum"
    sha256sum --check "$helm_archive.sha256sum"
    tar -xzf "$helm_archive" linux-amd64/helm
    install -m 0755 linux-amd64/helm /usr/local/bin/helm
    rm -f "$helm_archive" "$helm_archive.sha256sum" linux-amd64/helm
)
helm version --short
helm list --all-namespaces --output json
kubectl wait --for=condition=Ready "node/$(hostname)" --timeout=600s
kubectl -n kube-system wait --for=condition=Available deployment/coredns --timeout=300s
kubectl -n kube-system rollout status deployment/coredns --timeout=300s
kubectl get nodes -o wide
