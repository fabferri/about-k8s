# Local Hyper-V Kubernetes cluster specification

## 1. Objective and scope

Provision a fully automated Ubuntu Server Kubernetes **lab** on the local Windows
computer, using the existing ISO:

```text
C:\ISO\ubuntu-24.04.2-live-server-amd64.iso
```

The topology is **one control-plane node** and **one or more worker nodes**.
The requested "compute node" is interpreted as the control plane; Kubernetes
workloads run on the workers. The control-plane scheduling taint remains in place.
`WorkerCount` controls how many workers are created in a **new** cluster.

**No WSL is installed, invoked, or required.** Hyper-V orchestration is
PowerShell. A small native Windows Python helper prepares installation media with
`pycdlib`, preserving Ubuntu's Rock Ridge/Joliet filenames and UEFI boot catalog.
Linux Bash commands execute only inside the Ubuntu VMs, over SSH.
Neither `oscdimg`, a Linux management VM, nor a custom Ubuntu cloud image is required.

Not included: high availability, production hardening, additional control planes,
in-place scaling/resume, upgrades, ingress, LoadBalancer integration, persistent
storage provisioning, or offline installation.

## 2. Deliverables

| File | Responsibility |
| --- | --- |
| [New-HyperVKubernetesCluster.ps1](./New-HyperVKubernetesCluster.ps1) | Validate prerequisites; prepare media; create and boot VMs; discover IPs; bootstrap and validate Kubernetes |
| [New-AutoinstallIso.py](./New-AutoinstallIso.py) | Create a node-specific ISO from the original without modifying the source |
| [Initialize-KubernetesNode.sh](./Initialize-KubernetesNode.sh) | Configure containerd and kubeadm inside each guest; initialize/join/verify |
| [requirements.txt](./requirements.txt) | Pin the native Python ISO library |
| [tests](./tests) | Focused PowerShell and ISO-builder tests; no VM creation |

## 3. Host prerequisites

- An x64 Windows edition that supports Hyper-V: Windows 11 Pro/Enterprise/Education
  or Windows Server with Hyper-V enabled, its PowerShell module installed, and
  the required reboot already completed. Windows Home is not supported.
- Hardware virtualization and SLAT enabled in firmware.
- Run Windows PowerShell 5.1 or PowerShell 7 **as Administrator**.
- Native Windows **Python 3.10+**, `pip`, and the dependency in `requirements.txt`.
- Windows OpenSSH Client (`ssh.exe`) with `StrictHostKeyChecking=accept-new`
  support, plus an existing OpenSSH private/public key pair. `ssh-keygen.exe` is
  needed only to create a pair.
- An existing External switch, or an Internal switch already configured with
  routing/NAT **and a DHCP server**. An Internal switch alone supplies neither
  DHCP nor Internet access. The script does not create switches or change host
  network settings. Private switches are rejected.
- Enough currently free memory for every VM plus a 2 GiB host reserve.
  Defaults with one worker need **10 GiB currently free** (8 GiB guests + 2 GiB).
  This reserve is a minimum check, not a host capacity recommendation.
- Free disk capacity for a full ISO copy per VM, growing VHDX disks, Hyper-V
  configuration, Ubuntu updates, and container images. Budget at least the sum of
  the configured virtual disk maxima plus `(WorkerCount + 1) * source ISO size`.
  The script does not reserve this disk space.

Python dependency setup from this directory, without changing global packages:

```powershell
python.exe -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r .\requirements.txt
Get-VMSwitch | Format-Table Name, SwitchType
```

If needed, create a dedicated key. Use a passphrase plus an already configured
Windows `ssh-agent`, or explicitly accept the risks of an unencrypted lab key.
SSH runs in batch mode and never prompts for a passphrase. Both the private key
and its adjacent `.pub` file must exist, and must match.

```powershell
ssh-keygen.exe -t ed25519 -f "$env:USERPROFILE\.ssh\hyperv-k8s"
```

## 4. Network requirements

The host and all VMs must communicate on the selected switch. DHCP supplies
IPv4 addressing, gateway, and working DNS. Ubuntu's Hyper-V integration daemon
reports guest IPs to the host; the script polls those addresses and verifies SSH
against an installation-complete marker before continuing.

Each VM receives a unique **static MAC address** recorded in `nodes.json`.
**Create DHCP reservations for those MAC addresses.** In particular, changing the
control-plane IP after bootstrap breaks the API endpoint and certificates.
The script does not administer DHCP. Hyper-V's Default Switch is suitable only
for disposable experiments: its network and leases can change.

