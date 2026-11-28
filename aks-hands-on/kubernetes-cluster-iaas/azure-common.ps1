<#
.SYNOPSIS
    Shared Azure CLI helpers for the kubeadm Kubernetes lab on Azure VMs.

.DESCRIPTION
    Dot-source this file from the deployment scripts to load settings from
    init.json and define common helpers for reading the administrator and RSA key,
    checking vCPU quotas, validating and creating Ubuntu 24.04 VMs, running
    remote shell commands, and applying and monitoring Custom Script extensions.

    Bootstrap scripts are passed through protected extension settings; temporary
    local settings files are permission-restricted and removed after use.
    Loading this file defines helpers and settings but does not deploy resources.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$settings = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'init.json') -Raw | ConvertFrom-Json
foreach ($key in @('subscriptionName', 'resourceGroup', 'location', 'vmSize')) {
    if (-not $settings.PSObject.Properties[$key] -or [string]::IsNullOrWhiteSpace($settings.$key)) {
        throw "Missing deployment setting: $key"
    }
}
$script:Subscription = $settings.subscriptionName
$script:ResourceGroup = $settings.resourceGroup
$script:Location = $settings.location
$script:ControlPlane = 'kube-cp'
$script:Image = 'Canonical:ubuntu-24_04-lts:server:latest'
$script:VmSize = $settings.vmSize
$script:SshPrivateKeyPath = Join-Path $PSScriptRoot '.ssh\kube-iaas_rsa'
$script:SshPublicKeyPath = "$script:SshPrivateKeyPath.pub"

function Read-LabCredentials {
    [CmdletBinding()]
    param([string]$Path = (Join-Path $PSScriptRoot '.secret'))
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw 'Create .secret with an administrator field before deployment'
    }
    $values = @{}
    try {
        foreach ($line in [IO.File]::ReadAllLines($Path)) {
            if ([string]::IsNullOrWhiteSpace($line) -or $line.TrimStart().StartsWith('#')) { continue }
            if ($line -notmatch '^\s*(administrator|adminpassword)\s*[:=]\s*(.+?)\s*$') {
                throw 'Invalid .secret format; use administrator=...'
            }
            $key = $Matches[1].ToLowerInvariant()
            if ($key -eq 'adminpassword') {
                Write-Warning 'adminpassword is ignored: VMs now use RSA SSH keys. Remove it from .secret.'
                continue
            }
            if ($values.ContainsKey($key)) { throw "Duplicate credential field: $key" }
            $value = $Matches[2]
            if ($value.Length -ge 2 -and
                (($value.StartsWith('"') -and $value.EndsWith('"')) -or
                 ($value.StartsWith("'") -and $value.EndsWith("'")))) {
                $value = $value.Substring(1, $value.Length - 2)
            }
            $values[$key] = $value
        }
        if (-not $values.ContainsKey('administrator') -or
            [string]::IsNullOrWhiteSpace($values.administrator)) {
            throw '.secret must contain administrator'
        }
        if ($values.administrator -notmatch '^[a-z_][a-z0-9_-]{0,31}$') {
            throw 'The administrator must be a valid Linux username'
        }
        return @{ UserName = $values.administrator }
    }
    finally { $values.Clear(); $line = $null; $value = $null }
}

function Read-LabSshPublicKey {
    param([string]$Path = $script:SshPublicKeyPath)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw 'RSA public key not found. Run .\generate-rsa-key.ps1 before deployment.'
    }
    $key = [IO.File]::ReadAllText($Path).Trim()
    if ($key -notmatch '^(ssh-rsa [A-Za-z0-9+/]+={0,2})(?: [^\r\n]*)?$') {
        throw 'The public key must be a single OpenSSH RSA public key'
    }
    $keyData = $Matches[1]
    $null = Get-Command ssh-keygen -ErrorAction Stop
    $fingerprint = & ssh-keygen -l -f $Path
    if ($LASTEXITCODE -ne 0 -or ($fingerprint -join "`n") -notmatch '^(\d+)\s.*\(RSA\)$') {
        throw 'Invalid RSA public key'
    }
    if ([int]$Matches[1] -lt 2048) { throw 'Azure requires RSA keys of at least 2048 bits' }
    return $keyData
}

