$scriptPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'New-HyperVKubernetesCluster.ps1'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw ($parseErrors | Out-String) }
foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($statement.Extent.Text))
    }
}

Describe 'Unattended Ubuntu configuration' {
    It 'Uses the requested hostname, DHCP, key-only SSH and a locked password' {
        $config = New-AutoinstallConfiguration -NodeName 'lab-worker03' `
            -Username 'kubeadmin' -PublicKey 'ssh-ed25519 AAAAtest example' | ConvertFrom-Json
        $config.autoinstall.identity.hostname | Should Be 'lab-worker03'
        $config.autoinstall.identity.password | Should Be '!'
        $config.autoinstall.ssh.'allow-pw' | Should Be $false
        $config.autoinstall.ssh.'authorized-keys'[0] | Should Be 'ssh-ed25519 AAAAtest example'
        $config.autoinstall.network.ethernets.primary.dhcp4 | Should Be $true
        $config.autoinstall.network.ethernets.primary.'dhcp-identifier' | Should Be 'mac'
    }

    It 'Powers off and marks the installed disk so the installer is not mistaken for the guest' {
        $config = New-AutoinstallConfiguration -NodeName 'lab-cp01' `
            -Username 'operator' -PublicKey 'ssh-ed25519 AAAAtest' | ConvertFrom-Json
        $config.autoinstall.shutdown | Should Be 'poweroff'
        $config.autoinstall.storage.swap.size | Should Be 0
        $config.autoinstall.kernel.package | Should Be 'linux-virtual'
        ($config.autoinstall.packages -contains 'linux-cloud-tools-virtual') | Should Be $true
        ($config.autoinstall.'late-commands' -contains 'touch /target/var/lib/hyperv-k8s-installed') | Should Be $true
        $config.autoinstall.'late-commands'[0] | Should Match 'operator ALL=\(ALL\) NOPASSWD:ALL'
    }
}

Describe 'Kubernetes network validation' {
    It 'Computes unsigned IPv4 boundaries, including high addresses' {
        $network = Get-IPv4Network '192.168.0.0/16'
        $network.Start | Should Be 3232235520
        $network.End | Should Be 3232301055
        (Get-IPv4Network '10.244.1.7/32').Start | Should Be 183763207
    }

    It 'Rejects malformed CIDRs and host bits in a network address' {
        { Get-IPv4Network '10.244.1.1/16' } | Should Throw
        { Get-IPv4Network '300.1.1.0/24' } | Should Throw
        { Get-IPv4Network '10.0.0.0/33' } | Should Throw
        { Get-IPv4Network 'not-a-network' } | Should Throw
        { Get-IPv4Network '10.0.0.0/0' } | Should Throw
    }
}

Describe 'Guest address uniqueness validation' {
    BeforeEach {
        $check = $ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.IfStatementAst] -and
            $_.Extent.Text -like '*Hyper-V reported duplicate guest IP addresses*'
        }
        $validateAddresses = [scriptblock]::Create($check.Extent.Text)
    }

    It 'Accepts distinct guest addresses without resolving the array Address method' {
        $nodes = @(
            [pscustomobject]@{ Address = '192.168.1.213' }
            [pscustomobject]@{ Address = '192.168.1.71' }
        )
        { . $validateAddresses } | Should Not Throw
    }

    It 'Rejects duplicate guest addresses' {
        $nodes = @(
            [pscustomobject]@{ Address = '192.168.1.213' }
            [pscustomobject]@{ Address = '192.168.1.213' }
        )
        { . $validateAddresses } | Should Throw 'Hyper-V reported duplicate guest IP addresses'
    }
}

Describe 'Native Windows process invocation' {
    It 'Preserves quoted arguments, trailing backslashes and multiline input' {
        $arguments = @('spaces in a path\', 'a"quoted"value', '', "two`nlines")
        $result = Invoke-NativeProcess -FilePath 'python.exe' -ArgumentList (
            @('-c', 'import json,sys; print(json.dumps([sys.argv[1:], sys.stdin.read()]))') + $arguments
        ) -InputText "line1`nline2"
        $decoded = ConvertFrom-Json $result.Output
        ($decoded[0] -join '|') | Should Be ($arguments -join '|')
        $decoded[1] | Should Be "line1`nline2"
    }

    It 'Propagates failures and captures diagnostic output' {
        { Invoke-NativeProcess -FilePath 'python.exe' -ArgumentList @(
            '-c', 'import sys; sys.stderr.write("specific failure"); sys.exit(7)'
        ) } | Should Throw 'specific failure'
        $result = Invoke-NativeProcess -FilePath 'python.exe' -ArgumentList @(
            '-c', 'import sys; sys.exit(8)'
        ) -AllowFailure
        $result.ExitCode | Should Be 8
    }
}
