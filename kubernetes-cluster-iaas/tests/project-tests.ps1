<#
.SYNOPSIS
    Run local regression tests for the Azure IaaS Kubernetes deployment scripts.

.DESCRIPTION
    Validates administrator parsing, RSA key generation, owner-only permissions,
    key reuse, SSH-only VM provisioning, private-IP login, VM identity checks,
    SKU-family quotas, exact Ubuntu image resolution, worker scaling, extension
    monitoring, and VM state refresh.

    Requires PowerShell 7.3 or later and OpenSSH ssh-keygen. Generates real RSA
    keys and test credentials in a temporary directory, then removes them.
    Azure CLI calls, SSH connections, and polling delays are mocked; no Azure
    resources are created and the project's .secret file is not read.
    Failed assertions stop execution with an error.

.EXAMPLE
    pwsh -NoProfile -File .\tests\project-tests.ps1
    Run the tests from the project root.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\azure-common.ps1"

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern)
    try { & $Action }
    catch {
        if ("$_" -notmatch $Pattern) { throw "Unexpected error: $_" }
        return
    }
    throw "Expected an error matching: $Pattern"
}

$directory = Join-Path ([IO.Path]::GetTempPath()) ("kube-tests-" + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $directory
$path = Join-Path $directory '.secret'
try {
    [IO.File]::WriteAllText($path, 'administrator = "testadmin"')
    $credential = Read-LabCredentials -Path $path
    Assert-True ($credential.UserName -eq 'testadmin') 'Quoted username was not parsed'
    Assert-True (-not $credential.ContainsKey('Password')) 'VM passwords must not be returned'
    [IO.File]::WriteAllText($path, "administrator: 'testadmin'`nadminpassword=test-only-value")
    $warnings = @()
    $credential = Read-LabCredentials -Path $path -WarningVariable warnings -WarningAction SilentlyContinue
    Assert-True ($credential.UserName -eq 'testadmin' -and $warnings.Count -eq 1) 'Legacy password must be ignored with a warning'
    [IO.File]::WriteAllText($path, '')
    Assert-Throws { Read-LabCredentials -Path $path } 'must contain'
    [IO.File]::WriteAllText($path, "administrator=testadmin`nadministrator=other")
    Assert-Throws { Read-LabCredentials -Path $path } 'Duplicate'
    [IO.File]::WriteAllText($path, 'administrator=bad user')
    Assert-Throws { Read-LabCredentials -Path $path } 'valid Linux username'
    Assert-Throws { Read-LabCredentials -Path (Join-Path $directory 'missing') } 'Create .secret'

    $keyDirectory = Join-Path $directory '.ssh'
    $privatePath = Join-Path $keyDirectory 'kube-iaas_rsa'
    $publicPath = "$privatePath.pub"
    Assert-Throws { Read-LabSshPublicKey -Path $publicPath } 'generate-rsa-key'
    & "$PSScriptRoot\..\generate-rsa-key.ps1" -KeyDirectory $keyDirectory -NoPassphrase
    $publicKey = Read-LabSshPublicKey -Path $publicPath
    $fingerprint = & ssh-keygen -l -f $publicPath
    Assert-True ($fingerprint -match '^4096 .* \(RSA\)$') 'Generated key must be 4096-bit RSA'
    $derivedKey = & ssh-keygen -y -f $privatePath
    Assert-True (($derivedKey -split '\s+')[0..1] -join ' ' -eq $publicKey) 'Private and public keys do not match'
    $originalHash = (Get-FileHash -LiteralPath $privatePath).Hash
    & "$PSScriptRoot\..\generate-rsa-key.ps1" -KeyDirectory $keyDirectory -NoPassphrase
    Assert-True ((Get-FileHash -LiteralPath $privatePath).Hash -eq $originalHash) 'Rerun replaced the private key'
    if ($env:OS -eq 'Windows_NT') {
        $acl = Get-Acl -LiteralPath $privatePath
        $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User
        Assert-True ($acl.AreAccessRulesProtected -and @($acl.Access | Where-Object {
            $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]) -ne $owner
        }).Count -eq 0) 'Private key must be accessible only to its owner'
    }
    $publicText = [IO.File]::ReadAllText($publicPath)
    Remove-Item -LiteralPath $publicPath
    Assert-Throws { & "$PSScriptRoot\..\generate-rsa-key.ps1" -KeyDirectory $keyDirectory -NoPassphrase } 'Incomplete RSA key pair'
    [IO.File]::WriteAllText($publicPath, 'ssh-ed25519 AAAA')
    Assert-Throws { Read-LabSshPublicKey -Path $publicPath } 'OpenSSH RSA'
    [IO.File]::WriteAllText($publicPath, $publicText)

    $script:MockVm = [pscustomobject]@{
        name = 'mock-vm'
        tags = @{ project = 'kube-iaas' }
        location = $script:Location
        hardwareProfile = @{ vmSize = $script:VmSize }
        storageProfile = @{ imageReference = [pscustomobject]@{
            publisher = 'Canonical'; offer = 'ubuntu-24_04-lts'; sku = 'server'
            version = '24.04.202611170'; exactVersion = '24.04.202611170'
        } }
        provisioningState = 'Succeeded'
        osProfile = @{
            adminUsername = 'testadmin'
            linuxConfiguration = @{
                disablePasswordAuthentication = $true
                ssh = @{ publicKeys = @(@{ keyData = "$publicKey test-comment" }) }
            }
        }
    }
    $script:MockVms = @()
    $script:CreateArguments = @()
    $script:LatestImageVersion = '24.04.202611170'
    $script:ImageResolveCalls = 0
    $script:MockQuotas = @(
        [pscustomobject]@{ name = @{ value = 'cores' }; currentValue = 0; limit = 100 },
        [pscustomobject]@{ name = @{ value = 'standardDav6Family' }; currentValue = 0; limit = 4 },
        [pscustomobject]@{ name = @{ value = 'standardDASv5Family' }; currentValue = 0; limit = 1000 }
    )
    function Invoke-Az {
        param([string[]]$Arguments)
        switch ($Arguments[1]) {
            'image' {
                $script:ImageResolveCalls++
                return [pscustomobject]@{ name = $script:LatestImageVersion }
            }
            'list-skus' { return [pscustomobject]@{
                name = $script:VmSize; restrictions = @(); family = 'standardDav6Family'
                capabilities = @([pscustomobject]@{ name = 'vCPUs'; value = '2' })
            } }
            'list-usage' { return $script:MockQuotas }
            'list' { return $script:MockVms }
            'create' {
                $script:CreateArguments = $Arguments
                $script:MockVms = @($script:MockVm)
                return
            }
            default { throw 'Unexpected Azure call in SSH/quota test' }
        }
    }
    Assert-LabCapacity -RequiredNames @('worker-1', 'worker-2')
    Assert-Throws { Assert-LabCapacity -RequiredNames @('worker-1', 'worker-2', 'worker-3') } 'standardDav6Family'
    $script:MockQuotas[0].limit = 3
    Assert-Throws { Assert-LabCapacity -RequiredNames @('worker-1', 'worker-2') } 'cores'
    $script:MockQuotas[0].limit = 100
    $script:MockVms = @([pscustomobject]@{ name = 'worker-1' })
    Assert-LabCapacity -RequiredNames @('worker-1', 'worker-2', 'worker-3')
    $script:MockVms = @()
    $resolvedImage = Resolve-LabImage
    $script:LatestImageVersion = '24.04.202612010'
    $reference = $script:MockVm.storageProfile.imageReference
    $reference.version = 'latest'
    Assert-True ((Get-LabVmImage $script:MockVm) -eq $resolvedImage -and $script:ImageResolveCalls -eq 1) 'Workers must retain the control plane image without resolving a newer latest image'
    $script:LatestImageVersion = 'latest'
    Assert-Throws { Resolve-LabImage } 'resolve the latest Ubuntu image'
    $reference.exactVersion = ''
    Assert-Throws { Get-LabVmImage $script:MockVm } 'exact Ubuntu image version'
    $reference.version = '24.04.202611170'
    Assert-True ((Get-LabVmImage $script:MockVm) -eq $resolvedImage) 'Explicit versions must work when exactVersion is unavailable'
    Assert-Throws { New-LabVm -Name 'mock-vm' -AdminUser testadmin -SshPublicKey $publicKey -Image $script:Image } 'exact resolved image'
    New-LabVm -Name 'mock-vm' -PrivateIp '10.20.0.10' -AdminUser testadmin -SshPublicKey $publicKey -Image $resolvedImage
    Assert-True ($script:CreateArguments[$script:CreateArguments.IndexOf('--image') + 1] -eq $resolvedImage) 'VM must use the exact resolved image rather than latest'
    Assert-True ($script:CreateArguments[$script:CreateArguments.IndexOf('--authentication-type') + 1] -eq 'ssh') 'VM must use SSH authentication'
    Assert-True ($script:CreateArguments[$script:CreateArguments.IndexOf('--ssh-key-values') + 1] -eq $publicKey) 'VM must receive the generated public key'
    Assert-True ('--admin-password' -notin $script:CreateArguments) 'VM provisioning must not pass a password'
    $script:MockVms = @()
    $reference.version = '24.04.202612010'
    Assert-Throws {
        New-LabVm -Name 'mock-vm' -PrivateIp '10.20.0.10' -AdminUser testadmin -SshPublicKey $publicKey -Image $resolvedImage
    } 'different image than requested'
    $reference.version = '24.04.202611170'
    $script:CreateArguments = @()
    New-LabVm -Name 'mock-vm' -PrivateIp '10.20.0.10' -AdminUser testadmin -SshPublicKey $publicKey
    Assert-True ($script:CreateArguments.Count -eq 0) 'Compatible SSH VM must be reused'
    Assert-Throws { New-LabVm -Name 'mock-vm' -AdminUser other -SshPublicKey $publicKey } 'different administrator'
    Assert-Throws { New-LabVm -Name 'mock-vm' -AdminUser testadmin -SshPublicKey 'ssh-rsa different' } 'SSH public key'
    $script:MockVm.osProfile.linuxConfiguration.disablePasswordAuthentication = $false
    Assert-Throws { Assert-LabVm $script:MockVm } 'SSH-key-only'
    $script:MockVm.osProfile.linuxConfiguration.disablePasswordAuthentication = $true
    $script:MockVm.hardwareProfile.vmSize = 'Standard_D2as_v5'
    Assert-Throws { Assert-LabVm $script:MockVm } 'incompatible VM'
    $script:MockVm.hardwareProfile.vmSize = $script:VmSize

    foreach ($file in @('azure-common.ps1', 'connect-vm.ps1', 'init.json')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot "..\$file") -Destination (Join-Path $directory $file)
    }
    [IO.File]::WriteAllText($path, 'administrator=testadmin')
    $connection = @{ Vm = $script:MockVm; Arguments = @(); ExitCode = 0 }
    function az {
        $global:LASTEXITCODE = 0
        switch ($args[1]) {
            'show' { return ($connection.Vm | ConvertTo-Json -Depth 10 -Compress) }
            'list-ip-addresses' { return (ConvertTo-Json -Depth 10 -Compress -InputObject @(
                @{ virtualMachine = @{ network = @{
                    privateIpAddresses = @('10.20.0.10')
                    publicIpAddresses = @(@{ ipAddress = '198.51.100.1' })
                } } }
            )) }
            default { throw 'Unexpected Azure call in connection test' }
        }
    }
    function ssh {
        $connection.Arguments = @($args)
        $global:LASTEXITCODE = $connection.ExitCode
    }
    & (Join-Path $directory 'connect-vm.ps1') -VmName mock-vm
    Assert-True ($connection.Arguments[-1] -eq 'testadmin@10.20.0.10') 'SSH must target the VM private IP, not its public IP'
    Assert-True ($connection.Arguments[$connection.Arguments.IndexOf('-i') + 1] -eq $privatePath) 'SSH must use the generated private key'
    Assert-True ('PasswordAuthentication=no' -in $connection.Arguments -and
        'KbdInteractiveAuthentication=no' -in $connection.Arguments -and
        'IdentitiesOnly=yes' -in $connection.Arguments -and
        'StrictHostKeyChecking=ask' -in $connection.Arguments) 'SSH must enforce key authentication and host-key verification'
    $connection.ExitCode = 255
    Assert-Throws { & (Join-Path $directory 'connect-vm.ps1') -VmName mock-vm } 'SSH connection .* failed'
}
finally {
    foreach ($file in @('azure-common.ps1', 'connect-vm.ps1', 'init.json')) {
        $copy = Join-Path $directory $file
        if (Test-Path -LiteralPath $copy) { Remove-Item -LiteralPath $copy -Force }
    }
    foreach ($keyFile in @((Join-Path $directory '.ssh\kube-iaas_rsa'), (Join-Path $directory '.ssh\kube-iaas_rsa.pub'))) {
        if (Test-Path -LiteralPath $keyFile) { Remove-Item -LiteralPath $keyFile -Force }
    }
    $keyDirectory = Join-Path $directory '.ssh'
    if (Test-Path -LiteralPath $keyDirectory) { Remove-Item -LiteralPath $keyDirectory -Force }
    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $directory -Force
}

