#!/usr/bin/env bash
# Bootstrap an Ubuntu 24.04 Kubernetes worker VM via Custom Script.
# Run as root with KUBERNETES_VERSION, CONTROL_PLANE_IP, JOIN_TOKEN, and CA_HASH
# set; bootstrap-common.sh must be in the same directory.
# Shared preparation disables swap and configures Kubernetes and containerd.
# Join the control plane on port 6443 using the supplied token and CA pin,
# keeping kubeadm join output in a root-only log, then check kubelet is active.
# Existing workers are reused only if their configured API endpoint matches;
# nodes with a control-plane administrator configuration are rejected.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/bootstrap-common.sh"
[[ ! -f /etc/kubernetes/admin.conf ]] || { echo "Refusing to join a control plane as a worker" >&2; exit 1; }
prepare_node
: "${CONTROL_PLANE_IP:?Control-plane IP is required}"
: "${JOIN_TOKEN:?Join token is required}"
: "${CA_HASH:?CA pin is required}"
if [[ ! -f /etc/kubernetes/kubelet.conf ]]; then
    # kubeadm can print the bootstrap token; retain its log with root-only access.
    umask 077
    kubeadm join "$CONTROL_PLANE_IP:6443" --token "$JOIN_TOKEN" \
        --discovery-token-ca-cert-hash "$CA_HASH" \
        --cri-socket unix:///run/containerd/containerd.sock >/var/log/kubeadm-join.log 2>&1
else
    grep -Fq "server: https://$CONTROL_PLANE_IP:6443" /etc/kubernetes/kubelet.conf ||
        { echo "Worker belongs to a different API endpoint" >&2; exit 1; }
fi
systemctl is-active --quiet kubelet
echo "Worker bootstrap completed: $(hostname)"
