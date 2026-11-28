<#
.SYNOPSIS
    Verify Azure VM configuration and Kubernetes lab health.

.DESCRIPTION
    Requires an authenticated Azure CLI session and deployment settings in
    init.json. Loads azure-common.ps1 to locate and validate the control-plane
    VM and requested numbered worker VMs.

    Uses Azure VM Run Command to check Ubuntu 24.04, disabled swap, kernel
    networking settings, active containerd and kubelet services, systemd cgroup
    configuration, container runtime connectivity, and matching Kubernetes
    utility versions on each node.

    Runs verify-cluster.sh on the control plane with the expected total node
    count and selected CNI plugin. Retries this cluster-level check up to three
    times, waiting 20 seconds between attempts, and throws on final failure.

.PARAMETER WorkerCount
    Number of expected workers, from 0 to 244. Defaults to 1; the expected total
    node count includes one additional control-plane node.

.PARAMETER CniPlugin
    Expected pod networking plugin: cilium (default) or flannel.

.EXAMPLE
    .\verify-cluster.ps1 -WorkerCount 2 -CniPlugin cilium
#>

[CmdletBinding()]
param(
    [ValidateRange(0, 244)][int]$WorkerCount = 1,
    [ValidateSet('flannel', 'cilium')][string]$CniPlugin = 'cilium'
)
. "$PSScriptRoot\azure-common.ps1"
$vms = Get-LabVms
foreach ($name in @($script:ControlPlane) + @(Get-LabWorkerNames $WorkerCount)) {
    $vm = @($vms | Where-Object name -EQ $name)
    if ($vm.Count -ne 1) { throw "Missing VM $name" }
    Assert-LabVm $vm[0]
    $null = Invoke-LabCommand -VmName $name -ScriptText @'
set -eu
. /etc/os-release
test "$ID" = ubuntu
test "$VERSION_ID" = 24.04
test "$(wc -l </proc/swaps)" -eq 1
test "$(sysctl -n net.ipv4.ip_forward)" -eq 1
test "$(sysctl -n net.bridge.bridge-nf-call-iptables)" -eq 1
systemctl is-active --quiet containerd kubelet
grep -q 'SystemdCgroup = true' /etc/containerd/config.toml
grep -q 'cgroupDriver: systemd' /var/lib/kubelet/config.yaml
crictl info >/dev/null
test "$(kubeadm version -o short)" = "$(kubectl version --client -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)["clientVersion"]["gitVersion"])')"
test "$(kubeadm version -o short)" = "$(kubelet --version | awk '{print $2}')"
echo KUBE_COMMAND_OK
'@
}
$text = "export EXPECTED_NODES=$($WorkerCount + 1)`nexport CNI_PLUGIN=$($CniPlugin.ToLowerInvariant())`n" +
    [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'verify-cluster.sh'))
for ($attempt = 1; $attempt -le 3; $attempt++) {
    try {
        $result = Invoke-LabCommand -VmName $script:ControlPlane -ScriptText $text
        Write-Host $result
        break
    }
    catch {
        if ($attempt -eq 3) { throw }
        Write-Warning "Cluster check attempt $attempt failed: $_"
        Start-Sleep -Seconds 20
    }
}
