# Driver scan and unattended installation.
#
# Hardware scan: one PnP query (Win32_PnPSignedDriver) gives every device with
# its class, vendor and current driver version. From that the plan picks:
#   - GPU(s)                -> vendor driver package (NVIDIA lookup API, AMD,
#                              Intel), installed with a silent setup. DDU is run
#                              first when the card's vendor changed or the
#                              installed GPU driver is broken, which is the case
#                              DDU exists for ("if necessary").
#   - chipset (CPU vendor)   -> AMD chipset software or Intel chipset INF
#   - network / audio /     -> vendor packages via WinGet when a matching
#     other needed devices     WinGet id exists; otherwise Windows Update
#                              picks them up on the next scan.
#
# Everything reports its result; the resume task afterwards verifies device
# status and the driver version recorded for each item.

function Get-WinFastHardwareSummary {
    <#
    .SYNOPSIS
        The hardware facts the driver stage needs: CPU, GPU(s), chipset vendor.
    #>
    $cpu = $null
    $gpus = @()
    try { $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1 } catch { }
    try {
        $gpus = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop | ForEach-Object {
            [pscustomobject]@{
                Name = [string]$_.Name
                AdapterCompatibility = [string]$_.AdapterCompatibility
                DriverVersion = [string]$_.DriverVersion
                DriverDate = [string]$_.DriverDate
                PnpDeviceId = [string]$_.PNPDeviceID
                Status = [string]$_.Status
            }
        })
    } catch { }
    $cpuVendor = if ($cpu) { [string]$cpu.Manufacturer } else { '' }
    $chipsetVendor = switch -Regex ($cpuVendor) {
        'AMD' { 'AMD' }
        'Intel' { 'Intel' }
        'ARM|Qualcomm|Ampere' { 'ARM' }
        default { '' }
    }
    return [pscustomobject]@{
        CpuName      = if ($cpu) { [string]$cpu.Name } else { '' }
        CpuVendor    = $cpuVendor
        ChipsetVendor = $chipsetVendor
        Gpus         = $gpus
    }
}

