# Browser changeover: install Brave, make it the default for everything, then
# remove Microsoft Edge.
#
# Making Brave the default is the part Windows fights: since Windows 8, a
# file/protocol association only counts when the UserChoice key carries a hash
# derived from the association, the user SID, the ProgId, a minute-resolution
# timestamp and a constant Microsoft string; since 2024 the UCPD driver also
# blocks non-Microsoft tools from writing the http/https keys, and regini.exe is
# the known way round it. This code computes the hash and writes the key with
# regini.exe, which is the technique SetUserFTA/PS-SFTA established.

function Get-WinFastUserChoiceHash {
    <#
    .SYNOPSIS
        Computes the UserChoice Hash for an extension or protocol association.

    .DESCRIPTION
        The algorithm Microsoft ships inside shell32.dll: MD5 of the
        lower-cased base string (extension, SID, ProgId, hex file time, the
        "User Choice set via Windows User Experience {GUID}" string), passed
        through a fixed 32-bit mixing function twice and XOR-combined. Reverse
        engineered by Christoph Kolbicz (SetUserFTA); the verified vector in the
        tests pins this implementation.

    .PARAMETER Extension
        File extension ('.html') or protocol ('http').

    .PARAMETER UserSid
        SID of the user, lower-case.

    .PARAMETER ProgId
        Progress id the association is being set to ('BraveHTML').

    .PARAMETER Timestamp
        16 hex digits of the UserChoice key's last-write time, rounded down to
        the minute.

    .OUTPUTS
        Base64 hash string.
    #>
    param(
        [Parameter(Mandatory)][string]$Extension,
        [Parameter(Mandatory)][string]$UserSid,
        [Parameter(Mandatory)][string]$ProgId,
        [Parameter(Mandatory)][string]$Timestamp
    )
    $experience = 'user choice set via windows user experience {d18b6dd5-6124-4341-9318-804003bafa0b}'
    $baseInfo = ("$Extension$UserSid$ProgId$Timestamp$experience").ToLowerInvariant()
    return (Get-WinFastUserChoiceHashRaw -BaseInfo $baseInfo)
}