function Protect-LabSshPath {
    param([Parameter(Mandatory)][string]$Path)
    $item = Get-Item -LiteralPath $Path
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Refusing to change SSH permissions on a symbolic link or junction'
    }
    if ($env:OS -eq 'Windows_NT') {
        $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl = Get-Acl -LiteralPath $Path
        if ($acl.GetOwner([Security.Principal.SecurityIdentifier]) -ne $owner) {
            throw 'The SSH key directory and private key must be owned by the current user'
        }
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($existingRule in @($acl.Access)) { $acl.RemoveAccessRuleSpecific($existingRule) }
        if ($item.PSIsContainer) {
            $rule = [Security.AccessControl.FileSystemAccessRule]::new(
                $owner, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')
        }
        else {
            $rule = [Security.AccessControl.FileSystemAccessRule]::new($owner, 'FullControl', 'Allow')
        }
        $acl.AddAccessRule($rule)
        # Persist access-rule changes without requiring audit-policy privileges.
        if ($item.PSIsContainer) {
            [IO.FileSystemAclExtensions]::SetAccessControl([IO.DirectoryInfo]$item, $acl)
        }
        else {
            [IO.FileSystemAclExtensions]::SetAccessControl([IO.FileInfo]$item, $acl)
        }
    }
    else {
        $mode = if ($item.PSIsContainer) { '700' } else { '600' }
        & chmod $mode -- $Path
        if ($LASTEXITCODE -ne 0) { throw 'Could not restrict SSH key permissions' }
    }
}

function Get-LabWorkerNames {
    param([ValidateRange(0, 244)][int]$WorkerCount)
    for ($index = 1; $index -le $WorkerCount; $index++) { "kube-worker-$index" }
}

function Invoke-Az {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $result = & az @Arguments --subscription $script:Subscription --only-show-errors --output json
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: az $($Arguments[0]) $($Arguments[1]) (exit $LASTEXITCODE)" }
    if ($result) { return ($result -join "`n" | ConvertFrom-Json) }
}

function Get-LabVms {
    return @(Invoke-Az -Arguments @('vm', 'list', '-g', $script:ResourceGroup))
}

function Resolve-LabImage {
    $image = Invoke-Az -Arguments @('vm', 'image', 'show', '--location', $script:Location,
        '--urn', $script:Image)
    if (-not $image -or -not $image.PSObject.Properties['name'] -or
        $image.name -notmatch '^\d+\.\d+\.\d+$') {
        throw 'Unable to resolve the latest Ubuntu image to an exact version'
    }
    $urn = $script:Image -replace ':latest$', ":$($image.name)"
    Write-Host "Resolved Ubuntu image: $urn"
    return $urn
}

function Get-LabVmImage {
    param($Vm)
    $reference = $Vm.storageProfile.imageReference
    $version = $reference.version
    if ($reference.PSObject.Properties['exactVersion'] -and
        -not [string]::IsNullOrWhiteSpace($reference.exactVersion)) {
        $version = $reference.exactVersion
    }
    if ($version -notmatch '^\d+\.\d+\.\d+$') {
        throw "Unable to determine the exact Ubuntu image version of VM $($Vm.name)"
    }
    return "$($reference.publisher):$($reference.offer):$($reference.sku):$version"
}

function Get-LabVmSku {
    $skus = @(Invoke-Az -Arguments @('vm', 'list-skus', '--location', $script:Location,
        '--size', $script:VmSize, '--all') | Where-Object name -EQ $script:VmSize)
    if ($skus.Count -ne 1 -or @($skus[0].restrictions).Count -gt 0) {
        throw 'Requested VM SKU is unavailable'
    }
    return $skus[0]
}

function Assert-LabCapacity {
    param([string[]]$RequiredNames)
    $existingNames = @(Get-LabVms | ForEach-Object { $_.name })
    $sku = Get-LabVmSku
    $cpuCapability = @($sku.capabilities | Where-Object name -EQ 'vCPUs')
    $vcpus = 0
    if ([string]::IsNullOrWhiteSpace($sku.family) -or $cpuCapability.Count -ne 1 -or
        -not [int]::TryParse([string]$cpuCapability[0].value, [ref]$vcpus) -or $vcpus -lt 1) {
        throw 'Unable to read the VM SKU quota family and vCPU count'
    }
    $needed = $vcpus * @($RequiredNames | Where-Object { $_ -notin $existingNames }).Count
    $quotas = @(Invoke-Az -Arguments @('vm', 'list-usage', '--location', $script:Location) |
        Where-Object { $_.name.value -in @('cores', $sku.family) })
    if ($quotas.Count -ne 2) { throw 'Unable to validate regional and VM-family vCPU quotas' }
    foreach ($quota in $quotas) {
        if ([int]$quota.currentValue + $needed -gt [int]$quota.limit) {
            throw "Insufficient quota: $($quota.name.value)"
        }
    }
}

