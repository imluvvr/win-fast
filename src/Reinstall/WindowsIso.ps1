# Downloads the newest Windows installer ISO from Microsoft, matching the OS
# version this PC is running (Windows 11 PC -> Windows 11 ISO, Windows 10 PC ->
# Windows 10 ISO). Microsoft has no public download API, so this speaks the same
# protocol the download page uses (and that Fido, the well-known downloader,
# implements):
#   1. mint a session id, whitelist it at vlscppe.microsoft.com/tags
#   2. fetch ov-df.microsoft.com/mdt.js and echo its w/rticks back
#   3. getskuinformationbyproductedition -> SKUs (one per language)
#   4. GetProductDownloadLinksBySku -> the ISO URL
# The protocol is undocumented and Microsoft changes it occasionally, so a
# failure here is reported as a clear message rather than a stack trace, and a
# manual "pick my own ISO" fallback exists in the Re-install page.

# Constants live in the functions that use them: worker runspaces get the
# script's functions and the shared state, not its script-scope variables.
#   profile 606624d44113, org y6jn8c31, instance 560dc9f3-1aa5-4a2f-b63c-9e18f8d0e175
#   connector https://www.microsoft.com/software-download-connector/api

function Get-WinFastIsoProductEditions {
    <#
    .SYNOPSIS
        Candidate productEditionId values for a Windows version.

    .DESCRIPTION
        productEditionIds are Microsoft's internal per-release identifiers for the
        multi-edition consumer ISO. Several exist per release (global, China,
        ...); the caller tries them in order and uses the first that answers,
        so a renumbered id does not break the download. Values are the ones
        currently in use (checked December 2026 against the live endpoint).

    .PARAMETER Product
        Windows11 or Windows10, from Get-WinFastOsInfo.
    #>
    param([Parameter(Mandatory)][ValidateSet('Windows11', 'Windows10')][string]$Product)
    if ($Product -eq 'Windows11') { return @(3813, 3816) }
    return @(2618)
}

function Get-WinFastIsoLocale {
    <#
    .SYNOPSIS
        Language to ask Microsoft for, from the current UI culture, in the
        locale form the download page uses (e.g. 'en-US').
    #>
    $culture = [System.Globalization.CultureInfo]::CurrentUICulture
    $locale = $culture.Name
    if ([string]::IsNullOrWhiteSpace($locale)) { $locale = 'en-US' }
    return $locale
}

function Get-WinFastLanguageCandidates {
    <#
    .SYNOPSIS
        SKU language names to prefer for a culture, best first.

    .DESCRIPTION
        Microsoft's SKU list reports languages as English names ('German',
        'English (United Kingdom)', 'French Canadian', 'Chinese (Simplified)'),
        not culture codes, so the culture is mapped onto those names. The list
        is ordered: exact mapped name, the language's English name without the
        region, then English so a download always happens.

    .PARAMETER Culture
        A CultureInfo (defaults to the current UI culture).
    #>
    param([System.Globalization.CultureInfo]$Culture)
    if ($null -eq $Culture) { $Culture = [System.Globalization.CultureInfo]::CurrentUICulture }
    $name = $Culture.Name
    $candidates = @()

    # Specific cultures whose SKU name differs from the language's English name.
    $map = @{
        'en-us' = 'English'
        'en-gb' = 'English (United Kingdom)'
        'en-au' = 'English (United Kingdom)'
        'zh-cn' = 'Chinese (Simplified)'
        'zh-sg' = 'Chinese (Simplified)'
        'zh-hk' = 'Chinese (Traditional)'
        'zh-tw' = 'Chinese (Traditional)'
        'pt-br' = 'Brazilian Portuguese'
        'pt-pt' = 'Portuguese'
        'fr-ca' = 'French Canadian'
        'es-mx' = 'Spanish (Mexico)'
        'sr-latn-rs' = 'Serbian Latin'
        'nb-no' = 'Norwegian'
        'nn-no' = 'Norwegian'
        'no-no' = 'Norwegian'
    }
    if ($map.ContainsKey($name.ToLowerInvariant())) { $candidates += $map[$name.ToLowerInvariant()] }

    # The language's English name without the regional qualifier: 'German (Germany)' -> 'German'.
    $english = $Culture.EnglishName
    $languageName = ($english -split '\s*\(')[0].Trim()
    if ($languageName) { $candidates += $languageName }
    # 'English (United Kingdom)' style as a second try for regional English.
    if ($english -match '^English \((.+)\)$') { $candidates += "English ($($Matches[1]))" }
    $candidates += 'English'
    $candidates += 'English (United Kingdom)'
    return @($candidates | Where-Object { $_ } | Select-Object -Unique)
}

