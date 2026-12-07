#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Sets OTEL_SERVICE_NAME (and optionally service.version / extra resource
    attributes) on one IIS application pool via applicationHost.config.

.DESCRIPTION
    Works for both ASP.NET (.NET Framework) and ASP.NET Core in-process apps,
    without touching the app's Web.config (so deployments don't overwrite it).
    Requires IIS 10+. Recycles only the target app pool.

    Note: setting OTEL_RESOURCE_ATTRIBUTES here REPLACES the server-wide value
    for this pool, so the script re-includes deployment.environment.name.

.PARAMETER DeploymentEnvironment
    Optional. Defaults to the deployment.environment.name already set
    server-wide by Install-OtelDotNetAutoIIS.ps1 (W3SVC service environment).
    The script stops if neither is available.

.EXAMPLE
    .\Set-IisAppOtelServiceName.ps1 -AppPool 'OrdersApiPool' -ServiceName 'orders-api' -ServiceVersion '4.2.1'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $AppPool,
    [Parameter(Mandatory)] [string] $ServiceName,
    [string] $ServiceVersion,
    [string] $DeploymentEnvironment
)

$ErrorActionPreference = 'Stop'
Import-Module WebAdministration
if (-not (Test-Path "IIS:\AppPools\$AppPool")) { throw "App pool '$AppPool' not found." }

$appcmd = "$env:windir\System32\inetsrv\appcmd.exe"

# Default the environment to the server-wide value so a staging server isn't
# silently tagged as production.
if (-not $DeploymentEnvironment) {
    $w3svcEnv = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\W3SVC' -Name Environment -ErrorAction SilentlyContinue).Environment
    $serverAttrs = @($w3svcEnv) | Where-Object { $_ -like 'OTEL_RESOURCE_ATTRIBUTES=*' } | Select-Object -First 1
    if ($serverAttrs -and $serverAttrs -match '(?:=|,)deployment\.environment\.name=([^,]+)') {
        $DeploymentEnvironment = $Matches[1]
    }
}
if (-not $DeploymentEnvironment) {
    throw "No server-wide deployment.environment.name found on W3SVC. Pass -DeploymentEnvironment."
}

function Set-PoolEnv([string]$Name, [string]$Value) {
    # remove if present (ignore error when absent), then add
    & $appcmd set config -section:system.applicationHost/applicationPools `
        "/-[name='$AppPool'].environmentVariables.[name='$Name']" /commit:apphost 2>$null | Out-Null
    & $appcmd set config -section:system.applicationHost/applicationPools `
        "/+[name='$AppPool'].environmentVariables.[name='$Name',value='$Value']" /commit:apphost | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "appcmd failed setting $Name on $AppPool" }
}

Set-PoolEnv 'OTEL_SERVICE_NAME' $ServiceName

$attrs = "deployment.environment.name=$DeploymentEnvironment"
if ($ServiceVersion) { $attrs += ",service.version=$ServiceVersion" }
Set-PoolEnv 'OTEL_RESOURCE_ATTRIBUTES' $attrs

Restart-WebAppPool -Name $AppPool
Write-Host "App pool '$AppPool' -> service.name=$ServiceName ($attrs). Pool recycled."
