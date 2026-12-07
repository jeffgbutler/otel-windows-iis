#Requires -RunAsAdministrator
#Requires -PSEdition Desktop
<#
.SYNOPSIS
    Installs OpenTelemetry .NET automatic instrumentation and registers it for
    every application hosted in IIS on this server.

.DESCRIPTION
    * Must run in Windows PowerShell 5.1 (not PowerShell 7) - the module requires it.
    * Register-OpenTelemetryForIIS RESTARTS IIS. Run in a maintenance window.
    * Sets server-wide defaults (OTLP endpoint = local collector, environment)
      on the W3SVC and WAS services so every app pool inherits them.
    * Per-app service names are set afterwards with Set-IisAppOtelServiceName.ps1
      or Web.config (see ..\iis\). Without one, .NET Framework apps get an
      auto-generated name like "SiteName\VirtualPath".
    * Keeps a copy of OpenTelemetry.DotNet.Auto.psm1 in the install directory
      (C:\Program Files\OpenTelemetry .NET AutoInstrumentation\) so the
      upgrade and uninstall steps in the README can import it later.

.PARAMETER Version
    Release tag of opentelemetry-dotnet-instrumentation. Pin it.

.PARAMETER DeploymentEnvironment
    Value for deployment.environment.name. If omitted, the value already set
    on W3SVC is kept (production on a first install).

.PARAMETER LocalModulePath / LocalArchivePath
    For offline servers: pre-downloaded OpenTelemetry.DotNet.Auto.psm1 and the
    Windows zip (opentelemetry-dotnet-instrumentation-windows.zip).

.PARAMETER SkipReleaseVerification
    The v1.20 install flow verifies release artifacts with the GitHub CLI
    (gh.exe). If gh is not on the server, either install it, verify the files
    on a workstation and use -Local*Path, or pass this switch (not recommended).
#>
[CmdletBinding()]
param(
    [string] $Version = 'v1.20.0',
    [string] $DeploymentEnvironment,
    [string] $OtlpEndpoint = 'http://localhost:4318',
    [string] $LocalModulePath,
    [string] $LocalArchivePath,
    [switch] $SkipReleaseVerification
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$repo = 'open-telemetry/opentelemetry-dotnet-instrumentation'

# Keep the server's existing environment on re-runs and upgrades.
if (-not $DeploymentEnvironment) {
    $w3svcEnv = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\W3SVC' -Name Environment -ErrorAction SilentlyContinue).Environment
    $serverAttrs = @($w3svcEnv) | Where-Object { $_ -like 'OTEL_RESOURCE_ATTRIBUTES=*' } | Select-Object -First 1
    if ($serverAttrs -and $serverAttrs -match '(?:=|,)deployment\.environment\.name=([^,]+)') {
        $DeploymentEnvironment = $Matches[1]
    }
}
if (-not $DeploymentEnvironment) { $DeploymentEnvironment = 'production' }
Write-Host "Deployment environment: $DeploymentEnvironment"

# ---------------------------------------------------------------------------
# 1. Get the PowerShell module (verified)
# ---------------------------------------------------------------------------
$dl = Join-Path $env:TEMP "otel-dotnet-auto-$Version"
New-Item -ItemType Directory -Force -Path $dl | Out-Null

if ($LocalModulePath) {
    $modulePath = (Resolve-Path $LocalModulePath).Path
} else {
    $modulePath = Join-Path $dl 'OpenTelemetry.DotNet.Auto.psm1'
    Invoke-WebRequest -UseBasicParsing -OutFile $modulePath `
        -Uri "https://github.com/$repo/releases/download/$Version/OpenTelemetry.DotNet.Auto.psm1"

    if (-not $SkipReleaseVerification) {
        if (-not (Get-Command gh.exe -ErrorAction SilentlyContinue)) {
            throw "gh.exe (GitHub CLI) not found. Install it, use -LocalModulePath/-LocalArchivePath, or pass -SkipReleaseVerification."
        }
        gh release verify-asset $Version $modulePath --repo $repo
        if ($LASTEXITCODE -ne 0) { throw "Release asset verification failed." }
        gh attestation verify $modulePath --repo $repo `
            --signer-workflow "$repo/.github/workflows/release.yml" --source-ref "refs/tags/$Version"
        if ($LASTEXITCODE -ne 0) { throw "Attestation verification failed." }
    }
}

# Hold the module's bytes: Install-OpenTelemetryCore wipes the install
# directory, which may be where -LocalModulePath points.
$moduleBytes = [IO.File]::ReadAllBytes($modulePath)
Import-Module $modulePath -Force

# ---------------------------------------------------------------------------
# 2. Install core files
# ---------------------------------------------------------------------------
$installArgs = @{}
if ($LocalArchivePath)        { $installArgs.LocalPath = (Resolve-Path $LocalArchivePath).Path }
if ($SkipReleaseVerification) { $installArgs.SkipReleaseVerification = $true }
Install-OpenTelemetryCore @installArgs

# Keep the module next to the install for later upgrade / uninstall.
$installDir = Get-OpenTelemetryInstallDirectory
if (-not $installDir) { throw "Install-OpenTelemetryCore did not report an install directory." }
$keptModule = Join-Path $installDir 'OpenTelemetry.DotNet.Auto.psm1'
[IO.File]::WriteAllBytes($keptModule, $moduleBytes)
Write-Host "Module kept at $keptModule"

# ---------------------------------------------------------------------------
# 3. Register for IIS  (sets profiler env vars on W3SVC + WAS, restarts IIS)
# ---------------------------------------------------------------------------
Write-Host "Registering for IIS - IIS will restart ..."
Register-OpenTelemetryForIIS

# ---------------------------------------------------------------------------
# 4. Server-wide OTEL_* defaults, MERGED into what step 3 wrote
# ---------------------------------------------------------------------------
$defaults = [ordered]@{
    OTEL_EXPORTER_OTLP_ENDPOINT = $OtlpEndpoint
    OTEL_EXPORTER_OTLP_PROTOCOL = 'http/protobuf'
    OTEL_RESOURCE_ATTRIBUTES    = "deployment.environment.name=$DeploymentEnvironment"
    OTEL_TRACES_SAMPLER         = 'parentbased_always_on'
    # Keep log message bodies readable in Honeycomb
    OTEL_DOTNET_AUTO_LOGS_INCLUDE_FORMATTED_MESSAGE = 'true'
}

foreach ($svc in 'W3SVC', 'WAS') {
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$svc"
    $existing = @((Get-ItemProperty -Path $key -Name Environment -ErrorAction SilentlyContinue).Environment)
    $map = [ordered]@{}
    foreach ($line in $existing) {
        if ($line -and $line.Contains('=')) {
            $k, $v = $line.Split('=', 2); $map[$k] = $v
        }
    }
    foreach ($k in $defaults.Keys) { $map[$k] = $defaults[$k] }
    $merged = $map.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }
    Set-ItemProperty -Path $key -Name Environment -Value ([string[]]$merged) -Type MultiString
    Write-Host "$svc environment:"; $merged | ForEach-Object { Write-Host "   $_" }
}

# ---------------------------------------------------------------------------
# 5. Restart IIS so the merged defaults take effect
# ---------------------------------------------------------------------------
iisreset.exe /restart | Out-Null
Write-Host ""
Write-Host "Done. Next: set a service name per app (iis\Set-IisAppOtelServiceName.ps1 or Web.config),"
Write-Host "then send a few requests and look for the service in Honeycomb."
