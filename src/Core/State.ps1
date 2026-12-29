# State that must survive a reboot: the Setup Windows run stages itself so the
# resume task picks up exactly where it left off. A plain JSON file in
# ProgramData is enough; nothing here is secret.

function Read-WinFastState {
    <#
    .SYNOPSIS
        Loads state.json, or an empty state when there is none.
    #>
    $path = Get-WinFastStatePath
    $state = [ordered]@{}
    try {
        if (Test-Path -LiteralPath $path) {
            $raw = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $loaded = $raw | ConvertFrom-Json
                foreach ($property in $loaded.PSObject.Properties) { $state[$property.Name] = $property.Value }
            }
        }
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'State' -Message "Could not read state file '$path': $($_.Exception.Message). Starting fresh."
    }
    return $state
}

function Write-WinFastState {
    <#
    .SYNOPSIS
        Saves the state hashtable to state.json atomically.
    #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$State)
    $path = Get-WinFastStatePath
    $dir = Split-Path -Parent $path
    try {
        if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        $json = $State | ConvertTo-Json -Depth 8
        $temp = "$path.tmp"
        [System.IO.File]::WriteAllText($temp, $json, [System.Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $temp -Destination $path -Force
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'State' -Message "Could not save state file '$path': $($_.Exception.Message)"
    }
}

function Set-WinFastStateValue {
    <#
    .SYNOPSIS
        Merges values into state.json in one read-modify-write.

    .PARAMETER Values
        Name/value pairs to store. A key whose value is $null is removed.
    #>
    param([Parameter(Mandatory)][hashtable]$Values)
    $state = Read-WinFastState
    foreach ($key in $Values.Keys) {
        if ($null -eq $Values[$key]) { $state.Remove($key) } else { $state[$key] = $Values[$key] }
    }
    Write-WinFastState -State $state
    return $state
}

function Clear-WinFastState {
    <# .SYNOPSIS Deletes state.json at the end of a completed run. #>
    $path = Get-WinFastStatePath
    try { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop } } catch { }
}

function Test-WinFastResumePending {
    <# .SYNOPSIS Whether a Setup Windows run is waiting to resume after a reboot. #>
    $state = Read-WinFastState
    return ($state.Contains('resume') -and [string]$state['resume'] -eq 'drivers-verify')
}

# Downloads: small wrapper over WebClient/BITS-free HTTP with progress reporting.
# A plain .NET download stream is used instead of Invoke-WebRequest because
# Windows PowerShell 5.1's Invoke-WebRequest buffers the whole response in memory
# and is an order of magnitude slower for a 5 GB ISO.

function Get-WinFastRemoteFileSize {
    <#
    .SYNOPSIS
        Content-Length of a URL in bytes, or -1 when the server does not report it.
    #>
    param([Parameter(Mandatory)][string]$Url)
    try {
        $request = [System.Net.HttpWebRequest]::Create($Url)
        $request.Method = 'HEAD'
        $request.UserAgent = 'WinFast'
        $request.AllowAutoRedirect = $true
        $request.Timeout = 30000
        $response = $request.GetResponse()
        $length = $response.ContentLength
        $response.Close()
        return [int64]$length
    } catch {
        return [int64]-1
    }
}

function Save-WinFastDownload {
    <#
    .SYNOPSIS
        Downloads a URL to a file, resuming a partial file when the server allows it.

    .DESCRIPTION
        Reports bytes written through the OnProgress scriptblock (bytes, total)
        at most a few dozen times. A .partial file is kept until the download
        completes so an interrupted download resumes instead of restarting.

    .PARAMETER Url
        Source URL.

    .PARAMETER Destination
        Target file path. Parent folder is created.

    .PARAMETER OnProgress
        Optional scriptblock receiving (writtenBytes, totalBytes).

    .PARAMETER TimeoutSeconds
        Read/write timeout. A stalled connection is retried once.
    #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Destination,
        [scriptblock]$OnProgress,
        [int]$TimeoutSeconds = 120
    )
    $dir = Split-Path -Parent $Destination
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $partial = "$Destination.partial"
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            $existing = if (Test-Path -LiteralPath $partial) { (Get-Item -LiteralPath $partial).Length } else { 0 }
            # A partial file that is already the whole file (or larger) cannot be
            # resumed: "Range: bytes=<size>-" answers 416 Range Not Satisfiable, which
            # would fail the download on every attempt. Start it again instead.
            if ($existing -gt 0) {
                try {
                    $head = [System.Net.HttpWebRequest]::Create($Url)
                    $head.Method = 'HEAD'
                    $head.UserAgent = 'WinFast'
                    $head.Timeout = $TimeoutSeconds * 1000
                    $head.AllowAutoRedirect = $true
                    $headResponse = $head.GetResponse()
                    $remoteLength = $headResponse.ContentLength
                    $headResponse.Close()
                    if ($remoteLength -ge 0 -and $existing -ge $remoteLength) {
                        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
                        $existing = 0
                    }
                } catch { }
            }
            $request = [System.Net.HttpWebRequest]::Create($Url)
            $request.UserAgent = 'WinFast'
            $request.Timeout = $TimeoutSeconds * 1000
            $request.ReadWriteTimeout = $TimeoutSeconds * 1000
            $request.AllowAutoRedirect = $true
            if ($existing -gt 0) { $request.AddRange($existing) }
            $response = $request.GetResponse()
            try {
                $total = if ($response.ContentLength -ge 0) { $response.ContentLength + $existing } else { -1 }
                $mode = if ($existing -gt 0 -and $response.StatusCode -eq [System.Net.HttpStatusCode]::PartialContent) { [System.IO.FileMode]::Append } else { [System.IO.FileMode]::Create }
                if ($mode -eq [System.IO.FileMode]::Create) { $existing = 0 }
                $stream = $response.GetResponseStream()
                $file = [System.IO.FileStream]::new($partial, $mode, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                try {
                    $buffer = New-Object byte[] (1024 * 256)
                    [int64]$written = $existing
                    $reported = 0
                    $lastReport = [datetime]::MinValue
                    while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                        $file.Write($buffer, 0, $read)
                        $written += $read
                        if ($OnProgress) {
                            $now = [datetime]::UtcNow
                            if (($now - $lastReport).TotalMilliseconds -ge 400 -or ($reported -eq 0)) {
                                $reported++
                                $lastReport = $now
                                try { & $OnProgress $written $total } catch { }
                            }
                        }
                    }
                    if ($OnProgress) { try { & $OnProgress $written $total } catch { } }
                } finally {
                    $file.Dispose()
                    $stream.Dispose()
                }
            } finally {
                $response.Close()
            }
            Move-Item -LiteralPath $partial -Destination $Destination -Force
            return $Destination
        } catch {
            $message = $_.Exception.Message
            # 416 means the partial file no longer matches the remote: drop it and
            # try again rather than failing the whole download.
            if ($message -match '416|Range Not Satisfiable') {
                Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
            }
            if ($attempt -ge 3) { throw "Download failed after $attempt attempts: $message" }
            Write-WinFastLog -Level 'WARN' -Component 'Download' -Message "Attempt $attempt failed ($message); retrying $Url"
            Start-Sleep -Seconds 3
        }
    }
}

function Format-WinFastBytes {
    <# .SYNOPSIS Human-readable size, e.g. '4.2 GB'. #>
    param([int64]$Bytes)
    if ($Bytes -lt 0) { return '?' }
    $units = @('B', 'KB', 'MB', 'GB', 'TB')
    $value = [double]$Bytes
    $index = 0
    while ($value -ge 1024 -and $index -lt ($units.Count - 1)) { $value /= 1024; $index++ }
    if ($index -eq 0) { return "$Bytes B" }
    return ('{0:0.0} {1}' -f $value, $units[$index])
}
