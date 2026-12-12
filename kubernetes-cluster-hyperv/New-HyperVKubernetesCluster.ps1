#Requires -Version 5.1
#Requires -RunAsAdministrator
#Requires -Modules Hyper-V
<#
.SYNOPSIS
Creates an unattended Ubuntu Kubernetes lab on local Hyper-V, without WSL.
.EXAMPLE
.\New-HyperVKubernetesCluster.ps1 -SwitchName 'External' -WorkerCount 2 `
    -SshPrivateKeyPath "$env:USERPROFILE\.ssh\id_ed25519" `
    -PythonPath '.\.venv\Scripts\python.exe'
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$SwitchName,

    [ValidateRange(1, 32)]
    [int]$WorkerCount = 1,

    [ValidatePattern('^[a-z][a-z0-9-]{0,29}[a-z0-9]$')]
    [string]$ClusterName = 'k8s',

    [string]$IsoPath = 'C:\ISO\ubuntu-24.04.2-live-server-amd64.iso',
    [string]$StorageRoot = "$env:ProgramData\HyperV\Kubernetes",
    [string]$PythonPath = 'python.exe',
    [string]$SshPrivateKeyPath = "$env:USERPROFILE\.ssh\id_ed25519",

    [ValidatePattern('^[a-z][a-z0-9_-]{0,30}$')]
    [string]$AdminUsername = 'kubeadmin',

    [ValidateRange(2, 64)]
    [int]$ControlPlaneCpuCount = 2,
    [ValidateRange(1, 64)]
    [int]$WorkerCpuCount = 2,
    [ValidateRange(2, 256)]
    [int]$ControlPlaneMemoryGB = 4,
    [ValidateRange(2, 256)]
    [int]$WorkerMemoryGB = 4,
    [ValidateRange(25, 2048)]
    [int]$ControlPlaneDiskGB = 60,
    [ValidateRange(25, 2048)]
    [int]$WorkerDiskGB = 40,

    [ValidatePattern('^v1\.[0-9]{2}$')]
    [string]$KubernetesMinor = 'v1.35',
    [ValidatePattern('^v[0-9]+\.[0-9]+\.[0-9]+$')]
    [string]$CalicoVersion = 'v3.33.1',
    [string]$PodCidr = '10.244.0.0/16',
    [string]$ServiceCidr = '10.96.0.0/12',

    [ValidateRange(10, 180)]
    [int]$InstallTimeoutMinutes = 45,
    [ValidateRange(2, 60)]
    [int]$SshTimeoutMinutes = 10,
    [ValidatePattern('^[a-fA-F0-9]{64}$')]
    [string]$ExpectedIsoSha256
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-NativeProcess {
    param(
        [string]$FilePath,
        [string[]]$ArgumentList,
        [string]$InputText = '',
        [switch]$AllowFailure
    )
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $FilePath
    # ProcessStartInfo.ArgumentList is unavailable in Windows PowerShell 5.1.
    $quoted = foreach ($argument in $ArgumentList) {
        '"' + (($argument -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
    }
    $startInfo.Arguments = $quoted -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo
    try {
        [void]$process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.StandardInput.Write($InputText)
        $process.StandardInput.Close()
        $process.WaitForExit()
        $result = [pscustomobject]@{
            ExitCode = $process.ExitCode
            Output = $stdout.GetAwaiter().GetResult()
            ErrorOutput = $stderr.GetAwaiter().GetResult()
        }
        if ($result.ExitCode -ne 0 -and -not $AllowFailure) {
            # Do not echo arguments: SSH join settings contain a short-lived token.
            throw "$FilePath exited with code $($result.ExitCode).`n$($result.Output)`n$($result.ErrorOutput)"
        }
        return $result
    }
    finally {
        $process.Dispose()
    }
}

function Write-Utf8File {
    param([string]$Path, [string]$Content)
    [IO.File]::WriteAllText($Path, $Content.Replace("`r`n", "`n"), (New-Object Text.UTF8Encoding($false)))
}

function Get-IPv4Network {
    param([string]$Cidr)
    if ($Cidr -notmatch '^(\d{1,3}\.){3}\d{1,3}/(\d{1,2})$') {
        throw "Invalid IPv4 CIDR: $Cidr"
    }
    $parts = $Cidr.Split('/')
    $octets = @($parts[0].Split('.') | ForEach-Object { [int]$_ })
    $prefix = [int]$parts[1]
    if (@($octets | Where-Object { $_ -gt 255 }).Count -gt 0 -or $prefix -lt 1 -or $prefix -gt 32) {
        throw "Invalid IPv4 CIDR: $Cidr"
    }
    [long]$address = 0
    foreach ($octet in $octets) { $address = ($address -shl 8) -bor $octet }
    [long]$size = [long][Math]::Pow(2, (32 - $prefix))
    [long]$start = $address - ($address % $size)
    if ($address -ne $start) { throw "CIDR must use its network address: $Cidr" }
    [pscustomobject]@{ Start = $start; End = $start + $size - 1; Prefix = $prefix }
}

function New-AutoinstallConfiguration {
    param([string]$NodeName, [string]$Username, [string]$PublicKey)
    @{
        autoinstall = @{
            version = 1
            'refresh-installer' = @{ update = $false }
            locale = 'en_US.UTF-8'
            keyboard = @{ layout = 'us' }
            identity = @{ hostname = $NodeName; username = $Username; password = '!' }
            ssh = @{ 'install-server' = $true; 'allow-pw' = $false; 'authorized-keys' = @($PublicKey) }
            network = @{
                version = 2
                ethernets = @{
                    primary = @{
                        match = @{ name = 'e*' }
                        dhcp4 = $true
                        dhcp6 = $false
                        'dhcp-identifier' = 'mac'
                    }
                }
            }
            storage = @{ layout = @{ name = 'direct' }; swap = @{ size = 0 } }
            kernel = @{ package = 'linux-virtual' }
            packages = @('linux-cloud-tools-virtual', 'linux-tools-virtual', 'python3')
            'late-commands' = @(
                "printf '%s\n' '$Username ALL=(ALL) NOPASSWD:ALL' > /target/etc/sudoers.d/90-k8s-admin",
                'chmod 0440 /target/etc/sudoers.d/90-k8s-admin',
                'touch /target/var/lib/hyperv-k8s-installed'
            )
            shutdown = 'poweroff'
        }
    } | ConvertTo-Json -Depth 12
}

function Invoke-NodeCommand {
    param(
        [string]$NodeName,
        [string]$Address,
        [string]$Command,
        [string]$InputText = '',
        [switch]$AllowFailure
    )
    $arguments = @(
        '-i', $SshPrivateKeyPath,
        '-o', 'BatchMode=yes',
        '-o', 'IdentitiesOnly=yes',
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', "UserKnownHostsFile=$script:KnownHostsPath",
        '-o', "HostKeyAlias=$NodeName",
        '-o', 'ConnectTimeout=5',
        '-o', 'ConnectionAttempts=1',
        '-o', 'ServerAliveInterval=15',
        '-o', 'ServerAliveCountMax=4',
        "$AdminUsername@$Address", $Command
    )
    Invoke-NativeProcess -FilePath $script:SshExe -ArgumentList $arguments `
        -InputText $InputText -AllowFailure:$AllowFailure
}

function Wait-NodeSsh {
    param([string]$NodeName)
    $deadline = (Get-Date).AddMinutes($SshTimeoutMinutes)
    $lastError = 'Hyper-V has not reported a routable IPv4 address.'
    while ((Get-Date) -lt $deadline) {
        if ((Get-VM -Name $NodeName).State -ne 'Running') {
            throw "$NodeName stopped before SSH became available. Inspect its VM console."
        }
        $addresses = @(
            Get-VMNetworkAdapter -VMName $NodeName |
                Select-Object -ExpandProperty IPAddresses |
                Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' -and $_ -notmatch '^(169\.254\.|127\.|0\.)' }
        )
        foreach ($address in $addresses) {
            $probe = Invoke-NodeCommand -NodeName $NodeName -Address $address `
                -Command 'test -f /var/lib/hyperv-k8s-installed && sudo -n true' -AllowFailure
            if ($probe.ExitCode -eq 0) { return $address }
            $lastError = $probe.ErrorOutput + $probe.Output
            Write-Verbose "SSH not ready for ${NodeName}: $lastError"
        }
        Start-Sleep -Seconds 10
    }
    throw "SSH timed out for ${NodeName}: $lastError"
}