function Assert-LabVm {
    param($Vm)
    if (-not $Vm.tags -or $Vm.tags.'project' -ne 'kube-iaas' -or
        $Vm.hardwareProfile.vmSize -ne $script:VmSize -or $Vm.location -ne $script:Location -or
        $Vm.storageProfile.imageReference.publisher -ne 'Canonical' -or
        $Vm.storageProfile.imageReference.offer -ne 'ubuntu-24_04-lts') {
        throw "Refusing to reuse unowned or incompatible VM $($Vm.name)"
    }
    if (-not $Vm.osProfile.linuxConfiguration.disablePasswordAuthentication) {
        throw "VM $($Vm.name) must use SSH-key-only authentication; migrate or recreate it explicitly"
    }
    if ($Vm.provisioningState -ne 'Succeeded') {
        $view = Invoke-Az -Arguments @('vm', 'get-instance-view', '-g', $script:ResourceGroup, '-n', $Vm.name)
        $running = @($view.instanceView.statuses | Where-Object code -EQ 'PowerState/running').Count -eq 1
        $failedBootstrap = @($view.instanceView.extensions | Where-Object {
            $_.name -eq 'CustomScript' -and
            @($_.statuses | Where-Object { $_.code -like 'ProvisioningState/failed*' }).Count -gt 0
        }).Count -eq 1
        if (-not ($running -and ($view.provisioningState -eq 'Succeeded' -or $failedBootstrap))) {
            throw "VM $($Vm.name) is not successfully provisioned"
        }
    }
}

function Assert-LabSshIdentity {
    param($Vm, [string]$AdminUser, [string]$SshPublicKey)
    Assert-LabVm $Vm
    $keys = @($Vm.osProfile.linuxConfiguration.ssh.publicKeys | ForEach-Object {
        ($_.keyData.Trim() -split '\s+')[0..1] -join ' '
    })
    if ($Vm.osProfile.adminUsername -ne $AdminUser -or $SshPublicKey -notin $keys) {
        throw "VM $($Vm.name) has a different administrator or SSH public key; migrate it explicitly"
    }
}

function New-LabVm {
    param([string]$Name, [string]$PrivateIp, [string]$AdminUser,
        [Parameter(Mandatory)][string]$SshPublicKey, [string]$Image)
    $existing = @(Get-LabVms | Where-Object name -EQ $Name)
    if ($existing.Count -gt 0) {
        Assert-LabSshIdentity -Vm $existing[0] -AdminUser $AdminUser -SshPublicKey $SshPublicKey
        return
    }
    if ($Image -notmatch '^[^:]+:[^:]+:[^:]+:\d+\.\d+\.\d+$') {
        throw 'An exact resolved image URN is required when creating a VM'
    }
    $null = Invoke-Az -Arguments @(
        'vm', 'create', '-g', $script:ResourceGroup, '-n', $Name,
        '--location', $script:Location, '--image', $Image, '--size', $script:VmSize,
        '--admin-username', $AdminUser, '--authentication-type', 'ssh', '--ssh-key-values', $SshPublicKey,
        '--vnet-name', 'kube-vnet', '--subnet', 'nodes', '--nsg', 'kube-nsg',
        '--private-ip-address', $PrivateIp, '--public-ip-address', "$Name-pip",
        '--public-ip-sku', 'Standard', '--storage-sku', 'StandardSSD_LRS',
        '--os-disk-size-gb', '32', '--tags', 'project=kube-iaas'
    )
    $created = @(Get-LabVms | Where-Object name -EQ $Name)
    if ($created.Count -ne 1) { throw "VM $Name was not created" }
    Assert-LabSshIdentity -Vm $created[0] -AdminUser $AdminUser -SshPublicKey $SshPublicKey
    if ((Get-LabVmImage $created[0]) -ne $Image) {
        throw "VM $Name was created with a different image than requested"
    }
}

