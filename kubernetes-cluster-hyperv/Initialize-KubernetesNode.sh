#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

mode="${1:?Expected prepare, init, calico, join, or verify}"
shift
trap 'status=$?; echo "Guest operation $mode failed at line $LINENO (exit $status)." >&2; exit "$status"' ERR

case "$mode" in
    prepare)
        minor="${1:?Expected Kubernetes minor version}"
        package_version="${2:-}"
        test -f /var/lib/hyperv-k8s-installed
        cloud-init status --wait
        swapoff -a
        sed -i '/^[^#].*[[:space:]]swap[[:space:]]/s/^/#/' /etc/fstab
        cat > /etc/modules-load.d/kubernetes.conf <<'EOF'
overlay
br_netfilter
EOF
        modprobe overlay
        modprobe br_netfilter
        cat > /etc/sysctl.d/99-kubernetes.conf <<'EOF'
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
EOF
        sysctl --system
        apt-get -o DPkg::Lock::Timeout=300 update
        apt-get -o DPkg::Lock::Timeout=300 install -y \
            ca-certificates curl gpg containerd conntrack socat
        runtime_version="$(containerd --version | awk '{print $3}')"
        runtime_version="${runtime_version#v}"
        if [[ "${minor#v1.}" -ge 36 && "${runtime_version%%.*}" -lt 2 ]]; then
            echo "Kubernetes $minor requires containerd 2.x; Ubuntu supplied $runtime_version." >&2
            exit 1
        fi
        install -d -m 755 /etc/containerd /etc/apt/keyrings
        containerd config default > /etc/containerd/config.toml
        if ! grep -q 'SystemdCgroup = false' /etc/containerd/config.toml; then
            echo "Unrecognized containerd configuration; cannot enable systemd cgroups." >&2
            exit 1
        fi
        sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' /etc/containerd/config.toml
        systemctl enable containerd
        systemctl restart containerd
        curl --fail --silent --show-error --location --retry 5 \
            "https://pkgs.k8s.io/core:/stable:/$minor/deb/Release.key" \
            -o /tmp/kubernetes-release.key
        gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg \
            /tmp/kubernetes-release.key
        rm /tmp/kubernetes-release.key
        echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/$minor/deb/ /" \
            > /etc/apt/sources.list.d/kubernetes.list
        apt-get -o DPkg::Lock::Timeout=300 update
        if [[ -z "$package_version" ]]; then
            package_version="$(apt-cache madison kubeadm | awk 'NR == 1 {print $3}')"
        fi
        test -n "$package_version"
        apt-get -o DPkg::Lock::Timeout=300 install -y \
            "kubelet=$package_version" "kubeadm=$package_version" "kubectl=$package_version"
        apt-mark hold kubelet kubeadm kubectl
        systemctl enable kubelet
        ;;
    init|calico)
        address="${1:?Expected API address}"
        pod_cidr="${2:?Expected pod CIDR}"
        service_cidr="${3:?Expected service CIDR}"
        calico_version="${4:?Expected Calico version}"
        kubernetes_version="$(kubeadm version -o short)"
        if [[ ! "$kubernetes_version" =~ ^v1\.([0-9]+)\. ]]; then
            echo "Unexpected Kubernetes version: $kubernetes_version." >&2
            exit 1
        fi
        kubernetes_minor="${BASH_REMATCH[1]}"
        if [[ "$kubernetes_minor" -lt 34 ]]; then
            echo "This Calico installation requires Kubernetes v1.34 or later." >&2
            exit 1
        fi
        calico_crds=v3_projectcalico_org.yaml
        patch_args=()
        if [[ "$kubernetes_minor" -lt 36 ]]; then
            calico_crds=v3_projectcalico_org-v1beta1.yaml
            if [[ "$mode" == init ]]; then
                mkdir -p /etc/kubernetes/kubeadm-patches
                cat > /etc/kubernetes/kubeadm-patches/kube-apiserver+json.json <<'EOF'
