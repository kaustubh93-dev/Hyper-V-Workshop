#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Hydrates and deploys an MSLab environment (DC, Server 2025 parent disks, nodes) on a lab Hyper-V host.
.DESCRIPTION
    Without -Run (e.g. via Azure Run Command) it stages itself to C:\MSLabSetup and starts a SYSTEM
    scheduled task, then returns. The task (also triggered at startup, so it survives the Hyper-V reboot)
    waits for the 'InternalNAT' switch from setup-host.ps1, downloads MSLab and the Server 2025 evaluation
    ISO, writes LabConfig.ps1 and runs 1_Prereq, 2_CreateParentDisks and Deploy unattended.
    Progress: C:\MSLabSetup\status.txt and C:\MSLabSetup\mslab-host.log.
#>
[CmdletBinding()]
param(
    [string]$IsoUrl = 'https://software-static.download.prss.microsoft.com/dbazure/888969d5-f34g-4e03-ac9d-1f9786c66749/26100.1742.240906-0331.ge_release_svc_refresh_SERVER_EVAL_x64FRE_en-us.iso',
    [ValidateRange(0, 6)]
    [int]$NodeCount = 3,
    [ValidateRange(2, 16)]
    [int]$NodeMemoryGB = 5,
    [ValidateLength(8, 64)]
    [string]$AdminPassword = 'LS1setup!',
    [switch]$GuestInfoOnly,
    [switch]$GuestFeaturesOnly,
    [switch]$Run
)

$ErrorActionPreference = 'Stop'
$stage = 'C:\MSLabSetup'
$labRoot = 'V:\MSLab'
$isoDir = 'V:\ISO\Server2025'
$taskName = 'MSLabSetup'
$statusFile = Join-Path $stage 'status.txt'
$maintenanceCheckpoint = Join-Path $stage 'host-maintenance.txt'

function Set-Status([string]$Message) {
    $line = "$(Get-Date -Format o) $Message"
    Add-Content -Path $statusFile -Value $line
    Write-Output $line
}

function Get-RemoteFile([string]$Uri, [string]$Destination) {
    & curl.exe --fail --location --retry 3 --silent --show-error --output "$Destination.partial" $Uri
    if ($LASTEXITCODE -ne 0) { throw "Download failed ($LASTEXITCODE): $Uri" }
    Move-Item -Path "$Destination.partial" -Destination $Destination -Force
}

function Invoke-MSLabStep([string]$Script) {
    Set-Status "RUNNING $Script"
    $proc = Start-Process -FilePath powershell.exe -WorkingDirectory $labRoot -Wait -PassThru -NoNewWindow `
        -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$labRoot\$Script`""
    Set-Status "FINISHED $Script exit=$($proc.ExitCode)"
}

# Storage VLANs have no DHCP, so nodes would otherwise sit on APIPA addresses
function Set-NodeStorageIp {
    $cred = New-Object PSCredential('CORP\LabAdmin', (ConvertTo-SecureString $AdminPassword -AsPlainText -Force))
    $subnets = [ordered]@{ Storage1 = '10.10.1'; Storage2 = '10.10.2' }
    foreach ($vm in Get-VM -Name 'MSLab-Node*' | Sort-Object Name) {
        $nodeNumber = [int]($vm.Name -replace '\D')
        $deadline = (Get-Date).AddMinutes(20)
        while ($true) {
            try { Invoke-Command -VMName $vm.Name -Credential $cred -ScriptBlock { $true } -ErrorAction Stop | Out-Null; break }
            catch {
                if ((Get-Date) -gt $deadline) { throw "$($vm.Name) not reachable via PowerShell Direct: $_" }
                Start-Sleep -Seconds 30
            }
        }
        foreach ($net in $subnets.Keys) {
            $mac = (Get-VMNetworkAdapter -VM $vm -Name $net).MacAddress -replace '(..)(?!$)', '$1-'
            Invoke-Command -VMName $vm.Name -Credential $cred -ArgumentList $mac, $net, "$($subnets[$net]).$nodeNumber" -ScriptBlock {
                param($Mac, $Name, $Ip)
                $nic = Get-NetAdapter | Where-Object MacAddress -eq $Mac
                if ($nic.Name -ne $Name) { Rename-NetAdapter -Name $nic.Name -NewName $Name }
                if (-not (Get-NetIPAddress -InterfaceAlias $Name -IPAddress $Ip -ErrorAction SilentlyContinue)) {
                    New-NetIPAddress -InterfaceAlias $Name -IPAddress $Ip -PrefixLength 24 | Out-Null
                }
            }
        }
        Set-Status "STORAGE IPs set on $($vm.Name): 10.10.1.$nodeNumber, 10.10.2.$nodeNumber"
    }
}