Guest outbound Internet access is required for Ubuntu APT repositories,
`pkgs.k8s.io`, `registry.k8s.io`, GitHub, and the container registries referenced
by the pinned Calico manifests. No HTTP proxy configuration is supplied.

Required connectivity:

| Source -> destination | Protocol/port | Purpose |
| --- | --- | --- |
| Host -> every VM | TCP 22 | SSH automation |
| Host and nodes -> control plane | TCP 6443 | Kubernetes API |
| Control plane -> every node | TCP 10250 | Kubelet API |
| All nodes -> all nodes | UDP 4789 | Calico VXLAN; BGP is disabled |
| Nodes -> DNS/DHCP/upstream services | Standard DNS, DHCP, HTTP/HTTPS | Installation, addressing, downloads |
| Lab clients -> worker nodes, if used | TCP/UDP 30000-32767 | Optional NodePort services |

Single-node etcd uses TCP 2379-2380 locally on the control plane; scheduler and
controller-manager secure ports are not exposed as lab client endpoints.
Do not expose etcd, kubelet, or VXLAN to untrusted networks.
The script does not modify Windows, upstream, or guest firewall rules.

Default pod network: `10.244.0.0/16`; service network: `10.96.0.0/12`.
Neither may overlap the VM LAN, host networks, VPNs, or each other.
The script checks pod/service overlap and discovered node addresses; it cannot
prove that every route or remote network in the environment is non-overlapping.
Pod CIDRs must be aligned IPv4 networks of /24 or larger, and service CIDRs /28
or larger. Each node receives a /24 pod subnet with kubeadm's default allocation.
The pod CIDR must contain at least `1 + WorkerCount` such subnets.
Calico IPAM uses /26 blocks within an IP pool matching the pod CIDR, independently
of kubeadm's node CIDR allocation. VXLAN is enabled for all inter-node pod traffic.

## 5. Parameters and default topology

| Parameter | Default | Description |
| --- | --- | --- |
| `SwitchName` | Required | Existing Hyper-V switch name |
| `WorkerCount` | `1` | Number of new workers, 1-32 |
| `ClusterName` | `k8s` | Lowercase naming prefix |
| `IsoPath` | `C:\ISO\ubuntu-24.04.2-live-server-amd64.iso` | Ubuntu Server 24.04.2 AMD64 source ISO |
| `StorageRoot` | `$env:ProgramData\HyperV\Kubernetes` | Parent of the cluster-specific output directory |
| `PythonPath` | `python.exe` | Native Windows interpreter with `pycdlib` installed |
| `SshPrivateKeyPath` | `$env:USERPROFILE\.ssh\id_ed25519` | Existing private key; public key is this path plus `.pub` |
| `AdminUsername` | `kubeadmin` | Non-root Ubuntu administrator |
| `ControlPlaneCpuCount` / `WorkerCpuCount` | `2` / `2` | vCPUs per VM |
| `ControlPlaneMemoryGB` / `WorkerMemoryGB` | `4` / `4` | Fixed RAM in GiB |
| `ControlPlaneDiskGB` / `WorkerDiskGB` | `60` / `40` | Maximum dynamic VHDX size in GiB |
| `KubernetesMinor` | `v1.35` | Kubernetes APT repository minor |
| `CalicoVersion` | `v3.33.1` | Version-tagged Calico CRDs and Tigera Operator manifests |
| `PodCidr` / `ServiceCidr` | See section 4 | IPv4 cluster networks |
| `InstallTimeoutMinutes` | `45` | Shared deadline for unattended installations |
| `SshTimeoutMinutes` | `10` | Per-node SSH discovery timeout |
| `ExpectedIsoSha256` | Unset | Recommended SHA256 from verified Ubuntu release checksums |
| `WhatIf` / `Confirm` | PowerShell common switches | Preview creation or control confirmation |

VM names: `k8s-cp01`, `k8s-worker01`, `k8s-worker02`, and so on.
All VMs use generation 2, UEFI, Ubuntu-compatible Secure Boot
(`MicrosoftUEFICertificateAuthority`), one NIC, one OS disk, fixed RAM, and
disabled automatic checkpoints. Automatic VM start is disabled; host shutdown
requests a graceful guest shutdown.

Kubernetes v1.35 is intentional: it supports Ubuntu 24.04's containerd 1.x.
The script rejects Kubernetes v1.36+ if the installed runtime is still 1.x.
It does not upgrade containerd from third-party repositories. Verify lifecycle
and compatibility before changing versions or using this lab after v1.35 support
ends. The control plane selects the newest patch package in the chosen minor at
execution time; workers install **that exact same package version**.
Packages are held against unintended APT upgrades.

