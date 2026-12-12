# Deploy a local Kubernetes cluster on Hyper-V

Follow these steps to create **one Ubuntu control-plane VM and a configurable
number of Ubuntu worker VMs** on your local Windows computer.

The deployment uses `C:\ISO\ubuntu-24.04.2-live-server-amd64.iso`, installs Ubuntu
automatically, and bootstraps Kubernetes with kubeadm, containerd, and Calico.
**No WSL is used.** PowerShell runs on Windows; a native Windows Python helper
builds the unattended ISOs. Bash runs only inside the Ubuntu VMs.

This is a lab deployment, not a production or highly available cluster. For the
complete design and parameter reference, see [SPECIFICATION.md](./SPECIFICATION.md).

## 1. Prepare the Windows host

Before starting, ensure you have:

- Windows 11 Pro/Enterprise/Education or Windows Server with Hyper-V and its
  PowerShell module installed. Windows Home is not supported.
- Hardware virtualization enabled in firmware, and any Hyper-V installation
  reboot completed.
- Windows PowerShell 5.1 or PowerShell 7, opened **as Administrator**.
- Native Windows Python **3.10 or later**, including `pip` and `venv`.
- Windows OpenSSH Client: `ssh.exe`, `ssh-keygen.exe`, and, for passphrase-protected
  keys, `ssh-agent` and `ssh-add.exe`.
- An existing Hyper-V switch with DHCP, DNS, Internet connectivity, and
  host-to-guest connectivity.
- Enough free RAM and disk space for all VMs and one full ISO copy per VM.

Default VM resources:

| Role | Count | vCPUs per VM | RAM per VM | Maximum VHDX size per VM |
| --- | --- | --- | --- | --- |
| Control plane | 1 | 2 | 4 GiB | 60 GiB |
| Worker | `WorkerCount` | 2 | 4 GiB | 40 GiB |

With **two workers**, the script requires at least **14 GiB currently free RAM**:
12 GiB for the guests plus a 2 GiB host reserve. Budget disk space for 140 GiB of
virtual disk growth, three ISO copies, and configuration files.

Check the installed tools from your elevated PowerShell window:

```powershell
Get-Command Get-VM, Get-VMSwitch, ssh.exe, ssh-keygen.exe, python.exe
python.exe --version
```

Resolve missing prerequisites before continuing. Installing or enabling Hyper-V
is a separate host setup task; the deployment script does not do it.

## 2. Open the project directory and check the ISO

Run the following commands in the same elevated PowerShell session, using your
usual Windows account so its SSH keys and agent are available:

```powershell
Set-Location 'C:\Users\fabferri\Desktop\kubernetes-cluster-hybrperv'

$IsoPath = 'C:\ISO\ubuntu-24.04.2-live-server-amd64.iso'
if (-not (Test-Path -LiteralPath $IsoPath -PathType Leaf)) {
    throw "Ubuntu Server ISO not found: $IsoPath"
}
```

Keep the deployment files together:

- [New-HyperVKubernetesCluster.ps1](./New-HyperVKubernetesCluster.ps1)
- [New-AutoinstallIso.py](./New-AutoinstallIso.py)
- [Initialize-KubernetesNode.sh](./Initialize-KubernetesNode.sh)
- [requirements.txt](./requirements.txt)

The source ISO is not modified.

## 3. Install the native Windows Python dependency

Create a project-local virtual environment and install the pinned ISO library:

```powershell
python.exe -m venv .venv
if ($LASTEXITCODE -ne 0) { throw 'Python virtual environment creation failed.' }

.\.venv\Scripts\python.exe -m pip install -r .\requirements.txt
if ($LASTEXITCODE -ne 0) { throw 'Python dependency installation failed.' }

.\.venv\Scripts\python.exe -c "import pycdlib; print('ISO library ready')"
if ($LASTEXITCODE -ne 0) { throw 'Python dependency check failed.' }
```

Virtual environment activation is unnecessary: the deployment will use its
interpreter explicitly.

## 4. Prepare an SSH key