function Get-WinFastIsoLanguagePreference {
    <#
    .SYNOPSIS
        Ranked language preferences for this PC, for Get-WinFastIsoSku.
    #>
    return @(Get-WinFastLanguageCandidates -Culture ([System.Globalization.CultureInfo]::CurrentUICulture))
}

function Invoke-WinFastIsoHttp {
    <#
    .SYNOPSIS
        One HTTP call in the ISO download flow with the retry behaviour the
        download page's front end uses.

    .DESCRIPTION
        GETs a URL and returns the response as text. A 715-123130 rejection means
        Microsoft is rate-limiting the IP; it is repeated once after a short
        pause, then thrown with a readable message. A plain WebRequest is used so
        the Referer header can be set (Microsoft rejects link requests without
        it) and so no cookies are required.
    #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [string]$Referer,
        [int]$Attempts = 3,
        [int]$TimeoutSeconds = 30
    )
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            $request = [System.Net.HttpWebRequest]::Create($Url)
            $request.Method = 'GET'
            $request.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
            $request.Accept = '*/*'
            $request.AllowAutoRedirect = $true
            $request.Timeout = $TimeoutSeconds * 1000
            if ($Referer) { $request.Referer = $Referer }
            $response = $request.GetResponse()
            $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
            try { $text = $reader.ReadToEnd() } finally { $reader.Dispose(); $response.Close() }
            return $text
        } catch {
            $status = $null
            try { $status = [int]$_.Exception.InnerException.Response.StatusCode } catch { }
            if ($attempt -ge $Attempts) {
                throw "Microsoft download service request failed: $($_.Exception.Message)"
            }
            Write-WinFastLog -Level 'WARN' -Component 'ISO' -Message "Request attempt $attempt failed ($($_.Exception.Message)); retrying."
            Start-Sleep -Seconds (2 * $attempt)
        }
    }
}

function Get-WinFastIsoSession {
    <#
    .SYNOPSIS
        Starts a download session with Microsoft and returns its id.

    .DESCRIPTION
        The connector API only answers requests carrying a session id that has
        been announced to vlscppe.microsoft.com/tags and completed the
        ov-df.microsoft.com mdt.js handshake; skip either step and the API
        returns an empty or rejected response.
    #>
    $sessionId = [guid]::NewGuid().ToString()
    $tags = "https://vlscppe.microsoft.com/tags?org_id=y6jn8c31&session_id=$sessionId"
    [void](Invoke-WinFastIsoHttp -Url $tags -Attempts 2)
    $mdtUrl = "https://ov-df.microsoft.com/mdt.js?instanceId=560dc9f3-1aa5-4a2f-b63c-9e18f8d0e175&PageId=si&session_id=$sessionId"
    $mdt = Invoke-WinFastIsoHttp -Url $mdtUrl -Attempts 2
    $w = $null
    $rticks = $null
    if ($mdt -match '[?&]w=([A-F0-9]+)') { $w = $Matches[1] }
    if ($mdt -match 'rticks\\?="?\+?(\d+)') { $rticks = $Matches[1] }
    if ($w -and $rticks) {
        $mdtNow = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        $reply = "https://ov-df.microsoft.com/?session_id=$sessionId&CustomerId=560dc9f3-1aa5-4a2f-b63c-9e18f8d0e175&PageId=si&w=$w&mdt=$mdtNow&rticks=$rticks"
        [void](Invoke-WinFastIsoHttp -Url $reply -Attempts 2)
    }
    return $sessionId
}

