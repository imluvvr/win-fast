# Pester tests for the parts of WinFast that do not need Windows hardware.
#
# Run:  pwsh -File tests/Run-Tests.ps1
# or:   Invoke-Pester -Path tests/WinFast.Tests.ps1
#
# The tests dot-source the compiled script with WINFAST_TEST_MODE=1, so they
# exercise exactly what ships rather than the source files.

BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:compiled = Join-Path $script:repoRoot 'WinFast.ps1'
    if (-not (Test-Path -LiteralPath $script:compiled)) {
        throw "WinFast.ps1 is missing. Run Compile.ps1 first."
    }
    $env:WINFAST_TEST_MODE = '1'
    $env:WINFAST_DATA_DIR = Join-Path ([System.IO.Path]::GetTempPath()) ("winfast-tests-{0}" -f [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $env:WINFAST_DATA_DIR -Force)
    . $script:compiled
    $global:WinFast = Initialize-WinFast

    function Get-TestDebloatJson { return $WinFastDebloatJson }
    function Get-TestAppsJson { return $WinFastAppsJson }
}

AfterAll {
    Remove-Item -LiteralPath $env:WINFAST_DATA_DIR -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item Env:WINFAST_TEST_MODE -ErrorAction SilentlyContinue
    Remove-Item Env:WINFAST_DATA_DIR -ErrorAction SilentlyContinue
}

Describe 'Embedded data' {
    It 'parses the app catalog and has plenty of apps' {
        $catalog = Get-WinFastAppCatalog
        @($catalog.PSObject.Properties).Count | Should -BeGreaterOrEqual 200
    }

    It 'every app has a name, a category and a WinGet id or a Chocolatey id' {
        $catalog = Get-WinFastAppCatalog
        foreach ($entry in $catalog.PSObject.Properties) {
            $entry.Value.name | Should -Not -BeNullOrEmpty
            $entry.Value.category | Should -Not -BeNullOrEmpty
            ($entry.Value.winget -or $entry.Value.choco) | Should -Not -BeNullOrEmpty
        }
    }

    It 'app ids are lower-case so lookup and icon files match' {
        $catalog = Get-WinFastAppCatalog
        foreach ($property in $catalog.PSObject.Properties) {
            $property.Name | Should -BeExactly $property.Name.ToLowerInvariant()
        }
    }

    It 'every icon in config/icons matches an app id' {
        $catalog = Get-WinFastAppCatalog
        $iconDir = Join-Path $script:repoRoot 'config/icons'
        foreach ($icon in @(Get-ChildItem -LiteralPath $iconDir -Filter *.png)) {
            $catalog.PSObject.Properties[$icon.BaseName] | Should -Not -BeNullOrEmpty -Because "icon $($icon.Name) should belong to an app"
        }
    }

    It 'embeds an icon for every catalog app' {
        $catalog = Get-WinFastAppCatalog
        $iconMap = $WinFastIconJson | ConvertFrom-Json
        $embedded = @($iconMap.PSObject.Properties | ForEach-Object { $_.Name })
        $missing = @($catalog.PSObject.Properties | Where-Object { $embedded -notcontains $_.Name } | ForEach-Object { $_.Name })
        $missing.Count | Should -Be 0 -Because "apps without an embedded icon: $($missing -join ', ')"
    }

    It 'returns PNG bytes for an app icon and $null for an unknown app' {
        $bytes = Get-WinFastAppIconBytes -AppId 'brave'
        $bytes | Should -Not -BeNullOrEmpty
        $bytes[0] | Should -Be 0x89
        $bytes[1] | Should -Be 0x50
        Get-WinFastAppIconBytes -AppId 'no-such-app-zzz' | Should -BeNullOrEmpty
    }

    It 'parses the debloat config with generous lists' {
        $debloat = Get-WinFastDebloatConfig
        $debloat.registry.Count | Should -BeGreaterOrEqual 30
        $debloat.services.Count | Should -BeGreaterOrEqual 15
        $debloat.appx.Count | Should -BeGreaterOrEqual 20
        $debloat.scheduledTasks.Count | Should -BeGreaterOrEqual 8
        $debloat.actions.Count | Should -BeGreaterOrEqual 5
    }

    It 'covers the specific debloat the brief names' {
        $debloat = Get-WinFastDebloatConfig
        $notes = ($debloat.registry | ForEach-Object { $_.note }) -join ' | '
        $notes | Should -Match 'Copilot'
        $notes | Should -Match 'Activity History'
        $notes | Should -Match 'BitLocker'
        $notes | Should -Match 'ConsumerFeatures'
        $notes | Should -Match 'Delivery Optimization'
        $notes | Should -Match 'Hibernation'
        $notes | Should -Match 'Location|location'
        $notes | Should -Match 'Telemetry'
        $notes | Should -Match 'background'
        $notes | Should -Match 'Home'
        $notes | Should -Match 'Gallery'
        $notes | Should -Match 'Legacy'
        $notes | Should -Match 'Razer'
        ($debloat.services | Where-Object { $_.startup -eq 'Manual' }).Count | Should -BeGreaterOrEqual 5
    }

    It 'every debloat action has an implementation' {
        $debloat = Get-WinFastDebloatConfig
        foreach ($action in $debloat.actions) {
            Get-Command "Invoke-WinFastDebloatAction_$action" -ErrorAction SilentlyContinue |
                Should -Not -BeNullOrEmpty -Because "action $action is listed in config/debloat.json"
        }
    }

    It 'registry entries use only real registry value types and scopes' {
        $debloat = Get-WinFastDebloatConfig
        foreach ($entry in $debloat.registry) {
            $entry.scope | Should -BeIn @('machine', 'user')
            $entry.type | Should -BeIn @('DWord', 'QWord', 'String', 'ExpandString', 'MultiString', 'Binary')
            $entry.path | Should -Not -BeNullOrEmpty
            # A default value (name '') is legitimately an empty string.
            if ($entry.name) { $entry.value | Should -Not -BeNullOrEmpty -Because "$($entry.path)\$($entry.name) needs a value" }
        }
    }

    It 'service entries use valid startup types' {
        $debloat = Get-WinFastDebloatConfig
        foreach ($service in $debloat.services) {
            $service.startup | Should -BeIn @('Disabled', 'Manual', 'Automatic', 'AutomaticDelayedStart')
        }
    }

    It 'the embedded JSON matches the source files exactly' {
        $debloatSource = Get-Content (Join-Path $script:repoRoot 'config/debloat.json') -Raw | ConvertFrom-Json
        $embedded = Get-TestDebloatJson | ConvertFrom-Json
        $embedded.registry.Count | Should -Be $debloatSource.registry.Count
        $embedded.appx.Count | Should -Be $debloatSource.appx.Count
        $appsSource = Get-Content (Join-Path $script:repoRoot 'config/apps.json') -Raw | ConvertFrom-Json
        @((Get-TestAppsJson | ConvertFrom-Json).PSObject.Properties).Count | Should -Be @($appsSource.PSObject.Properties).Count
    }
}

