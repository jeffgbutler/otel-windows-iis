#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Installs the OpenTelemetry Collector (contrib) on Windows Server as a
    service and deploys the Honeycomb host + IIS config.

.PARAMETER HoneycombApiKey
    Honeycomb ingest key. Stored only in the collector service's environment
    (HKLM\SYSTEM\CurrentControlSet\Services\otelcol-contrib\Environment),
    not as a machine-wide variable.

.PARAMETER ConfigPath
    Path to otel-collector-config.yaml from this bundle.

.PARAMETER Version
    Collector version to install. Pin this; test before bumping.

.PARAMETER Region
    US or EU Honeycomb.

.PARAMETER MsiPath
    Optional pre-downloaded MSI (for servers without internet access).

.EXAMPLE
    .\Install-OtelCollector.ps1 -HoneycombApiKey 'hcaik_xxx' -ConfigPath ..\config\otel-collector-config.yaml

.EXAMPLE
    # Offline / air-gapped
    .\Install-OtelCollector.ps1 -HoneycombApiKey 'hcaik_xxx' -ConfigPath ..\config\otel-collector-config.yaml `
        -MsiPath C:\staging\otelcol-contrib_0.166.0_windows_x64.msi
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $HoneycombApiKey,
    [Parameter(Mandatory)] [string] $ConfigPath,
    [string] $Version = '0.166.0',
    [ValidateSet('US', 'EU')] [string] $Region = 'US',
    [string] $MetricsDataset = 'windows-host-metrics',
    [string] $DeploymentEnvironment = 'production',
    [string] $MsiPath
)

$ErrorActionPreference = 'Stop'
$ServiceName = 'otelcol-contrib'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$ConfigPath = (Resolve-Path $ConfigPath).Path
$workDir    = Join-Path $env:TEMP "otelcol-install-$Version"
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

# ---------------------------------------------------------------------------
# 1. Download (unless an MSI was supplied) and verify checksum
# ---------------------------------------------------------------------------
$msiName = "otelcol-contrib_${Version}_windows_x64.msi"
$baseUrl = "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v$Version"

if (-not $MsiPath) {
    $MsiPath = Join-Path $workDir $msiName
    Write-Host "Downloading $msiName ..."
    Invoke-WebRequest -Uri "$baseUrl/$msiName" -OutFile $MsiPath -UseBasicParsing

    # Each release publishes <msi>.sha256 alongside the MSI
    try {
        $expected = (Invoke-WebRequest -Uri "$baseUrl/$msiName.sha256" -UseBasicParsing).Content
        if ($expected -is [byte[]]) { $expected = [Text.Encoding]::ASCII.GetString($expected) }
        $expected = $expected.Trim().Split(' ')[0].ToLower()
        $actual   = (Get-FileHash $MsiPath -Algorithm SHA256).Hash.ToLower()
        if ($expected -ne $actual) { throw "Checksum mismatch for $msiName (expected $expected, got $actual)" }
        Write-Host "Checksum OK ($actual)."
    } catch [System.Net.WebException] {
        Write-Warning "Could not download $msiName.sha256; verify the MSI hash manually against the GitHub release."
    }
}

# ---------------------------------------------------------------------------
# 2. Install the MSI (creates the otelcol-contrib service)
# ---------------------------------------------------------------------------
$log = Join-Path $workDir 'msi-install.log'
Write-Host "Installing $MsiPath ..."
$p = Start-Process msiexec.exe -Wait -PassThru -ArgumentList @(
    '/i', "`"$MsiPath`"", '/qn', '/norestart', '/l*v', "`"$log`""
)
if ($p.ExitCode -notin 0, 3010) { throw "msiexec failed with exit code $($p.ExitCode). See $log" }

$svc = Get-CimInstance Win32_Service -Filter "Name='$ServiceName'"
if (-not $svc) { throw "Service '$ServiceName' not found after install. See $log" }

# ---------------------------------------------------------------------------
# 3. Work out which config file the service reads, then replace it
# ---------------------------------------------------------------------------
$exePath = ($svc.PathName -replace '^"([^"]+)".*$', '$1')
$targetConfig = $null
if ($svc.PathName -match '--config[= ]"?([^"]+?\.ya?ml)"?(\s|$)') { $targetConfig = $Matches[1] }
if (-not $targetConfig) { $targetConfig = Join-Path (Split-Path $exePath) 'config.yaml' }
Write-Host "Service binary : $exePath"
Write-Host "Service config : $targetConfig"

if (Test-Path $targetConfig) {
    Copy-Item $targetConfig "$targetConfig.$(Get-Date -Format yyyyMMddHHmmss).bak"
}
Copy-Item $ConfigPath $targetConfig -Force

# ---------------------------------------------------------------------------
# 4. Service-scoped environment variables (API key, region, dataset)
# ---------------------------------------------------------------------------
$endpoint = if ($Region -eq 'EU') { 'api.eu1.honeycomb.io:443' } else { 'api.honeycomb.io:443' }
$envVars = @(
    "HONEYCOMB_API_KEY=$HoneycombApiKey",
    "HONEYCOMB_OTLP_ENDPOINT=$endpoint",
    "HONEYCOMB_METRICS_DATASET=$MetricsDataset",
    "DEPLOYMENT_ENVIRONMENT=$DeploymentEnvironment"
)
$svcKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
New-ItemProperty -Path $svcKey -Name Environment -PropertyType MultiString -Value $envVars -Force | Out-Null

# Lock the config down: it doesn't hold the key, but no reason for users to edit it.
icacls $targetConfig /inheritance:r /grant:r 'SYSTEM:(F)' 'Administrators:(F)' | Out-Null

# ---------------------------------------------------------------------------
# 5. Validate config, set recovery actions, (re)start
# ---------------------------------------------------------------------------
Write-Host "Validating config ..."
$env:HONEYCOMB_API_KEY = $HoneycombApiKey   # validate resolves ${env:...}
& $exePath validate "--config=$targetConfig"
if ($LASTEXITCODE -ne 0) { throw "Config validation failed." }
Remove-Item Env:\HONEYCOMB_API_KEY

sc.exe config  $ServiceName start= delayed-auto | Out-Null
sc.exe failure $ServiceName reset= 86400 actions= restart/5000/restart/5000/restart/30000 | Out-Null

Restart-Service $ServiceName -Force
Start-Sleep -Seconds 5

# ---------------------------------------------------------------------------
# 6. Smoke test
# ---------------------------------------------------------------------------
$status = (Get-Service $ServiceName).Status
Write-Host "Service status: $status"
try {
    $hc = Invoke-WebRequest -Uri 'http://localhost:13133/' -UseBasicParsing -TimeoutSec 5
    Write-Host "Health check: HTTP $($hc.StatusCode)"
} catch {
    Write-Warning "Health check did not respond. Check Event Viewer > Windows Logs > Application (source: $ServiceName)."
}
foreach ($port in 4317, 4318) {
    $ok = (Test-NetConnection -ComputerName localhost -Port $port -WarningAction SilentlyContinue).TcpTestSucceeded
    Write-Host ("OTLP port {0}: {1}" -f $port, $(if ($ok) { 'listening' } else { 'NOT listening' }))
}
