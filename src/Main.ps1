# Entry point. Runs on the main thread: relaunches elevated when needed, loads
# the configs, and either runs a headless self-check or starts the interface
# on its own STA thread and waits for it.

function Initialize-WinFast {
    <#
    .SYNOPSIS
        Loads the shared state and the embedded configs into the main runspace.
    #>
    $state = New-WinFastSharedState
    $global:WinFast = $state
    $state.Debloat = $WinFastDebloatJson | ConvertFrom-Json
    $state.Config = $WinFastAppsJson | ConvertFrom-Json
    $state.Xaml = $WinFastXaml
    $state.Version = $WinFastVersion
    return $state
}

function Start-WinFast {
    <#
    .SYNOPSIS
        The script's real entry point: elevation, init, then interface or headless.

    .PARAMETER Resume
        Resumed by the post-reboot scheduled task: the window opens on the
        setup resume and verifies the drivers.

    .PARAMETER NoElevate
        Already elevated; do not relaunch.

    .PARAMETER Headless
        Run the self-check instead of the window (for tests and CI).
    #>
    param([switch]$Resume, [switch]$NoElevate, [switch]$Headless)

    $state = Initialize-WinFast

    if ($Headless) {
        # Offline/CI self-check: validate the embedded data, the hash vector and
        # the catalog shape, and print a summary. No Windows-only calls.
        $summary = Test-WinFastSelfCheck
        Write-Host ($summary | ConvertTo-Json -Depth 4)
        if (-not $summary.Ok) { exit 1 }
        exit 0
    }

    # Elevation: the whole tool (BitLocker, DISM, diskpart, service and registry
    # writes) needs an admin token. Relaunching as admin gives a new process and
    # a new window, so this process exits as soon as the child is up.
    #
    # Two ways the script can have been started:
    #   1. from a file (powershell -File WinFast.ps1) -> that file is relaunched
    #   2. piped straight from the internet (irm .../WinFast.ps1 | iex) -> there
    #      is no file, so a copy is fetched from the canonical URL first; the
    #      elevated child and the post-reboot task both need a real file
    if (-not $NoElevate -and -not (Test-WinFastAdmin)) {
        $ps = Get-WinFastPowerShellExe
        if (-not $ps) { $ps = 'powershell.exe' }
        $launchPath = Get-WinFastSelfCopy
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$launchPath`"", '-NoElevate')
        if ($Resume) { $argList += '-Resume' }
        Write-Host 'WinFast needs Administrator rights. Relaunching elevated...'
        try {
            Start-Process -FilePath $ps -ArgumentList $argList -Verb RunAs -ErrorAction Stop | Out-Null
            return
        } catch {
            Write-Host "Could not relaunch elevated: $($_.Exception.Message)"
            Write-Host 'Continuing unelevated; some steps will fail.'
        }
    }

    Write-WinFastLog -Component 'WinFast' -Message "WinFast $WinFastVersion starting (PowerShell $($PSVersionTable.PSVersion), OS $([Environment]::OSVersion.Version), elevated=$(Test-WinFastAdmin), resume=$Resume)."
    Write-WinFastLog -Component 'WinFast' -Message "Log file: $($state.LogPath)"

    # The post-reboot task and the elevated relaunch both need a real file to
    # run. A piped run (irm ... | iex) has none, so Get-WinFastSelfCopy fetches
    # one from the canonical URL; a file-based run keeps using its own file.
    try {
        $state.ScriptPath = Get-WinFastSelfCopy
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'WinFast' -Message "Could not prepare a local script copy: $($_.Exception.Message)"
    }
    $env:WinFastScriptPath = $state.ScriptPath

    if ($Resume) {
        # Resumed after the driver reboot: skip straight into the verification.
        $state.Resume = $true
    } elseif (Test-WinFastResumePending) {
        # The task was missed (manual start after the reboot): finish the job.
        $state.Resume = $true
    }

    Initialize-WinFastPool | Out-Null

    # The interface runs on its own STA runspace so the main thread can simply
    # wait; this is what lets the window paint and the workers run in parallel.
    $uiRunspace = [runspacefactory]::CreateRunspace($Host, (New-WinFastSessionState))
    $uiRunspace.ApartmentState = 'STA'
    $uiRunspace.ThreadOptions = 'ReuseThread'
    $uiRunspace.Open()
    $uiShell = [powershell]::Create()
    $uiShell.Runspace = $uiRunspace
    [void]$uiShell.AddScript({ Start-WinFastUi })
    $uiHandle = $uiShell.BeginInvoke()

    # Anything the UI thread writes goes to the same log.
    while (-not $uiHandle.AsyncWaitHandle.WaitOne(200)) {
        Receive-WinFastUiStream -PowerShell $uiShell
    }
    try { $uiShell.EndInvoke($uiHandle) | Out-Null } catch {
        Write-WinFastLog -Level 'ERROR' -Component 'UI' -Message "The interface stopped: $($_.Exception.Message)"
    }
    Receive-WinFastUiStream -PowerShell $uiShell
    $uiShell.Dispose()
    $uiRunspace.Dispose()

    Close-WinFastPool
    Write-WinFastLog -Component 'WinFast' -Message 'WinFast closed.'
}

function Receive-WinFastUiStream {
    <# .SYNOPSIS Drains a PowerShell's output/warnings/errors into the log. #>
    param([Parameter(Mandatory)][System.Management.Automation.PowerShell]$PowerShell)
    try {
        $output = $PowerShell.EndInvoke
        $streams = $PowerShell.Streams
        foreach ($record in $streams.Error) { Write-WinFastLog -Level 'ERROR' -Component 'UI' -Message $record.ToString() }
        foreach ($record in $streams.Warning) { Write-WinFastLog -Level 'WARN' -Component 'UI' -Message $record.ToString() }
    } catch { }
}

function Test-WinFastSelfCheck {
    <#
    .SYNOPSIS
        Offline checks of the embedded data and the pure helpers, usable on any
        platform. Exit code 1 when a check fails.
    #>
    $checks = @()
    $state = $global:WinFast

    # App catalog
    $apps = Get-WinFastAppCatalog
    $appCount = @($apps.PSObject.Properties).Count
    $withWinget = @($apps.PSObject.Properties | Where-Object { $_.Value.winget }).Count
    $checks += [pscustomobject]@{ Name = 'App catalog parsed'; Ok = ($appCount -ge 200); Detail = "$appCount apps, $withWinget with a WinGet id" }

    # Debloat config
    $debloat = Get-WinFastDebloatConfig
    $checks += [pscustomobject]@{ Name = 'Debloat config parsed'; Ok = ($debloat.registry.Count -ge 20 -and $debloat.services.Count -ge 10 -and $debloat.appx.Count -ge 10); Detail = "$($debloat.registry.Count) registry, $($debloat.services.Count) services, $($debloat.appx.Count) appx, $($debloat.scheduledTasks.Count) tasks, $($debloat.actions.Count) actions" }

    # Debloat actions all exist
    $missingActions = @()
    foreach ($action in $debloat.actions) {
        if (-not (Get-Command "Invoke-WinFastDebloatAction_$action" -ErrorAction SilentlyContinue)) { $missingActions += $action }
    }
    $checks += [pscustomobject]@{ Name = 'Debloat actions implemented'; Ok = ($missingActions.Count -eq 0); Detail = $(if ($missingActions.Count) { "Missing: $($missingActions -join ', ')" } else { 'all present' }) }

    # UserChoice hash vector (reverse-engineered algorithm, known-good vector)
    $vector = Get-WinFastUserChoiceHashRaw -BaseInfo ('.3g2' + 's-1-5-21-819709642-920330688-1657285119-500' + 'wmp11.assocfile.3g2' + '01d4d98267246000' + 'user choice set via windows user experience {d18b6dd5-6124-4341-9318-804003bafa0b}')
    $checks += [pscustomobject]@{ Name = 'UserChoice hash vector'; Ok = ($vector -eq 'PCCqEmkvW2Y='); Detail = "computed '$vector', expected 'PCCqEmkvW2Y='" }

    # Answer file renders and parses
    $answer = New-WinFastAutoUnattendXml -EditionId 'Professional' -ImageIndex 6
    $xmlOk = $false
    $xmlError = ''
    try { $doc = [xml]::new(); $doc.LoadXml($answer.Xml); $xmlOk = $true } catch { $xmlError = $_.Exception.Message }
    $checks += [pscustomobject]@{ Name = 'Answer file XML valid'; Ok = $xmlOk; Detail = $(if ($xmlOk) { "$($answer.Xml.Length) chars" } else { $xmlError }) }

    # Answer file must contain the image index and a first-logon script
    $checks += [pscustomobject]@{ Name = 'Answer file content'; Ok = ($answer.Xml -match '<Value>6</Value>' -and $answer.FirstLogonScript -match 'WinFast first-logon debloat'); Detail = 'image index and first-logon script present' }

    # XAML parses as XML and defines every named control the code uses
    $xamlOk = $false
    $xamlError = ''
    try { $xdoc = [xml]::new(); $xdoc.LoadXml($WinFastXaml); $xamlOk = $true } catch { $xamlError = $_.Exception.Message }
    $namedInXaml = @()
    if ($xamlOk) {
        foreach ($node in $xdoc.SelectNodes('//*')) {
            $name = $node.GetAttribute('Name')
            if ([string]::IsNullOrWhiteSpace($name)) { $name = $node.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml') }
            if (-not [string]::IsNullOrWhiteSpace($name)) { $namedInXaml += $name }
        }
    }
    $checks += [pscustomobject]@{ Name = 'Interface XAML valid'; Ok = ($xamlOk -and $namedInXaml.Count -ge 40); Detail = $(if ($xamlOk) { "$($namedInXaml.Count) named controls" } else { $xamlError }) }
    $required = @('PageHome','PageReinstall','PageSetup','PageApps','HomeReinstallButton','HomeSetupButton','ReinstallUsbList','ReinstallUsbModal','ReinstallBiosModal','ReinstallRebootPanel','SetupStepsPanel','SetupStatus','SetupProgress','AppsPanel','AppsCategoryBox','AppsSearchBox','AppsInstallButton','TitleBar','BackButton','CloseButton','MinimizeButton','FooterStatus','FooterLogButton','ReinstallProgress','ReinstallStatus','ReinstallDetail','ReinstallUsbPanel','ReinstallUsbConfirm','ReinstallUsbRefresh','ReinstallUsbWarning','ReinstallUsbModalHint','ReinstallRebootTitle','ReinstallRebootText','ReinstallRebootButton','ReinstallManualRebootButton','ReinstallBiosText','ReinstallBiosUnderstand','AppsSelectedLabel','AppsStatusLabel','AppsSubheading','SetupSubheading','ReinstallSubheading','TitleSubtitle','HomeVersionLabel','RootBorder','PageHome','ReinstallLog','SetupLog')
    $missing = @($required | Where-Object { $xamlOk -and ($namedInXaml -notcontains $_) })
    $checks += [pscustomobject]@{ Name = 'Interface controls present'; Ok = ($missing.Count -eq 0); Detail = $(if ($missing.Count) { "Missing: $($missing -join ', ')" } else { 'all present' }) }

    # Categories and filtering
    $categories = Get-WinFastAppCategories
    $filtered = Get-WinFastFilteredApps -Category 'Browsers' -Search 'brave'
    $checks += [pscustomobject]@{ Name = 'App filtering'; Ok = ($categories.Count -gt 5 -and @($filtered).Count -ge 1); Detail = "$($categories.Count) categories, 'brave' in Browsers: $(@($filtered).Count)" }

    # Embedded icon map covers the catalog.
    $iconCount = 0
    $iconOk = $true
    $iconDetail = ''
    try {
        $iconMap = $WinFastIconJson | ConvertFrom-Json
        $iconCount = @($iconMap.PSObject.Properties).Count
        $sample = $iconMap.PSObject.Properties | Select-Object -First 1
        $bytes = [Convert]::FromBase64String([string]$sample.Value)
        # PNG magic number: 89 50 4E 47
        $iconOk = ($iconCount -ge 200 -and $bytes[0] -eq 0x89 -and $bytes[1] -eq 0x50 -and $bytes[2] -eq 0x4E -and $bytes[3] -eq 0x47)
        $iconDetail = "$iconCount embedded icons"
    } catch {
        $iconOk = $false
        $iconDetail = "icon map unreadable: $($_.Exception.Message)"
    }
    $checks += [pscustomobject]@{ Name = 'App icons embedded'; Ok = $iconOk; Detail = $iconDetail }

    return [pscustomobject]@{
        Ok     = (@($checks | Where-Object { -not $_.Ok }).Count -eq 0)
        Checks = $checks
        Failed = @($checks | Where-Object { -not $_.Ok }).Count
    }
}

# --- Run ---
# Tests dot-source this file with WINFAST_TEST_MODE=1 to load the functions
# without starting anything; the guard keeps that possible from one script.
if ($env:WINFAST_TEST_MODE -ne '1') {
    Start-WinFast -Resume:$Resume -NoElevate:$NoElevate -Headless:$Headless
}
