# OpenTelemetry on Windows Server + IIS → Honeycomb

This bundle installs the **OpenTelemetry Collector (contrib)** as a Windows service and turns on **.NET auto-instrumentation** for apps in IIS. One collector on each server handles:

| Signal | Source | Honeycomb destination |
|---|---|---|
| Host metrics (CPU, memory, disk, filesystem, network, paging, load, uptime, w3wp process stats) | `hostmetrics` receiver | Honeycomb metrics, `service.name = windows-host` |
| IIS metrics (requests, connections, bytes, queue, threads, app-pool state/uptime) | `iis` receiver | Honeycomb metrics, `service.name = windows-host` |
| App traces + logs | .NET auto-instrumentation → OTLP on `localhost:4318` | one dataset per `service.name` |
| App runtime metrics (GC, threadpool, HTTP) | .NET auto-instrumentation → OTLP | Honeycomb metrics, under the app's `service.name` |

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
    -HoneycombApiKey 'hcaik_XXXXXXXX' `
    -ConfigPath ..\config\otel-collector-config.yaml `
    -Region US `
    -DeploymentEnvironment production
```

The script runs these steps:

1. Downloads `otelcol-contrib_0.166.0_windows_x64.msi` and checks it against the release's SHA-256 checksums.
2. Installs it silently. This creates the `otelcol-contrib` service ("OpenTelemetry Collector") and an Application Event Log source.
3. Reads the service's command line to find the config file it uses, backs that file up, and replaces it with the config from this bundle.
4. Stores the API key, endpoint and environment as **service-scoped** environment variables (`HKLM\SYSTEM\CurrentControlSet\Services\otelcol-contrib\Environment`). Other processes can't see them.
5. Runs `otelcol-contrib validate`, sets the service to delayed-auto start with restart-on-failure, and restarts it.
6. Checks `http://localhost:13133` (health check) and ports 4317/4318.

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

This writes `<environmentVariables>` for that pool into `applicationHost.config` and recycles only that pool. If you'd rather keep the settings with the app, use Web.config instead (samples A and B). Pick one method per app.

> One app pool per service. If several apps share a pool, they also share a `service.name`.

## Step 4: Verify

| Check | How |
|---|---|
| Collector running | `Get-Service otelcol-contrib`; `Invoke-WebRequest http://localhost:13133` |
| Collector errors | Event Viewer → Windows Logs → Application, source `otelcol-contrib` |
| Profiler attached to IIS | `Get-ItemProperty HKLM:\SYSTEM\CurrentControlSet\Services\W3SVC -Name Environment` should list `COR_PROFILER` / `CORECLR_PROFILER` / `OTEL_*` |
| Instrumentation logs | `C:\ProgramData\OpenTelemetry .NET AutoInstrumentation\logs\` |
| Data in Honeycomb | Send a few requests to each site, then look for: one dataset per `service.name` (traces), and host/IIS metrics under `service.name = windows-host` such as `system.cpu.utilization`, `iis.request.count`, `process.memory.usage` (where `process.executable.name = w3wp.exe`) |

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
.\Install-OtelCollector.ps1 -HoneycombApiKey 'hcaik_XXXX' -ConfigPath ..\config\otel-collector-config.yaml -MsiPath C:\staging\otelcol-contrib_0.166.0_windows_x64.msi
.\Install-OtelDotNetAutoIIS.ps1 -LocalModulePath C:\staging\OpenTelemetry.DotNet.Auto.psm1 -LocalArchivePath C:\staging\opentelemetry-dotnet-instrumentation-windows.zip -SkipReleaseVerification
```

## Upgrade

- **Collector:** re-run `Install-OtelCollector.ps1 -Version <new>`. The MSI upgrades in place and the script backs up the current config before replacing it.
- **.NET auto-instrumentation:** `Import-Module "OpenTelemetry.DotNet.Auto.psm1"` → `Unregister-OpenTelemetryForIIS` → `Update-OpenTelemetryCore` → `Register-OpenTelemetryForIIS`. Then re-run step 4 of `Install-OtelDotNetAutoIIS.ps1` (or the whole script) so the OTEL_* defaults are merged back in.

## Uninstall

```powershell
# .NET auto-instrumentation (restarts IIS)
Import-Module "C:\Program Files\OpenTelemetry .NET AutoInstrumentation\OpenTelemetry.DotNet.Auto.psm1"   # or wherever Get-OpenTelemetryInstallDirectory points
Unregister-OpenTelemetryForIIS
Uninstall-OpenTelemetryCore

# Collector
Get-Package -Name 'OpenTelemetry Collector*' | Uninstall-Package   # or Apps & Features
```

After unregistering, check that no `OTEL_*` entries are left in the W3SVC/WAS `Environment` registry values. Remove any leftovers by hand.