## 6. Example execution

Use the real switch name returned by `Get-VMSwitch`. Review the confirmation
prompt: this creates real VMs and writes to local storage.

```powershell
# Preview: performs read-only prerequisite checks, creates no VMs or output.
.\New-HyperVKubernetesCluster.ps1 `
    -SwitchName 'External-LAN' `
    -WorkerCount 3 `
    -PythonPath '.\.venv\Scripts\python.exe' `
    -SshPrivateKeyPath "$env:USERPROFILE\.ssh\hyperv-k8s" `
    -WhatIf

# Provision one control-plane VM and three worker VMs.
.\New-HyperVKubernetesCluster.ps1 `
    -SwitchName 'External-LAN' `
    -WorkerCount 3 `
    -StorageRoot 'D:\HyperV\Kubernetes' `
    -PythonPath '.\.venv\Scripts\python.exe' `
    -SshPrivateKeyPath "$env:USERPROFILE\.ssh\hyperv-k8s"
```

Optionally add `-ExpectedIsoSha256 '<verified 64-character hash>'`.
Obtain the checksum from authenticated Ubuntu release metadata; merely hashing
the local file does not establish its authenticity.
Use `-Confirm:$false` only after reviewing parameters for unattended execution.

## 7. Automated lifecycle and persistent results

1. Validate source/key/helper files, Python dependency, switch, resource
   availability, CIDRs, and naming collisions before creating VMs.
2. Create a cluster output directory restricted to the invoking Windows user,
   local Administrators, and SYSTEM.
3. Generate one autoinstall configuration and full ISO per VM. Enable the
   `autoinstall` kernel argument and short GRUB timeout. Update changed media
   checksums. The source ISO remains unchanged. Media are for optical UEFI boot,
   not writing to a USB stick.
4. Create empty dynamic disks and VMs, attach the prepared ISOs, and start all
   unattended installs. The installer uses only the newly created guest OS disk;
   no host disks are attached.
5. Install Ubuntu with DHCP, a locked local password, SSH public-key access,
   passwordless sudo for the chosen administrator, and Hyper-V integration
   (`linux-virtual`, `linux-cloud-tools-virtual`, and `linux-tools-virtual`,
   including the matching kernel-specific `hv-kvp-daemon`).
   Power off after successful installation.
6. Detach DVDs, boot installed disks, discover IPv4 addresses, and verify SSH.
7. Disable swap; enable forwarding, bridge filtering, and kernel modules.
   Install containerd with systemd cgroups and matching Kubernetes packages.
8. Run `kubeadm init`; install version-tagged Calico CRDs and the Tigera Operator.
   Use the v1beta1 Calico CRDs for Kubernetes below v1.36, and the standard CRDs
   for v1.36+. Kubernetes v1.34/1.35 require kube-apiserver patches enabling
   `MutatingAdmissionPolicy` and the `admissionregistration.k8s.io/v1beta1` API.
   Verify the admission API is discoverable before applying Calico resources;
   Kubernetes below v1.34 is rejected by this installation path.
   Create an Installation with the requested pod CIDR, VXLAN, outgoing
   NAT, and BGP disabled. No optional observability components are installed.
9. Create a 30-minute bootstrap token, join workers, then delete the token.
   It is not stored in inventory or configuration files.
10. Require exactly `1 + WorkerCount` nodes, all `Ready`; require successful
    Calico node/controller and CoreDNS rollouts. Only then save the cluster-admin kubeconfig.

This workflow installs Calico only on new clusters; it does not migrate or
replace the CNI in existing Flannel clusters. Do not install two CNIs together.
The guest helper's `calico` mode installs only Calico on an already initialized
control plane, using the same four arguments as `init`; it does not run kubeadm
init or modify an existing API-server manifest. This permits targeted recovery
after enabling a missing admission API, not general provisioning resume.

The cluster directory contains VHDX/configuration files, prepared ISOs,
per-node autoinstall JSON, `nodes.json`, a dedicated SSH `known_hosts`, and
`admin.conf` after successful verification. All remain after the script exits.
Prepared media contain public keys, not private keys or login passwords.
They still grant passwordless administrative access to whoever owns that key.