[
  {"op":"add","path":"/spec/containers/0/command/-","value":"--feature-gates=MutatingAdmissionPolicy=true"},
  {"op":"add","path":"/spec/containers/0/command/-","value":"--runtime-config=admissionregistration.k8s.io/v1beta1=true"}
]
EOF
                patch_args=(--patches /etc/kubernetes/kubeadm-patches)
            fi
        fi
        if [[ "$mode" == init ]]; then
            test ! -f /etc/kubernetes/admin.conf
            kubeadm init \
                --apiserver-advertise-address="$address" \
                --control-plane-endpoint="$address:6443" \
                --pod-network-cidr="$pod_cidr" \
                --service-cidr="$service_cidr" \
                --kubernetes-version="$kubernetes_version" \
                --cri-socket=unix:///run/containerd/containerd.sock \
                "${patch_args[@]}"
        else
            test -f /etc/kubernetes/admin.conf
        fi
        export KUBECONFIG=/etc/kubernetes/admin.conf
        admission_resources="$(kubectl api-resources \
            --api-group=admissionregistration.k8s.io -o name)"
        if ! grep -qx 'mutatingadmissionpolicies.admissionregistration.k8s.io' <<< "$admission_resources"; then
            echo "MutatingAdmissionPolicy is unavailable. On Kubernetes 1.34/1.35, enable" >&2
            echo "--feature-gates=MutatingAdmissionPolicy=true and" >&2
            echo "--runtime-config=admissionregistration.k8s.io/v1beta1=true on kube-apiserver." >&2
            exit 1
        fi
        calico_url="https://raw.githubusercontent.com/projectcalico/calico/$calico_version/manifests"
        curl --fail --silent --show-error --location --retry 5 \
            "$calico_url/$calico_crds" -o /etc/kubernetes/calico-crds.yaml
        curl --fail --silent --show-error --location --retry 5 \
            "$calico_url/tigera-operator.yaml" -o /etc/kubernetes/tigera-operator.yaml
        kubectl apply --server-side -f /etc/kubernetes/calico-crds.yaml
        kubectl apply --server-side -f /etc/kubernetes/tigera-operator.yaml
        kubectl wait --for=condition=Established \
            crd/installations.operator.tigera.io --timeout=120s
        kubectl -n tigera-operator rollout status deployment/tigera-operator --timeout=300s
        cat > /etc/kubernetes/calico-installation.yaml <<EOF
apiVersion: operator.tigera.io/v1
kind: Installation
metadata:
  name: default
spec:
  calicoNetwork:
    bgp: Disabled
    ipPools:
      - name: default-ipv4-ippool
        blockSize: 26
        cidr: $pod_cidr
        encapsulation: VXLAN
        natOutgoing: Enabled
        nodeSelector: all()
EOF
        kubectl apply -f /etc/kubernetes/calico-installation.yaml
        ;;
    join)
        read -r endpoint token ca_hash <<< "${1:?Expected join settings}"
        test ! -f /etc/kubernetes/kubelet.conf
        kubeadm join "$endpoint" --token "$token" \
            --discovery-token-ca-cert-hash "$ca_hash" \
            --cri-socket=unix:///run/containerd/containerd.sock
        ;;
    verify)
        expected="${1:?Expected node count}"
        shift
        export KUBECONFIG=/etc/kubernetes/admin.conf
        actual="$(kubectl get nodes -o name | wc -l)"
        if [[ "$actual" -ne "$expected" ]]; then
            echo "Expected $expected Kubernetes nodes, found $actual." >&2
            exit 1
        fi
        kubectl label nodes "$@" node-role.kubernetes.io/worker=worker --overwrite
        kubectl wait --for=condition=Ready nodes --all --timeout=600s
        kubectl -n calico-system wait --for=create daemonset/calico-node --timeout=600s
        kubectl -n calico-system rollout status daemonset/calico-node --timeout=300s
        kubectl -n calico-system wait --for=create deployment/calico-kube-controllers --timeout=300s
        kubectl -n calico-system rollout status deployment/calico-kube-controllers --timeout=300s
        kubectl -n kube-system rollout status deployment/coredns --timeout=300s
        kubectl get nodes -o wide
        ;;
    *)
        echo "Unknown operation: $mode" >&2
        exit 1
        ;;
esac