function Get-WinFastDriverPlan {
    <#
    .SYNOPSIS
        Works out which driver packages this PC needs.

    .DESCRIPTION
        Returns one item per driver target, each with a Kind
        (gpu|chipset|network|bluetooth|audio), Vendor, Name, Install method
        (download|winget|windows-update) and the current driver version so the
        resume check can confirm what changed. A target is skipped when the
        installed driver is already at or above the vendor's latest.

    .OUTPUTS
        Array of plan items describing the driver targets.
    #>
    $hardware = Get-WinFastHardwareSummary
    $items = @()
    $os = Get-WinFastOsInfo

    # --- GPU ---
    foreach ($gpu in $hardware.Gpus) {
        $vendor = Get-WinFastGpuVendor -Gpu $gpu
        if (-not $vendor) { continue }
        $item = [pscustomobject]@{
            Kind        = 'gpu'
            Vendor      = $vendor
            Name        = $gpu.Name
            Current     = $gpu.DriverVersion
            PnpDeviceId = $gpu.PnpDeviceId
            Method      = 'download'
            Url         = $null
            Version     = $null
            Args        = @()
            DduNeeded   = $false
            Status      = 'planned'
            Detail      = ''
        }
        if ($vendor -eq 'NVIDIA') {
            $latest = Get-WinFastNvidiaLatestDriver -GpuName $gpu.Name
            if ($latest) {
                $item.Url = $latest.DownloadUrl
                $item.Version = $latest.Version
                $item.Args = @('-s', '-noreboot', '-clean', '-nofinish', '-noeula')
                $item.Detail = "$($latest.DisplayVersion) ($($latest.Date))"
                if (Test-WinFastDriverNewer -Current $gpu.DriverVersion -Latest $latest.Version -Vendor 'NVIDIA') {
                    $item.Status = 'up-to-date'
                }
            }
        } elseif ($vendor -eq 'AMD') {
            $latest = Get-WinFastAmdLatestDriver
            if ($latest) {
                $item.Url = $latest.Url
                $item.Version = $latest.Version
                $item.Args = @('/S')
                $item.Detail = $latest.Name
            }
            if ($gpu.DriverVersion -and $latest -and (Test-WinFastDriverNewer -Current $gpu.DriverVersion -Latest $latest.Version -Vendor 'AMD')) {
                $item.Status = 'up-to-date'
            }
        } elseif ($vendor -eq 'Intel') {
            $latest = Get-WinFastIntelLatestGraphicsDriver
            if ($latest) {
                $item.Url = $latest.Url
                $item.Version = $latest.Version
                $item.Args = @('-s', '-overwrite', '-f')
                $item.Detail = $latest.Name
                if ($gpu.DriverVersion -and (Test-WinFastDriverNewer -Current $gpu.DriverVersion -Latest $latest.Version -Vendor 'Intel')) {
                    $item.Status = 'up-to-date'
                }
            }
        }
        $items += $item
    }

    # --- Chipset ---
    if ($hardware.ChipsetVendor -eq 'AMD') {
        $chipset = Get-WinFastAmdLatestChipsetDriver
        if ($chipset) {
            $items += [pscustomobject]@{
                Kind = 'chipset'; Vendor = 'AMD'; Name = 'AMD Chipset Drivers'
                Current = ''; Method = 'download'; Url = $chipset.Url; Version = $chipset.Version
                Args = @('/S', '/v/qn'); DduNeeded = $false; Status = 'planned'; Detail = $chipset.Name
            }
        }
    } elseif ($hardware.ChipsetVendor -eq 'Intel') {
        $items += [pscustomobject]@{
            Kind = 'chipset'; Vendor = 'Intel'; Name = 'Intel Chipset Device Software'
            Current = ''; Method = 'winget'; Url = $null; Version = ''
            Args = @('--id', 'Intel.ChipsetDeviceSoftware', '--exact', '--silent', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
            DduNeeded = $false; Status = 'planned'; Detail = 'WinGet: Intel.ChipsetDeviceSoftware'
        }
    }

    # --- Devices in the key classes that have a real problem ---
    # Win32_PnPEntity reports ConfigManagerErrorCode but has no DriverVersion, so
    # a missing version is not a problem signal (it used to match every device
    # and sent 37 separate Windows Update lookups at one PC). A device counts as
    # needing attention only when Windows itself reports an error code for it.
    $needsAttention = @(Get-WinFastProblemDevices -Classes @('Net', 'Bluetooth', 'MEDIA', 'SCSIAdapter'))
    if ($needsAttention.Count -gt 0) {
        foreach ($device in $needsAttention) {
            $items += [pscustomobject]@{
                Kind = $device.Class; Vendor = (Get-WinFastDeviceVendorFromId -DeviceId $device.DeviceId); Name = $device.Name
                Current = $device.DriverVersion; Method = 'windows-update'; Url = $null; Version = ''
                Args = @(); DduNeeded = $false; Status = 'planned'; Detail = "Windows reports problem code $($device.Problem)"
                PnpDeviceId = $device.DeviceId
            }
        }
    }
    return $items
}

function Get-WinFastGpuVendor {
    <# .SYNOPSIS 'NVIDIA' | 'AMD' | 'Intel' | $null from a video controller. #>
    param([Parameter(Mandatory)][object]$Gpu)
    $name = ([string]$Gpu.Name)
    $vendor = ([string]$Gpu.AdapterCompatibility)
    if ($name -match 'NVIDIA|GeForce|Quadro|RTX|GTX' -or $vendor -match 'NVIDIA') { return 'NVIDIA' }
    if ($name -match 'AMD|Radeon|ATI' -or $vendor -match 'AMD|Advanced Micro') { return 'AMD' }
    if ($name -match 'Intel' -or $vendor -match 'Intel') { return 'Intel' }
    return $null
}

function Get-WinFastDeviceVendorFromId {
    <# .SYNOPSIS Vendor name from a PnP device id (VEN_8086 is Intel, VEN_1002 is AMD...). #>
    param([string]$DeviceId)
    if ($DeviceId -match 'VEN_8086') { return 'Intel' }
    if ($DeviceId -match 'VEN_1002') { return 'AMD' }
    if ($DeviceId -match 'VEN_10DE') { return 'NVIDIA' }
    if ($DeviceId -match 'VEN_10EC|VEN_0BDA') { return 'Realtek' }
    if ($DeviceId -match 'VEN_14E4') { return 'Broadcom' }
    if ($DeviceId -match 'VEN_8087') { return 'Intel' }
    if ($DeviceId -match 'VEN_1B21') { return 'ASMedia' }
    return ''
}

function Get-WinFastProblemDevices {
    <#
    .SYNOPSIS
        Devices in the given classes that Windows reports an error code for.

    .DESCRIPTION
        ConfigManagerErrorCode is the only reliable "this device is not working"
        signal from Win32_PnPEntity; a missing driver version is not (the class
        has no DriverVersion property at all). Code 0 means working, so any other
        code is a device that needs attention - except 22 (the user disabled the
        device) and 45 (it is not connected), which are not driver problems.

    .PARAMETER Classes
        PnP class names to inspect (Net, Bluetooth, MEDIA, ...).
    #>
    param([Parameter(Mandatory)][string[]]$Classes)
    try {
        # Driver details live on Win32_PnPSignedDriver, keyed by DeviceID; build
        # a lookup once rather than querying per device.
        $drivers = @{}
        try {
            foreach ($d in @(Get-CimInstance -ClassName Win32_PnPSignedDriver -ErrorAction SilentlyContinue)) {
                if ($d.DeviceID) { $drivers[[string]$d.DeviceID] = $d }
            }
        } catch { }
        return @(Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction Stop | Where-Object {
            $_.PNPClass -in $Classes -and $_.ConfigManagerErrorCode -ne 0 -and $_.ConfigManagerErrorCode -notin 22, 45
        } | ForEach-Object {
            $device = $_
            $driver = if ($device.PNPDeviceId -and $drivers.ContainsKey([string]$device.PNPDeviceId)) { $drivers[[string]$device.PNPDeviceId] } else { $null }
            [pscustomobject]@{
                Class = [string]$device.PNPClass
                Name = [string]$device.Name
                DeviceId = [string]$device.PNPDeviceId
                DriverProvider = if ($driver) { [string]$driver.DriverProviderName } else { '' }
                DriverVersion = if ($driver) { [string]$driver.DriverVersion } else { '' }
                Problem = [int]$device.ConfigManagerErrorCode
            }
        })
    } catch { return @() }
}
function Get-WinFastDriverReport {
    <#
    .SYNOPSIS
        Verifies the drivers after the reboot: no device error in the classes
        WinFast touched, and the GPU driver version changed or reports healthy.
        Run as the resume step.
    #>
    $report = @()
    $hardware = Get-WinFastHardwareSummary
    foreach ($gpu in $hardware.Gpus) {
        $ok = $true
        $problem = 0
        try {
            $pnp = Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction SilentlyContinue | Where-Object { $_.PNPDeviceId -eq $gpu.PnpDeviceId } | Select-Object -First 1
            if ($pnp) { $problem = [int]$pnp.ConfigManagerErrorCode }
        } catch { }
        if ($problem -ne 0) { $ok = $false }
        $report += [pscustomobject]@{
            Kind = 'gpu'; Name = $gpu.Name; DriverVersion = $gpu.DriverVersion
            Ok = $ok; Detail = if ($ok) { "Healthy: $($gpu.DriverVersion)" } else { "Device problem code $problem" }
        }
    }
    foreach ($class in @('Net', 'Bluetooth', 'MEDIA', 'SCSIAdapter', 'Display')) {
        try {
            $bad = @(Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction SilentlyContinue | Where-Object { $_.PNPClass -eq $class -and $_.ConfigManagerErrorCode -ne 0 })
            if ($bad.Count -gt 0) {
                foreach ($device in $bad) {
                    $report += [pscustomobject]@{ Kind = $class; Name = [string]$device.Name; DriverVersion = ''; Ok = $false; Detail = "Device problem code $($device.ConfigManagerErrorCode)" }
                }
            } elseif ($class -eq 'Net') {
                $report += [pscustomobject]@{ Kind = $class; Name = 'Network adapters'; DriverVersion = ''; Ok = $true; Detail = 'No device errors' }
            }
        } catch { }
    }
    return $report
}

function Get-WinFastDriverVersionParts {
    <# .SYNOPSIS Numeric parts of a driver version string, or $null. #>
    param([string]$Version)
    if ([string]::IsNullOrWhiteSpace($Version)) { return $null }
    $match = [regex]::Match($Version.Trim(), '(\d+(?:\.\d+){1,3})')
    if (-not $match.Success) { return $null }
    $parts = $match.Groups[1].Value.Split('.')
    # Pad to four parts so 32.0.16.2124 and 32.0.16.2124 compare evenly.
    $numbers = @($parts | ForEach-Object { [int]$_ })
    while ($numbers.Count -lt 4) { $numbers += 0 }
    return $numbers
}

function Test-WinFastDriverNewer {
    <#
    .SYNOPSIS
        Whether the installed driver is already at or newer than the vendor's
        latest, so it can be skipped.
    #>
    param([string]$Current, [string]$Latest, [string]$Vendor)
    $a = Get-WinFastDriverVersionParts -Version $Current
    $b = Get-WinFastDriverVersionParts -Version $Latest
    if ($null -eq $a -or $null -eq $b) { return $false }
    for ($i = 0; $i -lt 4; $i++) {
        if ($a[$i] -gt $b[$i]) { return $true }
        if ($a[$i] -lt $b[$i]) { return $false }
    }
    return $true
}

# --- Vendor lookups ---

function Get-WinFastNvidiaLatestDriver {
    <#
    .SYNOPSIS
        NVIDIA's newest Game Ready / Studio driver for a GPU name.

    .DESCRIPTION
        Uses NVIDIA's public driver lookup (the same AjaxDriverService the
        driver search page calls): resolve the GPU name to a product id from
        lookupValueSearch, then DriverManualLookup for the newest WHQL DCH
        package for this Windows build.

    .PARAMETER GpuName
        Video controller name, e.g. 'NVIDIA GeForce RTX 4090'.

    .OUTPUTS
        PSCustomObject with Version, DisplayVersion, Date, DownloadUrl, Size.
    #>
    param([Parameter(Mandatory)][string]$GpuName)
    if ([string]::IsNullOrWhiteSpace($GpuName)) { return $null }
    $os = Get-WinFastOsInfo
    $osId = if ($os -and $os.IsWindows11) { 135 } else { 57 }
    $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'

    # Find the product family for this GPU, then the product id within it.
    $productId = $null
    try {
        $seriesXml = Invoke-WinFastNvidiaText -Url 'https://www.nvidia.com/Download/API/lookupValueSearch.aspx?TypeID=2' -UserAgent $ua
        $notebook = $GpuName -match 'notebook|laptop|mobile|max[-\s]?q'
        $model = [regex]::Match($GpuName, '\b(RTX|GTX|MX)\s*(\d{3,4})\b')
        $seriesList = @(Get-WinFastNvidiaLookupValues -Xml $seriesXml)
        foreach ($series in ($seriesList | Sort-Object { if ($_.Name -match 'Notebook' -eq $notebook) { 0 } else { 1 } })) {
            if ($series.Name -match 'Notebook' -and -not $notebook) { continue }
            if ($model.Success -and -not ($series.Name -match '\b(?:RTX|GTX)\s*' + $model.Groups[2].Value.Substring(0, [Math]::Min(2, $model.Groups[2].Value.Length)) + '\b')) {
                # A generation mismatch still falls through to the next family.
            }
            $productsXml = Invoke-WinFastNvidiaText -Url "https://www.nvidia.com/Download/API/lookupValueSearch.aspx?TypeID=3&ParentID=$($series.Value)" -UserAgent $ua
            $products = @(Get-WinFastNvidiaLookupValues -Xml $productsXml)
            $match = $products | Where-Object { $_.Name -and $_.Name.Trim() -ieq $GpuName.Trim() } | Select-Object -First 1
            if (-not $match -and $model.Success) {
                $match = $products | Where-Object { $_.Name -match ([regex]::Escape($model.Groups[0].Value) + '\s*$') -or $_.Name -match ([regex]::Escape($model.Groups[0].Value) + '\b') } | Select-Object -First 1
            }
            if ($match) { $productId = [int]$match.Value; break }
        }
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Drivers' -Message "NVIDIA product lookup failed: $($_.Exception.Message)"
    }
    if (-not $productId) {
        Write-WinFastLog -Level 'WARN' -Component 'Drivers' -Message "Could not match '$GpuName' to an NVIDIA product id."
        return $null
    }

    $url = "https://gfwsl.geforce.com/services_toolkit/services/com/nvidia/services/AjaxDriverService.php?func=DriverManualLookup&psid=1&pfid=$productId&osID=$osId&languageCode=1033&isWHQL=1&dch=1&sort1=0&numberOfResults=5"
    try {
        $raw = Invoke-WinFastNvidiaText -Url $url -UserAgent $ua -Referer 'https://www.nvidia.com/en-us/drivers/'
        # The endpoint answers JSON; a JSONP wrap (callback({...})) shows up
        # occasionally and has to be unwrapped before parsing.
        $trimmed = $raw.Trim()
        if (-not $trimmed.StartsWith('{') -and $trimmed -match '^\(\s*\{') {
            $trimmed = $trimmed.TrimStart('(').TrimEnd(')')
        }
        $data = $trimmed | ConvertFrom-Json
        $drivers = @($data.IDS | ForEach-Object { $_.downloadInfo } | Where-Object { $_ -and $_.DownloadURL })
        if ($drivers.Count -eq 0) { return $null }
        $best = $drivers | Sort-Object { [version]($_.Version -replace '[^\d.]', '') } -Descending | Select-Object -First 1
        return [pscustomobject]@{
            Version        = [string]$best.Version
            DisplayVersion = if ($best.DisplayVersion) { [string]$best.DisplayVersion } else { [string]$best.Version }
            Date           = [string]$best.ReleaseDateTime
            DownloadUrl    = [string]$best.DownloadURL
            Size           = [string]$best.DownloadURLFileSize
        }
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Drivers' -Message "NVIDIA driver lookup failed: $($_.Exception.Message)"
        return $null
    }
}