$IsoPath = (Resolve-Path -LiteralPath $IsoPath).ProviderPath
$SshPrivateKeyPath = (Resolve-Path -LiteralPath $SshPrivateKeyPath).ProviderPath
$publicKeyPath = "$SshPrivateKeyPath.pub"
$publicKey = (Get-Content -LiteralPath $publicKeyPath -Raw).Trim()
if ($publicKey -notmatch '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/]+={0,3}( [^\r\n]*)?$') {
    throw "Expected one OpenSSH public key in $publicKeyPath."
}
if ($AdminUsername -eq 'root') { throw 'Use a non-root administrator username.' }
$pythonExe = (Get-Command $PythonPath -CommandType Application -ErrorAction Stop).Source
$script:SshExe = (Get-Command 'ssh.exe' -CommandType Application -ErrorAction Stop).Source
[void](Invoke-NativeProcess -FilePath $pythonExe -ArgumentList @('-c',
    'import sys, pycdlib; assert sys.version_info >= (3, 10), "Python 3.10+ is required"'))
$vmSwitch = Get-VMSwitch -Name $SwitchName -ErrorAction Stop
if ($vmSwitch.SwitchType -eq 'Private') {
    throw 'A Private switch cannot provide host-to-guest SSH. Use an External or correctly routed Internal switch.'
}
$podNetwork = Get-IPv4Network $PodCidr
$serviceNetwork = Get-IPv4Network $ServiceCidr
if ($podNetwork.Prefix -gt 24) { throw 'Kubeadm requires a pod CIDR of /24 or larger for its default node allocation.' }
if ([Math]::Pow(2, (24 - $podNetwork.Prefix)) -lt ($WorkerCount + 1)) {
    throw 'PodCidr does not contain enough /24 subnets for every control-plane and worker node.'
}
if ($serviceNetwork.Prefix -gt 28) { throw 'ServiceCidr must be /28 or larger.' }
if ($podNetwork.Start -le $serviceNetwork.End -and $serviceNetwork.Start -le $podNetwork.End) {
    throw 'PodCidr and ServiceCidr must not overlap.'
}
if ($ExpectedIsoSha256) {
    if ((Get-FileHash -LiteralPath $IsoPath -Algorithm SHA256).Hash -ne $ExpectedIsoSha256) {
        throw 'The Ubuntu ISO SHA256 does not match ExpectedIsoSha256.'
    }
}
else {
    Write-Warning 'ISO authenticity was not checked. Supply ExpectedIsoSha256 from a verified Ubuntu checksum.'
}
$clusterPath = Join-Path ([IO.Path]::GetFullPath($StorageRoot)) $ClusterName
if (Test-Path -LiteralPath $clusterPath) {
    throw "Cluster output already exists: $clusterPath. This script creates a fresh cluster; it does not resume or scale one."
}
$nodes = @(
    [pscustomobject]@{
        Name = "$ClusterName-cp01"; Role = 'control-plane'
        Cpu = $ControlPlaneCpuCount; MemoryGB = $ControlPlaneMemoryGB; DiskGB = $ControlPlaneDiskGB
        Address = ''; MacAddress = ''; Iso = ''; Disk = ''
    }
    for ($index = 1; $index -le $WorkerCount; $index++) {
        [pscustomobject]@{
            Name = '{0}-worker{1:d2}' -f $ClusterName, $index; Role = 'worker'
            Cpu = $WorkerCpuCount; MemoryGB = $WorkerMemoryGB; DiskGB = $WorkerDiskGB
            Address = ''; MacAddress = ''; Iso = ''; Disk = ''
        }
    }
)
$existingVMs = @(Get-VM | Select-Object -ExpandProperty Name)
foreach ($node in $nodes) {
    if ($existingVMs -contains $node.Name) { throw "A VM named $($node.Name) already exists." }
}
$memoryNeeded = ([long]$ControlPlaneMemoryGB + [long]$WorkerCount * $WorkerMemoryGB) * 1GB
$freeMemory = [long](Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB
if ($freeMemory -lt ($memoryNeeded + 2GB)) {
    throw "Insufficient free RAM: guests need $([Math]::Round($memoryNeeded / 1GB, 1)) GiB plus 2 GiB reserved for the host."
}
$isoBuilder = Join-Path $PSScriptRoot 'New-AutoinstallIso.py'
$guestScriptPath = Join-Path $PSScriptRoot 'Initialize-KubernetesNode.sh'
foreach ($required in @($isoBuilder, $guestScriptPath)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "Missing helper: $required" }
}
if (-not $PSCmdlet.ShouldProcess(
    "$ClusterName on local Hyper-V switch $SwitchName",
    "Create, install, and bootstrap 1 control-plane and $WorkerCount worker VM(s)"
)) { return }