Use an existing OpenSSH key pair, or create a dedicated pair in the project's
`.key` folder. Run this from the project directory to check for the folder,
create it if missing, and prepare the key pair:

```powershell
$SshKeyFolder = Join-Path $PWD.Path '.key'
if (-not (Test-Path -LiteralPath $SshKeyFolder -PathType Container)) {
    New-Item -ItemType Directory -Path $SshKeyFolder -ErrorAction Stop | Out-Null
}

$SshKeyPath = Join-Path $SshKeyFolder 'hyperv-k8s'

if (-not (Test-Path -LiteralPath $SshKeyPath)) {
    ssh-keygen.exe -t ed25519 -f $SshKeyPath
    if ($LASTEXITCODE -ne 0) { throw 'SSH key generation failed.' }
}

if (-not (Test-Path -LiteralPath $SshKeyPath) -or
    -not (Test-Path -LiteralPath "$SshKeyPath.pub")) {
    throw 'Both the SSH private key and its adjacent .pub file must exist.'
}
```

Choose a passphrase when prompted. For an existing key, set `$SshKeyPath` to its
private key path instead. Do not overwrite an existing key or share its private
file. The private key and public key must match. The `.key` folder is excluded
from Git to prevent accidentally committing keys.

For a passphrase-protected key, load it into the Windows SSH agent **before**
deployment. These commands start the host's SSH agent and change its startup
type to Manual if it was disabled:

```powershell
$agent = Get-Service ssh-agent -ErrorAction Stop
if ($agent.StartType -eq 'Disabled') {
    Set-Service ssh-agent -StartupType Manual
}
Start-Service ssh-agent

ssh-add.exe $SshKeyPath
if ($LASTEXITCODE -ne 0) { throw 'Could not load the SSH key into the agent.' }
ssh-add.exe -l
```

The script uses non-interactive SSH and cannot prompt for a key passphrase.
If you deliberately use an unencrypted lab key, agent loading is optional;
protect the private key carefully.

Ubuntu is configured for key-only SSH and passwordless sudo for `kubeadmin`.
Its password is locked; there is no generated console login password.

## 5. Select the network and deployment settings

List the existing switches:

```powershell
Get-VMSwitch | Format-Table Name, SwitchType
```

Prefer an **External** switch connected to a trusted LAN with DHCP. An Internal
switch works only if DHCP and routing/NAT are already configured. A plain
Internal switch is insufficient; Private switches are rejected.

Ensure that:

- The Windows host can reach the guests on TCP 22 and the control plane on TCP 6443.
- Nodes can communicate on TCP 6443, TCP 10250, and UDP 8472 as appropriate.
- Guests can resolve DNS and reach Ubuntu repositories, `pkgs.k8s.io`,
  `registry.k8s.io`, GitHub, and the Calico container registries.
- Pod CIDR `10.244.0.0/16` and service CIDR `10.96.0.0/12` do not overlap your
  LAN, VPN, host networks, or each other.

Set the parameters below. **Replace `External-LAN` with your actual switch
name**, and adjust the worker count and storage location as needed:

```powershell
$Deployment = @{
    SwitchName        = 'External-LAN'
    WorkerCount       = 2
    ClusterName       = 'k8s'
    IsoPath           = $IsoPath
    StorageRoot       = "C:\VMS\Kubernetes"
    PythonPath        = (Resolve-Path '.\.venv\Scripts\python.exe').ProviderPath
    SshPrivateKeyPath = $SshKeyPath
}

$ClusterPath = Join-Path $Deployment.StorageRoot $Deployment.ClusterName
```

`WorkerCount = 2` creates three VMs:

```text
k8s-cp01
k8s-worker01
k8s-worker02
```

These names apply to new deployments. Existing VMs and guest hostnames are not
renamed. The default cluster output directory is now
`$env:ProgramData\HyperV\Kubernetes\k8s`.

To customize resources or networks, add parameters before previewing:

