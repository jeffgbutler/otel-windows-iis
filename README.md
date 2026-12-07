# OpenTelemetry on Windows Server + IIS → Honeycomb

This bundle installs the **OpenTelemetry Collector (contrib)** as a Windows service and turns on **.NET auto-instrumentation** for apps in IIS. One collector on each server handles:

| Signal | Source | Honeycomb destination |
|---|---|---|
| Host metrics (CPU, memory, disk, filesystem, network, paging, load, uptime, w3wp process stats) | `hostmetrics` receiver | the environment's metrics dataset (tagged `service.name = windows-host`) |
| IIS metrics (requests, connections, bytes, queue, threads, app-pool state/uptime) | `iis` receiver | the environment's metrics dataset (tagged `service.name = windows-host`) |
| App traces + logs | .NET auto-instrumentation → OTLP on `localhost:4318` | one dataset per `service.name` |
| App runtime metrics (GC, threadpool, HTTP) | .NET auto-instrumentation → OTLP | the environment's metrics dataset (tagged with the app's `service.name`) |

```
 ┌──────────── Windows Server ─────────────────────────────┐
 │  IIS (w3wp.exe)  ──OTLP http://localhost:4318──┐        │
 │   └ .NET auto-instrumentation                  ▼        │
 │                                     ┌──────────────────┐ │
 │  Perf counters / host APIs ───────▶ │ otelcol-contrib  │─┼──▶ api.honeycomb.io:443 (OTLP/gRPC)
 │                                     │ (Windows service)│ │
 │                                     └──────────────────┘ │
 └─────────────────────────────────────────────────────────┘
```

**Pinned versions:** Collector contrib **v0.166.0**, .NET auto-instrumentation **v1.20.0**. Test before you bump either one.

## Contents

```
config/otel-collector-config.yaml        Collector config (host + IIS + OTLP → Honeycomb)
scripts/Install-OtelCollector.ps1        Installs the MSI, deploys the config, sets the API key, smoke-tests
scripts/Install-OtelDotNetAutoIIS.ps1    Installs .NET auto-instrumentation and registers it for IIS
iis/Set-IisAppOtelServiceName.ps1        Sets service.name/version for one app pool
iis/web.config.samples.txt               Web.config / applicationHost.config alternatives
```

---

## Prerequisites

