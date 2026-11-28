# Kubernetes on Azure IaaS

This project automates the deployment and validation of a self-managed Kubernetes lab on Azure Infrastructure as a Service (IaaS). 

PowerShell scripts use Azure CLI to provision Ubuntu 24.04 VMs with one control-plane node and a configurable number of workers. 

Azure Linux Custom Script Extensions install matching kubeadm, kubelet and kubectl packages, configure containerd, and deploy Cilium (default) or Flannel
for Pod networking.

Designed for hands-on learning and testing, the lab automatically checks node readiness, system components, and cluster networking after deployment. 

The project is well suited to lab environments for learning Kubernetes, experimenting with network plugins, and testing cluster configurations.

It is not Azure Kubernetes Service (AKS) and does not provide a highly available, production-ready architecture.

## Quick start (fresh lab)

For a fresh lab, after configuring the administrator in `.secret`, run from the
project root:

```powershell
az login
.\generate-rsa-key.ps1
.\deploy.ps1 -WorkerCount 2 -CniPlugin cilium
```

Use `-WorkerCount 2` for two workers.

Deployment creates the infrastructure, configures the control plane and worker, and automatically verifies the cluster.


## Settings and architecture

`init.json` supplies the subscription name, resource group, VM size and region:

```json
{
  "subscriptionName": "Hybrid-PM-Test-2",
  "resourceGroup": "kube2",
  "vmSize": "Standard_D2as_v6",
  "location": "uksouth"
}
```

Every Azure CLI call explicitly selects this subscription without changing your
CLI default. Each VM has 2 vCPUs, 8 GiB of memory and a 32-GiB Standard SSD.
For a fresh lab, `Canonical:ubuntu-24_04-lts:server:latest` is resolved once to
the latest exact image version available in the configured region before
creating the control plane. Every new worker uses the control plane's exact
image version, including workers added later. The resolved version is printed
during deployment and verified after VM creation. Existing VMs are not
reimaged or upgraded automatically. 
This selects the latest Ubuntu 24.04 server image, not a newer Ubuntu release. 
VMs use RSA SSH-key authentication with password authentication disabled.

| Component | Configuration |
| --- | --- |
| Resource group | `kube2` in `uksouth` |
| VNet / subnet | `kube-vnet`, `10.20.0.0/16` / `nodes`, `10.20.0.0/24` |
| Control plane | `kube-cp`, private IP `10.20.0.10` |
| Workers | `kube-worker-N`, private IP `10.20.0.(10+N)` |
| Pod / Service networks | `10.244.0.0/16` / `10.96.0.0/12` |
| Kubernetes | Latest stable 1.36 patch on initial deployment; held matching packages |
| Runtime | Ubuntu containerd, CRI enabled, systemd cgroups |
| CNI | Cilium 1.20.3 by default; optional Flannel 0.27.4 |
| Control-plane tools | Helm 4.3.1; Cilium CLI 0.20.1 for Cilium |

The control plane also schedules application Pods. Both CNI options use VXLAN;
Cilium uses Kubernetes-assigned PodCIDRs and retains kube-proxy. Its operator uses
one replica for this lab. Flannel does not enforce Kubernetes NetworkPolicy.

The scripts create the resource group, VNet, subnet, NSG, and one VM, NIC, OS disk,
Standard public IPv4 address and Custom Script Extension per node. Public IPs
provide explicit outbound internet access. The NSG is attached to the node subnet
and NICs, permits traffic inside the node subnet, and denies other inbound traffic.
SSH, Kubernetes API and NodePorts are not exposed publicly. No public script
storage account, Azure route table or NIC IP forwarding is required.

## Prerequisites and credentials

- Azure CLI, PowerShell 7.3 or later, and OpenSSH (`ssh` and `ssh-keygen`);
  sign in with `az login`.
- Permissions to create compute/network resources and invoke VM Run Command in
  the configured subscription, plus sufficient regional and Da v6-family quota
  (`standardDav6Family`). The scripts derive the quota family and vCPU count
  from Azure SKU metadata.
- Outbound access from the VMs to Ubuntu, Kubernetes, Cilium/Flannel, Helm and
  container registries.
- Python 3 and Bash (Git Bash on Windows) for the local unit tests.

Create a local `.secret` file containing your VM administrator username:

```text
administrator = "your-linux-admin"
```

Both `=` and `:` separators are accepted. Matching single or double quotes are
optional. The administrator must be a valid Linux username; Azure also validates
its reserved names. Passwords are no longer required. A legacy `adminpassword`
field is ignored with a warning; remove it from your local file. Do not print
the file, include it in transcripts, or commit it. `.secret` is ignored.