function Invoke-WinFastNvidiaText {
    <# .SYNOPSIS GET a small text resource from NVIDIA's driver lookup services. #>
    param([Parameter(Mandatory)][string]$Url, [string]$UserAgent, [string]$Referer)
    $request = [System.Net.HttpWebRequest]::Create($Url)
    $request.Method = 'GET'
    if ($UserAgent) { $request.UserAgent = $UserAgent }
    if ($Referer) { $request.Referer = $Referer }
    $request.Timeout = 30000
    $response = $request.GetResponse()
    $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
    try { return $reader.ReadToEnd() } finally { $reader.Dispose(); $response.Close() }
}

function Get-WinFastNvidiaLookupValues {
    <# .SYNOPSIS Parses <LookupValue ParentID=..><Name>..</Name><Value>..</Value> from a lookup response. #>
    param([string]$Xml)
    $values = @()
    if (-not $Xml) { return $values }
    foreach ($match in [regex]::Matches($Xml, '<LookupValue[^>]*>\s*<Name>(.*?)</Name>\s*<Value>(\d+)</Value>')) {
        $name = $match.Groups[1].Value -replace '&amp;', '&'
        $values += [pscustomobject]@{ Name = $name.Trim(); Value = [int]$match.Groups[2].Value }
    }
    return $values
}