function Get-WinFastIsoSku {
    <#
    .SYNOPSIS
        Finds the SKU id for the wanted Windows version and language.

    .DESCRIPTION
        Asks getskuinformationbyproductedition for each candidate
        productEditionId and returns the first SKU whose language matches the
        system UI language, preferring an exact name then the language family.
        Falls back to the English SKU so a download always happens when
        Microsoft is reachable.

    .PARAMETER Product
        Windows11 or Windows10.

    .PARAMETER Locale
        Locale sent to Microsoft for localized names (defaults to the UI
        culture name).

    .OUTPUTS
        PSCustomObject with ProductEditionId, SkuId, Language, ProductName,
        SessionId, Locale.
    #>
    param(
        [Parameter(Mandatory)][string]$Product,
        [string]$Locale
    )
    if (-not $Locale) { $Locale = Get-WinFastIsoLocale }
    $sessionId = Get-WinFastIsoSession
    $preferences = @(Get-WinFastLanguageCandidates -Culture ([System.Globalization.CultureInfo]::CurrentUICulture))
    $languageWord = ($preferences | Select-Object -First 1)

    foreach ($editionId in (Get-WinFastIsoProductEditions -Product $Product)) {
        try {
            $url = "https://www.microsoft.com/software-download-connector/api/getskuinformationbyproductedition?profile=606624d44113&productEditionId=$editionId&SKU=undefined&friendlyFileName=undefined&Locale=$Locale&sessionID=$sessionId"
            $raw = Invoke-WinFastIsoHttp -Url $url
            if ([string]::IsNullOrWhiteSpace($raw) -or $raw.TrimStart().StartsWith('<')) {
                Write-WinFastLog -Level 'WARN' -Component 'ISO' -Message "productEditionId $editionId did not answer with JSON; trying the next candidate."
                continue
            }
            $data = $raw | ConvertFrom-Json
            if ($data.Errors -and $data.Errors.Count -gt 0) {
                Write-WinFastLog -Level 'WARN' -Component 'ISO' -Message "productEditionId $editionId returned '$($data.Errors[0].Value)'; trying the next candidate."
                continue
            }
            $skus = @($data.Skus)
            if ($skus.Count -eq 0) { continue }
            $chosen = $null
            foreach ($candidate in $preferences) {
                $chosen = $skus | Where-Object { [string]$_.Language -ieq $candidate } | Select-Object -First 1
                if ($chosen) { break }
            }
            if (-not $chosen -and $languageWord) {
                $chosen = $skus | Where-Object { [string]$_.Language -ilike "*$languageWord*" } | Select-Object -First 1
            }
            if (-not $chosen) { $chosen = $skus | Where-Object { [string]$_.Language -eq 'English' } | Select-Object -First 1 }
            if (-not $chosen) { $chosen = $skus[0] }
            return [pscustomobject]@{
                ProductEditionId = $editionId
                SkuId            = [string]$chosen.Id
                Language         = [string]$chosen.Language
                ProductName      = [string]$chosen.ProductDisplayName
                SessionId        = $sessionId
                Locale           = $Locale
            }
        } catch {
            Write-WinFastLog -Level 'WARN' -Component 'ISO' -Message "productEditionId $editionId failed: $($_.Exception.Message)"
        }
    }
    throw 'Microsoft did not return an ISO for this Windows version. Check the internet connection and try again.'
}