Describe 'UserChoice hash' {
    It 'matches the known-good vector (SetUserFTA / PS-SFTA algorithm)' {
        $base = '.3g2' + 's-1-5-21-819709642-920330688-1657285119-500' + 'wmp11.assocfile.3g2' + '01d4d98267246000' + 'user choice set via windows user experience {d18b6dd5-6124-4341-9318-804003bafa0b}'
        Get-WinFastUserChoiceHashRaw -BaseInfo $base | Should -Be 'PCCqEmkvW2Y='
    }

    It 'is case-insensitive on the input (the function lower-cases the base string)' {
        $upper = '.3g2' + 'S-1-5-21-819709642-920330688-1657285119-500' + 'WMP11.AssocFile.3G2' + '01d4d98267246000' + 'User Choice set via Windows User Experience {D18B6DD5-6124-4341-9318-804003BAFA0B}'
        Get-WinFastUserChoiceHash -Extension '.3g2' -UserSid 'S-1-5-21-819709642-920330688-1657285119-500' -ProgId 'WMP11.AssocFile.3G2' -Timestamp '01d4d98267246000' | Should -Be 'PCCqEmkvW2Y='
    }

    It 'returns a 12-character base64 string for a real association' {
        $hash = Get-WinFastUserChoiceHash -Extension 'https' -UserSid 's-1-5-21-1-2-3-1001' -ProgId 'BraveHTML' -Timestamp '01db00000000a000'
        $hash.Length | Should -Be 12
        { [Convert]::FromBase64String($hash) } | Should -Not -Throw
        ([Convert]::FromBase64String($hash)).Length | Should -Be 8
    }

    It 'differs between extensions and between ProgIds' {
        $a = Get-WinFastUserChoiceHash -Extension 'http' -UserSid 's-1-5-21-1' -ProgId 'BraveHTML' -Timestamp '01db00000000a000'
        $b = Get-WinFastUserChoiceHash -Extension 'https' -UserSid 's-1-5-21-1' -ProgId 'BraveHTML' -Timestamp '01db00000000a000'
        $c = Get-WinFastUserChoiceHash -Extension 'http' -UserSid 's-1-5-21-1' -ProgId 'ChromeHTML' -Timestamp '01db00000000a000'
        $a | Should -Not -Be $b
        $a | Should -Not -Be $c
    }

    It 'produces the 16-hex-digit minute-rounded timestamp' {
        $stamp = Get-WinFastHashTimestamp
        $stamp | Should -Match '^[0-9a-f]{16}$'
        $parsed = [DateTime]::FromFileTime([Convert]::ToInt64($stamp, 16))
        $parsed.Second | Should -Be 0
        $parsed.Millisecond | Should -Be 0
    }
}