function Get-WinFastUserChoiceHashRaw {
    <#
    .SYNOPSIS
        The hash mixing function on its own (base string in, Base64 hash out).
    #>
    param([Parameter(Mandatory)][string]$BaseInfo)

    function Get-ShiftRight([long]$value, [int]$count) {
        if ($value -band 0x80000000) { return (($value -shr $count) -bxor 0xFFFF0000) }
        return ($value -shr $count)
    }
    function Get-Long([byte[]]$bytes, [int]$index = 0) { return [BitConverter]::ToInt32($bytes, $index) }
    function Convert-Int32([long]$value) {
        $bytes = [BitConverter]::GetBytes($value)
        return [BitConverter]::ToInt32($bytes, 0)
    }

    [byte[]]$bytesBaseInfo = [System.Text.Encoding]::Unicode.GetBytes($BaseInfo)
    $bytesBaseInfo += 0x00, 0x00
    [byte[]]$bytesMD5 = [System.Security.Cryptography.MD5]::Create().ComputeHash($bytesBaseInfo)

    $lengthBase = ($BaseInfo.Length * 2) + 2
    $length = (($lengthBase -band 4) -le 1) + (Get-ShiftRight $lengthBase 2) - 1
    if ($length -le 1) { return '' }

    # Pass 1
    $cache = [long]0; $outHash1 = [long]0; $pdata = 0
    $md51 = (((Get-Long $bytesMD5) -bor 1) + 0x69FB0000L)
    $md52 = ((Get-Long $bytesMD5 4) -bor 1) + 0x13DB0000L
    $counter = (Get-ShiftRight ($length - 2) 1) + 1
    while ($counter -gt 0) {
        $r0 = Convert-Int32 ((Get-Long $bytesBaseInfo $pdata) + $outHash1)
        $r1 = Convert-Int32 (Get-Long $bytesBaseInfo ($pdata + 4))
        $pdata += 8
        $r2a = Convert-Int32 (($r0 * $md51) - (0x10FA9605L * (Get-ShiftRight $r0 16)))
        $r2b = Convert-Int32 ((0x79F8A395L * $r2a) + (0x689B6B9FL * (Get-ShiftRight $r2a 16)))
        $r3 = Convert-Int32 ((0xEA970001L * $r2b) - (0x3C101569L * (Get-ShiftRight $r2b 16)))
        $r4 = Convert-Int32 ($r3 + $r1)
        $r5 = Convert-Int32 ($cache + $r3)
        $r6a = Convert-Int32 (($r4 * $md52) - (0x3CE8EC25L * (Get-ShiftRight $r4 16)))
        $r6b = Convert-Int32 ((0x59C3AF2DL * $r6a) - (0x2232E0F1L * (Get-ShiftRight $r6a 16)))
        $outHash1 = Convert-Int32 ((0x1EC90001L * $r6b) + (0x35BD1EC9L * (Get-ShiftRight $r6b 16)))
        $outHash2 = Convert-Int32 ($r5 + $outHash1)
        $cache = [long]$outHash2
        $counter--
    }
    [byte[]]$outHash = New-Object byte[] 16
    [BitConverter]::GetBytes($outHash1).CopyTo($outHash, 0)
    [BitConverter]::GetBytes($outHash2).CopyTo($outHash, 4)

    # Pass 2. The multipliers stay 32-bit here, so they are widened to [long]
    # explicitly: Int32 * Int32 overflows into a double in PowerShell and the
    # result is no longer a 32-bit wrapped hash.
    $cache = [long]0; $outHash1 = [long]0; $pdata = 0
    $md51 = [long]((Get-Long $bytesMD5) -bor 1)
    $md52 = [long]((Get-Long $bytesMD5 4) -bor 1)
    $counter = (Get-ShiftRight ($length - 2) 1) + 1
    while ($counter -gt 0) {
        $r0 = Convert-Int32 ((Get-Long $bytesBaseInfo $pdata) + $outHash1)
        $pdata += 8
        $r1a = Convert-Int32 ($r0 * $md51)
        $r1b = Convert-Int32 ((0xB1110000L * $r1a) - (0x30674EEFL * (Get-ShiftRight $r1a 16)))
        $r2a = Convert-Int32 ((0x5B9F0000L * $r1b) - (0x78F7A461L * (Get-ShiftRight $r1b 16)))
        $r2b = Convert-Int32 ((0x12CEB96DL * (Get-ShiftRight $r2a 16)) - (0x46930000L * $r2a))
        $r3 = Convert-Int32 ((0x1D830000L * $r2b) + (0x257E1D83L * (Get-ShiftRight $r2b 16)))
        $r4a = Convert-Int32 ($md52 * ($r3 + (Get-Long $bytesBaseInfo ($pdata - 4))))
        $r4b = Convert-Int32 ((0x16F50000L * $r4a) - (0x5D8BE90BL * (Get-ShiftRight $r4a 16)))
        $r5a = Convert-Int32 ((0x96FF0000L * $r4b) - (0x2C7C6901L * (Get-ShiftRight $r4b 16)))
        $r5b = Convert-Int32 ((0x2B890000L * $r5a) + (0x7C932B89L * (Get-ShiftRight $r5a 16)))
        $outHash1 = Convert-Int32 ((0x9F690000L * $r5b) - (0x405B6097L * (Get-ShiftRight $r5b 16)))
        $outHash2 = Convert-Int32 ($outHash1 + $cache + $r3)
        $cache = [long]$outHash2
        $counter--
    }
    [BitConverter]::GetBytes($outHash1).CopyTo($outHash, 8)
    [BitConverter]::GetBytes($outHash2).CopyTo($outHash, 12)

    $hashValue1 = ((Get-Long $outHash 8) -bxor (Get-Long $outHash))
    $hashValue2 = ((Get-Long $outHash 12) -bxor (Get-Long $outHash 4))
    [byte[]]$outHashBase = New-Object byte[] 8
    [BitConverter]::GetBytes($hashValue1).CopyTo($outHashBase, 0)
    [BitConverter]::GetBytes($hashValue2).CopyTo($outHashBase, 4)
    return [Convert]::ToBase64String($outHashBase)
}

