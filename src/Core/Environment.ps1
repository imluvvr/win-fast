# Shared, thread-safe state and environment helpers. Every function that a worker
# runspace calls must keep its state in $global:WinFast (a synchronized hashtable
# installed by Start-WinFast), never in script scope.

function Get-WinFastDataDir {
    <#
    .SYNOPSIS
        Folder for WinFast's own files: logs, state, cached installers.

    .DESCRIPTION
        %ProgramData%\WinFast on Windows; WINFAST_DATA_DIR overrides it (used by
        tests and portable runs); the temp directory is the last resort.
    #>
    $root = $env:WINFAST_DATA_DIR
    if ([string]::IsNullOrWhiteSpace($root)) {
        $base = $env:ProgramData
        if ([string]::IsNullOrWhiteSpace($base)) { $base = [System.IO.Path]::GetTempPath() }
        $root = Join-Path $base 'WinFast'
    }
    return $root
}

function Get-WinFastStatePath {
    <# .SYNOPSIS Path of the JSON file that carries state across a reboot. #>
    return (Join-Path (Get-WinFastDataDir) 'state.json')
}

function Get-WinFastCacheDir {
    <# .SYNOPSIS Folder for downloaded installers, ISOs and extraction work. #>
    return (Join-Path (Get-WinFastDataDir) 'cache')
}

function Get-WinFastScriptCopyPath {
    <#
    .SYNOPSIS
        Stable copy of this script used by the resume scheduled task.

    .DESCRIPTION
        A reboot task outlives the folder the user launched WinFast from (a
        download folder, a USB stick, a temp extraction), so the scheduled
        action always points at a copy under ProgramData.
    #>
    return (Join-Path (Get-WinFastDataDir) 'WinFast.ps1')
}

function Get-WinFastSelfCopy {
    <#
    .SYNOPSIS
        A real file holding this script, for the elevated relaunch and the
        post-reboot task.

    .DESCRIPTION
        When WinFast was started from a file, that file is the answer. When it
        was piped straight from the internet (irm ... | iex), there is no file
        at all: the same script is fetched from its canonical URL into the
        stable copy path, so the elevated child and the reboot task have
        something to run.

    .PARAMETER Force
        Re-download even when a copy is already present.
    #>
    param([switch]$Force)
    $state = $global:WinFast
    $runningFrom = if ($state -and $state.ScriptPath) { [string]$state.ScriptPath } else { '' }
    if (-not $Force -and $runningFrom -and (Test-Path -LiteralPath $runningFrom)) {
        return $runningFrom
    }
    $copy = Get-WinFastScriptCopyPath
    $dir = Split-Path -Parent $copy
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    if ($Force -or -not (Test-Path -LiteralPath $copy)) {
        # The script was piped in (no file behind it): fetch the same script
        # from its canonical URL so the elevated child and the reboot task
        # have a real file to run.
        Write-WinFastLog -Component 'WinFast' -Message "Fetching a local copy of WinFast from $WinFastSourceUrl"
        [void](Save-WinFastDownload -Url $WinFastSourceUrl -Destination $copy)
    } else {
        # A cached copy from an earlier run is only kept when it is this build:
        # otherwise a fresh one-liner would relaunch (and schedule) an older
        # script than the one the user just fetched.
        $cachedVersion = ''
        try {
            # Get-Content (not File.ReadLines): ReadLines is lazy and Select-Object
            # -First leaves the handle open, so a later Move-Item over this
            # path fails with 'file is being used by another process'.
            $head = @(Get-Content -LiteralPath $copy -TotalCount 60 -ErrorAction Stop)
            $line = $head | Where-Object { $_ -match '^\$WinFastVersion\s*=' } | Select-Object -First 1
            if ($line) { $cachedVersion = ($line -replace '^.*=\s*''([^'']*)''.*$', '$1') }
        } catch { }
        if ($cachedVersion -ne [string]$WinFastVersion) {
            Write-WinFastLog -Component 'WinFast' -Message ("Cached copy is {0}, this is {1}: fetching the current script." -f $(if ($cachedVersion) { $cachedVersion } else { 'an older build' }), $WinFastVersion)
            [void](Save-WinFastDownload -Url $WinFastSourceUrl -Destination $copy)
        }
    }
    if ($state) { $state.ScriptPath = $copy }
    return $copy
}

function New-WinFastSharedState {
    <# .SYNOPSIS The one hashtable shared by the UI thread and every worker. #>
    $state = [hashtable]::Synchronized(@{})
    $state.Debloat = $null
    $state.Config = $null
    $state.Xaml = $null
    # Windows PowerShell 5.1's Join-Path takes only two paths, so join in steps.
    $logName = 'winfast_{0}.log' -f (Get-Date -Format 'yyyyMMdd_HHmmss')
    $state.LogPath = Join-Path (Join-Path (Get-WinFastDataDir) 'logs') $logName
    $state.LogLock = [hashtable]::Synchronized(@{})
    $state.SyncRoot = [hashtable]::Synchronized(@{})
    $state.Pool = $null
    $state.SessionState = $null
    $state.Form = $null
    $state.UiDispatch = $null
    $state.UiDispatcher = $null
    $state.CancelRequested = $false
    $state.ActiveJob = $null
    $state.Progress = 0
    $state.Status = ''
    # Workers run in other runspaces, where $PSCommandPath is empty; the resume
    # task and the icon lookup need this stable path instead.
    $scriptPath = $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($scriptPath)) { $scriptPath = $env:WinFastScriptPath }
    $state.ScriptPath = $scriptPath
    return $state
}