- Windows Server 2016 or later, **IIS 10+**, x64. (The IIS receiver doesn't support Windows on ARM64.)
- Local Administrator rights.
- **Windows PowerShell 5.1** for the .NET step. PowerShell 7 won't work for it.
- Outbound HTTPS to `github.com` for downloads (or stage the files yourself, see [Offline install](#offline--air-gapped-install)). Outbound TCP 443 to `api.honeycomb.io` (US) or `api.eu1.honeycomb.io` (EU).
- A Honeycomb **ingest API key** for the target environment.
- .NET apps: .NET Framework **4.6.2+**, or a supported .NET (Core) version.
- **A maintenance window.** Registering for IIS restarts IIS.
- Optional: GitHub CLI (`gh.exe`) for release-signature checks on the .NET artifacts.

---

## Step 1: Install the Collector

From an elevated PowerShell in the bundle's `scripts` folder:

```powershell
Set-ExecutionPolicy -Scope Process Bypass -Force
.\Install-OtelCollector.ps1 `
    -ConfigPath ..\config\otel-collector-config.yaml `
    -Region US `
    -DeploymentEnvironment production
```

The script prompts for the Honeycomb API key, which keeps it out of your PowerShell command history. You can pass `-HoneycombApiKey` instead, for unattended installs.

The script runs these steps:

1. Reads any settings already stored on the service. On a re-run, an API key, region or environment you leave out keeps its stored value.
2. Downloads `otelcol-contrib_0.166.0_windows_x64.msi` and checks it against the release's `.sha256` file. If the checksum can't be downloaded or doesn't match, the script stops.
3. Installs it silently. This creates the `otelcol-contrib` service ("OpenTelemetry Collector") and an Application Event Log source.
4. Reads the service's command line to find the config file it uses.
5. Runs `otelcol-contrib validate` on the bundle's config. Only if that passes does it back up the service's config file and replace it.
6. Stores the API key, endpoint and environment as **service-scoped** environment variables (`HKLM\SYSTEM\CurrentControlSet\Services\otelcol-contrib\Environment`), keeping any other entries there such as `HTTPS_PROXY`. This keeps the key out of other processes' environments, but it is not a secret store: anyone who can read that registry key can read the API key.
7. Sets the service to delayed-auto start with restart-on-failure, and restarts it.
8. Checks `http://localhost:13133` (health check) and ports 4317/4318.

> **Use the contrib MSI.** The core `otelcol` distribution doesn't include the `iis` receiver, `windowsperfcounters` or `windowseventlog`.

<details><summary>Manual equivalent</summary>

```powershell
$v = '0.166.0'
Invoke-WebRequest "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v$v/otelcol-contrib_${v}_windows_x64.msi" -OutFile otelcol-contrib.msi
Start-Process msiexec.exe -Wait -ArgumentList '/i otelcol-contrib.msi /qn /norestart'

# Find the config path the service is using:
(Get-CimInstance Win32_Service -Filter "Name='otelcol-contrib'").PathName

# Copy the config there, then set the service env vars:
New-ItemProperty HKLM:\SYSTEM\CurrentControlSet\Services\otelcol-contrib -Name Environment `
  -PropertyType MultiString -Force -Value @('HONEYCOMB_API_KEY=hcaik_XXXX','HONEYCOMB_OTLP_ENDPOINT=api.honeycomb.io:443')
Restart-Service otelcol-contrib
```

To point the service at a different config path at install time, pass the MSI property `COLLECTOR_SVC_ARGS`. Example: `COLLECTOR_SVC_ARGS="--config=C:\otel\config.yaml"`.
</details>

## Step 2: Turn on .NET auto-instrumentation for IIS

> ⚠️ This step restarts IIS twice. Schedule it.

Run from an elevated **Windows PowerShell 5.1** (`powershell.exe`, not `pwsh.exe`):

```powershell
.\Install-OtelDotNetAutoIIS.ps1 -DeploymentEnvironment production
# no gh.exe on the box?  add  -SkipReleaseVerification   (or use the offline flow below)
```

The script runs these steps:

1. Downloads `OpenTelemetry.DotNet.Auto.psm1` for v1.20.0 and, if `gh` is available, verifies the release asset and its build attestation.
2. Runs `Install-OpenTelemetryCore`, which installs to `C:\Program Files\OpenTelemetry .NET AutoInstrumentation\`.
3. Runs `Register-OpenTelemetryForIIS`. This sets the profiler and startup environment variables on the **W3SVC** and **WAS** services, so every app pool inherits them, and restarts IIS.
4. **Merges** server-wide defaults into those same service environments without overwriting what step 3 wrote:
   - `OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318`
   - `OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf`
   - `OTEL_RESOURCE_ATTRIBUTES=deployment.environment.name=<env>`
   - `OTEL_TRACES_SAMPLER=parentbased_always_on`
5. Runs `iisreset` again.

This covers both ASP.NET (.NET Framework) and ASP.NET Core running in-process under IIS. For ASP.NET Core **out-of-process** hosting, also set the variables in the app's `<aspNetCore><environmentVariables>` block (sample B in `iis/web.config.samples.txt`).

## Step 3: Give each app a real service name

Without a name, .NET Framework apps get one generated in the form `SiteName\VirtualPath`, for example `Default Web Site\OrdersApi`. That's usable, but it isn't a good name for a Honeycomb dataset. Set an explicit name per app pool:

```powershell
cd ..\iis
.\Set-IisAppOtelServiceName.ps1 -AppPool 'OrdersApiPool' -ServiceName 'orders-api' -ServiceVersion '4.2.1'
```

This writes `<environmentVariables>` for that pool into `applicationHost.config` and recycles only that pool. The pool's `OTEL_RESOURCE_ATTRIBUTES` replaces the server-wide one, so the script copies `deployment.environment.name` from the server-wide value. Pass `-DeploymentEnvironment` to override it. If you'd rather keep the settings with the app, use Web.config instead (samples A and B). Pick one method per app.

> One app pool per service. If several apps share a pool, they also share a `service.name`.

## Step 4: Verify

| Check | How |
|---|---|
| Collector running | `Get-Service otelcol-contrib`; `Invoke-WebRequest http://localhost:13133` |
| Collector errors | Event Viewer → Windows Logs → Application, source `otelcol-contrib` |
| Profiler attached to IIS | `Get-ItemProperty HKLM:\SYSTEM\CurrentControlSet\Services\W3SVC -Name Environment` should list `COR_PROFILER` / `CORECLR_PROFILER` / `OTEL_*` |
| Instrumentation logs | `C:\ProgramData\OpenTelemetry .NET AutoInstrumentation\logs\` |
| Data in Honeycomb | Send a few requests to each site, then look for: one dataset per `service.name` (traces), and host/IIS metrics in the environment's metrics dataset, such as `system.cpu.utilization`, `iis.request.count`, `process.memory.usage` (where `process.executable.name = w3wp.exe`) |

Useful starting metrics queries:
- `HEATMAP(system.cpu.utilization)` grouped by `host.name`
- `SUM(iis.request.count)` grouped by `iis.site`
- `MAX(iis.request.queue.count)` grouped by `iis.application_pool`

For a quick local look while troubleshooting, uncomment the `debug` exporter in the config, add it to a pipeline, and restart the service. Output goes to the Event Log.

---

## Tuning notes

- **Scrape interval** is 30s for both host and IIS metrics. Lower it to 10s if you need finer resolution, at the cost of more events.
- **Per-process metrics** are limited to `w3wp` and the collector itself. Widening the regex in `hostmetrics.process.include` raises cardinality quickly.
- **Event logs:** uncomment the `windowseventlog/*` receivers, the `resource/eventlog` processor and the `logs/eventlog` pipeline.
- **ASP.NET queue/rejection counters:** uncomment `windowsperfcounters/aspnet` and add it to `metrics/host`.
- **Sampling:** traces aren't sampled. At high volume, put Refinery in front of Honeycomb and point the `otlp/honeycomb` exporter at it.
- **Disable a specific instrumentation:** use env vars such as `OTEL_DOTNET_AUTO_TRACES_SQLCLIENT_INSTRUMENTATION_ENABLED=false`. Set them server-wide on W3SVC/WAS or per pool.
- **Proxy egress:** set `HTTPS_PROXY=http://proxy:port` in the collector service's `Environment` value, then restart the service.

## Offline / air-gapped install

On a machine with internet access, download these files and check their hashes:
- `otelcol-contrib_0.166.0_windows_x64.msi` from the opentelemetry-collector-releases v0.166.0 release
- `OpenTelemetry.DotNet.Auto.psm1` and `opentelemetry-dotnet-instrumentation-windows.zip` from the opentelemetry-dotnet-instrumentation v1.20.0 release

Then run on the server:

```powershell
.\Install-OtelCollector.ps1 -ConfigPath ..\config\otel-collector-config.yaml -Region US -DeploymentEnvironment production -MsiPath C:\staging\otelcol-contrib_0.166.0_windows_x64.msi
.\Install-OtelDotNetAutoIIS.ps1 -LocalModulePath C:\staging\OpenTelemetry.DotNet.Auto.psm1 -LocalArchivePath C:\staging\opentelemetry-dotnet-instrumentation-windows.zip -SkipReleaseVerification
```

## Upgrade

**Collector:** re-run the install script with the new version. The API key, endpoint and environment stored on the service are kept, and the script backs up the current config before replacing it.

```powershell
.\Install-OtelCollector.ps1 -ConfigPath ..\config\otel-collector-config.yaml -Version <new>
```

**.NET auto-instrumentation:** remove the installed version with its own module, then run the install script for the new version. Don't use the module's `Update-OpenTelemetryCore`: it always installs GitHub's latest release rather than a version you pinned and tested.

```powershell
iisreset /stop
Import-Module "C:\Program Files\OpenTelemetry .NET AutoInstrumentation\OpenTelemetry.DotNet.Auto.psm1"
Unregister-OpenTelemetryForIIS -NoReset
Uninstall-OpenTelemetryCore
.\Install-OtelDotNetAutoIIS.ps1 -Version v<new>   # keeps the server's environment, registers, merges the OTEL_* defaults, starts IIS
```

Servers installed with an older copy of `Install-OtelDotNetAutoIIS.ps1` don't have the module in the install directory. Download `OpenTelemetry.DotNet.Auto.psm1` for the version that's installed and import that.

## Uninstall

```powershell
# .NET auto-instrumentation (restarts IIS)
Import-Module "C:\Program Files\OpenTelemetry .NET AutoInstrumentation\OpenTelemetry.DotNet.Auto.psm1"   # kept there by Install-OtelDotNetAutoIIS.ps1
Unregister-OpenTelemetryForIIS
Uninstall-OpenTelemetryCore

# Collector
Get-Package -Name 'OpenTelemetry Collector*' | Uninstall-Package   # or Apps & Features
```

After unregistering, check that no `OTEL_*` entries are left in the W3SVC/WAS `Environment` registry values. Remove any leftovers by hand.