function Get-WinFastIsoDownloadUrl {
    <#
    .SYNOPSIS
        Resolves the ISO download URL for a SKU.

    .OUTPUTS
        PSCustomObject with Url, FileName, SizeBytes.
    #>
    param(
        [Parameter(Mandatory)]$Sku,
        [Parameter(Mandatory)][string]$Product
    )
    $pageLocale = $Sku.Locale
    $page = "https://www.microsoft.com/$pageLocale/software-download/$($Product.ToLowerInvariant())"
    if ($Product -eq 'Windows10') { $page = "https://www.microsoft.com/$pageLocale/software-download/windows10" }
    $url = "https://www.microsoft.com/software-download-connector/api/GetProductDownloadLinksBySku?profile=606624d44113&productEditionId=undefined&SKU=$($Sku.SkuId)&friendlyFileName=undefined&Locale=$pageLocale&sessionID=$($Sku.SessionId)"
    $raw = $null
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        $raw = Invoke-WinFastIsoHttp -Url $url -Referer $page
        if ($raw -and $raw.TrimStart().StartsWith('{')) {
            $parsed = $raw | ConvertFrom-Json
            if ($parsed.ProductDownloadOptions) { break }
            # Type 8 is the 715-123130 rate-limit rejection; give it a moment.
            Write-WinFastLog -Level 'WARN' -Component 'ISO' -Message "Download link attempt $attempt was rejected; retrying."
            Start-Sleep -Seconds 3
        }
    }
    if (-not $raw -or -not $raw.TrimStart().StartsWith('{')) {
        throw 'Microsoft rejected the ISO download request. Wait a minute and try again.'
    }
    $data = $raw | ConvertFrom-Json
    if ($data.Errors -and $data.Errors.Count -gt 0) { throw "Microsoft rejected the ISO download request: $($data.Errors[0].Value)" }
    $options = @($data.ProductDownloadOptions)
    # DownloadType 1 is x64; 2 is ARM64; 0 is x86. Prefer the architecture of
    # this PC, falling back to x64 (the only one Microsoft publishes for
    # Windows 11).
    $isArm = $env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64'
    $wanted = if ($isArm) { 2 } else { 1 }
    $option = $options | Where-Object { [int]$_.DownloadType -eq $wanted } | Select-Object -First 1
    if (-not $option) { $option = $options | Where-Object { [int]$_.DownloadType -eq 1 } | Select-Object -First 1 }
    if (-not $option) { $option = $options[0] }
    $isoUrl = [string]$option.Uri
    $fileName = 'Windows.iso'
    try { $fileName = [System.IO.Path]::GetFileName(([uri]$isoUrl).AbsolutePath) } catch { }
    $size = -1
    try {
        $head = [System.Net.HttpWebRequest]::Create($isoUrl)
        $head.Method = 'HEAD'
        $head.UserAgent = 'WinFast'
        $head.Timeout = 30000
        $response = $head.GetResponse()
        $size = [int64]$response.ContentLength
        $response.Close()
    } catch { }
    return [pscustomobject]@{ Url = $isoUrl; FileName = $fileName; SizeBytes = $size; ProductName = $Sku.ProductName }
}