Generate a 4096-bit RSA SSH key pair with the PowerShell script in the project root:

```powershell
.\generate-rsa-key.ps1
```

OpenSSH prompts for a private-key passphrase. For explicitly unattended use,
`.\generate-rsa-key.ps1 -NoPassphrase` creates an unencrypted private key instead.
The private key is `.ssh\kube-iaas_rsa`; the public key is `.ssh\kube-iaas_rsa.pub`. 
The script restricts the dedicated `.ssh` directory and private key to your account, reuses complete existing RSA keys without
overwriting them, and rejects incomplete pairs. Both key files are ignored by Git. 
Keep the private key on your trusted SSH client, back it up securely, and
never send it to Azure or include it in logs. 
Deployment sends only the public
key to each VM's administrator account.

Custom Script payloads are sent in protected settings. 
Temporary protected JSON files are stored in the ACL-restricted `.protected` directory and removed after submission completes. 
Bootstrap tokens are short-lived, CA-pinned and revoked after each worker operation. Treat Azure Run Command responses containing tokens as sensitive; authorized Azure operators and VM root can access bootstrap data.
`.protected` is actively used by **azure-common.ps1**

## Deploy

After generating the RSA keys, deploy the control plane and one worker with
default Cilium from this directory:

```powershell
.\deploy.ps1 -WorkerCount 1
```

For two workers, use `-WorkerCount 2`. To deploy the control plane alone:

```powershell
.\deploy.ps1 -WorkerCount 0
```

Create or reconcile workers after the control plane is ready:

```powershell
.\create-workers.ps1 -WorkerCount 3
.\verify-cluster.ps1 -WorkerCount 3
```

The worker count is the desired total, not an incremental quantity. Rerunning `3`
reuses workers 1 through 3. Smaller counts never delete existing workers; verify
using the actual total. Counts above two are supported, up to 244 workers because
of the fixed subnet/IP allocation; Azure quota and capacity may impose lower
limits. Each new VM uses the administrator from `.secret` and the same RSA public
key. Existing VMs must match the project tag, VM size, region and Ubuntu image
family, have password authentication disabled, and use the expected administrator
and public key when provisioning or connecting.

Changing these files does not resize or reconfigure existing VMs. Previously
deployed `Standard_D2as_v5` or password-authenticated VMs are rejected. Explicitly
migrate their size and authentication, or recreate the dedicated lab after
preserving any data you need. The scripts never silently resize, delete, or
replace existing VMs.

Deployment validates SKU, image and quota, creates the infrastructure, polls each
Custom Script Extension until success/failure/timeout, and then automatically
connects to every requested VM using Azure Run Command. Reruns do not reset
kubeadm, change CNI, rotate cluster certificates or implicitly upgrade packages.

### Select Cilium or Flannel

Choose the CNI when creating a fresh cluster:

```powershell
.\deploy.ps1 -WorkerCount 1 -CniPlugin cilium
# Alternative for a fresh cluster:
.\deploy.ps1 -WorkerCount 1 -CniPlugin flannel
.\verify-cluster.ps1 -WorkerCount 1 -CniPlugin flannel
```

Use the same CNI selection when rerunning deployment or verification. Workers
receive the selected CNI automatically. 

Both options install Helm on the control plane using a checksum-verified official binary. 
Cilium additionally installs its checksum-verified CLI. A conflicting existing CNI or saved selection is rejected; these scripts do not perform an in-place network migration.

## Validation and access

```powershell
.\verify-cluster.ps1 -WorkerCount 1 -CniPlugin cilium
```

Validation checks Ubuntu 24.04, disabled swap, forwarding, containerd and kubelet,
systemd cgroups, CRI, matching Kubernetes binaries and node versions, exact cluster
membership, Ready/schedulable nodes, all control-plane components, healthy system
Pods, kube-proxy, CoreDNS, the selected CNI, and Helm version/API access. Temporary
DaemonSet Pods run on every node including the control plane and exercise DNS,
ClusterIP Services and all Pod-to-Pod paths. The validation namespace is removed
afterward. Cluster verification retries up to three times and fails explicitly.

Access the cluster without opening inbound ports:

```powershell
az vm run-command invoke --subscription Hybrid-PM-Test-2 -g kube2 -n kube-cp `
  --command-id RunShellScript `
  --scripts 'sudo KUBECONFIG=/etc/kubernetes/admin.conf kubectl get nodes -o wide'
```

For an interactive RSA-authenticated SSH session, use the root-level login script:

```powershell
.\connect-vm.ps1
.\connect-vm.ps1 -VmName kube-worker-1
```