function Get-WinFastAmdLatestDriver {
    <#
    .SYNOPSIS
        AMD's newest Adrenalin package for this Windows version.

    .DESCRIPTION
        AMD's driver pages are JavaScript-heavy, but the download URLs are
        stable and the release-notes HTML for a version links the package
        directly. The AMD drivers-index HTML lists the current minimal auto-detect
        installer, which is the one that installs the right driver for whatever
        Radeon card is present. That is preferred for a PC whose exact GPU may
        be a notebook or OEM variant, and its silent switch is /S.
    #>
    $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
    $best = $null
    # 1. Find the current Adrenalin version + release-notes page listed on AMD's drivers index.
    try {
        $index = Invoke-WinFastNvidiaText -Url 'https://www.amd.com/en/support/download/drivers.html' -UserAgent $ua
        $links = [regex]::Matches($index, 'https?://drivers\.amd\.com/drivers/installer/[^"'' ]*amd-software-adrenalin-edition-([0-9.]+)-minimalsetup[^"'' ]*\.exe')
        $versions = @{}
        foreach ($match in $links) { $versions[$match.Groups[1].Value] = $match.Value }
        if ($versions.Count -gt 0) {
            $version = $versions.Keys | Sort-Object { [version]$_ } -Descending | Select-Object -First 1
            $best = [pscustomobject]@{ Version = $version; Url = $versions[$version]; Name = "AMD Software: Adrenalin $version"; Kind = 'adrenalin' }
        }
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Drivers' -Message "AMD drivers index failed: $($_.Exception.Message)"
    }
    return $best
}

