<#
.SYNOPSIS
    Create or reuse Azure VMs and join them to the existing Kubernetes lab.

.DESCRIPTION
    Requires the control plane and networking created by deploy.ps1. Loads shared
    settings and helpers from azure-common.ps1, the administrator from .secret,
    and the generated RSA public key. Validates the control-plane VM and
    available vCPU quotas, then
    provisions kube-worker-1 through kube-worker-N with fixed private IPs.

    New workers use the control plane's exact Ubuntu image version, including
    when workers are added after a newer Marketplace image has been published.
    Each worker runs worker-node.sh through a Custom Script extension using the
    control plane's Kubernetes version and a short-lived, CA-pinned join token.
    The token is revoked after each extension attempt. Existing additional
    workers are never deleted.

.PARAMETER WorkerCount
    Desired numbered worker set, from 1 to 244. A value of 1 provisions
    kube-worker-1; a value of 2 provisions kube-worker-1 and kube-worker-2.

.EXAMPLE
    .\create-workers.ps1 -WorkerCount 2
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)][ValidateRange(1, 244)][int]$WorkerCount
)
. "$PSScriptRoot\azure-common.ps1"
$vms = Get-LabVms
$cp = @($vms | Where-Object name -EQ $script:ControlPlane)
if ($cp.Count -ne 1) { throw 'Deploy the control plane with deploy.ps1 first' }
Assert-LabVm $cp[0]
$resolvedImage = Get-LabVmImage $cp[0]
$credentials = Read-LabCredentials
$sshPublicKey = Read-LabSshPublicKey
Assert-LabCapacity -RequiredNames @(Get-LabWorkerNames $WorkerCount)
$details = Invoke-LabCommand -VmName $script:ControlPlane -ScriptText @'
set -eu
kubeadm version -o short
echo KUBE_COMMAND_OK
'@
if ($details -notmatch 'v(1\.36\.\d+)') { throw 'Unable to read control-plane version' }
$version = $Matches[1]
foreach ($index in 1..$WorkerCount) {
    $name = "kube-worker-$index"
    New-LabVm -Name $name -PrivateIp "10.20.0.$(10 + $index)" -AdminUser $credentials.UserName -SshPublicKey $sshPublicKey -Image $resolvedImage
    $details = Invoke-LabCommand -VmName $script:ControlPlane -ScriptText @'
set -eu
kubeadm token create --ttl 1h --print-join-command
echo KUBE_COMMAND_OK
'@
    if ($details -notmatch '--token ([a-z0-9]{6}\.[a-z0-9]{16}).*--discovery-token-ca-cert-hash (sha256:[a-f0-9]{64})') {
        throw 'Unable to obtain a pinned, short-lived join credential'
    }
    $token = $Matches[1]
    $hash = $Matches[2]
    try {
        Set-LabExtension -VmName $name -RoleScript 'worker-node.sh' -Environment @{
            KUBERNETES_VERSION = $version; CONTROL_PLANE_IP = '10.20.0.10'; JOIN_TOKEN = $token; CA_HASH = $hash
        }
    }
    finally {
        $null = Invoke-LabCommand -VmName $script:ControlPlane -ScriptText "set -eu`nkubeadm token delete '$token'`necho KUBE_COMMAND_OK"
        $token = $null
        $details = $null
    }
}
Write-Host "$WorkerCount requested worker(s) provisioned; existing additional workers are never deleted."