[void](New-Item -ItemType Directory -Path $clusterPath)
# Kubeconfig is cluster-admin material. Limit all output to this user, SYSTEM, and local administrators.
$acl = New-Object Security.AccessControl.DirectorySecurity
$acl.SetAccessRuleProtection($true, $false)
$currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
foreach ($sid in @($currentSid, [Security.Principal.SecurityIdentifier]'S-1-5-18',
    [Security.Principal.SecurityIdentifier]'S-1-5-32-544')) {
    $rule = New-Object Security.AccessControl.FileSystemAccessRule(
        $sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    [void]$acl.AddAccessRule($rule)
}
Set-Acl -LiteralPath $clusterPath -AclObject $acl
$script:KnownHostsPath = Join-Path $clusterPath 'known_hosts'
$guestScript = (Get-Content -LiteralPath $guestScriptPath -Raw).Replace("`r`n", "`n")
$inventoryPath = Join-Path $clusterPath 'nodes.json'
$usedMacs = @(Get-VM | Get-VMNetworkAdapter | Select-Object -ExpandProperty MacAddress)

foreach ($node in $nodes) {
    Write-Host "Preparing unattended ISO for $($node.Name)..."
    $node.Iso = Join-Path $clusterPath "$($node.Name).iso"
    $node.Disk = Join-Path $clusterPath "$($node.Name).vhdx"
    do { $node.MacAddress = '02' + [guid]::NewGuid().ToString('N').Substring(0, 10) }
    while ($usedMacs -contains $node.MacAddress)
    $usedMacs += $node.MacAddress
    $configurationPath = Join-Path $clusterPath "$($node.Name)-autoinstall.json"
    Write-Utf8File -Path $configurationPath -Content (
        New-AutoinstallConfiguration -NodeName $node.Name -Username $AdminUsername -PublicKey $publicKey)
    [void](Invoke-NativeProcess -FilePath $pythonExe -ArgumentList @(
        $isoBuilder, '--source', $IsoPath, '--destination', $node.Iso,
        '--configuration', $configurationPath))
}
Write-Utf8File -Path $inventoryPath -Content (ConvertTo-Json -InputObject $nodes -Depth 5)

foreach ($node in $nodes) {
    Write-Host "Creating $($node.Name)..."
    $vm = New-VM -Name $node.Name -Generation 2 -Path $clusterPath `
        -MemoryStartupBytes ([long]$node.MemoryGB * 1GB) -SwitchName $SwitchName `
        -NewVHDPath $node.Disk -NewVHDSizeBytes ([long]$node.DiskGB * 1GB)
    Set-VMMemory -VM $vm -DynamicMemoryEnabled $false
    Set-VMProcessor -VM $vm -Count $node.Cpu
    Set-VM -VM $vm -AutomaticStartAction Nothing -AutomaticStopAction ShutDown -CheckpointType Disabled
    Set-VMNetworkAdapter -VMName $node.Name -StaticMacAddress $node.MacAddress
    $dvd = Add-VMDvdDrive -VMName $node.Name -Path $node.Iso -Passthru
    Set-VMFirmware -VM $vm -EnableSecureBoot On -SecureBootTemplate MicrosoftUEFICertificateAuthority `
        -FirstBootDevice $dvd
}
Write-Host 'Starting unattended installations. Each VM powers off when installation finishes.'
$installDeadline = (Get-Date).AddMinutes($InstallTimeoutMinutes)
foreach ($node in $nodes) { Start-VM -Name $node.Name }
foreach ($node in $nodes) {
    while ((Get-VM -Name $node.Name).State -ne 'Off') {
        $state = (Get-VM -Name $node.Name).State
        if ($state -ne 'Running' -and $state -ne 'Stopping') {
            throw "$($node.Name) entered unexpected state $state. Inspect its VM console."
        }
        if ((Get-Date) -gt $installDeadline) {
            throw "Installation timed out for $($node.Name). Inspect /var/log/installer using its VM console."
        }
        Start-Sleep -Seconds 10
    }
    Set-VMDvdDrive -VMName $node.Name -Path $null
    $disk = Get-VMHardDiskDrive -VMName $node.Name
    Set-VMFirmware -VMName $node.Name -FirstBootDevice $disk
    Start-VM -Name $node.Name
}
foreach ($node in $nodes) {
    Write-Host "Discovering installed guest $($node.Name) through Hyper-V integration services..."
    $node.Address = Wait-NodeSsh -NodeName $node.Name
    Write-Utf8File -Path $inventoryPath -Content (ConvertTo-Json -InputObject $nodes -Depth 5)
    $guestAddress = Get-IPv4Network "$($node.Address)/32"
    foreach ($network in @($podNetwork, $serviceNetwork)) {
        if ($guestAddress.Start -ge $network.Start -and $guestAddress.End -le $network.End) {
            throw "Guest address $($node.Address) overlaps PodCidr or ServiceCidr. Use non-overlapping cluster networks."
        }
    }
}
if (@($nodes | Select-Object -ExpandProperty Address -Unique).Count -ne $nodes.Count) {
    throw 'Hyper-V reported duplicate guest IP addresses. Check DHCP and VM networking.'
}

$controlPlane = $nodes[0]
Write-Host 'Preparing the control-plane runtime and Kubernetes packages...'
[void](Invoke-NodeCommand -NodeName $controlPlane.Name -Address $controlPlane.Address `
    -Command "sudo -n timeout 1800 bash -s -- prepare $KubernetesMinor" -InputText $guestScript)
$packageResult = Invoke-NodeCommand -NodeName $controlPlane.Name -Address $controlPlane.Address `
    -Command 'dpkg-query -W -f=''${Version}'' kubeadm'
$packageVersion = $packageResult.Output.Trim()
if ($packageVersion -notmatch '^[0-9]+\.[0-9]+\.[0-9]+-[0-9.]+$') {
    throw "Unexpected Kubernetes package version: $packageVersion"
}
foreach ($node in @($nodes | Where-Object Role -eq 'worker')) {
    Write-Host "Preparing worker $($node.Name) with Kubernetes package $packageVersion..."
    [void](Invoke-NodeCommand -NodeName $node.Name -Address $node.Address `
        -Command "sudo -n timeout 1800 bash -s -- prepare $KubernetesMinor $packageVersion" -InputText $guestScript)
}
Write-Host "Initializing the Kubernetes API at $($controlPlane.Address):6443..."
[void](Invoke-NodeCommand -NodeName $controlPlane.Name -Address $controlPlane.Address `
    -Command "sudo -n timeout 1800 bash -s -- init $($controlPlane.Address) $PodCidr $ServiceCidr $CalicoVersion" `
    -InputText $guestScript)