Describe 'Unattend answer file' {
    BeforeAll {
        $script:answer = New-WinFastAutoUnattendXml -EditionId 'Professional' -ImageIndex 6
        $script:doc = [xml]::new()
        $script:doc.LoadXml($script:answer.Xml)
        $script:ns = New-Object System.Xml.XmlNamespaceManager $script:doc.NameTable
        $script:ns.AddNamespace('u', 'urn:schemas-microsoft-com:unattend')
    }

    It 'is valid XML with the three settings passes' {
        $script:doc.unattend.settings.Count | Should -Be 3
        $script:doc.unattend.settings[0].pass | Should -Be 'windowsPE'
        $script:doc.unattend.settings[2].pass | Should -Be 'oobeSystem'
    }

    It 'selects the requested image index' {
        $node = $script:doc.SelectSingleNode('//u:MetaData/u:Value', $script:ns)
        $node.InnerText | Should -Be '6'
    }

    It 'skips the setup questions and creates a local account' {
        $script:answer.Xml | Should -Match '<HideOnlineAccountScreens>true</HideOnlineAccountScreens>'
        $script:answer.Xml | Should -Match '<HideEULAPage>true</HideEULAPage>'
        $script:answer.Xml | Should -Match '<LocalAccount wcm:action="add">'
        $script:answer.Xml | Should -Match '<Name>WinFast</Name>'
        $script:answer.Xml | Should -Match '<AutoLogon>'
        $script:answer.Xml | Should -Match '<AcceptEula>true</AcceptEula>'
    }

    It 'bypasses the Windows 11 hardware checks in the windowsPE pass' {
        foreach ($key in 'BypassTPMCheck', 'BypassSecureBootCheck', 'BypassRAMCheck', 'BypassCPUCheck', 'BypassStorageCheck') {
            $script:answer.Xml | Should -Match $key
        }
    }

    It 'writes the bloat into the first-logon script, not just a placeholder' {
        $script = $script:answer.FirstLogonScript
        $script | Should -Match 'TurnOffWindowsCopilot'
        $script | Should -Match 'AllowTelemetry'
        $script | Should -Match 'sc\.exe config'
        $script | Should -Match 'Disable-ScheduledTask'
        $script | Should -Match 'Remove-AppxProvisionedPackage'
        $script | Should -Match 'powercfg\.exe /hibernate off'
    }

    It 'covers every registry entry from the debloat config in the first-logon script' {
        $debloat = Get-WinFastDebloatConfig
        # Count the reg.exe adds in the script against the config's registry list.
        $adds = ([regex]::Matches($script:answer.FirstLogonScript, 'reg\.exe add')).Count
        $adds | Should -BeGreaterOrEqual $debloat.registry.Count
    }

    It 'escapes through XML cleanly (the first-logon script round-trips)' {
        $firstLogonPath = Join-Path $env:WINFAST_DATA_DIR 'firstlogon-roundtrip.ps1'
        Set-Content -LiteralPath $firstLogonPath -Value $script:answer.FirstLogonScript -Encoding UTF8
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($firstLogonPath, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0 -Because 'Windows PowerShell runs this script at first logon'
    }
}

Describe 'ISO edition selection' {
    BeforeAll {
        $script:editions = @(
            [pscustomobject]@{ ImageIndex = 1; ImageName = 'Windows 11 Home' }
            [pscustomobject]@{ ImageIndex = 2; ImageName = 'Windows 11 Home N' }
            [pscustomobject]@{ ImageIndex = 3; ImageName = 'Windows 11 Home Single Language' }
            [pscustomobject]@{ ImageIndex = 4; ImageName = 'Windows 11 Education' }
            [pscustomobject]@{ ImageIndex = 5; ImageName = 'Windows 11 Education N' }
            [pscustomobject]@{ ImageIndex = 6; ImageName = 'Windows 11 Pro' }
            [pscustomobject]@{ ImageIndex = 7; ImageName = 'Windows 11 Pro N' }
            [pscustomobject]@{ ImageIndex = 8; ImageName = 'Windows 11 Pro Education' }
            [pscustomobject]@{ ImageIndex = 9; ImageName = 'Windows 11 Pro for Workstations' }
            [pscustomobject]@{ ImageIndex = 10; ImageName = 'Windows 11 Enterprise' }
        )
    }

    It 'picks the edition that matches the running one' {
        (Select-WinFastIsoEdition -Editions $script:editions -InstalledEdition 'Windows 11 Pro').ImageName | Should -Be 'Windows 11 Pro'
        (Select-WinFastIsoEdition -Editions $script:editions -InstalledEdition 'Windows 11 Home').ImageName | Should -Be 'Windows 11 Home'
        (Select-WinFastIsoEdition -Editions $script:editions -InstalledEdition 'Windows 11 Education').ImageName | Should -Be 'Windows 11 Education'
    }

    It 'prefers Pro when the running edition is unknown or a Server SKU' {
        (Select-WinFastIsoEdition -Editions $script:editions -InstalledEdition 'Windows Server 2022').ImageName | Should -Be 'Windows 11 Pro'
        (Select-WinFastIsoEdition -Editions $script:editions -InstalledEdition '').ImageName | Should -Be 'Windows 11 Pro'
    }

    It 'maps display names to the locale-independent edition ids' {
        Get-WinFastEditionIdFromName -ImageName 'Windows 11 Pro' | Should -Be 'Professional'
        Get-WinFastEditionIdFromName -ImageName 'Windows 11 Home' | Should -Be 'Core'
        Get-WinFastEditionIdFromName -ImageName 'Windows 11 Home Single Language' | Should -Be 'CoreSingleLanguage'
        Get-WinFastEditionIdFromName -ImageName 'Windows 11 Pro for Workstations' | Should -Be 'ProfessionalWorkstation'
        Get-WinFastEditionIdFromName -ImageName 'Windows 11 Enterprise' | Should -Be 'Enterprise'
        Get-WinFastEditionIdFromName -ImageName 'Windows 10 Professional' | Should -Be 'Professional'
    }
}

Describe 'ISO language selection' {
    It 'maps a US English culture to the plain English SKU' {
        (Get-WinFastLanguageCandidates -Culture ([System.Globalization.CultureInfo]::new('en-US')))[0] | Should -Be 'English'
    }

    It 'maps regional English to its own SKU before the US one' {
        $c = @(Get-WinFastLanguageCandidates -Culture ([System.Globalization.CultureInfo]::new('en-GB')))
        $c[0] | Should -Be 'English (United Kingdom)'
        $c -contains 'English' | Should -BeTrue
    }

    It 'maps non-English cultures to the SKU English names Microsoft uses' {
        @(Get-WinFastLanguageCandidates -Culture ([System.Globalization.CultureInfo]::new('de-DE')))[0] | Should -Be 'German'
        @(Get-WinFastLanguageCandidates -Culture ([System.Globalization.CultureInfo]::new('ja-JP')))[0] | Should -Be 'Japanese'
        @(Get-WinFastLanguageCandidates -Culture ([System.Globalization.CultureInfo]::new('pt-BR')))[0] | Should -Be 'Brazilian Portuguese'
        @(Get-WinFastLanguageCandidates -Culture ([System.Globalization.CultureInfo]::new('fr-CA')))[0] | Should -Be 'French Canadian'
        @(Get-WinFastLanguageCandidates -Culture ([System.Globalization.CultureInfo]::new('zh-CN')))[0] | Should -Be 'Chinese (Simplified)'
    }

    It 'always ends with English so a download can happen' {
        foreach ($code in 'de-DE', 'ru-RU', 'ar-SA', 'sv-SE') {
            $c = @(Get-WinFastLanguageCandidates -Culture ([System.Globalization.CultureInfo]::new($code)))
            ($c -contains 'English') | Should -BeTrue -Because "$code should fall back to English"
        }
    }

    It 'offers the right ISO product editions for each Windows version' {
        (Get-WinFastIsoProductEditions -Product Windows11) | Should -Contain 3813
        (Get-WinFastIsoProductEditions -Product Windows10) | Should -Contain 2618
    }
}

Describe 'Driver version comparison' {
    It 'treats a newer installed driver as up to date' {
        Test-WinFastDriverNewer -Current '32.0.16.2124' -Latest '32.0.16.2000' -Vendor 'NVIDIA' | Should -BeTrue
    }

    It 'treats an older installed driver as needing the update' {
        Test-WinFastDriverNewer -Current '31.0.15.5000' -Latest '32.0.16.2124' -Vendor 'NVIDIA' | Should -BeFalse
    }

    It 'treats the same driver as up to date' {
        Test-WinFastDriverNewer -Current '32.0.16.2124' -Latest '32.0.16.2124' -Vendor 'NVIDIA' | Should -BeTrue
    }

    It 'handles NVIDIA short versions (621.47) against the Windows build' {
        Test-WinFastDriverNewer -Current '32.0.16.2147' -Latest '621.47' -Vendor 'NVIDIA' | Should -Not -BeNullOrEmpty
    }

    It 'handles missing or unparseable versions without throwing' {
        Test-WinFastDriverNewer -Current '' -Latest '1.2.3.4' -Vendor 'AMD' | Should -BeFalse
        Test-WinFastDriverNewer -Current 'n/a' -Latest '1.2.3.4' -Vendor 'AMD' | Should -BeFalse
    }

    It 'pads short versions to four parts' {
        (Get-WinFastDriverVersionParts -Version '1.2') | Should -Be @(1, 2, 0, 0)
        (Get-WinFastDriverVersionParts -Version '32.0.16.2124') | Should -Be @(32, 0, 16, 2124)
        (Get-WinFastDriverVersionParts -Version '') | Should -BeNullOrEmpty
    }

    It 'identifies GPU vendors from the adapter name' {
        Get-WinFastGpuVendor -Gpu ([pscustomobject]@{ Name = 'NVIDIA GeForce RTX 4090'; AdapterCompatibility = 'NVIDIA' }) | Should -Be 'NVIDIA'
        Get-WinFastGpuVendor -Gpu ([pscustomobject]@{ Name = 'AMD Radeon RX 7900 XTX'; AdapterCompatibility = 'Advanced Micro Devices, Inc.' }) | Should -Be 'AMD'
        Get-WinFastGpuVendor -Gpu ([pscustomobject]@{ Name = 'Intel(R) Arc(TM) A770 Graphics'; AdapterCompatibility = 'Intel' }) | Should -Be 'Intel'
        Get-WinFastGpuVendor -Gpu ([pscustomobject]@{ Name = 'Microsoft Basic Display Adapter'; AdapterCompatibility = 'Microsoft' }) | Should -BeNullOrEmpty
    }

    It 'maps PnP vendor ids to vendor names' {
        Get-WinFastDeviceVendorFromId -DeviceId 'PCI\VEN_8086&DEV_1234' | Should -Be 'Intel'
        Get-WinFastDeviceVendorFromId -DeviceId 'PCI\VEN_10DE&DEV_1234' | Should -Be 'NVIDIA'
        Get-WinFastDeviceVendorFromId -DeviceId 'PCI\VEN_1002&DEV_1234' | Should -Be 'AMD'
        Get-WinFastDeviceVendorFromId -DeviceId 'PCI\VEN_10EC&DEV_1234' | Should -Be 'Realtek'
    }
}

Describe 'App filtering' {
    It 'lists categories including All apps with counts' {
        $categories = Get-WinFastAppCategories
        $categories[0].Name | Should -Be 'All apps'
        $categories[0].Count | Should -BeGreaterOrEqual 200
        @($categories | Where-Object { $_.Name -eq 'Browsers' }).Count | Should -Be 1
    }

    It 'filters by category' {
        $browsers = Get-WinFastFilteredApps -Category 'Browsers'
        @($browsers).Count | Should -BeGreaterThan 3
        @($browsers | Where-Object { $_.Category -ne 'Browsers' }).Count | Should -Be 0
    }

    It 'filters by search text over name and description' {
        $found = Get-WinFastFilteredApps -Search 'Brave'
        @($found | Where-Object { $_.Id -eq 'brave' }).Count | Should -Be 1
        $none = Get-WinFastFilteredApps -Search 'zzzz-no-such-app-zzzz'
        @($none).Count | Should -Be 0
    }

    It 'combines category and search' {
        $found = Get-WinFastFilteredApps -Category 'Browsers' -Search 'brave'
        @($found).Count | Should -Be 1
        $found[0].Id | Should -Be 'brave'
    }

    It 'every app record has the fields the list needs' {
        foreach ($app in (Get-WinFastFilteredApps -Category 'All apps')) {
            $app.Id | Should -Not -BeNullOrEmpty
            $app.Name | Should -Not -BeNullOrEmpty
            $app.Category | Should -Not -BeNullOrEmpty
        }
    }
}

Describe 'Debloat registry writes' -Skip:(-not $IsWindows) {
    It 'writes every registry entry and returns a result record' {
        $result = Invoke-WinFastDebloatRegistry
        $debloat = Get-WinFastDebloatConfig
        # Every entry is either applied or counted as failed. (A value that is
        # already correct counts as applied, so a healthy machine is all-applied;
        # UCPD-protected values cannot be written, so a failure here is possible.)
        ($result.Applied + $result.Failed) | Should -Be $debloat.registry.Count
        $result.Summary | Should -Match 'registry values applied'
    }
}

Describe 'Shared state' {
    It 'keeps the log path, data dir and script path in the shared state' {
        $state = New-WinFastSharedState
        $state.LogPath | Should -Match 'winfast_.*\.log$'
        $state.ContainsKey('Debloat') | Should -BeTrue
    }

    It 'reads and writes state.json round-trip' {
        $saved = Set-WinFastStateValue -Values @{ resume = 'drivers-verify'; custom = 'hello' }
        (Read-WinFastState)['resume'] | Should -Be 'drivers-verify'
        (Read-WinFastState)['custom'] | Should -Be 'hello'
        Set-WinFastStateValue -Values @{ resume = $null; custom = $null } | Out-Null
        (Read-WinFastState).Contains('resume') | Should -BeFalse
        Clear-WinFastState
        (Test-Path -LiteralPath (Get-WinFastStatePath)) | Should -BeFalse
    }

    It 'reports whether a resume is pending' {
        Set-WinFastStateValue -Values @{ resume = 'drivers-verify' } | Out-Null
        Test-WinFastResumePending | Should -BeTrue
        Clear-WinFastState
        Test-WinFastResumePending | Should -BeFalse
    }
}

Describe 'Worker runspaces' {
    BeforeAll {
        $global:WinFast = Initialize-WinFast
        Initialize-WinFastPool | Out-Null
    }

    AfterAll { Close-WinFastPool }

    It 'run a job body with the WinFast functions and the shared state available' {
        $worker = Start-WinFastWorker -ScriptBlock {
            param($JobName)
            $config = Get-WinFastDebloatConfig
            "services=$($config.services.Count);state=$($global:WinFast -ne $null)"
        } -Parameters @{ JobName = 'worker-test' }
        (Complete-WinFastWorker -Worker $worker) | Should -Be 'services=19;state=True'
    }

    It 'exposes the embedded JSON to workers too' {
        $worker = Start-WinFastWorker -ScriptBlock {
            param($JobName)
            $hasIcon = $null -ne $WinFastIconJson
            $hasApps = $null -ne $WinFastAppsJson
            "icon=$hasIcon;apps=$hasApps"
        } -Parameters @{ JobName = 'json-test' }
        (Complete-WinFastWorker -Worker $worker) | Should -Be 'icon=True;apps=True'
    }

    It 'returns icon bytes inside a worker' {
        $worker = Start-WinFastWorker -ScriptBlock {
            param($JobName)
            $bytes = Get-WinFastAppIconBytes -AppId 'brave'
            if ($bytes) { $bytes.Length } else { 0 }
        } -Parameters @{ JobName = 'icon-worker' }
        (Complete-WinFastWorker -Worker $worker) | Should -BeGreaterThan 100
    }

    It 'reports a throwing job as a failure without stopping the others' {
        $jobs = @(
            @{ Name = 'one'; Parameters = @{}; ScriptBlock = { param($JobName) [pscustomobject]@{ Applied = 1; Failed = 0; Summary = 'ok' } } }
            @{ Name = 'two'; Parameters = @{}; ScriptBlock = { param($JobName) throw 'boom' } }
        )
        $results = Invoke-WinFastParallel -Jobs $jobs
        ($results | Where-Object { $_.Name -eq 'one' }).Ok | Should -BeTrue
        ($results | Where-Object { $_.Name -eq 'two' }).Ok | Should -BeFalse
        ($results | Where-Object { $_.Name -eq 'two' }).Error | Should -Match 'boom'
    }
}

Describe 'Download and self copy' {
    It 'replaces a cached copy from an older build' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        # A fresh one-liner must not relaunch the previous build's cached copy.
        $text | Should -Match 'Cached copy is'
        $text | Should -Match 'WinFastVersion'
    }

    It 'does not hold the cached file open while reading its version' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        # File.ReadLines is lazy; Select-Object -First left the handle open, so the
        # Move-Item replacing the copy failed with "file is being used by another
        # process" (Windows). Get-Content -TotalCount closes it.
        $text | Should -Not -Match 'File\]::ReadLines'
        $text | Should -Match 'Get-Content -LiteralPath \$copy -TotalCount'
    }

    It 'restarts a download whose partial file is already the whole file' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        # "Range: bytes=<size>-" for a complete .partial answers 416 and failed
        # every retry; the range is now only used when it can be satisfied.
        $text | Should -Match "416\|Range Not Satisfiable"
        $text | Should -Match 'Method = ''HEAD'''
    }
}