# Saved state can't be restored if the host restarts on a different CPU (resize or reallocation), so shut down instead
function Set-LabVmPolicy {
    $vms = @(Get-VM -Name 'MSLab-*')
    foreach ($vm in $vms) {
        if ($vm.State -eq 'Saved') { Remove-VMSavedState -VM $vm }
        elseif ($vm.State -ne 'Off') { Stop-VM -VM $vm -Force }
        $delay = if ($vm.Name -eq 'MSLab-DC') { 0 } else { 120 }
        Set-VM -VM $vm -AutomaticStopAction ShutDown -AutomaticStartAction Start -AutomaticStartDelay $delay
    }
    $vms | Sort-Object { $_.Name -ne 'MSLab-DC' }, Name | Start-VM
    Set-Status 'VM policy set: shut down on host stop, auto-start with host (DC first)'
}

function Get-WorkshopDisplayScript {
    @'
param([switch]$BannerOnly)
$ErrorActionPreference = 'Stop'

function Get-WorkshopDetails {
    $identity = Get-Content (Join-Path $PSScriptRoot 'identity.json') -Raw | ConvertFrom-Json
    $computer = Get-CimInstance Win32_ComputerSystem
    $os = Get-CimInstance Win32_OperatingSystem
    "Azure host : $($identity.AzureHost)"
    "Guest VM   : $($identity.GuestName)"
    "Role       : $($identity.Role)"
    "Computer   : $env:COMPUTERNAME"
    "Domain     : $($computer.Domain)"
    "User       : $env:USERDOMAIN\$env:USERNAME"
    "OS         : $($os.Caption) (build $($os.BuildNumber))"
    "CPU / RAM  : $($computer.NumberOfLogicalProcessors) vCPU / $([math]::Round($computer.TotalPhysicalMemory / 1GB, 1)) GB"
    Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' } |
        Sort-Object InterfaceAlias, IPAddress | ForEach-Object { "$($_.InterfaceAlias) : $($_.IPAddress)/$($_.PrefixLength)" }
    "Updated    : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
}

function Set-WorkshopWallpaper([string[]]$Details) {
    Add-Type -AssemblyName System.Drawing
    Add-Type -AssemblyName System.Windows.Forms
    if (-not ('WorkshopDesktop.Native' -as [type])) {
        Add-Type -TypeDefinition @"
using System.Runtime.InteropServices;
namespace WorkshopDesktop {
    public static class Native {
        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern bool SystemParametersInfo(uint action, uint parameter, string value, uint flags);
    }
}
"@
    }
    $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bitmap = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    $font = New-Object System.Drawing.Font('Consolas', 14)
    $brush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
    try {
        $graphics.Clear([System.Drawing.Color]::FromArgb(24, 48, 42))
        $graphics.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
        $width = [math]::Max(100, $bounds.Width - 64)
        $rectangle = New-Object System.Drawing.RectangleF(32, 32, $width, ($bounds.Height - 96))
        $graphics.DrawString(($Details -join [Environment]::NewLine), $font, $brush, $rectangle)
        $folder = Join-Path $env:LOCALAPPDATA 'Workshop'
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        $wallpaper = Join-Path $folder 'desktop.bmp'
        $bitmap.Save($wallpaper, [System.Drawing.Imaging.ImageFormat]::Bmp)
        if (-not [WorkshopDesktop.Native]::SystemParametersInfo(20, 0, $wallpaper, 3)) {
            throw (New-Object ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))
        }
    }
    finally {
        $brush.Dispose()
        $font.Dispose()
        $graphics.Dispose()
        $bitmap.Dispose()
    }
}