```powershell
# Optional examples; uncomment and adjust only if needed.
# $Deployment.ControlPlaneMemoryGB = 6
# $Deployment.WorkerMemoryGB = 4
# $Deployment.WorkerCpuCount = 2
# $Deployment.PodCidr = '10.200.0.0/16'
# $Deployment.ServiceCidr = '10.208.0.0/12'
```

Recommended: obtain the ISO's SHA256 from authenticated Ubuntu release metadata
and add it to the parameters:

```powershell
# Replace the placeholder before uncommenting.
# $Deployment.ExpectedIsoSha256 = '<verified 64-character SHA256>'
```

Without this parameter, the script warns that ISO authenticity was not checked.
Computing the local file's hash alone does not establish authenticity.

## 6. Preview the deployment

```powershell
.\New-HyperVKubernetesCluster.ps1 @Deployment -WhatIf
```

This performs read-only prerequisite checks but does not create VMs, media, or
the cluster output directory. It does not test guest Internet access or a full
SSH connection, since the VMs do not exist yet.

Resolve any errors before proceeding. Existing VM names or an existing
`$ClusterPath` block deployment.

If PowerShell blocks script execution, follow your organization's signing and
execution-policy requirements. Where permitted, you can set a policy for this
session only, then rerun the preview:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy RemoteSigned
```

Do not change machine-wide policy or bypass organization policy.

## 7. Run the deployment

```powershell
$deployment.AdminUsername = 'myadmin'
.\New-HyperVKubernetesCluster.ps1 @Deployment
```

Review the confirmation and approve it when ready. Keep the PowerShell window
open until the command finishes.

The script automatically:

1. Builds a separate unattended Ubuntu ISO for each node.
2. Creates generation 2 VMs and their dynamic VHDX disks.
3. Starts Ubuntu installations; each VM powers off when installation finishes.
4. Detaches the installer DVDs and boots the installed operating systems.
5. Discovers DHCP addresses through Hyper-V integration services.
6. Installs and configures containerd and matching Kubernetes packages.
7. Initializes the control plane and installs Calico through the Tigera Operator.
8. Joins and labels the workers, then removes the short-lived join token.
9. Checks the exact node count, all nodes' Ready condition, Calico, and CoreDNS.
10. Saves the cluster-admin kubeconfig and prints the node inventory.

Some package-installation stages produce no live output in the host window.
The default 45-minute installation timeout applies to Ubuntu installation, not
the entire deployment.

New clusters use Calico `v3.33.1` with VXLAN on UDP **4789**, BGP disabled,
and an IP pool matching `PodCidr`. Calico runs on every node; the operator is
installed once from the control plane. Use `CalicoVersion` to select a compatible
release with the same operator manifest layout. This change does **not** migrate
existing Flannel clusters: do not install a second CNI on a running cluster.

On Kubernetes 1.34/1.35, provisioning enables the API-server
`MutatingAdmissionPolicy` feature gate and its beta API before installing Calico.

In another elevated PowerShell window, you can inspect a VM without interrupting
the deployment:

```powershell
Get-VM -Name 'k8s-cp01', 'k8s-worker01', 'k8s-worker02' |
    Format-Table Name, State, Status

vmconnect.exe localhost k8s-cp01
```

Adjust these names if you changed the cluster name or worker count.

## 8. Record addresses and reserve DHCP leases

After deployment, inspect the inventory:

```powershell
$Nodes = @(Get-Content -LiteralPath (Join-Path $ClusterPath 'nodes.json') -Raw |
    ConvertFrom-Json)
$Nodes | Format-Table Name, Role, Address, MacAddress
```

Use these MAC/IP pairs to create reservations on your DHCP server or router.
You can do this as soon as the inventory contains discovered addresses.
The script assigns stable MAC addresses but does **not** create reservations.

**Keep the control-plane IP stable.** A changed address can break the Kubernetes
API endpoint and certificates. Hyper-V's Default Switch can change its subnet
and leases; use it only for disposable experiments.

## 9. Verify and access Kubernetes

Collection of IP addresse of hyper-V VMs:
```powershell
Get-VM | Get-VMNetworkAdapter |
    Select-Object VMName, IPAddresses |
    Format-Table -AutoSize