Assert-True (@(Get-LabWorkerNames 0).Count -eq 0) 'Control-plane-only deployment must not create workers'
Assert-True ((@(Get-LabWorkerNames 3) -join ',') -eq 'kube-worker-1,kube-worker-2,kube-worker-3') 'Worker counts above two must be supported'
Assert-True (@(Get-LabWorkerNames 244)[-1] -eq 'kube-worker-244') 'Subnet capacity boundary is incorrect'
Assert-Throws { Get-LabWorkerNames 245 } '244'

function Start-Sleep { param([int]$Seconds) }
function Invoke-Az {
    param([string[]]$Arguments)
    if ($Arguments[0] -eq 'vm' -and $Arguments[1] -eq 'get-instance-view') {
        return $script:VmView
    }
    return [pscustomobject]@{ provisioningState = $script:States.Dequeue() }
}
$script:States = [Collections.Generic.Queue[string]]::new()
foreach ($state in @('Creating', 'Updating', 'Succeeded')) { $script:States.Enqueue($state) }
Wait-LabExtension -VmName mock-vm
Assert-True ($script:States.Count -eq 0) 'Monitoring stopped before deployment completed'
$script:States.Enqueue('Failed')
Assert-Throws { Wait-LabExtension -VmName mock-vm } 'Bootstrap failed'
$script:States.Enqueue('Canceled')
Assert-Throws { Wait-LabExtension -VmName mock-vm } 'Bootstrap failed'
$script:States.Enqueue('Updating')
Assert-Throws { Wait-LabExtension -VmName mock-vm -TimeoutSeconds 0 } 'Timed out'