function Write-WinFastLog {
    <#
    .SYNOPSIS
        Appends one line to the session log and echoes it to the console.

    .DESCRIPTION
        Safe to call from any thread: the file append is serialised with the
        shared LogLock. A log failure never breaks the operation being logged.
    #>
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')][string]$Level = 'INFO',
        [string]$Component = 'WinFast'
    )

    $line = '[{0}] [{1}] [{2}] {3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level, $Component, $Message
    $state = $global:WinFast
    try {
        $path = $null
        $lock = $null
        if ($null -ne $state) { $path = $state.LogPath; $lock = $state.LogLock }
        if ([string]::IsNullOrWhiteSpace($path)) {
            $dir = Join-Path (Get-WinFastDataDir) 'logs'
            $path = Join-Path $dir ('winfast_{0}.log' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
        }
        $dir = Split-Path -Parent $path
        if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        $entered = $false
        if ($null -ne $lock) { $entered = [System.Threading.Monitor]::TryEnter($lock, 5000); }
        try { [System.IO.File]::AppendAllText($path, $line + [Environment]::NewLine) }
        finally { if ($entered) { [System.Threading.Monitor]::Exit($lock) } }
    } catch {
        # Logging must never take the operation down with it.
    }
    Write-Host $line
}

function Get-WinFastLogTail {
    <#
    .SYNOPSIS
        The last few lines of the session log, for the on-screen log box.
    #>
    param([int]$Lines = 40)
    $state = $global:WinFast
    $path = if ($state) { [string]$state.LogPath } else { '' }
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
            $text = $reader.ReadToEnd()
            $reader.Dispose()
        } finally { $stream.Dispose() }
        $all = $text -split "`r?`n"
        return (($all | Where-Object { $_ } | Select-Object -Last $Lines) -join "`r`n")
    } catch {
        return ''
    }
}

function Test-WinFastAdmin {
    <# .SYNOPSIS Whether this process is running elevated. #>
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        # WindowsIdentity is unavailable outside Windows (Linux unit-test runs).
        return $false
    }
}

function Get-WinFastPowerShellExe {
    <#
    .SYNOPSIS
        Path to the Windows PowerShell 5.1 host, or $null when not on Windows.

    .DESCRIPTION
        WinFast targets Windows PowerShell 5.1: WPF, the Dism cmdlets and the
        Appx cmdlets are all reliable there and flaky on PowerShell 7. When the
        script is started from pwsh it relaunches itself under this host.
    #>
    $windows = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if ($env:SystemRoot -and (Test-Path -LiteralPath $windows)) { return $windows }
    $command = Get-Command 'powershell.exe' -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    return $null
}

function Get-WinFastFreeDriveLetter {
    <#
    .SYNOPSIS
        First unused drive letter from D to Z, or $null when none is left.
    #>
    $used = @()
    if ($env:SystemRoot -and (Get-Command Get-PSDrive -ErrorAction SilentlyContinue)) {
        $used = @((Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue).Name)
        $used += @((Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter } | ForEach-Object { [string]$_.DriveLetter }))
    }
    foreach ($code in 68..90) {
        $letter = [string][char]$code
        if ($used -notcontains $letter) { return $letter }
    }
    return $null
}

function Test-WinFastInternet {
    <#
    .SYNOPSIS
        Whether an HTTP endpoint answers, used to fail fast before a download.
    #>
    param([string]$Uri = 'https://www.microsoft.com', [int]$TimeoutSeconds = 10)
    try {
        $request = [System.Net.HttpWebRequest]::Create($Uri)
        $request.Method = 'HEAD'
        $request.Timeout = $TimeoutSeconds * 1000
        $request.UserAgent = 'WinFast'
        $response = $request.GetResponse()
        $response.Close()
        return $true
    } catch {
        return $false
    }
}

function Get-WinFastOsInfo {
    <#
    .SYNOPSIS
        The running Windows version, or $null off Windows.

    .OUTPUTS
        PSCustomObject with Product (Windows11|Windows10|...), DisplayVersion,
        Build (int), Ubr (int), IsWindows11.
    #>
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    if (-not (Test-Path -LiteralPath $key)) { return $null }
    $props = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
    if ($null -eq $props) { return $null }
    $build = [int]$props.CurrentBuildNumber
    $product = [string]$props.ProductName
    $is11 = $build -ge 22000
    return [pscustomobject]@{
        ProductName    = $product
        DisplayVersion = [string]$props.DisplayVersion
        Build          = $build
        Ubr            = [int]$props.UBR
        IsWindows11    = $is11
        Product        = if ($is11) { 'Windows11' } elseif ($build -ge 10240) { 'Windows10' } else { 'Other' }
    }
}
