#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Installs the OpenTelemetry Collector (contrib) on Windows Server as a
    service and deploys the Honeycomb host + IIS config.

.DESCRIPTION
    Safe to re-run for upgrades. Settings you leave out (API key, region,
    environment) keep the values already stored on the service, and other
    entries in the service's Environment value (such as HTTPS_PROXY) are kept.

.PARAMETER HoneycombApiKey
    Honeycomb ingest key. Optional: if omitted, the key already stored on the
    service is reused, and on a first install the script prompts for it (which
    keeps it out of your PowerShell command history). Stored in the collector
    service's environment
    (HKLM\SYSTEM\CurrentControlSet\Services\otelcol-contrib\Environment),
    not as a machine-wide variable.

.PARAMETER ConfigPath
    Path to otel-collector-config.yaml from this bundle.

.PARAMETER Version
    Collector version to install. Pin this; test before bumping.

.PARAMETER Region
    US or EU Honeycomb. If omitted, the endpoint already stored on the service
    is kept (US on a first install).

.PARAMETER DeploymentEnvironment
    Value for deployment.environment.name on host/IIS metrics. If omitted, the
    value already stored on the service is kept (production on a first install).

.PARAMETER MsiPath
    Optional pre-downloaded MSI (for servers without internet access). Verify
    its hash yourself; the script only checks downloads it makes.

.EXAMPLE
    .\Install-OtelCollector.ps1 -ConfigPath ..\config\otel-collector-config.yaml -Region US -DeploymentEnvironment production

.EXAMPLE
    # Upgrade: keeps the stored key, endpoint and environment
    .\Install-OtelCollector.ps1 -ConfigPath ..\config\otel-collector-config.yaml -Version 0.167.0