$vm = [pscustomobject]@{
    name = 'mock-vm'
    tags = @{ project = 'kube-iaas' }
    location = $script:Location
    hardwareProfile = @{ vmSize = $script:VmSize }
    storageProfile = @{ imageReference = @{ publisher = 'Canonical'; offer = 'ubuntu-24_04-lts' } }
    provisioningState = 'Updating'
    osProfile = @{ linuxConfiguration = @{ disablePasswordAuthentication = $true } }
}
$script:VmView = [pscustomobject]@{
    provisioningState = 'Succeeded'
    instanceView = @{
        statuses = @([pscustomobject]@{ code = 'PowerState/running' })
        extensions = @()
    }
}
Assert-LabVm $vm
$script:VmView.provisioningState = 'Failed'
Assert-Throws { Assert-LabVm $vm } 'not successfully provisioned'
$script:VmView.instanceView.extensions = @([pscustomobject]@{
    name = 'CustomScript'
    statuses = @([pscustomobject]@{ code = 'ProvisioningState/failed/0' })
})
Assert-LabVm $vm
Write-Output 'Passed: RSA generation/protection/reuse, SSH-only provisioning and identity checks, exact Ubuntu image pinning, SKU-family quotas, administrator parsing, worker scaling, deployment monitoring and VM state refresh.'