The first SSH connection uses trust-on-first-use, scoped to this cluster's
`known_hosts` file and VM names. Use only a trusted lab network.
`admin.conf` is a **cluster-admin credential**; do not commit, email, or expose it.
No Windows `kubectl` installation or default kubeconfig overwrite is performed.

## 8. Acceptance and usage

Provisioning succeeds only after the automated checks in step 10. For three
workers, expect four Ready nodes: one control-plane node and three workers.

With an independently installed Windows `kubectl`:

```powershell
$env:KUBECONFIG = 'D:\HyperV\Kubernetes\k8s\admin.conf'
kubectl get nodes -o wide
kubectl get pods --all-namespaces
```

Workers are schedulable and receive the `node-role.kubernetes.io/worker=worker`
label, so `kubectl get nodes` displays their `worker` role.

Without Windows `kubectl`, SSH using an IP from `nodes.json`:

```powershell
ssh.exe -i "$env:USERPROFILE\.ssh\hyperv-k8s" kubeadmin@192.168.1.100
# Inside the control-plane VM:
sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get nodes -o wide
```

## 9. Failure handling and operations

Errors terminate provisioning with diagnostics. Created resources are retained,
not silently deleted, so the operator can investigate. This is intentionally a
fresh-create workflow: existing VM names or an existing cluster directory cause
an error. Changing `WorkerCount` and rerunning does **not** scale an existing
cluster. For a separate cluster, choose another `ClusterName`.

- **Boot/installation timeout:** open `vmconnect.exe localhost <VM-name>`.
  Inspect `/var/log/installer` and `/var/log/cloud-init.log`; check Internet, RAM,
  DHCP, Secure Boot template, and source ISO integrity.
- **SSH discovery timeout:** ensure `hv-kvp-daemon` is running in the installed
  guest, the switch has DHCP, TCP 22 is reachable, the key pair matches, and the
  private key is usable non-interactively.
- **Package/bootstrap failure:** inspect the reported SSH output and the VM's
  `journalctl -u containerd -u kubelet`, networking, DNS, registry access, and
  version compatibility. Errors do not trigger `kubeadm reset`.
- **NotReady nodes:** inspect Calico pods in `calico-system`, the Tigera Operator
  in `tigera-operator`, UDP 4789 connectivity, pod CIDR
  overlap, containerd cgroups, and `sudo swapon --show`.
- **Restarting the lab:** start the control plane, then the workers. Confirm
  DHCP reservations and readiness. No start-on-host-boot policy is installed.
- **Removal:** identify and shut down only this cluster's named VMs, remove
  their Hyper-V registrations, and separately remove their known disks/media
  if desired. There is deliberately no wildcard or automatic destructive cleanup.

## 10. Development validation

No Hyper-V changes are needed for these checks:

```powershell
Invoke-Pester .\tests\Provisioning.Tests.ps1
.\.venv\Scripts\python.exe -m unittest discover -s .\tests -p 'test_*.py'
```

Run the PowerShell tests in Windows PowerShell 5.1 with Pester 3/4; they test
extracted helper functions, not the privileged provisioning entry point.
If local script execution is disabled, an organization-permitted process-only
policy can be used, for example
`powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\New-HyperVKubernetesCluster.ps1 ...`.
Do not change machine-wide policy or bypass organization policy.
ISO tests verify both filename namespaces, changed checksums, preserved payloads,
UEFI catalog entries, and refusal to overwrite files.
Actual VM boot, APT access, DHCP discovery, and Kubernetes networking still require
an end-to-end run on the target Hyper-V network; parser/unit tests do not prove
those environment-dependent outcomes.

With Bash available, run `bash tests/Calico.Tests.sh` from the project directory.
These tests mock kubeadm, kubectl, and downloads, and redirect guest configuration
to temporary files; they do not initialize or modify a cluster.

## 11. References

- [Ubuntu: providing autoinstall configuration](https://canonical-subiquity.readthedocs-hosted.com/en/latest/tutorial/providing-autoinstall.html)
- [Ubuntu: autoinstall reference](https://canonical-subiquity.readthedocs-hosted.com/en/latest/reference/autoinstall-reference.html)
- [Kubernetes: installing kubeadm](https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/install-kubeadm/)
- [Kubernetes: creating a cluster with kubeadm](https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/create-cluster-kubeadm/)
- [Calico quickstart](https://docs.tigera.io/calico/latest/getting-started/kubernetes/quickstart)
- [Calico installation options](https://docs.tigera.io/calico/latest/getting-started/kubernetes/self-managed-onprem/config-options)
- [pycdlib documentation](https://clalancette.github.io/pycdlib/)
