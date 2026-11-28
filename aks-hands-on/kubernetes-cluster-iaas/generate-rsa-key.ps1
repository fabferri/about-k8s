#requires -Version 7.3
<#
.SYNOPSIS
    Generate the lab's 4096-bit RSA SSH key pair without overwriting existing keys.
.DESCRIPTION
    Uses OpenSSH ssh-keygen and restricts the key directory and private key to
    the current user. Prompts for a key passphrase unless -NoPassphrase is chosen.
    Existing complete RSA key pairs are reused; incomplete pairs are rejected.
.PARAMETER KeyDirectory
    Dedicated .ssh directory. Defaults to .ssh in the project root.
.PARAMETER NoPassphrase
    Explicitly create an unencrypted private key for unattended use.
.EXAMPLE
    .\generate-rsa-key.ps1
#>
[CmdletBinding()]
param(
    [string]$KeyDirectory = (Join-Path $PSScriptRoot '.ssh'),
    [switch]$NoPassphrase
)
. "$PSScriptRoot\azure-common.ps1"
$null = Get-Command ssh-keygen -ErrorAction Stop
$KeyDirectory = [IO.Path]::GetFullPath($KeyDirectory)
if ([IO.Path]::GetFileName($KeyDirectory.TrimEnd('\', '/')) -ne '.ssh') {
    throw 'Use a dedicated directory named .ssh for the RSA keys'
}
$privatePath = Join-Path $KeyDirectory 'kube-iaas_rsa'
$publicPath = "$privatePath.pub"
$privateExists = Test-Path -LiteralPath $privatePath -PathType Leaf
$publicExists = Test-Path -LiteralPath $publicPath -PathType Leaf
if ($privateExists -ne $publicExists) {
    throw 'Incomplete RSA key pair found; restore the matching pair before continuing. Nothing was overwritten.'
}
$null = New-Item -ItemType Directory -Path $KeyDirectory -Force
Protect-LabSshPath -Path $KeyDirectory
if (-not $privateExists) {
    $PSNativeCommandArgumentPassing = 'Standard'
    $arguments = @('-t', 'rsa', '-b', '4096', '-f', $privatePath, '-C', 'kube-iaas')
    if ($NoPassphrase) { $arguments += @('-N', '') }
    & ssh-keygen @arguments
    if ($LASTEXITCODE -ne 0) { throw 'RSA key generation failed; inspect any partial key files before retrying' }
}
$null = Read-LabSshPublicKey -Path $publicPath
Protect-LabSshPath -Path $privatePath
Write-Host "RSA keys ready. Private key: $privatePath; public key: $publicPath"