function Get-WinFastHashTimestamp {
    <#
    .SYNOPSIS
        Current time as the 16-hex-digit file time the UserChoice hash uses,
        rounded down to the minute.
    #>
    $now = [DateTime]::Now
    $rounded = [DateTime]::new($now.Year, $now.Month, $now.Day, $now.Hour, $now.Minute, 0)
    return $rounded.ToFileTime().ToString('x16')
}

function Get-WinFastBraveProgIds {
    <#
    .SYNOPSIS
        Brave's registered ProgIds on this PC, for web content and files.

    .DESCRIPTION
        The ProgId is not always the plain 'BraveHTML': recent Brave builds
        register per-user hashed ids such as
        'BraveHTML.3HKDIP5GEBLXMVYCITNFRQFDVM', listed under the browser's
        Capabilities registry key. Writing the plain id on such a build makes
        the association resolve to nothing, so the real ids are read from the
        browser's own registration. Falls back to the plain ids when the
        browser has not written its capabilities yet.

    .OUTPUTS
        PSCustomObject with Web, File and Pdf ProgIds.
    #>
    $fallback = [pscustomobject]@{ Web = 'BraveHTML'; File = 'BraveFile'; Pdf = 'BravePDF' }
    try {
        $clients = @(
            'HKCU:\Software\Clients\StartMenuInternet',
            'HKLM:\Software\Clients\StartMenuInternet'
        )
        foreach ($root in $clients) {
            if (-not (Test-Path -LiteralPath $root)) { continue }
            $key = Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue |
                Where-Object { $_.PSChildName -like 'Brave*' } | Select-Object -First 1
            if (-not $key) { continue }
            $cap = Join-Path $key.PSPath 'Capabilities'
            if (-not (Test-Path -LiteralPath $cap)) { continue }
            $url = Get-ItemProperty -LiteralPath (Join-Path $cap 'URLAssociations') -ErrorAction SilentlyContinue
            $file = Get-ItemProperty -LiteralPath (Join-Path $cap 'FileAssociations') -ErrorAction SilentlyContinue
            $web = if ($url -and $url.http) { [string]$url.http } else { $fallback.Web }
            # Image files (svg) have their own ProgId on Brave; the page ProgId
            # would make Windows look for a class it never registered.
            $svg = if ($file -and $file.'.svg') { [string]$file.'.svg' } else { $fallback.File }
            $pdf = if ($file -and $file.'.pdf') { [string]$file.'.pdf' } else { $fallback.Pdf }
            return [pscustomobject]@{ Web = $web; File = $svg; Pdf = $pdf }
        }
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message "Could not read Brave's ProgIds: $($_.Exception.Message)"
    }
    return $fallback
}

function Get-WinFastAssociationDefault {
    <#
    .SYNOPSIS
        The ProgId Windows currently uses for a protocol or extension.

    .DESCRIPTION
        Asks the shell (AssocQueryString) rather than reading one registry key,
        because Windows 11 26H2 keeps a second association key
        (UserChoiceLatest) and the effective default is not simply UserChoice.
        Works on Windows PowerShell 5.1 and 7.

    .PARAMETER Extension
        Protocol ('http') or extension ('.html').

    .OUTPUTS
        ProgId, or $null when unknown.
    #>
    param([Parameter(Mandatory)][string]$Extension)
    Initialize-WinFastNative
    try { return [WinFastNative.Assoc]::QueryProgId($Extension) } catch { return $null }
}