$joinResult = Invoke-NodeCommand -NodeName $controlPlane.Name -Address $controlPlane.Address `
    -Command 'sudo -n kubeadm token create --ttl 30m --print-join-command'
if ($joinResult.Output.Trim() -notmatch '^kubeadm join ([0-9.]+:6443) --token ([a-z0-9]{6}\.[a-z0-9]{16}) --discovery-token-ca-cert-hash (sha256:[a-f0-9]{64})$') {
    throw 'kubeadm returned an unexpected join command.'
}
$joinSettings = "$($Matches[1]) $($Matches[2]) $($Matches[3])"
try {
    foreach ($node in @($nodes | Where-Object Role -eq 'worker')) {
        Write-Host "Joining worker $($node.Name)..."
        [void](Invoke-NodeCommand -NodeName $node.Name -Address $node.Address `
            -Command "sudo -n timeout 900 bash -s -- join '$joinSettings'" -InputText $guestScript)
    }
}
finally {
    $tokenId = $joinSettings.Split(' ')[1].Split('.')[0]
    [void](Invoke-NodeCommand -NodeName $controlPlane.Name -Address $controlPlane.Address `
        -Command "sudo -n kubeadm token delete $tokenId")
    $joinSettings = $null
}
Write-Host 'Verifying exact node count, node readiness, Calico, and CoreDNS...'
$workerNames = (@($nodes | Where-Object Role -eq 'worker' | Select-Object -ExpandProperty Name) -join ' ')
$verification = Invoke-NodeCommand -NodeName $controlPlane.Name -Address $controlPlane.Address `
    -Command "sudo -n timeout 1500 bash -s -- verify $($nodes.Count) $workerNames" -InputText $guestScript
Write-Host $verification.Output
$kubeconfig = Invoke-NodeCommand -NodeName $controlPlane.Name -Address $controlPlane.Address `
    -Command 'sudo -n cat /etc/kubernetes/admin.conf'
$kubeconfigPath = Join-Path $clusterPath 'admin.conf'
Write-Utf8File -Path $kubeconfigPath -Content $kubeconfig.Output
Write-Host "Cluster ready. Inventory: $inventoryPath"
Write-Host "Cluster-admin kubeconfig: $kubeconfigPath"
Write-Host 'Reserve the VM MAC/IP pairs in DHCP before using this lab long-term.'
$nodes | Select-Object Name, Role, Address, MacAddress, Cpu, MemoryGB, DiskGB
