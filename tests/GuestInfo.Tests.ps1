$root = Split-Path $PSScriptRoot -Parent
$source = Join-Path $root 'scripts\mslab-host.ps1'
$tokens = $null
$parseErrors = $null
$syntax = [System.Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$parseErrors)
$factory = $syntax.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-WorkshopDisplayScript' }, $true)
if ($factory) { Invoke-Expression $factory.Extent.Text }
$installer = $syntax.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Install-WorkshopGuestInfo' }, $true)
if ($installer) { Invoke-Expression $installer.Extent.Text }

Describe 'Workshop guest identification' {
    It 'provides a self-contained display script without requiring BGInfo or external downloads' {
        $display = Get-WorkshopDisplayScript
        $display | Should Not BeNullOrEmpty
        $display | Should Not Match 'Invoke-WebRequest|DownloadString|Bginfo64.exe'
        $displayErrors = $null
        [System.Management.Automation.Language.Parser]::ParseInput($display, [ref]$tokens, [ref]$displayErrors) | Out-Null
        @($displayErrors).Count | Should Be 0
    }

    It 'shows the owning host and guest identity with current operating system and networking details' {
        $display = Get-WorkshopDisplayScript
        $display | Should Match 'Azure host'
        $display | Should Match 'Guest VM'
        $display | Should Match 'Get-NetIPAddress'
        $display | Should Match 'Win32_OperatingSystem'
        $display | Should Match 'Win32_ComputerSystem'
        $display | Should Match 'Domain'
    }

    It 'supports a console-only path that does not change wallpaper' {
        $display = Get-WorkshopDisplayScript
        $display | Should Match '\[switch\]\$BannerOnly'
        $display | Should Match 'if \(\$BannerOnly\)'
        $display | Should Match 'InstallationType.*Server Core'
    }

    It 'runs guest identification after storage configuration and before the final VM restart' {
        $text = Get-Content $source -Raw
        $text | Should Match '(?s)    Set-NodeStorageIp\r?\n    Set-LabGuestInfo\r?\n    Set-LabVmPolicy'
    }

    It 'offers an existing-lab refresh path before staging or rebuilding MSLab' {
        $text = Get-Content $source -Raw
        $text | Should Match '\[switch\]\$GuestInfoOnly'
        $text.IndexOf('if ($GuestInfoOnly)') | Should BeLessThan $text.IndexOf('if (-not $Run)')
    }

    It 'refreshes identification without deploying or restarting guest VMs' {
        $refresh = $syntax.Find({ param($node) $node -is [System.Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -eq '$GuestInfoOnly' }, $true)
        $refresh.Extent.Text | Should Match 'Set-LabGuestInfo'
        $refresh.Extent.Text | Should Match 'return'
        $refresh.Extent.Text | Should Not Match 'Invoke-MSLabStep|Start-ScheduledTask|Set-LabVmPolicy'
    }
}

Describe 'Workshop display values' {
    BeforeEach {
        Mock Get-Content { '{"AzureHost":"BLR-HOST-3","GuestName":"MSLab-Node1","Role":"S2D node"}' }
        Mock Get-CimInstance {
            param($ClassName)
            if ($ClassName -eq 'Win32_ComputerSystem') {
                [pscustomobject]@{ Domain = 'corp.contoso.com'; NumberOfLogicalProcessors = 2; TotalPhysicalMemory = 5GB }
            }
            else { [pscustomobject]@{ Caption = 'Windows Server 2025'; BuildNumber = '26100' } }
        }
        Mock Get-NetIPAddress {
            [pscustomobject]@{ InterfaceAlias = 'Storage1'; IPAddress = '10.10.1.1'; PrefixLength = 24 }
            [pscustomobject]@{ InterfaceAlias = 'Loopback'; IPAddress = '127.0.0.1'; PrefixLength = 8 }
        }
    }

    It 'formats guest metadata and current machine values without including credentials' {
        $display = Get-WorkshopDisplayScript
        $displaySyntax = [System.Management.Automation.Language.Parser]::ParseInput($display, [ref]$tokens, [ref]$parseErrors)
        $details = $displaySyntax.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-WorkshopDetails' }, $true)
        $detailsFile = Join-Path $TestDrive 'details.ps1'
        Set-Content $detailsFile $details.Extent.Text
        . $detailsFile
        $text = (Get-WorkshopDetails) -join "`n"

        $text | Should Match 'Azure host : BLR-HOST-3'
        $text | Should Match 'Guest VM   : MSLab-Node1'
        $text | Should Match 'corp.contoso.com'
        $text | Should Match '2 vCPU / 5 GB'
        $text | Should Match 'Storage1 : 10.10.1.1/24'
        $text | Should Not Match '127.0.0.1|Password|Credential'
    }

    It 'prints a console banner without invoking desktop APIs' {
        $displayFile = Join-Path $TestDrive 'display.ps1'
        Set-Content $displayFile (Get-WorkshopDisplayScript)
        Mock Write-Host { }
        Mock Get-ItemProperty { throw 'Desktop detection must not run in banner-only mode.' }
        Mock Add-Type { throw 'Desktop assemblies must not load in banner-only mode.' }
        $originalTitle = $Host.UI.RawUI.WindowTitle
        try {
            & $displayFile -BannerOnly

            Assert-MockCalled Write-Host -Times 1 -Exactly -ParameterFilter { $Object -match 'Azure host : BLR-HOST-3' }
            Assert-MockCalled Get-ItemProperty -Times 0 -Exactly
            Assert-MockCalled Add-Type -Times 0 -Exactly
        }
        finally { $Host.UI.RawUI.WindowTitle = $originalTitle }
    }

    It 'does not render a wallpaper on Server Core' {
        $displayFile = Join-Path $TestDrive 'core-display.ps1'
        Set-Content $displayFile (Get-WorkshopDisplayScript)
        Mock Get-ItemProperty { [pscustomobject]@{ InstallationType = 'Server Core' } }
        Mock Add-Type { throw 'Desktop assemblies must not load on Server Core.' }

        & $displayFile

        Assert-MockCalled Get-ItemProperty -Times 1 -Exactly
        Assert-MockCalled Add-Type -Times 0 -Exactly
    }
}

Describe 'Workshop guest installation' {
    It 'preserves existing profile content and registers a single banner across repeated installations' {
        $originalProgramData = $env:ProgramData
        $profileFile = Join-Path $TestDrive 'profile.ps1'
        Set-Content $profileFile 'Write-Host existing-profile'
        Mock Join-Path { $profileFile } -ParameterFilter { $Path -eq $PSHOME -and $ChildPath -eq 'profile.ps1' }
        Mock Set-Acl { }
        Mock New-ItemProperty { }
        $payload = @{
            Identity = @{ AzureHost = 'BLR-HOST-3'; GuestName = 'MSLab-DC'; Role = 'Domain controller' }
            Script = Get-WorkshopDisplayScript
        }
        try {
            $env:ProgramData = Join-Path $TestDrive 'ProgramData'
            Install-WorkshopGuestInfo -Payload $payload | Out-Null
            Install-WorkshopGuestInfo -Payload $payload | Out-Null

            $profile = Get-Content $profileFile -Raw
            $profile | Should Match 'existing-profile'
            ([regex]::Matches($profile, '-BannerOnly')).Count | Should Be 1
            $identity = Get-Content (Join-Path $env:ProgramData 'Workshop\identity.json') -Raw | ConvertFrom-Json
            $identity.AzureHost | Should Be 'BLR-HOST-3'
            Assert-MockCalled Set-Acl -Times 2 -Exactly
            Assert-MockCalled New-ItemProperty -Times 2 -Exactly -ParameterFilter {
                $Name -eq 'WorkshopGuestInfo' -and $Value -match '-NoProfile.*display.ps1'
            }
        }
        finally { $env:ProgramData = $originalProgramData }
    }
}