```

On k8s-cp01, try:
```bash
sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get nodes -o wide
sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get pods --all-namespaces
```
If that succeeds, configure your account:

```bash
mkdir -p "$HOME/.kube"
sudo cp /etc/kubernetes/admin.conf "$HOME/.kube/config"
sudo chown "$(id -u):$(id -g)" "$HOME/.kube/config"
chmod 600 "$HOME/.kube/config"

kubectl get nodes -o wide
kubectl get pods --all-namespaces
```

This file grants cluster-admin access.

If **/etc/kubernetes/admin.conf** is missing, control-plane initialization has not completed—consistent with the earlier provisioning failure. Do not rerun the full Hyper-V deployment or blindly run kubeadm init.

### Option A: Use kubectl inside the control-plane VM

No Windows kubectl installation is required:

```powershell
$ControlPlane = $Nodes | Where-Object Role -eq 'control-plane'
$KnownHostsPath = Join-Path $ClusterPath 'known_hosts'

ssh.exe -i $SshKeyPath `
    -o "UserKnownHostsFile=$KnownHostsPath" `
    -o "HostKeyAlias=$($ControlPlane.Name)" `
    "kubeadmin@$($ControlPlane.Address)"
```

The connection reuses the host-key record created during provisioning. Inside
the Ubuntu shell, run:

```bash
sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get nodes -o wide
sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get pods --all-namespaces
exit
```

### Option B: Use an existing Windows kubectl installation

Use a kubectl version compatible with the cluster, ideally the same minor.
The deployment does not install Windows kubectl.

```powershell
$env:KUBECONFIG = Join-Path $ClusterPath 'admin.conf'
kubectl get nodes -o wide
kubectl get pods --all-namespaces
```

For two workers, expect **three Ready nodes**: one `control-plane` and two
`worker` nodes. The control-plane taint remains in place so normal workloads run
on workers.

`admin.conf` grants cluster-admin access. Do not commit or share it. The output
directory is restricted to the invoking Windows user, Administrators, and SYSTEM.

## 10. Install Helm inside the control-plane VM

[Install-Helm.sh](./Install-Helm.sh) installs the Helm **CLI** in
`/usr/local/bin/helm`; it does not install a server or any charts in Kubernetes.
It downloads the latest stable Helm 4 Linux binary from `get.helm.sh`, verifies
its SHA256 checksum, and supports amd64 and arm64. Internet access, `curl`,
`tar`, and `sha256sum` are required. The checksum detects corruption; it is not
an independent signature verification.

From the Windows project directory, copy the script to the control-plane VM
(replace `edge` with your configured administrator username):

```powershell
scp.exe -i $SshKeyPath `
    -o "UserKnownHostsFile=$KnownHostsPath" `
    -o "HostKeyAlias=$($ControlPlane.Name)" `
    .\Install-Helm.sh "edge@$($ControlPlane.Address):Install-Helm.sh"