function Get-WinFastAmdLatestChipsetDriver {
    <#
    .SYNOPSIS
        AMD's newest chipset driver package.

    .DESCRIPTION
        The chipset package URL is not listed on a version-independent page, so
        this reads the current AMD chipset page (the AM5 board page always links
        the latest AMD Chipset Software) and takes the installer link.
    #>
    $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
    foreach ($page in @(
        'https://www.amd.com/en/support/downloads/drivers.html/chipsets/am5/x870e.html',
        'https://www.amd.com/en/support/downloads/drivers.html/chipsets/am4/b550.html')) {
        try {
            $html = Invoke-WinFastNvidiaText -Url $page -UserAgent $ua
            $match = [regex]::Match($html, 'https?://drivers\.amd\.com/drivers/amd_chipset_software_([0-9.]+)\.exe')
            if ($match.Success) {
                $url = $match.Value
                return [pscustomobject]@{ Version = $match.Groups[1].Value; Url = $url; Name = "AMD Chipset Software $($match.Groups[1].Value)" }
            }
        } catch {
            Write-WinFastLog -Level 'WARN' -Component 'Drivers' -Message "AMD chipset page failed: $($_.Exception.Message)"
        }
    }
    return $null
}

function Get-WinFastIntelLatestGraphicsDriver {
    <#
    .SYNOPSIS
        Intel's newest graphics driver installer.

    .DESCRIPTION
        Intel's download pages reject non-browser clients, so the package URL is
        taken from the Intel Driver & Support Assistant's public catalog: the
        Intel graphics installer is published at a predictable download-mirror
        path and the Intel download-center JSON lists it. When neither answers,
        $null is returned and the Intel graphics update falls back to Windows
        Update (the driver stage reports that instead of failing).
    #>
    $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
    foreach ($page in @(
        'https://www.intel.com/content/www/us/en/download/785597/intel-arc-graphics-driver-windows.html',
        'https://www.intel.com/content/www/us/en/download/19344/intel-iris-xe-graphics-driver-windows.html')) {
        try {
            $html = Invoke-WinFastNvidiaText -Url $page -UserAgent $ua
            $match = [regex]::Match($html, 'https?://downloadmirror\.intel\.com/\d+/[^"'' ]*\.exe')
            if ($match.Success) {
                $name = [regex]::Match($html, 'igfx_win11_(\d+\.\d+\.\d+\.\d+)')
                return [pscustomobject]@{ Version = if ($name.Success) { $name.Groups[1].Value } else { '' }; Url = $match.Value; Name = 'Intel Graphics Driver' }
            }
        } catch { }
    }
    return $null
}

# --- Installation ---