function Invoke-LabCommand {
    param([string]$VmName, [string]$ScriptText)
    $path = Join-Path ([IO.Path]::GetTempPath()) ("kube-run-" + [guid]::NewGuid() + '.sh')
    try {
        $delimiter = 'KUBE_SCRIPT_' + [guid]::NewGuid().ToString('N')
        $wrapped = "exec /bin/bash <<'$delimiter'`n$ScriptText`n$delimiter`n"
        [IO.File]::WriteAllText($path, $wrapped.Replace("`r`n", "`n"), [Text.UTF8Encoding]::new($false))
        $response = Invoke-Az -Arguments @('vm', 'run-command', 'invoke', '-g', $script:ResourceGroup,
            '-n', $VmName, '--command-id', 'RunShellScript', '--scripts', "@$path")
        $message = ($response.value | ForEach-Object { $_.message }) -join "`n"
        if ($message -notmatch 'KUBE_COMMAND_OK' -or $message -match '\[stderr\]\s*\S') {
            throw "Remote command failed on ${VmName}:`n$message"
        }
        return $message
    }
    finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
}

function Wait-LabExtension {
    param([string]$VmName, [int]$TimeoutSeconds = 5700)
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $previousState = ''
    do {
        $extension = Invoke-Az -Arguments @('vm', 'extension', 'show', '-g', $script:ResourceGroup,
            '--vm-name', $VmName, '--name', 'CustomScript')
        $state = $extension.provisioningState
        if ($state -ne $previousState) { Write-Host "${VmName}: CustomScript $state"; $previousState = $state }
        if ($state -eq 'Succeeded') { return }
        if ($state -in @('Failed', 'Canceled')) {
            throw "Bootstrap failed on $VmName; inspect /var/log/azure/custom-script/ and kubeadm logs"
        }
        if ([DateTime]::UtcNow -ge $deadline) { throw "Timed out monitoring bootstrap on $VmName" }
        Start-Sleep -Seconds 15
    } while ($true)
}

function Set-LabExtension {
    param([string]$VmName, [string]$RoleScript, [hashtable]$Environment)
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("set -euo pipefail`numask 077`nmkdir -p /var/lib/kube-iaas")
    foreach ($file in @('bootstrap-common.sh', $RoleScript)) {
        $bytes = [Text.Encoding]::UTF8.GetBytes(
            [IO.File]::ReadAllText((Join-Path $PSScriptRoot $file)).Replace("`r`n", "`n"))
        $encoded = [Convert]::ToBase64String($bytes)
        $lines.Add("printf '%s' '$encoded' | base64 -d > /var/lib/kube-iaas/$file")
    }
    foreach ($key in $Environment.Keys) {
        if ($Environment[$key] -notmatch '^[a-zA-Z0-9.:_-]+$') { throw "Unsafe value for $key" }
        $lines.Add("export $key='$($Environment[$key])'")
    }
    $lines.Add("bash /var/lib/kube-iaas/$RoleScript")
    $delimiter = 'KUBE_EXTENSION_' + [guid]::NewGuid().ToString('N')
    $scriptText = "#!/bin/sh`nexec /bin/bash <<'$delimiter'`n" +
        ($lines -join "`n") + "`n$delimiter`n"
    # Protected inline scripts avoid a public storage account and public join tokens.
    $protected = @{ script = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($scriptText)) } |
        ConvertTo-Json -Compress
    $directory = Join-Path $PSScriptRoot '.protected'
    $null = New-Item -ItemType Directory -Path $directory -Force
    if ($env:OS -eq 'Windows_NT') {
        & icacls $directory /inheritance:r /grant:r "$([Security.Principal.WindowsIdentity]::GetCurrent().Name):(OI)(CI)F" /q | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not restrict secret directory ACL' }
    }
    else {
        & chmod 700 $directory
        if ($LASTEXITCODE -ne 0) { throw 'Could not restrict secret directory permissions' }
    }
    $path = Join-Path $directory "$VmName.protected.json"
    try {
        [IO.File]::WriteAllText($path, $protected, [Text.UTF8Encoding]::new($false))
        $null = Invoke-Az -Arguments @('vm', 'extension', 'set', '-g', $script:ResourceGroup,
            '--vm-name', $VmName, '--publisher', 'Microsoft.Azure.Extensions',
            '--name', 'CustomScript', '--version', '2.1', '--protected-settings', "@$path",
            '--force-update', '--no-wait')
        Wait-LabExtension -VmName $VmName
    }
    finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
}
