#!/usr/bin/env bash
# Installs the Helm CLI in /usr/local/bin on Linux amd64 or arm64.
# Downloads an official release and verifies its SHA256 checksum.
# Usage: bash Install-Helm.sh [v3.x.y|v4.x.y]; defaults to latest stable Helm 4.
# Run on the control-plane VM or any Linux machine used to manage releases.
# Worker nodes do not need Helm, but may run this installer if used as clients.
# Helm commands require a kubeconfig with access to the target cluster.
# This script does not initialize Kubernetes or install charts or a server.
set -euo pipefail
trap 'status=$?; echo "Helm installation failed at line $LINENO (exit $status)." >&2; exit "$status"' ERR

if [[ $# -gt 1 || ( $# -eq 1 && ! "$1" =~ ^v[34]\.[0-9]+\.[0-9]+$ ) ]]; then
    echo "Usage: bash Install-Helm.sh [v3.x.y|v4.x.y]; defaults to the latest stable Helm 4." >&2
    exit 1
fi
if [[ "$(uname -s)" != Linux ]]; then
    echo "Run this script inside an Ubuntu VM, not on the Windows host." >&2
    exit 1
fi
case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64) arch=arm64 ;;
    *) echo "Unsupported CPU architecture: $(uname -m)." >&2; exit 1 ;;
esac
for tool in curl tar sha256sum install mktemp; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Required command is missing: $tool." >&2
        exit 1
    fi
done

privilege=()
if [[ $EUID -ne 0 ]]; then
    if ! command -v sudo >/dev/null 2>&1; then
        echo "Run as root or install sudo to write /usr/local/bin/helm." >&2
        exit 1
    fi
    sudo -v
    privilege=(sudo)
fi

version="${1:-}"
if [[ -z "$version" ]]; then
    version="$(curl --fail --silent --show-error --location --retry 5 \
        "https://get.helm.sh/helm4-latest-version?ts=$(date +%s)")"
fi
if [[ ! "$version" =~ ^v[34]\.[0-9]+\.[0-9]+$ ]]; then
    echo "Invalid Helm release version: $version." >&2
    exit 1
fi

workdir="$(mktemp -d)"
trap 'rm -rf -- "$workdir"' EXIT
archive="helm-${version}-linux-${arch}.tar.gz"
url="https://get.helm.sh/$archive"
echo "Downloading Helm $version for linux-$arch..."
curl --fail --silent --show-error --location --retry 5 "$url" -o "$workdir/$archive"
curl --fail --silent --show-error --location --retry 5 "$url.sha256" -o "$workdir/checksum"
checksum="$(cat "$workdir/checksum")"
if [[ ! "$checksum" =~ ^[a-fA-F0-9]{64}$ ]]; then
    echo "Invalid SHA256 checksum received for $archive." >&2
    exit 1
fi
printf '%s  %s\n' "$checksum" "$workdir/$archive" | sha256sum --check -
tar -xzf "$workdir/$archive" -C "$workdir" "linux-$arch/helm"
"${privilege[@]}" install -m 0755 "$workdir/linux-$arch/helm" /usr/local/bin/helm
/usr/local/bin/helm version --short
echo "Helm CLI installed. Use your Kubernetes kubeconfig to manage releases."