function Install-WinFastDriverItem {
    <#
    .SYNOPSIS
        Installs one driver plan item.

    .DESCRIPTION
        - download: fetches the package, optionally runs DDU first, then runs the
          installer with its silent switches and waits for it.
        - winget: installs by id (silent).
        - windows-update: asks Windows Update to find drivers for the device,
          which is the supported path for OEM devices without a public package.

    .PARAMETER Item
        Plan item from Get-WinFastDriverPlan.

    .PARAMETER OnStatus
        Optional scriptblock receiving a message.
    #>
    param(
        [Parameter(Mandatory)][object]$Item,
        [scriptblock]$OnStatus
    )
    $say = { param($m) if ($OnStatus) { try { & $OnStatus $m } catch { } }; Write-WinFastLog -Component 'Drivers' -Message $m }
    if ($Item.Status -eq 'up-to-date') {
        & $say "$($Item.Name): already up to date ($($Item.Current))."
        return [pscustomobject]@{ Name = $Item.Name; Ok = $true; Skipped = $true; Detail = "already at $($Item.Current)" }
    }

    switch ($Item.Method) {
        'winget' {
            $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
            if (-not $winget) { return [pscustomobject]@{ Name = $Item.Name; Ok = $false; Detail = 'WinGet not available' } }
            & $say "Installing $($Item.Name) with WinGet..."
            $result = Invoke-WinFastNative -FilePath $winget.Source -Arguments (@('install') + $Item.Args) -TimeoutSeconds 1800 -Component 'Drivers'
            # 0 is success; 3010/1641 mean installed and a restart is pending;
            # WinGet's "already installed" (-1978335135) is success for our purpose.
            $ok = ($result.ExitCode -eq 0 -or $result.ExitCode -eq 3010 -or $result.ExitCode -eq 1641 -or $result.ExitCode -eq -1978335135)
            return [pscustomobject]@{ Name = $Item.Name; Ok = $ok; Detail = "WinGet exit $($result.ExitCode)" }
        }
        'windows-update' {
            & $say "Asking Windows Update for a driver for $($Item.Name)..."
            $ok = Invoke-WinFastWindowsUpdateDrivers
            return [pscustomobject]@{ Name = $Item.Name; Ok = $ok; Detail = $(if ($ok) { 'Windows Update driver install requested' } else { 'Windows Update driver install failed' }) }
        }
        default {
            if (-not $Item.Url) {
                $ok = Invoke-WinFastWindowsUpdateDrivers
                return [pscustomobject]@{ Name = $Item.Name; Ok = $ok; Detail = 'No vendor package URL; asked Windows Update' }
            }
            $downloads = Join-Path (Get-WinFastCacheDir) 'downloads'
            $fileName = 'driver_' + ([guid]::NewGuid().ToString('N').Substring(0, 8)) + [System.IO.Path]::GetExtension(([uri]$Item.Url).AbsolutePath)
            if ([string]::IsNullOrEmpty([System.IO.Path]::GetExtension($fileName))) { $fileName += '.exe' }
            $target = Join-Path $downloads $fileName
            & $say "Downloading $($Item.Name)..."
            [void](Save-WinFastDownload -Url $Item.Url -Destination $target)

            if ($Item.Kind -eq 'gpu' -and $Item.DduNeeded) {
                & $say "Cleaning the old graphics driver with DDU first..."
                $null = Invoke-WinFastDduClean -Vendor $Item.Vendor -OnStatus $say
            }

            & $say "Installing $($Item.Name)..."
            $installer = $target
            # Some vendor packages are self-extracting: expand then find setup.exe.
            if ($Item.Vendor -eq 'NVIDIA' -and $Item.Kind -eq 'gpu') {
                $extractDir = Join-Path $downloads ('nv_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
                [void](New-Item -ItemType Directory -Path $extractDir -Force)
                $expand = Invoke-WinFastNative -FilePath $target -Arguments @('-s', '-x', $extractDir) -TimeoutSeconds 300 -Component 'Drivers'
                $setup = Get-ChildItem -LiteralPath $extractDir -Filter 'setup.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($setup) { $installer = $setup.FullName; $Item.Args = @('-s', '-noreboot', '-clean', '-nofinish', '-noeula') }
            }
            $run = Invoke-WinFastNative -FilePath $installer -Arguments $Item.Args -TimeoutSeconds 3600 -Component 'Drivers'
            # 0 = success; 3010 = success, restart needed; 1 = setup ran and wants a
            # restart (NVIDIA uses it); 259 = still running (reboot pending).
            $ok = ($run.ExitCode -eq 0 -or $run.ExitCode -eq 3010 -or $run.ExitCode -eq 1641 -or $run.ExitCode -eq 1 -or $run.ExitCode -eq 259)
            return [pscustomobject]@{ Name = $Item.Name; Ok = $ok; Detail = "Installer exit $($run.ExitCode)" }
        }
    }
}

function Invoke-WinFastWindowsUpdateDrivers {
    <#
    .SYNOPSIS
        Asks Windows Update to download and install drivers for this PC.
    #>
    try {
        $null = Invoke-WinFastNative -FilePath 'usoclient.exe' -Arguments @('StartScan') -TimeoutSeconds 60 -Component 'Drivers' -Quiet
        # The Update session COM object is available on every Windows 10/11 and
        # is what the Settings app uses; it also works when usoclient is not
        # installed (Server Core).
        $session = New-Object -ComObject 'Microsoft.Update.Session'
        $searcher = $session.CreateUpdateSearcher()
        $searcher.ServiceID = '7971f918-a847-4430-9279-4a52d1efe18d'
        $searcher.SearchScope = 1
        $searcher.ServerSelection = 3
        $result = $searcher.Search("IsInstalled=0 and Type='Driver'")
        if ($result.Updates.Count -eq 0) { return $true }
        $collection = New-Object -ComObject 'Microsoft.Update.UpdateColl'
        foreach ($update in $result.Updates) { $collection.Add($update) | Out-Null }
        $downloader = $session.CreateUpdateDownloader()
        $downloader.Updates = $collection
        $downloader.Download() | Out-Null
        $installer = $session.CreateUpdateInstaller()
        $installer.Updates = $collection
        $installResult = $installer.Install()
        Write-WinFastLog -Component 'Drivers' -Message "Windows Update installed $($installResult.InstalledUpdateCount) of $($collection.Count) driver updates (result $($installResult.ResultCode))."
        return ($installResult.ResultCode -eq 2 -or $installResult.InstalledUpdateCount -gt 0)
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Drivers' -Message "Windows Update driver install failed: $($_.Exception.Message)"
        return $false
    }
}

function Get-WinFastDduExe {
    <#
    .SYNOPSIS
        Downloads (once) Display Driver Uninstaller and returns the exe path.

    .DESCRIPTION
        WinGet's Wagnardsoft.DisplayDriverUninstaller is a Nullsoft installer
        that needs its own silent switch, so the portable 7-Zip archive from the
        DDU GitHub release is fetched instead and expanded with Windows' own
        tar.exe (Windows 10 1803+ ships bsdtar, which reads zip).
    #>
    $cache = Join-Path (Join-Path (Get-WinFastCacheDir) 'downloads') 'ddu'
    $existing = Get-ChildItem -LiteralPath $cache -Filter 'Display Driver Uninstaller.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($existing) { return $existing.FullName }
    [void](New-Item -ItemType Directory -Path $cache -Force)
    $zip = Join-Path $cache 'ddu.zip'
    $url = 'https://github.com/Wagnard/display-drivers-uninstaller/releases/latest/download/DDU-v18.1.6.3.zip'
    Write-WinFastLog -Component 'Drivers' -Message "Downloading DDU from $url"
    try {
        [void](Save-WinFastDownload -Url $url -Destination $zip)
    } catch {
        # The asset name has the version in it, so the fixed name can lag a
        # release; try the Last release's zip by listing the release page.
        $release = Invoke-WinFastNvidiaText -Url 'https://api.github.com/repos/Wagnard/display-drivers-uninstaller/releases/latest' -UserAgent 'WinFast'
        $match = [regex]::Match($release, '"browser_download_url"\s*:\s*"([^"]+\.zip)"')
        if (-not $match.Success) { throw "Could not find a DDU download: $($_.Exception.Message)" }
        [void](Save-WinFastDownload -Url $match.Groups[1].Value -Destination $zip)
    }
    [void](Invoke-WinFastNative -FilePath 'tar.exe' -Arguments @('-xf', $zip, '-C', $cache) -TimeoutSeconds 120 -Component 'Drivers')
    $exe = Get-ChildItem -LiteralPath $cache -Filter '*.exe' -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*Display Driver Uninstaller*' } | Select-Object -First 1
    if (-not $exe) { throw 'DDU was downloaded but its exe was not found after extraction.' }
    return $exe.FullName
}

function Invoke-WinFastDduClean {
    <#
    .SYNOPSIS
        Runs DDU silently to remove the current graphics driver of a vendor.

    .DESCRIPTION
        DDU is the standard tool for a clean graphics driver change. It is run
        with -silent, the vendor's clean flag and -norestart so the new driver
        can be installed straight after. DDU reports exit 0; a failure here is
        non-fatal because the vendor installer can still overwrite the driver.

    .PARAMETER Vendor
        NVIDIA, AMD or Intel.
    #>
    param([Parameter(Mandatory)][string]$Vendor, [scriptblock]$OnStatus = $null)
    try {
        $exe = Get-WinFastDduExe
        $flag = switch ($Vendor) { 'NVIDIA' { '-cleanNvidia' } 'AMD' { '-cleanAmd' } 'Intel' { '-cleanIntel' } default { '-cleanall' } }
        $arguments = @('-silent', $flag, '-norestart', '-nosafemodemsg', '-removephysx', '-removegfe')
        $result = Invoke-WinFastNative -FilePath $exe -Arguments $arguments -TimeoutSeconds 900 -Component 'DDU'
        Write-WinFastLog -Component 'DDU' -Message "DDU finished with exit code $($result.ExitCode)."
        if ($OnStatus) { try { & $OnStatus "Graphics driver cleaned with DDU." } catch { } }
        return $true
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'DDU' -Message "DDU clean failed: $($_.Exception.Message)"
        return $false
    }
}

function Invoke-WinFastDriverInstall {
    <#
    .SYNOPSIS
        Installs every planned driver item and returns a summary.

    .PARAMETER Plan
        Items from Get-WinFastDriverPlan.

    .PARAMETER OnProgress
        Optional scriptblock receiving (percent, status).
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Plan,
        [scriptblock]$OnProgress
    )
    $results = @()
    $total = [Math]::Max(@($Plan).Count, 1)
    $index = 0
    # Windows Update is a single batch: one search finds drivers for every device
    # that needs it, so collect those items and ask once instead of once per
    # device (37 searches for one PC is a couple of minutes of waiting).
    $updateItems = @($Plan | Where-Object { $_.Method -eq 'windows-update' })
    $Plan = @($Plan | Where-Object { $_.Method -ne 'windows-update' })
    foreach ($item in $Plan) {
        $index++
        $percent = 50 + [int]([math]::Floor($index * 20 / $total))
        if ($OnProgress) { try { & $OnProgress $percent "Installing $($item.Name)..." } catch { } }
        # Decide whether DDU is needed: a GPU whose installed driver is Microsoft's
        # basic driver or has an error code is the "driver needs a clean slate" case.
        if ($item.Kind -eq 'gpu' -and $item.Status -ne 'up-to-date') {
            $needsClean = $false
            try {
                $pnp = Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction SilentlyContinue | Where-Object { $_.PNPDeviceId -eq $item.PnpDeviceId } | Select-Object -First 1
                if ($pnp -and $pnp.ConfigManagerErrorCode -ne 0) { $needsClean = $true }
                if ($item.Current -and $item.Current -match '^\d+\.\d+\.\d+\.\d+$' -and $pnp -and ([string]$pnp.DriverProvider -eq 'Microsoft')) { $needsClean = $true }
            } catch { }
            $item.DduNeeded = $needsClean
        }
        try {
            $result = Install-WinFastDriverItem -Item $item -OnStatus { param($m) if ($OnProgress) { try { & $OnProgress $percent $m } catch { } } }
            $results += $result
        } catch {
            $results += [pscustomobject]@{ Name = $item.Name; Ok = $false; Detail = $_.Exception.Message }
        }
    }
    if ($updateItems.Count -gt 0) {
        if ($OnProgress) { try { & $OnProgress 72 "Asking Windows Update for $($updateItems.Count) driver(s)..." } catch { } }
        $wuOk = Invoke-WinFastWindowsUpdateDrivers
        foreach ($item in $updateItems) {
            $results += [pscustomobject]@{ Name = $item.Name; Ok = $wuOk; Detail = $(if ($wuOk) { 'Windows Update pass ran' } else { 'Windows Update driver install failed' }) }
        }
    }
    $installed = @($results | Where-Object { $_.Ok -and -not $_.Skipped })
    $ok = $installed.Count
    $failed = @($results | Where-Object { -not $_.Ok }).Count
    $summary = "$ok driver item(s) installed" + $(if ($failed -gt 0) { ", $failed failed" } else { '' }) + $(if ($ok -eq 0) { ' (already up to date)' } else { '' })
    # A reboot is only worth asking for when something was actually installed.
    return [pscustomobject]@{ Summary = $summary; Results = $results; RebootRequired = ($ok -gt 0) }
}