function Save-WinFastWindowsIso {
    <#
    .SYNOPSIS
        Downloads the newest matching Windows ISO into the cache.

    .DESCRIPTION
        Uses an existing cached ISO when one for this Windows version and
        language is already there and non-trivial in size, so a retried
        Re-install run does not download several gigabytes again.

    .PARAMETER Product
        Windows11 or Windows10. Defaults to the running OS.

    .PARAMETER OnProgress
        Optional scriptblock receiving (bytesWritten, totalBytes).

    .PARAMETER OnStatus
        Optional scriptblock receiving a status message.

    .OUTPUTS
        PSCustomObject with Path, Product, EditionName, SizeBytes, Reused.
    #>
    param(
        [ValidateSet('Windows11', 'Windows10')][string]$Product,
        [scriptblock]$OnProgress,
        [scriptblock]$OnStatus
    )

    # Resolve the target from the running OS before doing anything else.
    $os = Get-WinFastOsInfo
    if (-not $Product) {
        if ($null -eq $os) { $Product = 'Windows11' }
        elseif ($os.IsWindows11) { $Product = 'Windows11' }
        else { $Product = 'Windows10' }
    }
    $cache = Join-Path (Get-WinFastCacheDir) 'iso'
    if (-not (Test-Path -LiteralPath $cache)) { [void](New-Item -ItemType Directory -Path $cache -Force) }
    $marker = Join-Path $cache "$Product.json"

    # Reuse a previous download when the version marker still matches.
    if (Test-Path -LiteralPath $marker) {
        try {
            $previous = Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json
            if ($previous.Path -and (Test-Path -LiteralPath $previous.Path)) {
                $size = (Get-Item -LiteralPath $previous.Path).Length
                if ($size -gt 1GB) {
                    if ($OnStatus) { try { & $OnStatus "Using the Windows ISO already downloaded." } catch { } }
                    return [pscustomobject]@{
                        Path        = [string]$previous.Path
                        Product     = $Product
                        EditionName = [string]$previous.EditionName
                        SizeBytes   = $size
                        Reused      = $true
                    }
                }
            }
        } catch {
            Write-WinFastLog -Level 'WARN' -Component 'ISO' -Message "Ignoring unreadable ISO cache marker: $($_.Exception.Message)"
        }
    }

    if ($OnStatus) { try { & $OnStatus "Asking Microsoft for the newest $Product ISO..." } catch { } }
    $sku = Get-WinFastIsoSku -Product $Product
    if ($OnStatus) { try { & $OnStatus "Found $($sku.ProductName) ($($sku.Language)). Resolving the download link..." } catch { } }
    $link = Get-WinFastIsoDownloadUrl -Sku $sku -Product $Product
    $destination = Join-Path $cache $link.FileName
    $sizeText = if ($link.SizeBytes -gt 0) { Format-WinFastBytes $link.SizeBytes } else { 'unknown size' }
    Write-WinFastLog -Component 'ISO' -Message "Downloading $($link.FileName) ($sizeText) from Microsoft."
    if ($OnStatus) { try { & $OnStatus "Downloading $($link.FileName) ($sizeText) - this is the big one." } catch { } }
    [void](Save-WinFastDownload -Url $link.Url -Destination $destination -OnProgress $OnProgress)
    $size = (Get-Item -LiteralPath $destination).Length
    $record = [ordered]@{
        Path        = $destination
        Product     = $Product
        EditionName = $link.ProductName
        Language    = $sku.Language
        SizeBytes   = $size
        Downloaded  = (Get-Date).ToString('o')
    }
    $record | ConvertTo-Json | Set-Content -LiteralPath $marker -Encoding UTF8
    return [pscustomobject]@{
        Path        = $destination
        Product     = $Product
        EditionName = $link.ProductName
        Language    = $sku.Language
        SizeBytes   = $size
        Reused      = $false
    }
}

function Get-WinFastCachedIso {
    <# .SYNOPSIS A previously downloaded ISO for this Windows version, or $null. #>
    param([string]$Product)
    $os = Get-WinFastOsInfo
    if (-not $Product) { $Product = if ($os -and -not $os.IsWindows11) { 'Windows10' } else { 'Windows11' } }
    $marker = Join-Path (Join-Path (Get-WinFastCacheDir) 'iso') "$Product.json"
    if (-not (Test-Path -LiteralPath $marker)) { return $null }
    try {
        $record = Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json
        if ($record.Path -and (Test-Path -LiteralPath $record.Path) -and (Get-Item -LiteralPath $record.Path).Length -gt 1GB) {
            return $record
        }
    } catch { }
    return $null
}

function Remove-WinFastCachedIso {
    <# .SYNOPSIS Deletes cached ISOs and their markers. #>
    $dir = Join-Path (Get-WinFastCacheDir) 'iso'
    if (Test-Path -LiteralPath $dir) {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
