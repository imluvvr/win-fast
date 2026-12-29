<#
.SYNOPSIS
    Builds WinFast and runs the Pester suite.

.DESCRIPTION
    Works on any platform with PowerShell 7 and Pester 5+: the tests cover the
    platform-independent parts of WinFast (embedded data, hash, answer file,
    selection logic), so this is the quick gate before running on Windows.

.PARAMETER MinimumVersion
    Pester version to require when it is not already installed.
#>
param([string]$MinimumVersion = '5.0.0')

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

& (Join-Path $root 'Compile.ps1')

$pester = Get-Module -ListAvailable Pester | Sort-Object Version -Descending | Select-Object -First 1
if (-not $pester -or $pester.Version -lt [version]$MinimumVersion) {
    Write-Host "Installing Pester $MinimumVersion for the current user..."
    Set-PSRepository -Name PSGallery -InstallationPolicy Trusted -ErrorAction SilentlyContinue
    Install-Module Pester -MinimumVersion $MinimumVersion -Scope CurrentUser -Force -ErrorAction Stop
}
Import-Module Pester -MinimumVersion $MinimumVersion -Force

$config = New-PesterConfiguration
$config.Run.Path = Join-Path $PSScriptRoot 'WinFast.Tests.ps1'
$config.Run.Exit = $true
$config.Output.Verbosity = 'Detailed'
Invoke-Pester -Configuration $config