try {
    $details = @(Get-WorkshopDetails)
    if ($BannerOnly) {
        Write-Host ($details -join [Environment]::NewLine) -ForegroundColor Cyan
        $Host.UI.RawUI.WindowTitle = $details[0] + ' | ' + $details[1]
        return
    }
    if ((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').InstallationType -eq 'Server Core') { return }
    Set-WorkshopWallpaper -Details $details
}
catch {
    if ($BannerOnly) { Write-Warning "Workshop identification unavailable: $($_.Exception.Message)" }
    else {
        $folder = Join-Path $env:LOCALAPPDATA 'Workshop'
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        Add-Content (Join-Path $folder 'display-errors.log') "$(Get-Date -Format o) $($_.Exception.Message)"
        throw
    }
}
'@
}

function Install-WorkshopGuestInfo {
    param([hashtable]$Payload)
    $ErrorActionPreference = 'Stop'
    $folder = Join-Path $env:ProgramData 'Workshop'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($entry in @(@('S-1-5-18', 'FullControl'), @('S-1-5-32-544', 'FullControl'), @('S-1-5-32-545', 'ReadAndExecute'))) {
        $sid = New-Object System.Security.Principal.SecurityIdentifier($entry[0])
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($sid, $entry[1], 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $folder -AclObject $acl
    $Payload.Identity | ConvertTo-Json | Set-Content (Join-Path $folder 'identity.json') -Encoding UTF8
    $displayPath = Join-Path $folder 'display.ps1'
    Set-Content -LiteralPath $displayPath -Value $Payload.Script -Encoding UTF8
    $profilePath = Join-Path $PSHOME 'profile.ps1'
    $profileLine = "if (`$Host.Name -eq 'ConsoleHost') { & '$displayPath' -BannerOnly }"
    if (-not (Test-Path $profilePath) -or -not (Select-String -LiteralPath $profilePath -SimpleMatch $profileLine -Quiet)) {
        Add-Content -LiteralPath $profilePath -Value "`r`n$profileLine" -Encoding UTF8
    }
    $runKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
    $command = "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$displayPath`""
    New-ItemProperty -Path $runKey -Name 'WorkshopGuestInfo' -Value $command -PropertyType String -Force | Out-Null
    "Guest identification configured for $($Payload.Identity.GuestName); refresh at next sign-in."
}

function Set-LabGuestInfo {
    $credential = New-Object PSCredential('CORP\LabAdmin', (ConvertTo-SecureString $AdminPassword -AsPlainText -Force))
    $guests = @(Get-VM -Name 'MSLab-*' -ErrorAction Stop)
    if (-not $guests.Count) { throw 'No MSLab guests found; deploy MSLab before configuring identification.' }
    $installer = [scriptblock]::Create(${function:Install-WorkshopGuestInfo}.ToString())
    foreach ($guest in $guests) {
        if ($guest.State -ne 'Running') { throw "$($guest.Name) must be running to configure identification." }
        $payload = @{
            Identity = @{
                AzureHost = $env:COMPUTERNAME
                GuestName = $guest.Name
                Role = $(if ($guest.Name -eq 'MSLab-DC') { 'Domain controller' } else { 'S2D node' })
            }
            Script = Get-WorkshopDisplayScript
        }
        $deadline = (Get-Date).AddMinutes(20)
        while ($true) {
            try {
                Invoke-Command -VMName $guest.Name -Credential $credential -ScriptBlock { $true } -ErrorAction Stop | Out-Null
                break
            }
            catch {
                if ((Get-Date) -ge $deadline) { throw "$($guest.Name) not reachable for identification configuration: $_" }
                Start-Sleep -Seconds 30
            }
        }
        Invoke-Command -VMName $guest.Name -Credential $credential -ScriptBlock $installer -ArgumentList $payload -ErrorAction Stop
        Set-Status "IDENTIFICATION configured on $($guest.Name)"
    }
}

if ($GuestInfoOnly) {
    $savedParameters = Get-Content "$stage\params.json" -Raw | ConvertFrom-Json
    $AdminPassword = $savedParameters.AdminPassword
    Set-LabGuestInfo
    return
}

function Set-WorkshopHostSettings {
    Set-Status 'CONFIGURING host remote management, ping and power plan'
    Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 0
    Enable-NetFirewallRule -DisplayGroup 'Remote Desktop'
    Enable-PSRemoting -Force -SkipNetworkProfileCheck
    Enable-NetFirewallRule -DisplayName 'File and Printer Sharing (Echo Request - ICMPv4-In)',
        'File and Printer Sharing (Echo Request - ICMPv6-In)'
    & powercfg.exe /setactive SCHEME_MIN
    if ($LASTEXITCODE -ne 0) { throw "Could not activate the High performance power plan (exit $LASTEXITCODE)." }
}

function Install-WorkshopHostUpdates {
    Set-Status 'RUNNING host Windows Update scan and installation' | Out-Host
    $moduleVersion = '2.2.1.5'
    if (-not (Get-Module -ListAvailable -FullyQualifiedName @{ ModuleName = 'PSWindowsUpdate'; RequiredVersion = $moduleVersion })) {
        Install-Module -Name PSWindowsUpdate -RequiredVersion $moduleVersion -Repository PSGallery -Scope AllUsers -Force
    }
    Import-Module PSWindowsUpdate -RequiredVersion $moduleVersion
    if (Get-WURebootStatus -Silent) { return $true }

    $updates = @(Get-WindowsUpdate -Install -AcceptAll -IgnoreReboot -Confirm:$false)
    $updates | Format-Table -AutoSize | Out-Host
    if ($updates | Where-Object { $_.Result -match 'Failed|Aborted|Errors' }) {
        throw 'Windows Update reported failed installations. See the MSLab host transcript.'
    }
    return [bool](Get-WURebootStatus -Silent)
}

function Request-WorkshopUpdateRestart([string]$Checkpoint) {
    $rebootCount = [int](Get-Content -LiteralPath $Checkpoint -Raw)
    $rebootLimit = 3
    if ($rebootCount -ge $rebootLimit) { throw "Windows Update reached the reboot limit ($rebootLimit)." }
    Set-Content -LiteralPath $Checkpoint -Value ($rebootCount + 1)
    Set-Status "REBOOTING host for Windows Update ($($rebootCount + 1)/$rebootLimit)"
    Restart-Computer
}

function Set-LabGuestFeatures {
    $credential = New-Object PSCredential('CORP\LabAdmin', (ConvertTo-SecureString $AdminPassword -AsPlainText -Force))
    foreach ($node in Get-VM -Name 'MSLab-Node*' -ErrorAction Stop) {
        if (-not (Get-VMProcessor -VM $node).ExposeVirtualizationExtensions) {
            $wasRunning = $node.State -eq 'Running'
            if ($node.State -notin @('Off', 'Running')) { throw "$($node.Name) must be Off or Running before changing virtualization." }
            if ($wasRunning) { Stop-VM -VM $node -ErrorAction Stop }
            try {
                Set-VMProcessor -VM $node -ExposeVirtualizationExtensions $true -ErrorAction Stop
            }
            finally {
                if ($wasRunning) { Start-VM -VM $node -ErrorAction Stop }
            }
        }
        if (-not (Get-VMProcessor -VM $node).ExposeVirtualizationExtensions) { throw "Nested virtualization is disabled on $($node.Name)." }
        Write-Output "$($node.Name): nested virtualization enabled"
    }
    Invoke-Command -VMName 'MSLab-DC' -Credential $credential -ErrorAction Stop -ScriptBlock {
        $ErrorActionPreference = 'Stop'
        $serverRoles = @(Get-WindowsFeature Hyper-V, Failover-Clustering | Where-Object Installed | Select-Object -ExpandProperty Name)
        if ($serverRoles.Count -gt 0) {
            $removal = Uninstall-WindowsFeature -Name $serverRoles
            if (-not $removal.Success) { throw 'Failed to remove virtualization/cluster server roles from the DC.' }
            if ($removal.RestartNeeded -eq 'Yes') { throw 'DC requires a reboot to finish role removal; reboot it and rerun guest configuration.' }
        }
        $installation = Install-WindowsFeature RSAT-Hyper-V-Tools, RSAT-Clustering -IncludeAllSubFeature
        if (-not $installation.Success) { throw 'Failed to install DC management tools.' }
        Get-WindowsFeature Hyper-V, Failover-Clustering, RSAT-Hyper-V-Tools, RSAT-Clustering | Select-Object Name, Installed
    }
}

if ($GuestFeaturesOnly) {
    if (Test-Path "$stage\params.json") {
        $AdminPassword = (Get-Content "$stage\params.json" -Raw | ConvertFrom-Json).AdminPassword
    }
    Set-LabGuestFeatures
    return
}

function New-LabConfigContent {
    $pw = $AdminPassword.Replace("'", "''")
    @"
`$LabConfig = @{
    DomainAdminName          = 'LabAdmin'
    AdminPassword            = '$pw'
    Prefix                   = 'MSLab-'
    SwitchName               = 'LabSwitch'
    DCEdition                = '4'
    Internet                 = `$true
    UseHostDnsAsForwarder    = `$true
    ServerISOFolder          = '$isoDir'
    TelemetryLevel           = 'None'
    AutoClosePSWindows       = `$true
    AutoCleanUp              = `$true
    AutoStartAfterDeploy     = `$true
    AdditionalNetworksConfig = @()
    VMs                      = @()
}

`$LabConfig.AdditionalNetworksConfig += @{ NetName = 'Storage1'; NetAddress = '10.10.1.'; NetVLAN = '1'; Subnet = '255.255.255.0' }
`$LabConfig.AdditionalNetworksConfig += @{ NetName = 'Storage2'; NetAddress = '10.10.2.'; NetVLAN = '2'; Subnet = '255.255.255.0' }

for (`$i = 1; `$i -le $NodeCount; `$i++) {
    `$LabConfig.VMs += @{
        VMName             = "Node`$i"
        Configuration      = 'S2D'
        ParentVHD          = 'Win2025Core_G2.vhdx'
        HDDNumber          = 4
        HDDSize            = 100GB
        MemoryStartupBytes = ${NodeMemoryGB}GB
        VMProcessorCount   = 2
        AdditionalNetworks = `$true
    }
}
"@
}

if (-not $Run) {
    if (-not $PSCommandPath) { throw 'Run this script from a file so it can stage itself.' }
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    Copy-Item -LiteralPath $PSCommandPath -Destination "$stage\mslab-host.ps1" -Force
    @{ IsoUrl = $IsoUrl; NodeCount = $NodeCount; NodeMemoryGB = $NodeMemoryGB; AdminPassword = $AdminPassword } |
        ConvertTo-Json | Set-Content -Path "$stage\params.json" -Encoding UTF8

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$stage\mslab-host.ps1`" -Run"
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
    Start-ScheduledTask -TaskName $taskName
    Set-Status 'QUEUED MSLab setup task started'
    return
}

function Build-MSLabGuests {
    # When queued by the ARM template, Hyper-V is still installing/rebooting and setup-host.ps1 hasn't created the switch yet
    $deadline = (Get-Date).AddMinutes(60)
    $waiting = $false
    while (-not (Get-Command Get-VMSwitch -ErrorAction SilentlyContinue) -or -not (Get-VMSwitch -Name 'InternalNAT' -ErrorAction SilentlyContinue)) {
        if ((Get-Date) -gt $deadline) { throw "Switch 'InternalNAT' not found after 60 min. Check C:\HyperVSetup\status.txt." }
        if (-not $waiting) { Set-Status 'WAITING for Hyper-V and InternalNAT switch (setup-host.ps1)'; $waiting = $true }
        Start-Sleep -Seconds 60
    }

    # AutoCleanUp in 2_CreateParentDisks renames 3_Deploy.ps1 to Deploy.ps1
    if (-not (Test-Path "$labRoot\3_Deploy.ps1") -and -not (Test-Path "$labRoot\Deploy.ps1")) {
        Set-Status 'DOWNLOADING MSLab'
        New-Item -ItemType Directory -Path $labRoot -Force | Out-Null
        $zip = Join-Path $stage 'mslab.zip'
        Get-RemoteFile -Uri 'https://github.com/microsoft/MSLab/releases/download/v26.07.1/mslab_v26.07.1.zip' -Destination $zip
        Expand-Archive -Path $zip -DestinationPath $labRoot -Force
        Get-ChildItem -Path $labRoot -Recurse -File | Unblock-File
    }

    New-Item -ItemType Directory -Path $isoDir -Force | Out-Null
    if (-not (Get-ChildItem -Path $isoDir -Filter *.iso)) {
        Set-Status 'DOWNLOADING Windows Server 2025 evaluation ISO'
        Get-RemoteFile -Uri $IsoUrl -Destination (Join-Path $isoDir 'WindowsServer2025-Eval.iso')
    }

    Set-Content -Path "$labRoot\LabConfig.ps1" -Value (New-LabConfigContent) -Encoding UTF8

    # MSLab's Get-PackageProvider/Install-Module would prompt for NuGet and an untrusted repo, hanging this non-interactive task
    if (-not (Get-PackageProvider -ListAvailable -Name NuGet -ErrorAction SilentlyContinue)) {
        Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
    }
    Set-PSRepository -Name PSGallery -InstallationPolicy Trusted

    if (-not (Test-Path "$labRoot\ParentDisks\Win2025Core_G2.vhdx")) {
        Invoke-MSLabStep '1_Prereq.ps1'
        Invoke-MSLabStep '2_CreateParentDisks.ps1'
    }
    if (-not (Test-Path "$labRoot\ParentDisks\Win2025Core_G2.vhdx")) {
        throw "Parent disk not created. Check transcripts in $labRoot."
    }

    $deployScript = if (Test-Path "$labRoot\3_Deploy.ps1") { '3_Deploy.ps1' } else { 'Deploy.ps1' }
    Invoke-MSLabStep $deployScript
    if (-not (Get-VM -Name 'MSLab-DC' -ErrorAction SilentlyContinue)) {
        throw "MSLab-DC VM not found after Deploy. Check transcripts in $labRoot."
    }
    Set-LabGuestFeatures
    Set-NodeStorageIp
    Set-LabGuestInfo
    Set-LabVmPolicy
}

$params = Get-Content "$stage\params.json" -Raw | ConvertFrom-Json
$IsoUrl = $params.IsoUrl
$NodeCount = [int]$params.NodeCount
$NodeMemoryGB = [int]$params.NodeMemoryGB
$AdminPassword = $params.AdminPassword

Start-Transcript -Path (Join-Path $stage 'mslab-host.log') -Append | Out-Null
try {
    if (-not (Test-Path -LiteralPath $maintenanceCheckpoint)) {
        Build-MSLabGuests
        Set-WorkshopHostSettings
        Set-Content -LiteralPath $maintenanceCheckpoint -Value 0
    }
    $restartRequired = Install-WorkshopHostUpdates
    if ($restartRequired) {
        Request-WorkshopUpdateRestart -Checkpoint $maintenanceCheckpoint
        return
    }

    $guestNames = (Get-VM -Name 'MSLab-*').Name -join ', '
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $maintenanceCheckpoint
    Set-Status "COMPLETE VMs: $guestNames"
}
catch {
    Set-Status "FAILED $_"
    throw
}
finally {
    Stop-Transcript | Out-Null
}
