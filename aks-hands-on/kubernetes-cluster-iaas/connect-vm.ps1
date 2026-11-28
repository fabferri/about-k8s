<#
.SYNOPSIS
    Log in to a lab VM over its private IP using the generated RSA private key.
.DESCRIPTION
    Requires Azure CLI login, OpenSSH, the administrator in .secret, and network
    access from the node subnet. Public SSH remains blocked. Checks VM ownership,
    size and SSH-only authentication before starting an interactive SSH session.
.PARAMETER VmName
    Lab VM to connect to. Defaults to kube-cp.
.EXAMPLE
    .\connect-vm.ps1 -VmName kube-worker-1
#>
[CmdletBinding()]
param([string]$VmName = 'kube-cp')
. "$PSScriptRoot\azure-common.ps1"
$null = Get-Command ssh -ErrorAction Stop
if (-not (Test-Path -LiteralPath $script:SshPrivateKeyPath -PathType Leaf)) {
    throw 'RSA private key not found. Run .\generate-rsa-key.ps1 first.'
}
$credentials = Read-LabCredentials
$sshPublicKey = Read-LabSshPublicKey
$vm = Invoke-Az -Arguments @('vm', 'show', '-g', $script:ResourceGroup, '-n', $VmName)
Assert-LabSshIdentity -Vm $vm -AdminUser $credentials.UserName -SshPublicKey $sshPublicKey
$addresses = @(Invoke-Az -Arguments @('vm', 'list-ip-addresses', '-g', $script:ResourceGroup, '-n', $VmName))
if ($addresses.Count -ne 1) { throw "Unable to locate private IP addresses for $VmName" }
$privateIps = @($addresses[0].virtualMachine.network.privateIpAddresses)
if ($privateIps.Count -ne 1) { throw "Expected exactly one private IP address for $VmName" }
Write-Host "Connecting to $VmName at $($privateIps[0]); access from the node subnet is required."
& ssh -i $script:SshPrivateKeyPath -o IdentitiesOnly=yes -o PasswordAuthentication=no `
    -o KbdInteractiveAuthentication=no -o StrictHostKeyChecking=ask -o ConnectTimeout=15 `
    "$($credentials.UserName)@$($privateIps[0])"
if ($LASTEXITCODE -ne 0) { throw "SSH connection to $VmName failed (exit $LASTEXITCODE)" }