function Set-WinFastAssociation {
    <#
    .SYNOPSIS
        Makes Windows resolve one protocol or extension to a ProgId.

    .DESCRIPTION
        Asks the shell first: when the association already resolves to the
        ProgId nothing is written, which keeps Windows 11 26H2's own
        UserChoiceLatest association (written by the browser itself) intact.

        Otherwise it writes UserChoice directly and falls back to regini.exe
        when UCPD blocks the key (http, https, .htm, .html). Progress is read
        back with AssocQueryString rather than by looking at one registry key,
        because on 26H2 UserChoice and UserChoiceLatest disagree and only the
        shell's answer says which one Windows uses.

        If the association cannot be made to resolve, the value Windows resolved
        before is restored, so a failed attempt leaves the user with a working
        handler instead of none.

    .PARAMETER Extension
        Extension like '.html' or protocol like 'http'.

    .PARAMETER ProgId
        The ProgId to associate with (Brave's real, possibly hashed, id).

    .OUTPUTS
        $true when Windows resolves the extension to that ProgId.
    #>
    param(
        [Parameter(Mandatory)][string]$Extension,
        [Parameter(Mandatory)][string]$ProgId
    )
    Initialize-WinFastNative
    $resolved = Get-WinFastAssociationDefault -Extension $Extension
    if ($resolved -eq $ProgId) {
        Write-WinFastLog -Component 'Browser' -Message "Association $Extension already resolves to $ProgId."
        return $true
    }
    $wasResolved = $resolved

    $sid = ''
    try { $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value.ToLowerInvariant() } catch { }
    $timestamp = Get-WinFastHashTimestamp
    $hash = Get-WinFastUserChoiceHash -Extension $Extension -UserSid $sid -ProgId $ProgId -Timestamp $timestamp

    $isProtocol = -not $Extension.StartsWith('.')
    $base = if ($isProtocol) {
        "Software\Microsoft\Windows\Shell\Associations\UrlAssociations\$Extension"
    } else {
        "Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\$Extension"
    }
    $relativePath = "$base\UserChoice"
    $latestPath = "$base\UserChoiceLatest"

    # What the key held before, so a failed attempt can put it back.
    $beforeProgId = [string](Get-WinFastRegistryValue -Scope User -KeyPath $relativePath -Name 'ProgId')
    $beforeHash = [string](Get-WinFastRegistryValue -Scope User -KeyPath $relativePath -Name 'Hash')

    # Toast bookkeeping so Explorer does not reset the association.
    try {
        [Microsoft.Win32.Registry]::SetValue('HKEY_CURRENT_USER\SOFTWARE\Microsoft\Windows\CurrentVersion\ApplicationAssociationToasts', "$($ProgId)_$Extension", 0)
    } catch { }

    $wrote = $false
    try {
        if (Set-WinFastRegistryValue -Scope User -KeyPath $relativePath -Name 'ProgId' -Value $ProgId -Type String) {
            [void](Set-WinFastRegistryValue -Scope User -KeyPath $relativePath -Name 'Hash' -Value $hash -Type String)
            $wrote = ([string](Get-WinFastRegistryValue -Scope User -KeyPath $relativePath -Name 'ProgId') -eq $ProgId)
        }
    } catch { }

    # If the direct write did not land, the only remaining route is regini's
    # delete-and-recreate. That route is only taken while Windows resolves the
    # extension to nothing: when it already opens in another app, a failed
    # recreate would leave the user with no handler at all, and on builds where
    # UCPD blocks regini as well the delete really does go through while the
    # write does not.
    $canDelete = ($null -eq $resolved -or $resolved -eq '' -or $resolved -eq 'Unknown')
    if (-not $wrote -and $canDelete) {
        # UCPD blocks direct writes on protected keys (http, https, .htm, .html).
        # regini is a Microsoft-signed tool it usually lets through; it needs the
        # key deleted and recreated.
        $regini = Join-Path $env:SystemRoot 'System32\regini.exe'
        $tempDir = Join-Path $env:TEMP ("winfast_fta_{0}" -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void](New-Item -ItemType Directory -Path $tempDir -Force)
        try {
            if (Test-Path -LiteralPath $regini) {
                $hivePath = "\Registry\User\$sid\$relativePath"
                $deleteIni = Join-Path $tempDir 'del.ini'
                $setIni = Join-Path $tempDir 'set.ini'
                Set-Content -LiteralPath $deleteIni -Value "$hivePath [DELETE]" -Encoding ASCII
                Set-Content -LiteralPath $setIni -Value @($hivePath, "ProgId=`"$ProgId`"", "Hash=`"$hash`"", '0', '') -Encoding ASCII
                $null = Invoke-WinFastNative -FilePath $regini -Arguments @($deleteIni) -Component 'Browser' -Quiet
                Start-Sleep -Milliseconds 120
                $null = Invoke-WinFastNative -FilePath $regini -Arguments @($setIni) -Component 'Browser' -Quiet
            }
            $wrote = ([string](Get-WinFastRegistryValue -Scope User -KeyPath $relativePath -Name 'ProgId') -eq $ProgId)
        } catch {
            Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message "regini write for $Extension failed: $($_.Exception.Message)"
        } finally {
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # Windows 11 26H2 also consults UserChoiceLatest. It is UCPD-protected, so the
    # write is best-effort: keep it in step when it already exists and accepts it.
    try {
        if (Test-Path -LiteralPath ("HKCU:\" + $latestPath)) {
            [void](Set-WinFastRegistryValue -Scope User -KeyPath ($latestPath + '\ProgId') -Name 'ProgId' -Value $ProgId -Type String)
            [void](Set-WinFastRegistryValue -Scope User -KeyPath $latestPath -Name 'Hash' -Value $hash -Type String)
        }
    } catch { }

    $now = Get-WinFastAssociationDefault -Extension $Extension
    $ok = ($null -ne $now -and $now -eq $ProgId)

    if (-not $ok) {
        # Put back whatever Windows resolved before, so a failed attempt does
        # not leave the user with no handler at all.
        if ($wasResolved -and $wasResolved -ne $now) {
            try {
                if ($beforeProgId) {
                    [void](Set-WinFastRegistryValue -Scope User -KeyPath $relativePath -Name 'ProgId' -Value $beforeProgId -Type String)
                    if ($beforeHash) { [void](Set-WinFastRegistryValue -Scope User -KeyPath $relativePath -Name 'Hash' -Value $beforeHash -Type String) }
                }
                Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message "Association $Extension did not take ($ProgId); restored $wasResolved."
            } catch { }
        } else {
            Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message "Association $Extension still resolves to $now instead of $ProgId."
        }
    }

    Write-WinFastLog -Component 'Browser' -Message ("Association {0} -> {1}: {2}" -f $Extension, $ProgId, $(if ($ok) { 'set' } else { 'not set' }))
    if ($ok) {
        try { [WinFastNative.User32]::SHChangeNotify(0x08000000, 0, [IntPtr]::Zero, [IntPtr]::Zero) } catch { }
    }
    return $ok
}
function Get-WinFastBraveExe {
    <# .SYNOPSIS Path to brave.exe when Brave is installed, else $null. #>
    $candidates = @(
        (Join-Path ${env:ProgramFiles} 'BraveSoftware\Brave-Browser\Application\brave.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'BraveSoftware\Brave-Browser\Application\brave.exe'),
        (Join-Path $env:LOCALAPPDATA 'BraveSoftware\Brave-Browser\Application\brave.exe')
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    return $null
}

function Install-WinFastBrave {
    <#
    .SYNOPSIS
        Installs Brave (per-machine, silent) when it is not there yet.

    .DESCRIPTION
        WinGet is preferred, because it also registers the app for updates and
        handles the upgraded installer; if WinGet is unavailable or fails, the
        official offline installer is downloaded and run with its documented
        silent switches. Either path ends with the same check: brave.exe exists.
    #>
    $brave = Get-WinFastBraveExe
    if ($brave) {
        Write-WinFastLog -Component 'Browser' -Message "Brave is already installed at $brave."
        return $brave
    }
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($winget) {
        Write-WinFastLog -Component 'Browser' -Message 'Installing Brave with WinGet.'
        $result = Invoke-WinFastNative -FilePath $winget.Source -Arguments @(
            'install', '--id', 'Brave.Brave', '--exact', '--source', 'winget',
            '--accept-package-agreements', '--accept-source-agreements', '--silent', '--disable-interactivity'
        ) -TimeoutSeconds 600 -Component 'Browser'
        $brave = Get-WinFastBraveExe
        if ($brave) { return $brave }
        Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message "WinGet did not install Brave (exit $($result.ExitCode)); using the offline installer."
    }
    $installer = Join-Path (Join-Path (Get-WinFastCacheDir) 'downloads') 'BraveBrowserStandaloneSetup64.exe'
    $url = 'https://brave-browser-downloads.s3.brave.com/latest/BraveBrowserStandaloneSetup64.exe'
    Write-WinFastLog -Component 'Browser' -Message "Downloading Brave from $url"
    [void](Save-WinFastDownload -Url $url -Destination $installer)
    $run = Invoke-WinFastNative -FilePath $installer -Arguments @('/silent', '/install') -TimeoutSeconds 600 -Component 'Browser'
    $brave = Get-WinFastBraveExe
    if (-not $brave) { throw "Brave installation failed (installer exit $($run.ExitCode))." }
    return $brave
}

function Set-WinFastDefaultBrowser {
    <#
    .SYNOPSIS
        Makes Brave the default for the web protocols and HTML files.

    .DESCRIPTION
        The Brave ProgId is BraveHTML / Brave. Every protocol and file type a
        browser owns is set, because leaving even one (.xhtml, .svg) on Edge
        brings Edge back as a file handler. Also asks Brave itself to become
        default first (it registers its capabilities), then applies the
        associations, which is the combination that sticks on Windows 11.

    .OUTPUTS
        Number of associations that were set.
    #>
    param([string]$BraveExe)
    if (-not $BraveExe) { $BraveExe = Get-WinFastBraveExe }
    if (-not $BraveExe) { throw 'Brave is not installed.' }
    # Running the browser once registers its ProgIds in the user's profile.
    try {
        $proc = Start-Process -FilePath $BraveExe -ArgumentList @('--make-default-browser', '--no-startup-window') -PassThru -ErrorAction Stop
        $exited = $proc.WaitForExit(15000)
        if (-not $exited) { try { $proc.Kill() } catch { } }
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message "Could not run brave --make-default-browser: $($_.Exception.Message)"
    }

    # The ProgId is not always the plain 'BraveHTML': modern Brave builds register
    # per-user hashed ids (BraveHTML.<hash>), so read the browser's own
    # registration instead of assuming the name.
    $progIds = Get-WinFastBraveProgIds
    Write-WinFastLog -Component 'Browser' -Message "Brave ProgIds: web=$($progIds.Web), files=$($progIds.File)."
    # Essential targets are the ones Windows needs a browser for: without them
    # the user cannot open a web page or an HTML file. The rest are secondary
    # (a PC may legitimately keep an image viewer on .svg/.webp), so they are
    # set when they take but never hold up the stage.
    $targets = @(
        @{ Extension = 'http';     ProgId = $progIds.Web;  Essential = $true }
        @{ Extension = 'https';    ProgId = $progIds.Web;  Essential = $true }
        @{ Extension = '.htm';     ProgId = $progIds.Web;  Essential = $true }
        @{ Extension = '.html';    ProgId = $progIds.Web;  Essential = $true }
        @{ Extension = 'ftp';      ProgId = $progIds.Web;  Essential = $false }
        @{ Extension = '.shtml';   ProgId = $progIds.Web;  Essential = $false }
        @{ Extension = '.xht';     ProgId = $progIds.Web;  Essential = $false }
        @{ Extension = '.xhtml';   ProgId = $progIds.Web;  Essential = $false }
        @{ Extension = '.webp';    ProgId = $progIds.Web;  Essential = $false }
        @{ Extension = '.svg';     ProgId = $progIds.File; Essential = $false }
    )
    $set = 0
    $failed = @()
    $essentialFailed = @()
    foreach ($target in $targets) {
        if (Set-WinFastAssociation -Extension $target.Extension -ProgId $target.ProgId) {
            $set++
        } else {
            $failed += $target.Extension
            if ($target.Essential) { $essentialFailed += $target.Extension }
        }
    }
    if ($failed.Count -gt 0) {
        Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message ("Associations not taken: {0}" -f ($failed -join ', '))
    }
    return [pscustomobject]@{ Set = $set; Failed = $failed; EssentialFailed = $essentialFailed; ProgIds = $progIds }
}

function Remove-WinFastEdge {
    <#
    .SYNOPSIS
        Removes Microsoft Edge system-wide.

    .DESCRIPTION
        Edge lives in the protected SystemApps folder and refuses to uninstall
        until a placeholder MicrosoftEdge.exe is placed in the old Edge folder,
        which is the trick WinUtil's "Remove Edge" tweak uses and the only
        scriptable path that actually removes it. Runs Edge's own setup with
        --uninstall --system-level.

    .OUTPUTS
        $true when Edge no longer has its application folder.
    #>
    $edgeDir = Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application'
    if (-not (Test-Path -LiteralPath $edgeDir)) {
        Write-WinFastLog -Component 'Browser' -Message 'Microsoft Edge is not installed.'
        return $true
    }
    # Make sure the default browser is set before Edge goes away.
    $setup = Get-ChildItem -LiteralPath $edgeDir -Filter 'setup.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -Last 1
    if (-not $setup) {
        Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message "Edge setup.exe not found under $edgeDir."
        return $false
    }
    $placeholderDir = Join-Path $env:SystemRoot 'SystemApps\Microsoft.MicrosoftEdge_8wekyb3d8bbwe'
    try {
        if (-not (Test-Path -LiteralPath $placeholderDir)) { [void](New-Item -Path $placeholderDir -ItemType Directory -Force) }
        $placeholder = Join-Path $placeholderDir 'MicrosoftEdge.exe'
        if (-not (Test-Path -LiteralPath $placeholder)) { [System.IO.File]::WriteAllBytes($placeholder, [byte[]]@()) }
        # Stop Edge so the uninstaller is not blocked by the browser running.
        Get-Process -Name 'msedge', 'msedgewebview2' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        $result = Invoke-WinFastNative -FilePath $setup.FullName -Arguments @('--uninstall', '--system-level', '--force-uninstall', '--delete-profile') -TimeoutSeconds 600 -Component 'Browser'
        Write-WinFastLog -Component 'Browser' -Message "Edge uninstaller exit code $($result.ExitCode)."
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message "Edge removal failed: $($_.Exception.Message)"
        return $false
    }
    $removed = -not (Test-Path -LiteralPath (Join-Path $edgeDir 'msedge.exe'))
    if (-not $removed) {
        Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message 'Edge is still present after its uninstaller ran.'
    }
    return $removed
}

function Set-WinFastBrowserPreference {
    <#
    .SYNOPSIS
        The full browser stage: Brave installed, default everywhere, Edge gone.

    .OUTPUTS
        PSCustomObject with Summary and details.
    #>
    $brave = Install-WinFastBrave
    $associations = 0
    $failedAssociations = @()
    $essentialFailed = @()
    try {
        $default = Set-WinFastDefaultBrowser -BraveExe $brave
        $associations = [int]$default.Set
        $failedAssociations = @($default.Failed)
        $essentialFailed = @($default.EssentialFailed)
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message "Default browser could not be set: $($_.Exception.Message)"
    }
    # Edge is the only other browser, so removing it while a browser target did
    # not take would leave the user with nothing to open a page in. Keep it when
    # one of the essential targets (http, https, .htm, .html) failed.
    if ($essentialFailed.Count -eq 0) {
        $edgeRemoved = $false
        try { $edgeRemoved = Remove-WinFastEdge } catch {
            Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message "Edge removal failed: $($_.Exception.Message)"
        }
    } else {
        $edgeRemoved = $false
        Write-WinFastLog -Level 'WARN' -Component 'Browser' -Message ("Edge kept: {0} still do not resolve to Brave ({1})." -f $essentialFailed.Count, ($essentialFailed -join ', '))
    }
    $summary = "Brave installed; $associations web associations set to Brave; Edge " + $(if ($edgeRemoved) { 'removed' } elseif ($essentialFailed.Count -gt 0) { 'kept until the essential associations resolve' } else { 'left in place (could not be removed)' })
    Write-WinFastLog -Component 'Browser' -Message $summary
    return [pscustomobject]@{ Summary = $summary; Brave = $brave; Associations = $associations; EdgeRemoved = $edgeRemoved; FailedAssociations = $failedAssociations; EssentialFailed = $essentialFailed }
}