.EXAMPLE
    # Offline / air-gapped
    .\Install-OtelCollector.ps1 -ConfigPath ..\config\otel-collector-config.yaml `
        -MsiPath C:\staging\otelcol-contrib_0.166.0_windows_x64.msi
#>
[CmdletBinding()]
param(
    [string] $HoneycombApiKey,
    [Parameter(Mandatory)] [string] $ConfigPath,
    [string] $Version = '0.166.0',
    [ValidateSet('US', 'EU')] [string] $Region,
    [string] $DeploymentEnvironment,
    [string] $MsiPath
)

$ErrorActionPreference = 'Stop'
$ServiceName = 'otelcol-contrib'
$svcKey      = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$ConfigPath = (Resolve-Path $ConfigPath).Path
$workDir    = Join-Path $env:TEMP "otelcol-install-$Version"
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

# ---------------------------------------------------------------------------
# 0. Read the settings already on the service (before the MSI can touch them)
# ---------------------------------------------------------------------------
$previous = [ordered]@{}
$prevEnv  = (Get-ItemProperty -Path $svcKey -Name Environment -ErrorAction SilentlyContinue).Environment
foreach ($line in @($prevEnv)) {
    if ($line -and $line.Contains('=')) { $k, $v = $line.Split('=', 2); $previous[$k] = $v }
}
$previous.Remove('HONEYCOMB_METRICS_DATASET')   # obsolete; no longer used by the config

if (-not $HoneycombApiKey) { $HoneycombApiKey = $previous['HONEYCOMB_API_KEY'] }
if (-not $HoneycombApiKey) {
    $secure = Read-Host 'Honeycomb ingest API key' -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try     { $HoneycombApiKey = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}
if (-not $HoneycombApiKey) { throw 'A Honeycomb ingest API key is required.' }

$endpoint = if ($Region -eq 'EU')   { 'api.eu1.honeycomb.io:443' }
            elseif ($Region -eq 'US') { 'api.honeycomb.io:443' }
            elseif ($previous['HONEYCOMB_OTLP_ENDPOINT']) { $previous['HONEYCOMB_OTLP_ENDPOINT'] }
            else { 'api.honeycomb.io:443' }

if (-not $DeploymentEnvironment) { $DeploymentEnvironment = $previous['DEPLOYMENT_ENVIRONMENT'] }
if (-not $DeploymentEnvironment) { $DeploymentEnvironment = 'production' }

Write-Host "Honeycomb endpoint     : $endpoint"
Write-Host "Deployment environment : $DeploymentEnvironment"

# ---------------------------------------------------------------------------
# 1. Download (unless an MSI was supplied) and verify checksum
# ---------------------------------------------------------------------------
$msiName = "otelcol-contrib_${Version}_windows_x64.msi"
$baseUrl = "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v$Version"

if (-not $MsiPath) {
    $MsiPath = Join-Path $workDir $msiName
    Write-Host "Downloading $msiName ..."
    Invoke-WebRequest -Uri "$baseUrl/$msiName" -OutFile $MsiPath -UseBasicParsing

    # Each release publishes <msi>.sha256 alongside the MSI. No checksum, no install.
    try {
        $expected = (Invoke-WebRequest -Uri "$baseUrl/$msiName.sha256" -UseBasicParsing).Content
    } catch {
        throw "Could not download $msiName.sha256 ($($_.Exception.Message)). Verify the MSI by hand against the GitHub release, then re-run with -MsiPath."
    }
    if ($expected -is [byte[]]) { $expected = [Text.Encoding]::ASCII.GetString($expected) }
    $expected = $expected.Trim().Split(' ')[0].ToLower()
    $actual   = (Get-FileHash $MsiPath -Algorithm SHA256).Hash.ToLower()
    if ($expected -ne $actual) { throw "Checksum mismatch for $msiName (expected $expected, got $actual)" }
    Write-Host "Checksum OK ($actual)."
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
# 3. Work out which config file the service reads
# ---------------------------------------------------------------------------
$exePath = ($svc.PathName -replace '^"([^"]+)".*$', '$1')
$targetConfig = $null
if ($svc.PathName -match '--config[= ]"?([^"]+?\.ya?ml)"?(\s|$)') { $targetConfig = $Matches[1] }
if (-not $targetConfig) { $targetConfig = Join-Path (Split-Path $exePath) 'config.yaml' }
Write-Host "Service binary : $exePath"
Write-Host "Service config : $targetConfig"

# ---------------------------------------------------------------------------
# 4. Validate the new config BEFORE it replaces the one the service uses
# ---------------------------------------------------------------------------
Write-Host "Validating config ..."
$env:HONEYCOMB_API_KEY = $HoneycombApiKey   # validate resolves ${env:...}
try {
    & $exePath validate "--config=$ConfigPath"
    if ($LASTEXITCODE -ne 0) { throw "Config validation failed. The service's current config was left unchanged." }
} finally {
    Remove-Item Env:\HONEYCOMB_API_KEY -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------
# 5. Back up and replace the config
# ---------------------------------------------------------------------------
if (Test-Path $targetConfig) {
    Copy-Item $targetConfig "$targetConfig.$(Get-Date -Format yyyyMMddHHmmss).bak"
}
Copy-Item $ConfigPath $targetConfig -Force

# Lock the config down: it doesn't hold the key, but no reason for users to edit it.
icacls $targetConfig /inheritance:r /grant:r 'SYSTEM:(F)' 'Administrators:(F)' | Out-Null

# ---------------------------------------------------------------------------
# 6. Service-scoped environment variables, merged with any existing entries
# ---------------------------------------------------------------------------
$envMap = [ordered]@{}
foreach ($k in $previous.Keys) { $envMap[$k] = $previous[$k] }
$envMap['HONEYCOMB_API_KEY']       = $HoneycombApiKey
$envMap['HONEYCOMB_OTLP_ENDPOINT'] = $endpoint
$envMap['DEPLOYMENT_ENVIRONMENT']  = $DeploymentEnvironment
[string[]] $envVars = $envMap.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }
New-ItemProperty -Path $svcKey -Name Environment -PropertyType MultiString -Value $envVars -Force | Out-Null

# ---------------------------------------------------------------------------
# 7. Set recovery actions, (re)start
# ---------------------------------------------------------------------------
sc.exe config  $ServiceName start= delayed-auto | Out-Null
sc.exe failure $ServiceName reset= 86400 actions= restart/5000/restart/5000/restart/30000 | Out-Null

Restart-Service $ServiceName -Force
Start-Sleep -Seconds 5

# ---------------------------------------------------------------------------
# 8. Smoke test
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