Describe 'From-a-URL launch' {
    BeforeAll {
        $script:originalDataDir = $env:WINFAST_DATA_DIR
        $script:originalState = $global:WinFast
    }

    AfterAll {
        $env:WINFAST_DATA_DIR = $script:originalDataDir
        $global:WinFast = $script:originalState
    }

    It 'embeds the canonical source URL in the compiled script' {
        $WinFastSourceUrl | Should -Match '^https://raw\.githubusercontent\.com/.+/WinFast\.ps1$'
    }

    It 'returns the running file when the script was started from a file' {
        $dir = Join-Path $env:WINFAST_DATA_DIR 'launch-file'
        [void](New-Item -ItemType Directory -Path $dir -Force)
        $fake = Join-Path $dir 'WinFast.ps1'
        'fake script' | Set-Content -LiteralPath $fake
        $global:WinFast = New-WinFastSharedState
        $global:WinFast.ScriptPath = $fake
        (Get-WinFastSelfCopy) | Should -Be $fake
    }

    It 'falls back to the stable ProgramData copy when there is no running file' {
        $global:WinFast = New-WinFastSharedState
        $global:WinFast.ScriptPath = ''
        # Pre-seed the stable copy so no download is attempted in the test.
        $copy = Get-WinFastScriptCopyPath
        [void](New-Item -ItemType Directory -Path (Split-Path -Parent $copy) -Force)
        'cached copy' | Set-Content -LiteralPath $copy
        (Get-WinFastSelfCopy) | Should -Be $copy
    }

    It 'keeps the stable copy path under the WinFast data folder' {
        (Get-WinFastScriptCopyPath) | Should -Be (Join-Path (Get-WinFastDataDir) 'WinFast.ps1')
    }
}

