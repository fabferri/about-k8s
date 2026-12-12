#!/usr/bin/env bash
# Shared bootstrap helpers for Ubuntu 24.04 control-plane and worker nodes.
# Source this file from a node-role script, then call prepare_node as root with
# KUBERNETES_VERSION set to the required Kubernetes 1.36 patch version.
# Node preparation disables swap persistently, configures kernel networking,
# installs and holds matching Kubernetes packages, and configures containerd
# with systemd cgroups. It does not initialize or join the Kubernetes cluster.
# Sourcing this file also enables strict error handling and noninteractive apt.

set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export HOME="${HOME:-/root}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"
trap 'rc=$?; echo "Bootstrap failed at line $LINENO (exit $rc)" >&2; exit "$rc"' ERR

retry() {
    local attempt
    for attempt in 1 2 3 4 5; do
        if "$@"; then return 0; fi
        echo "Attempt $attempt failed: $1" >&2
        sleep "$((attempt * 10))"
    done
    return 1
}

prepare_node() {
    [[ $EUID -eq 0 ]] || { echo "Run as root" >&2; return 1; }
    : "${KUBERNETES_VERSION:?Kubernetes version is required}"
    [[ $KUBERNETES_VERSION =~ ^1\.36\.[0-9]+$ ]]
    . /etc/os-release
    [[ $ID == ubuntu && $VERSION_ID == 24.04 ]]
    cloud-init status --wait
    exec 9>/run/kube-iaas-bootstrap.lock
    flock -w 600 9

    swapoff -a
    sed -ri '/^[[:space:]]*#/! s/^([^#].*[[:space:]]swap[[:space:]].*)$/# kube-iaas: \1/' /etc/fstab
    mkdir -p /etc/waagent.conf.d
    if grep -q '^ResourceDisk.EnableSwap=' /etc/waagent.conf; then
        sed -i 's/^ResourceDisk.EnableSwap=.*/ResourceDisk.EnableSwap=n/' /etc/waagent.conf
    fi
    # Ubuntu cloud images may recreate a swapfile during later boots.
    mkdir -p /etc/cloud/cloud.cfg.d
    printf 'swap:\n  size: 0\n' >/etc/cloud/cloud.cfg.d/99-kube-no-swap.cfg
    while read -r unit _; do
        [[ -z $unit ]] || systemctl mask "$unit"
    done < <(systemctl list-units --type=swap --all --no-legend --plain)
    [[ $(wc -l </proc/swaps) -eq 1 ]]

    printf 'overlay\nbr_netfilter\n' >/etc/modules-load.d/kubernetes.conf
    modprobe overlay
    modprobe br_netfilter
    cat >/etc/sysctl.d/99-kubernetes.conf <<'EOF'
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
EOF
    sysctl --system
    # apt drops privileges to _apt when verifying repository signatures.
    for public_file in /etc/apt/keyrings/kubernetes-apt-keyring.gpg /etc/apt/sources.list.d/kubernetes.list; do
        if [[ -f $public_file ]]; then chmod 0644 "$public_file"; fi
    done
    retry apt-get -o DPkg::Lock::Timeout=120 update
    retry apt-get -o DPkg::Lock::Timeout=120 install -y ca-certificates curl gpg containerd conntrack socat iptables
    install -d -m 0755 /etc/apt/keyrings /etc/containerd
    curl --retry 5 -fsSL https://pkgs.k8s.io/core:/stable:/v1.36/deb/Release.key |
        gpg --batch --yes --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
    echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.36/deb/ /' \
        >/etc/apt/sources.list.d/kubernetes.list
    chmod 0644 /etc/apt/keyrings/kubernetes-apt-keyring.gpg /etc/apt/sources.list.d/kubernetes.list
    retry apt-get -o DPkg::Lock::Timeout=120 update
    local package_version installed package
    package_version=$(apt-cache madison kubeadm | awk -v v="$KUBERNETES_VERSION-" 'index($3,v)==1 && !found {print $3; found=1}')
    [[ -n $package_version ]] || { echo "Kubernetes package unavailable: $KUBERNETES_VERSION" >&2; return 1; }
    for package in kubelet kubeadm kubectl; do
        installed=$(dpkg-query -W -f='${Version}' "$package" 2>/dev/null || true)
        if [[ -n $installed && $installed != "$package_version" ]]; then
            echo "Refusing an implicit Kubernetes upgrade/downgrade: $package $installed" >&2
            return 1
        fi
    done
    retry apt-get -o DPkg::Lock::Timeout=120 install -y \
        "kubelet=$package_version" "kubeadm=$package_version" "kubectl=$package_version" cri-tools
    apt-mark hold kubelet kubeadm kubectl

    # Do not restart the container runtime on healthy reruns.
    if [[ ! -f /etc/containerd/kube-iaas-configured ]]; then
        containerd config default >/etc/containerd/config.toml
        sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' /etc/containerd/config.toml
        grep -q 'SystemdCgroup = true' /etc/containerd/config.toml
        systemctl restart containerd
        touch /etc/containerd/kube-iaas-configured
    fi
    cat >/etc/crictl.yaml <<'EOF'
runtime-endpoint: unix:///run/containerd/containerd.sock
image-endpoint: unix:///run/containerd/containerd.sock
timeout: 10
EOF
    systemctl enable --now containerd kubelet
    crictl info >/dev/null
}
