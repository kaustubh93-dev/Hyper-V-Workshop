BeforeAll {
$source = Join-Path $PSScriptRoot '..\scripts\mslab-host.ps1'
$tokens = $null
$parseErrors = $null
$syntax = [System.Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$parseErrors)
foreach ($name in 'Request-WorkshopUpdateRestart', 'Set-Status', 'Set-LabGuestFeatures') {
    $definition = $syntax.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
    if ($definition) { Invoke-Expression $definition.Extent.Text }
}
}

Describe 'Host post-build maintenance' {
    It 'enforces nested virtualization and DC management tools after deployment' {
        $text = Get-Content $source -Raw
        $text | Should -Match 'function Set-LabGuestFeatures'
        $text | Should -Match 'ExposeVirtualizationExtensions \$true'
        $text | Should -Match 'RSAT-Hyper-V-Tools'
        $text | Should -Match 'RSAT-Clustering'
        $text | Should -Match '(?s)Set-LabGuestFeatures\s+Set-NodeStorageIp'
        $text | Should -Match '\[switch\]\$GuestFeaturesOnly'
    }

    It 'configures the host after guest creation and resumes maintenance without redeploying guests' {
        $text = Get-Content $source -Raw
        ($text -match '(?s)if \(-not \(Test-Path -LiteralPath \$maintenanceCheckpoint\)\) \{\s+Build-MSLabGuests\s+Set-WorkshopHostSettings\s+Set-Content[^\r\n]+-Value 0\s+\}\s+\$restartRequired = Install-WorkshopHostUpdates') | Should -Be $true
    }

    It 'persists the next reboot count before restarting' {
        $checkpoint = Join-Path $TestDrive 'maintenance.txt'
        Set-Content -LiteralPath $checkpoint -Value 0
        Mock Set-Status { }
        Mock Restart-Computer { (Get-Content -LiteralPath $checkpoint -Raw).Trim() | Should -Be '1' }

        Request-WorkshopUpdateRestart -Checkpoint $checkpoint

        Should -Invoke Restart-Computer -Times 1 -Exactly -Scope It
    }

    It 'stops after the reboot limit instead of starting a reboot loop' {
        $checkpoint = Join-Path $TestDrive 'limit.txt'
        Set-Content -LiteralPath $checkpoint -Value 3
        Mock Set-Status { }
        Mock Restart-Computer { throw 'Unexpected restart' }

        { Request-WorkshopUpdateRestart -Checkpoint $checkpoint } | Should -Throw '*reboot limit*'
        Should -Invoke Restart-Computer -Times 0 -Exactly -Scope It
    }
}