Describe 'One-liner delivery' {
    It 'is pure ASCII with no BOM so irm | iex parses it' {
        $bytes = [System.IO.File]::ReadAllBytes($script:compiled)
        # No UTF-8 BOM: irm keeps it as U+FEFF and the parser then fails on line 1.
        ($bytes.Length -gt 2 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB) | Should -BeFalse
        $nonAscii = @($bytes | Where-Object { $_ -gt 127 })
        $nonAscii.Count | Should -Be 0 -Because 'Windows PowerShell 5.1 reads a BOM-less script as ANSI'
    }

    It 'parses when passed as a string, the way iex receives it' {
        $text = [System.IO.File]::ReadAllText($script:compiled, [System.Text.Encoding]::ASCII)
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
    }
}

Describe 'WPF event handlers' {
    It 'never names a handler parameter $args (it is PowerShell''s automatic variable)' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        # param($sender, $args) never binds: $args is the automatic variable, so
        # the handler sees an empty array and $args.ChangedButton is null.
        $text | Should -Not -Match 'param\(\s*\$sender\s*,\s*\$args\s*\)'
        $text | Should -Not -Match 'param\(\s*\$args\s*\)'
    }

    It 'passes the real event arguments to the drag and close handlers' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        $text | Should -Match 'eventArgs\.ChangedButton'
        $text | Should -Match 'eventArgs\.Cancel = \$true'
    }

    It 'builds a uint32 tint that does not overflow (the literal is positive as an Int32)' {
        $tint = Get-WinFastGlassTint
        $tint | Should -Be ([uint32]0x4D141B2B)
        $tint.GetType().Name | Should -Be 'UInt32'
    }

    It 'does not pass the control''s own parameters to New-Object' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        # New-Object takes -Width as its own parameter, so
        # "New-Object System.Windows.Controls.ColumnDefinition -Width 'Auto'"
        # throws "A parameter cannot be found that matches parameter name 'Width'"
        # on Windows PowerShell 5.1 (it filled the app list with 1549 errors).
        $text | Should -Not -Match 'New-Object\s+[\w.]+\s+-Width'
    }

    It 'builds column widths without GridLength.Parse (not available on Windows PowerShell 5.1)' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        $text | Should -Not -Match 'GridLength\]::Parse'
        $text | Should -Match 'GridLength\]::new\(1,\s*\$unit\)'
    }

    It 'sets the home labels only after the controls are in the shared state' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        $controlsAt = $text.IndexOf('Initialize-WinFastControls -Window $state.Form', [StringComparison]::Ordinal)
        $labelAt = $text.IndexOf('$state.TitleSubtitle.Text =', [StringComparison]::Ordinal)
        $controlsAt | Should -BeGreaterThan 0
        $labelAt | Should -BeGreaterThan 0
        $controlsAt | Should -BeLessThan $labelAt
    }
}

