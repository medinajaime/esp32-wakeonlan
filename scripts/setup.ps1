#requires -Version 5.1
<#
.SYNOPSIS
Guided Windows setup for ESP32 Wake-on-LAN via Tailscale.

.DESCRIPTION
Checks for ESP-IDF, installs Espressif EIM CLI with winget when possible,
collects project configuration, builds the firmware, and flashes an ESP32
using a Windows COM port.
#>

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$IdfVersion = "v5.5.3"
$ProjectRoot = Resolve-Path (Join-Path $PSScriptRoot "..")
Set-Location $ProjectRoot

function Write-Ok {
    param([string]$Message)
    Write-Host "[OK] $Message" -ForegroundColor Green
}

function Write-Info {
    param([string]$Message)
    Write-Host "     $Message"
}

function Write-Warn {
    param([string]$Message)
    Write-Host "[WARN] $Message" -ForegroundColor Yellow
}

function Write-Err {
    param([string]$Message)
    Write-Host "[ERR] $Message" -ForegroundColor Red
}

function Test-Command {
    param([string]$Name)
    return $null -ne (Get-Command $Name -ErrorAction SilentlyContinue)
}

function Invoke-External {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$FailureMessage
    )

    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$FailureMessage (exit code $LASTEXITCODE)"
    }
}

function ConvertTo-PlainText {
    param([securestring]$SecureText)

    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureText)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function Escape-KconfigString {
    param([string]$Value)
    $escaped = $Value -replace '\\', '\\'
    return ($escaped -replace '"', '\"')
}

function Unescape-KconfigString {
    param([string]$Value)
    return ($Value -replace '\\(.)', '$1')
}

function Find-EspIdfExport {
    $candidates = @()

    if ($env:IDF_PATH) {
        $candidates += (Join-Path $env:IDF_PATH "export.ps1")
    }

    $candidates += @(
        # Created by EIM, which setup uses to install ESP-IDF
        "C:\Espressif\tools\Microsoft.$IdfVersion.PowerShell_profile.ps1",
        (Join-Path $HOME "esp\esp-idf\export.ps1"),
        (Join-Path $HOME "esp-idf\export.ps1"),
        (Join-Path $HOME "Desktop\esp-idf\export.ps1"),
        "C:\Espressif\frameworks\esp-idf-$IdfVersion\export.ps1",
        "C:\Espressif\frameworks\esp-idf\export.ps1"
    )

    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path $candidate)) {
            return (Resolve-Path $candidate).Path
        }
    }

    return $null
}