```

Inside the Ubuntu VM, run:

```bash
sed -i 's/\r$//' Install-Helm.sh
bash Install-Helm.sh
helm version --short
helm list --all-namespaces
```

The installer uses `sudo` only when needed for installation. Run Helm commands
as your regular user with the kubeconfig configured in section 9. Installing
Helm does not initialize an unfinished Kubernetes cluster.

To select a specific stable Helm 3 or 4 release, pass its version as the single
argument, for example `bash Install-Helm.sh v4.0.0`. Rerunning the installer
replaces the installed Helm binary with the selected version. Helm is needed
only on the machine from which you manage releases, not on every worker.

## 11. Restarting or troubleshooting the lab

### Recover a Calico admission API installation failure

If `kubeadm init` succeeded but Calico reported `no matches for kind
"MutatingAdmissionPolicy"`, do **not** rerun the full deployment or reset kubeadm.
For Kubernetes 1.34/1.35, on the control-plane VM:

1. Back up the API-server manifest **outside** its watched directory:

   ```bash
   sudo cp /etc/kubernetes/manifests/kube-apiserver.yaml \
       /etc/kubernetes/kube-apiserver.yaml.before-calico
   sudoedit /etc/kubernetes/manifests/kube-apiserver.yaml
   ```

2. Add these entries under the API-server container's `command` list, preserving
   its existing arguments and indentation. If either flag already exists, merge
   the setting into its comma-separated value rather than adding a duplicate:

   ```yaml
   - --feature-gates=MutatingAdmissionPolicy=true
   - --runtime-config=admissionregistration.k8s.io/v1beta1=true
   ```

   Kubelet restarts the API server automatically; API access is briefly interrupted.
   Record these settings in your kubeadm configuration before any future upgrades.

3. Once the API server responds, confirm the output includes
   `mutatingadmissionpolicies` and `mutatingadmissionpolicybindings`:

   ```bash
   sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf api-resources \
       --api-group=admissionregistration.k8s.io
   ```

4. Copy the updated `Initialize-KubernetesNode.sh` from this project to the VM.
   Run its Calico-only mode with your **original** address, pod CIDR, service CIDR,
   and Calico version (replace these examples if your settings differ):

   ```bash
   sed -i 's/\r$//' Initialize-KubernetesNode.sh
   sudo bash Initialize-KubernetesNode.sh calico \
       192.168.1.215 10.244.0.0/16 10.96.0.0/12 v3.33.1
   ```

   This reapplies partially installed Calico resources without reinitializing
   Kubernetes. It does not join workers or complete the host deployment.

5. Generate a fresh worker join command on the control plane:

   ```bash
   sudo kubeadm token create --ttl 30m --print-join-command
   ```

   Run the printed command with `sudo` on each prepared, not-yet-joined worker.
   Treat its token as a credential; do not share it. After joining, delete it
   on the control plane with `sudo kubeadm token delete <token-id>`.
   For the one-worker topology, finish by running on the control plane:

   ```bash
   sudo bash Initialize-KubernetesNode.sh verify 2 k8s-worker01
   ```

   Adjust the expected node count and worker names for your topology. Configure
   your kubeconfig as described in section 9. This manual recovery does not save
   the Windows-side `admin.conf` automatically.

### Restarting existing VMs

VMs are not configured to start automatically with Windows. After a host restart,
start the control plane first, then the workers:

```powershell
Start-VM -Name $ControlPlane.Name
$Nodes | Where-Object Role -eq 'worker' | ForEach-Object {
    Start-VM -Name $_.Name
}
```

Run these commands only for stopped VMs. In a new PowerShell session, recreate
`$ClusterPath`, reload `$Nodes` from the inventory, and select `$ControlPlane`
as shown above. Verify IP addresses and Kubernetes readiness again.

| Problem | Next action |
| --- | --- |
| Installation timeout | Inspect the VM console, DHCP, Internet access, and installer logs under `/var/log/installer` |
| SSH discovery timeout | Check host-to-guest TCP 22, key/agent availability, and the guest's `hv-kvp-daemon` service |
| Duplicate guest IP addresses | Compare `Get-VMNetworkAdapter` addresses with `nodes.json`. Older script versions could falsely report duplicates because `$nodes.Address` resolved to an array method; the corrected check explicitly expands each node's `Address` property. A failed deployment cannot be resumed by rerunning the script |
| Package installation fails | Check guest DNS, Internet/repository access, and reported SSH diagnostics |
| Nodes are NotReady | Check Calico pods in `calico-system`, the Tigera Operator in `tigera-operator`, node-to-node UDP 4789 connectivity, CIDR overlap, and containerd/kubelet logs |
| Existing VM or output directory | Investigate the existing deployment; rerunning does not resume or replace it |

Failures leave resources in place for investigation. Do not blindly rerun or
delete the cluster directory: it contains VM disks and configuration.
The installed administrator has no console password; installer and guest
diagnostic access depend on the VM's current state and available SSH access.

Changing `WorkerCount` and rerunning does **not** add workers to an existing
cluster. To create a separate cluster, choose another `ClusterName` and ensure
enough resources are available. See [SPECIFICATION.md](./SPECIFICATION.md) for
further operational details and limitations.