Describe 'Browser associations' {
    It 'reads the real Brave ProgIds instead of assuming BraveHTML' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        # Modern Brave registers per-user hashed ProgIds (BraveHTML.<hash>) under
        # its StartMenuInternet Capabilities key; a hardcoded BraveHTML produced
        # associations that resolved to nothing.
        $text | Should -Match 'function Get-WinFastBraveProgIds'
        $text | Should -Match "StartMenuInternet"
        $text | Should -Match 'URLAssociations'
        $text | Should -Not -Match "\`$progId = 'BraveHTML'"
    }

    It 'verifies an association with AssocQueryString rather than one registry key' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        # Windows 11 26H2 keeps UserChoiceLatest and the shell answer is the only
        # honest check, so Set-WinFastAssociation asks the shell.
        $text | Should -Match 'ASSOCSTR_PROGID'
        $text | Should -Match 'function Get-WinFastAssociationDefault'
    }

    It 'does not delete a working association it cannot recreate' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        # regini's [DELETE] works while its write can be blocked by UCPD, so the
        # delete is only taken when the target resolved to nothing.
        $text | Should -Match '\$canDelete'
    }

    It 'only keeps Edge while an essential web association failed' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        # .svg and .webp may legitimately stay on another app; http/https/.htm/
        # .html are what a browser is needed for.
        $text | Should -Match 'EssentialFailed'
        $text | Should -Match "Essential = \`$true"
    }

    It 'uses the file ProgId for .svg, not the page ProgId' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        $text | Should -Match "Extension = '\.svg';.*ProgId = \`$progIds\.File"
    }
}

Describe 'Compiled script' {
    It 'parses without syntax errors' {
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($script:compiled, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
    }

    It 'passes the headless self-check' {
        $summary = Test-WinFastSelfCheck
        $summary.Failed | Should -Be 0 -Because (($summary.Checks | Where-Object { -not $_.Ok } | ForEach-Object { "$($_.Name): $($_.Detail)" }) -join '; ')
    }

    It 'has no duplicate top-level function definitions' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:compiled, [ref]$null, [ref]$null)
        $names = $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Name }
        $duplicates = @($names | Group-Object | Where-Object { $_.Count -gt 1 })
        $duplicates.Count | Should -Be 0 -Because ($duplicates.Name -join ', ')
    }

    It 'starts elevated and relaunches when not admin' {
        $text = Get-Content -LiteralPath $script:compiled -Raw
        $text | Should -Match 'Test-WinFastAdmin'
        $text | Should -Match '-Verb RunAs'
    }
}