It discovers the VM's private IP, checks its administrator/public key and VM
configuration, and invokes OpenSSH with the generated private key and password
fallback disabled. Verify the server fingerprint before accepting a new host
key; enter the private-key passphrase when prompted. The NSG still allows inbound
SSH only from the node subnet (`10.20.0.0/24`). 

Your SSH client must have a network path and an allowed source address in that subnet.
 A normal internet-connected workstation cannot connect directly, and RSA keys do not bypass the NSG. 
No VPN, Bastion, or public SSH rule is created. Automatic bootstrap and verification
continue using Azure Run Command so they do not require workstation SSH access.

The configured administrator's `.kube/config` on the control plane grants cluster-admin access. Protect it. No kubeconfig is downloaded to this workstation.

Run local tests without creating Azure resources:

```powershell
pwsh -NoProfile -File .\tests\project-tests.ps1
python -B -m unittest discover -s tests -p "test_*.py"
& "C:\Program Files\Git\bin\bash.exe" tests/cni-tests.sh
```

## Files

| File | Purpose |
| --- | --- |
| `SPEC.md` | Project requirements and acceptance checks |
| `init.json` / `.secret` | Public deployment settings / local administrator username |
| `generate-rsa-key.ps1` | Generate and protect the local 4096-bit RSA key pair |
| `connect-vm.ps1` | Log in to a VM over its private IP with the RSA private key |
| `.ssh` | Ignored local RSA private/public keys; never commit private keys |
| `deploy.ps1` | Infrastructure, control plane, workers and automatic verification |
| `create-workers.ps1` | Parameterized worker provisioning and joining |
| `azure-common.ps1` | Settings, RSA/identity checks, SKU quotas, CLI calls and extension monitoring |
| `bootstrap-common.sh` | Swap, kernel, containerd and pinned Kubernetes setup |
| `control-plane.sh` | Control-plane Custom Script payload, CNI, Helm and scheduling |
| `worker-node.sh` | Worker Custom Script payload and idempotent kubeadm join |
| `verify-cluster.ps1` / `.sh` | Azure/host checks and in-cluster health/network tests |
| `tests` | RSA, identity, quota, scaling, monitoring, CNI and health-validation unit tests |

## Troubleshooting and cleanup

Failures stop deployment with a nonzero result. Inspect the named VM's Custom
Script Extension state and `/var/log/azure/custom-script/`,
`/var/log/kubeadm-init.log`, `/var/log/kubeadm-join.log`, and
`journalctl -u kubelet` using Azure Run Command. Join logs are root-only.
Fix the reported cause and rerun the same deployment/count/CNI. Partial kubeadm
initialization is not automatically reset because that could destroy data.
Extension monitoring times out after 95 minutes; Azure limits Custom Script
execution to 90 minutes. Package operations retry five times.

For SSH timeouts, check the private network path and allowed source subnet;
public IPs are for egress, not inbound SSH. For `Permission denied (publickey)`,
check the administrator, matching key pair and key permissions. Lost or replaced
keys require explicit administrator-key recovery; generating another pair does
not update existing VMs. Do not disable host-key checking to hide a mismatch.

VMs, disks and public IPs incur charges. Deallocation stops compute charges but
not disk/public-IP charges. No automatic billable-resource deletion or rollback
is performed on failure. After checking that the dedicated group contains only
resources you intend to remove, clean up explicitly:

```powershell
az group delete --subscription Hybrid-PM-Test-2 --name kube2 --yes --no-wait
```

## Authoritative references

- [Kubernetes documentation](https://kubernetes.io/docs/home/)
- [Installing kubeadm](https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/install-kubeadm/)
- [Creating a kubeadm cluster](https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/create-cluster-kubeadm/)
- [Container runtimes and systemd cgroups](https://kubernetes.io/docs/setup/production-environment/container-runtimes/)
- [Required ports and protocols](https://kubernetes.io/docs/reference/networking/ports-and-protocols/)
- [Cilium with kubeadm](https://docs.cilium.io/en/stable/installation/k8s-install-kubeadm/)
- [Cilium Kubernetes compatibility](https://docs.cilium.io/en/stable/network/kubernetes/compatibility/)
- [Flannel deployment](https://github.com/flannel-io/flannel#deploying-flannel-manually)
- [Helm installation and verification](https://helm.sh/docs/intro/install/)

The official Kubernetes guidance informs persistent swap disablement, the `pkgs.k8s.io` repositories, matching package versions, CRI/cgroup configuration, non-overlapping networks, CNI readiness and intentional control-plane scheduling.

Kubernetes 1.36 is retained because it is in Cilium 1.20's tested compatibility matrix; installing the latest documentation's minor version is not an implicit cluster-upgrade operation.