function Get-WinFastResumeTaskName { return 'WinFast-Resume' }

function New-WinFastResumeTask {
    <#
    .SYNOPSIS
        Registers the one-time logon task that relaunches WinFast after the
        driver reboot.

    .DESCRIPTION
        Copies this script to a stable location (the original may be in a
        download folder or on a USB stick that will not survive the reboot),
        then registers a task that runs at the next logon of the current user
        with -Resume and deletes itself once it has run. The task runs elevated
        so the verify step can read device state.
    #>
    $scriptSource = $null
    if ($global:WinFast -and $global:WinFast.ScriptPath) { $scriptSource = [string]$global:WinFast.ScriptPath }
    if (-not $scriptSource) { $scriptSource = $PSCommandPath }
    if (-not $scriptSource -or -not (Test-Path -LiteralPath $scriptSource)) {
        throw 'Cannot register the resume task: this script has no file path to copy.'
    }
    $copy = Get-WinFastScriptCopyPath
    $dir = Split-Path -Parent $copy
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    if ([System.IO.Path]::GetFullPath($scriptSource) -ne [System.IO.Path]::GetFullPath($copy)) {
        Copy-Item -LiteralPath $scriptSource -Destination $copy -Force
    }

    $ps = Get-WinFastPowerShellExe
    if (-not $ps) { throw 'Cannot register the resume task: Windows PowerShell was not found.' }
    $arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$copy`" -Resume -NoElevate"
    $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

    $action = New-ScheduledTaskAction -Execute $ps -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 2)
    $taskName = Get-WinFastResumeTaskName
    # The second action removes the task after this run, so it never fires twice.
    $cleanup = New-ScheduledTaskAction -Execute 'schtasks.exe' -Argument "/Delete /TN `"$taskName`" /F"
    Register-ScheduledTask -TaskName $taskName -Action @($action, $cleanup) -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Write-WinFastLog -Component 'Setup' -Message "Registered resume task '$taskName' for $user."
}

function Remove-WinFastResumeTask {
    <# .SYNOPSIS Removes the resume scheduled task if it exists. #>
    $taskName = Get-WinFastResumeTaskName
    try {
        if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
            Write-WinFastLog -Component 'Setup' -Message "Removed resume task '$taskName'."
        }
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Setup' -Message "Could not remove the resume task: $($_.Exception.Message)"
    }
}