function Ensure-EspIdf {
    if (Test-Command "idf.py") {
        Write-Ok "ESP-IDF tools are already on PATH"
        return
    }

    $exportScript = Find-EspIdfExport
    if ($exportScript) {
        Write-Info "Activating ESP-IDF environment from $exportScript"
        # These scripts expect to continue after harmless errors
        $ErrorActionPreference = "Continue"
        . $exportScript
        $ErrorActionPreference = "Stop"
        if (Test-Command "idf.py") {
            Write-Ok "ESP-IDF environment activated"
            return
        }
    }

    Write-Warn "ESP-IDF $IdfVersion was not found on PATH"

    if (-not (Test-Command "eim")) {
        if (-not (Test-Command "winget")) {
            throw "winget is not available. Install ESP-IDF $IdfVersion with Espressif's Windows installer, then rerun .\scripts\setup.ps1."
        }

        Write-Info "Installing Espressif EIM CLI with winget..."
        Invoke-External `
            -Command "winget" `
            -Arguments @("install", "--id", "Espressif.EIM-CLI", "--source", "winget", "--accept-package-agreements", "--accept-source-agreements") `
            -FailureMessage "Failed to install Espressif EIM CLI"
    }

    if (-not (Test-Command "eim")) {
        throw "EIM CLI was installed but is not on PATH yet. Open a new PowerShell window and rerun .\scripts\setup.ps1."
    }

    Write-Info "Installing ESP-IDF $IdfVersion with EIM..."
    Invoke-External `
        -Command "eim" `
        -Arguments @("install", "-i", $IdfVersion) `
        -FailureMessage "Failed to install ESP-IDF $IdfVersion with EIM"

    $exportScript = Find-EspIdfExport
    if ($exportScript) {
        Write-Info "Activating ESP-IDF environment from $exportScript"
        # These scripts expect to continue after harmless errors
        $ErrorActionPreference = "Continue"
        . $exportScript
        $ErrorActionPreference = "Stop"
    }

    if (-not (Test-Command "idf.py")) {
        throw "ESP-IDF installed, but idf.py is still unavailable. Open the IDF_PowerShell shortcut on your desktop and rerun this script there."
    }

    Write-Ok "ESP-IDF environment activated"
}

function Get-IdfVersionText {
    if (-not (Test-Command "idf.py")) {
        return $null
    }

    try {
        return (& idf.py --version 2>$null | Select-Object -First 1)
    }
    catch {
        return $null
    }
}

function Get-SerialPorts {
    $ports = @()

    try {
        $ports = Get-CimInstance Win32_SerialPort -ErrorAction Stop |
            Sort-Object DeviceID |
            ForEach-Object {
                [PSCustomObject]@{
                    Port = $_.DeviceID
                    Name = $_.Name
                }
            }
    }
    catch {
        $ports = @()
    }

    if (-not $ports -or $ports.Count -eq 0) {
        try {
            $ports = [System.IO.Ports.SerialPort]::GetPortNames() |
                Sort-Object |
                ForEach-Object {
                    [PSCustomObject]@{
                        Port = $_
                        Name = "Serial port"
                    }
                }
        }
        catch {
            $ports = @()
        }
    }

    return @($ports)
}

function Read-Default {
    param(
        [string]$Prompt,
        [string]$Default
    )

    $label = $Prompt
    if ($Default) {
        $label = "$Prompt [$Default]"
    }

    $value = Read-Host $label
    if ([string]::IsNullOrWhiteSpace($value)) {
        return $Default
    }
    return $value.Trim()
}

function Read-Secret {
    param(
        [string]$Prompt,
        [string]$Saved
    )

    $label = $Prompt
    if ($Saved) {
        $label = "$Prompt [keep saved]"
    }

    $value = ConvertTo-PlainText (Read-Host $label -AsSecureString)
    if ([string]::IsNullOrEmpty($value)) {
        return $Saved
    }
    return $value
}

function Assert-ProjectRoot {
    if (-not (Test-Path "CMakeLists.txt") -or -not (Test-Path "sdkconfig.defaults")) {
        throw "Run this script from the esp32-wakeonlan project root, or run .\scripts\setup.ps1 from the repository."
    }

    if (-not (Test-Path "lib\tailscale\src")) {
        throw "Vendored Tailscale library not found in lib\tailscale\. Is the repo intact?"
    }
}

# Settings live in sdkconfig, which ESP-IDF needs anyway, so a rerun can reuse
# them without a second copy of the WiFi password and auth key.
function Get-SavedSettings {
    $settings = @{
        WIFI_SSID          = ""
        WIFI_PASSWORD      = ""
        TAILSCALE_AUTH_KEY = ""
        TARGET_MAC         = ""
        DEVICE_NAME        = "esp32-wol"
        LISTEN_PORT        = "9999"
        BROADCAST_IP       = "255.255.255.255"
        IsSaved            = $false
    }

    $path = Join-Path $ProjectRoot "sdkconfig"
    if (-not (Test-Path $path)) {
        return $settings
    }

    $saved = @{}
    foreach ($line in [IO.File]::ReadAllLines($path)) {
        if ($line -match '^CONFIG_WOL_([A-Z_]+)="(.*)"$') {
            $saved[$Matches[1]] = Unescape-KconfigString $Matches[2]
        }
        elseif ($line -match '^CONFIG_WOL_([A-Z_]+)=(\d+)$') {
            $saved[$Matches[1]] = $Matches[2]
        }
    }

    # Placeholders from Kconfig mean setup was never completed
    $key = $saved["TAILSCALE_AUTH_KEY"]
    if (-not $key -or $key -like "tskey-auth-XXXX*") {
        return $settings
    }

    foreach ($name in $saved.Keys) {
        $settings[$name] = $saved[$name]
    }
    $settings.IsSaved = $true
    return $settings
}

# Only the settings are written: ESP-IDF fills in the rest from sdkconfig.defaults.
function Save-Settings {
    param([hashtable]$Settings)

    $lines = @()
    foreach ($name in "WIFI_SSID", "WIFI_PASSWORD", "TAILSCALE_AUTH_KEY", "TARGET_MAC", "DEVICE_NAME", "BROADCAST_IP") {
        $lines += 'CONFIG_WOL_{0}="{1}"' -f $name, (Escape-KconfigString $Settings[$name])
    }
    $lines += 'CONFIG_WOL_LISTEN_PORT={0}' -f $Settings.LISTEN_PORT

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText((Join-Path $ProjectRoot "sdkconfig"), (($lines -join "`n") + "`n"), $utf8NoBom)
}

function Read-Settings {
    param([hashtable]$Settings)

    $oldSsid = $Settings.WIFI_SSID
    $Settings.WIFI_SSID = Read-Default "  WiFi SSID" $Settings.WIFI_SSID
    if ($Settings.WIFI_SSID -cne $oldSsid) {
        $Settings.WIFI_PASSWORD = ""
    }
    $Settings.WIFI_PASSWORD = Read-Secret "  WiFi password" $Settings.WIFI_PASSWORD
    Write-Info "Get an auth key at https://login.tailscale.com/admin/settings/keys"
    Write-Info "Tip: a reusable key also works if you set this up again. Leave Ephemeral off."
    $Settings.TAILSCALE_AUTH_KEY = (Read-Secret "  Tailscale auth key" $Settings.TAILSCALE_AUTH_KEY).Trim()
    $Settings.TARGET_MAC = Read-Default "  Target PC MAC address" $Settings.TARGET_MAC
    $Settings.DEVICE_NAME = Read-Default "  Device name" $Settings.DEVICE_NAME
    $Settings.LISTEN_PORT = Read-Default "  Listen port" $Settings.LISTEN_PORT
    $Settings.BROADCAST_IP = Read-Default "  Broadcast IP" $Settings.BROADCAST_IP
}

function Test-Settings {
    param([hashtable]$Settings)

    $valid = $true
    $Settings.TARGET_MAC = $Settings.TARGET_MAC -replace "-", ":"  # Windows shows it with dashes
    if ([string]::IsNullOrWhiteSpace($Settings.WIFI_SSID)) {
        Write-Err "WiFi SSID cannot be empty."
        $valid = $false
    }
    if ([string]::IsNullOrWhiteSpace($Settings.TAILSCALE_AUTH_KEY)) {
        Write-Err "Tailscale auth key cannot be empty."
        $valid = $false
    }
    if ($Settings.TARGET_MAC -notmatch '^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$') {
        Write-Err "Invalid MAC address: '$($Settings.TARGET_MAC)' (expected format: AA:BB:CC:DD:EE:FF)."
        $valid = $false
    }
    if ($Settings.LISTEN_PORT -notmatch '^[1-9][0-9]{3,4}$' -or [int]$Settings.LISTEN_PORT -lt 1024 -or [int]$Settings.LISTEN_PORT -gt 65535) {
        Write-Err "Listen port must be a number between 1024 and 65535."
        $valid = $false
    }
    return $valid
}

function Show-Settings {
    param([hashtable]$Settings)

    Write-Info "WiFi SSID     : $($Settings.WIFI_SSID)"
    Write-Info "Target MAC    : $($Settings.TARGET_MAC)"
    Write-Info "Device name   : $($Settings.DEVICE_NAME)"
    Write-Info "Listen port   : $($Settings.LISTEN_PORT)"
    Write-Info "Broadcast IP  : $($Settings.BROADCAST_IP)"
}

try {
    Write-Host ""
    Write-Host "esp32-wol - Windows setup" -ForegroundColor Cyan
    Write-Host "ESP32 Wake-on-LAN via Tailscale" -ForegroundColor Cyan
    Write-Host ""

    Assert-ProjectRoot
    Write-Ok "Project layout verified"

    if (-not (Test-Command "git")) {
        Write-Warn "git was not found on PATH. ESP-IDF installers usually include Git, but repair steps may need it."
    }

    if (-not (Test-Command "python")) {
        Write-Warn "python was not found on PATH. ESP-IDF may provide its own Python after activation."
    }

    # Dot-sourced because ESP-IDF defines idf.py as a function in the current scope
    . Ensure-EspIdf

    $idfVersionText = Get-IdfVersionText
    if ($idfVersionText) {
        Write-Info $idfVersionText
        if ($idfVersionText -notmatch [regex]::Escape($IdfVersion)) {
            Write-Warn "This project is tuned for ESP-IDF $IdfVersion. Continuing with the active ESP-IDF, but $IdfVersion is recommended."
        }
    }

    $ports = @(Get-SerialPorts)
    $defaultPort = "COM3"
    if ($ports.Count -gt 0) {
        Write-Host ""
        Write-Host "Detected serial ports:" -ForegroundColor Cyan
        for ($i = 0; $i -lt $ports.Count; $i++) {
            Write-Host ("  {0}. {1} - {2}" -f ($i + 1), $ports[$i].Port, $ports[$i].Name)
        }
        $defaultPort = $ports[0].Port
    }
    else {
        Write-Warn "No serial ports detected. You can still enter a COM port manually, such as COM3."
    }

    Write-Host ""
    Write-Host "Configuration" -ForegroundColor Cyan

    $settings = Get-SavedSettings
    $useSaved = $false
    if ($settings.IsSaved) {
        Write-Host "Saved settings from the last run:"
        Show-Settings $settings
        $useSaved = (Read-Host "Use these settings? [Y/n]") -notmatch '^\s*n'
        Write-Host ""
    }

    if (-not $useSaved) {
        Read-Settings $settings
    }
    while (-not (Test-Settings $settings)) {
        Write-Host ""
        Read-Settings $settings
    }

    $serialPort = Read-Default "  Serial port" $defaultPort

    if ($ports.Count -gt 0 -and ($ports.Port -notcontains $serialPort)) {
        Write-Warn "Serial port $serialPort was not in the detected list. Continuing anyway."
    }

    Write-Host ""
    Write-Host "Summary" -ForegroundColor Cyan
    Show-Settings $settings
    Write-Info "Serial port   : $serialPort"

    Save-Settings $settings

    try {
        Write-Host ""
        Write-Host "Building firmware..." -ForegroundColor Cyan
        Invoke-External -Command "idf.py" -Arguments @("build") -FailureMessage "idf.py build failed"
        Write-Ok "Build complete"

        Write-Host ""
        Write-Host "Flashing to $serialPort..." -ForegroundColor Cyan
        Invoke-External -Command "idf.py" -Arguments @("flash", "-p", $serialPort) -FailureMessage "idf.py flash failed"
        Write-Ok "Flash complete"
    }
    catch {
        Write-Err $_.Exception.Message
        Write-Host "Your settings are saved, so you can rerun setup.ps1 after fixing it."
        Write-Host ""
        Write-Host "If the build failed inside ESP-IDF's mbedtls component, repair the ESP-IDF install:" -ForegroundColor Yellow
        Write-Host "  cd `$env:IDF_PATH"
        Write-Host "  git submodule update --init --recursive"
        Write-Host "  .\install.ps1"
        Write-Host "  . .\export.ps1"
        Write-Host ""
        throw
    }

    Write-Host ""
    Write-Host "Done! ESP32 flashed successfully." -ForegroundColor Green
    Write-Host ""
    Write-Host "Open the serial monitor to see the ESP32 Tailscale IP:"
    if ($exportScript) {
        Write-Host "  . '$($exportScript -replace "'", "''")'" -ForegroundColor Cyan
    }
    Write-Host "  idf.py monitor -p $serialPort" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "Then wake your PC from any Tailscale peer by sending UDP traffic to:"
    Write-Host "  <esp32-tailscale-ip>:$($settings.LISTEN_PORT)" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "Tip: to stop its Tailscale login from expiring, find $($settings.DEVICE_NAME) at"
    Write-Host "https://login.tailscale.com/admin/machines and choose Disable key expiry."
    Write-Host ""
    Write-Host "If the PC doesn't wake, check that it uses Ethernet and that Wake on LAN"
    Write-Host "is enabled in its BIOS."
}
catch {
    Write-Host ""
    Write-Err $_.Exception.Message
    exit 1
}
