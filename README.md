```markdown
<div align="center">

<br />

```text
  ◆   T E S S E R A
  MYRAGE · Stealth Identity Shift
```

<p>
  <img src="https://img.shields.io/badge/VERSION-5.0.9-0B0E15?style=flat-square&labelColor=111622&color=2DD4BF" alt="Version 5.0.9" />
  <img src="https://img.shields.io/badge/PLATFORM-Windows%2010%20%2F%2011%20x64-0B0E15?style=flat-square&labelColor=111622&color=38BDF8" alt="Windows x64" />
  <img src="https://img.shields.io/badge/BINARY-PE%20x64%20%C2%B7%20ASLR%20%C2%B7%20DEP-0B0E15?style=flat-square&labelColor=111622&color=818CF8" alt="Hardened PE" />
  <img src="https://img.shields.io/badge/SIGNING-RSA--4096%20%C2%B7%20SHA--256-0B0E15?style=flat-square&labelColor=111622&color=34D399" alt="Signed" />
  <img src="https://img.shields.io/badge/DEPS-Zero%20External-0B0E15?style=flat-square&labelColor=111622&color=7E8EA8" alt="Zero Dependencies" />
</p>

<p>
  A native 64-bit Windows console utility for automated timezone &amp; locale synchronization,
  Advertising ID lockdown, DNS/network cache resets, safe temp purging, and verified MachineGuid rotation
  — packaged into a single ~105 KB hardened executable with a custom Win32 TUI compositor.
</p>

<p>
  <a href="#why-this-exists">Motivation</a> &nbsp;·&nbsp;
  <a href="#execution-pipeline">Pipeline</a> &nbsp;·&nbsp;
  <a href="#architecture--engineering">Architecture</a> &nbsp;·&nbsp;
  <a href="#controls">Controls</a> &nbsp;·&nbsp;
  <a href="#build--deployment">Build</a> &nbsp;·&nbsp;
  <a href="https://github.com/iBrokenShadow/tessera/releases">Releases</a>
</p>

<img src="assets/preview.png" alt="Tessera TUI" width="840" />
<img src="assets/preview1.png" alt="Tessera TUI" width="420" />
<img src="assets/preview1.png" alt="Tessera TUI" width="420" />

</div>

---

## Why This Exists

Configuring a fresh Windows workstation, resetting a QA/testing sandbox, or matching regional settings while working across travel, VMs, and VPN endpoints normally means jumping through Settings, legacy Control Panel, `tzutil`, `ipconfig`, `netsh`, and `regedit` by hand — and half of those changes silently revert when `tzautoupdate` wakes back up.

I built **Tessera** to collapse that entire workflow into a single zero-dependency executable that runs natively in Windows Terminal or ConHost without Electron bloat, background services, or leftover temp files. It is built for systems administration, localization QA, lab/VM provisioning, and workstation privacy hygiene.

---

## Execution Pipeline

Every phase is independently skippable (except the Advertising ID policy check) and runs with strict verification and bounded timeouts.

| Phase | Module | What It Does | Safety & Verification |
| :--- | :--- | :--- | :--- |
| **01** | **IP Sync** | Detects public IP, region, IANA zone, and regional date format across a 6-tier failover chain; compares against live OS state. | Auto-skips if already matched; offers 1-key sync or direct jump to manual entry on mismatch. |
| **02** | **Timezone & Locale** | Resolves cities, states, ISO codes, UTC/GMT offsets, or raw IANA IDs; updates Windows timezone, keyboard layout (`WinUserLanguageList` + `LoadKeyboardLayout`), culture, GeoID, and system locale. | Allow-lists against local `TimeZoneInfo` IDs; locks `tzautoupdate` off; triggers non-blocking `w32tm /resync /nowait` + Win32 `WM_SETTINGCHANGE` / `WM_TIMECHANGE` broadcast. |
| **03** | **Ad-ID Shield** | Disables `HKCU\...\AdvertisingInfo`, purges the tracking ID, disables tailored diagnostic experiences, and sets `HKLM\SOFTWARE\Policies\...\DisabledByGroupPolicy = 1`. | Reads back registry values post-write to confirm enforcement. |
| **04** | **Network & DNS** | **Quick:** `Clear-DnsClientCache`, `ipconfig /flushdns`, ARP table purge, NetBIOS refresh, `/registerdns`. **Deep:** adds Winsock catalog & IPv4/IPv6 stack reset. | Reports live before/after DNS cache record count; temp reset logs are swept immediately. |
| **05** | **Temp & Cache** | Async pre-scan calculates exact reclaimable bytes. **Quick:** `%TEMP%`, `Windows\Temp`, CrashDumps, WER, `D3DSCache`. **Full:** adds `SoftwareDistribution\Download`, Delivery Optimization, and unlocked Explorer `thumbcache`/`iconcache`. | Blocks symlink/junction traversal (`ReparsePoint` check); preserves root folder ACLs; never touches user profiles, Downloads, Recycle Bin, or browser cookies; cleanly stops & restores `wuauserv`/`bits`. |
| **06** | **MachineGuid** | Rotates `HKLM\SOFTWARE\Microsoft\Cryptography\MachineGuid` (64-bit native hive) using an auto-generated UUID or regex-validated 36-char hex input. | Mandatory crimson double-confirmation gate; writes an atomic, verified backup (`tessera.guid.<YYYY-MM-DD>.txt`) with a one-line restore command before touching the registry. |
| **07** | **Summary** | Displays per-module status, reclaimed storage, DNS delta, and backup path. | Reaps background runspaces, sweeps temp debris, unhooks Win32 events, restores console buffer, and releases the system mutex. |

---

## Architecture & Engineering

```text
  Tessera.exe (Native x64 PE · RSA-4096 Signed · requireAdministrator · PerMonitorV2)
   ├── Pre-Boot Security
   │    ├── SetDllDirectory("")             ──► blocks DLL planting from CWD / Downloads
   │    ├── Global\Tessera_HostLock_509     ──► <5ms single-instance check + window focus
   │    └── GZip Decompress + SHA-256 Check ──► verifies embedded payload before execution
   ├── Custom In-Process Runtime
   │    ├── TesseraPSHost + TesseraRawUI    ──► full System.Console-backed PSHost (no ps2exe)
   │    └── Pre-Compiled TesseraCore (C#)   ──► zero runtime csc.exe spawning or temp DLLs
   └── Atomic TUI & OS Mutation Engine
        ├── DEC ?2026h/l Frame Compositor   ──► single-buffer render, alt screen, zero flicker
        ├── Win32 Input & Window Guard      ──► ReadConsoleInput + SetWinEventHook (DPI-scaled)
        └── Bounded OS & Network Workers    ──► hard watchdogs, atomic .tmp swaps, cleanup hooks
```

### 1. Native x64 C# Host & Binary Hardening
Instead of wrapping the script with `ps2exe` (which breaks raw console input and triggers heuristics) or `IExpress` (which drops plaintext `.ps1` files into `%TEMP%`), `Build-TesseraExe.ps1` compiles a dedicated C# 5.0 host using Windows' built-in .NET 4.x x64 `csc.exe`:

* **In-Memory Verified Payload:** `tessera.ps1` is GZip-compressed (~77% reduction) into a PE manifest resource. On launch, the host decompresses it in memory and validates its SHA-256 digest before handing it to `System.Management.Automation`.
* **Pre-Compiled Win32 Core:** The builder extracts and compiles `TesseraCore` directly into `Tessera.exe`, eliminating runtime `Add-Type` / `csc.exe` spawning and cutting cold-start latency.
* **Full Custom `PSHost`:** Implements `PSHost`, `PSHostUserInterface`, and `PSHostRawUserInterface` mapped directly to `System.Console` so `$Host.UI.RawUI`, encodings, window metrics, and exit codes behave natively.
* **PE & Manifest Mitigations:** Compiled with `/platform:x64 /optimize+ /debug- /highentropyva+ /subsystemversion:6.02` (verified `HighEntropyVA`, `ASLR`, `DEP/NX`), `SetDllDirectory("")`, `PerMonitorV2` DPI scaling, `longPathAware`, and `activeCodePage: UTF-8`.

### 2. Zero-Flicker Frame Compositor & Raw Win32 Input
* **Atomic Double-Buffered Frames:** Renders into the alternate screen buffer (`ESC[?1049h`) wrapped in DEC Synchronized Output (`ESC[?2026h` / `ESC[?2026l`), assembling the entire viewport in a single `StringBuilder` write with zero trailing newline on the bottom row to prevent terminal scroll jitter.
* **Wall-Clock Animations:** Async loaders run on `Stopwatch.Elapsed.TotalSeconds` rather than frame counters, driving a full-width Gaussian RGB aurora wave and 1/8th-block (`▏▎▍▌▋▊▉█`) sub-pixel progress bars that stay smooth regardless of GC pauses.
* **Zero-Enter Input Loop:** Uses `WaitForSingleObject` + `ReadConsoleInput` to handle keyboard and mouse clicks without QuickEdit freezes while draining `MOUSE_MOVED` noise inside the timeout budget (0% idle CPU spin).
* **DPI-Scaled Window Guard & Crash Teardown:** A background `SetWinEventHook` (`EVENT_OBJECT_LOCATIONCHANGE`) thread enforces DPI-scaled minimum bounds (`1120×680` logical) in real time, and `SetConsoleCtrlHandler` guarantees terminal restoration and hook teardown even on `Ctrl+C`, window close, or OS shutdown.

### 3. Failover, Concurrency & Crash Hygiene
* **Multi-Tier Network Resolution:** 6-provider IP geolocation (`ipwho.is` → `ipapi.co` → `GeoJS` → `ipinfo.io` → `FreeIPAPI` → `ip-api.com`), 4-tier location search (built-in ISO fast index → `RestCountries` → `Open-Meteo` → `OSM Nominatim` / `Photon`), plus an offline IANA-to-Windows map and XPath-validated CLDR cache.
* **Zero-Hang Execution:** External binaries (`tzutil`, `w32tm`, `ipconfig`, `netsh`, `arp`, `nbtstat`) run via async-stream-draining `Process` wrappers with hard kill timeouts; Windows services (`tzautoupdate`, `w32time`, `wuauserv`, `bits`) use bounded `ServiceController.WaitForStatus` timeouts; canceled async runspaces are tracked and disposed cleanly.
* **Atomic Writes & Mutex Locking:** Both CLDR cache updates and `tessera.guid.<YYYY-MM-DD>.txt` backups write to `.tmp` files and swap atomically. A `Global\` Mutex blocks concurrent instances and cleanly reclaims abandoned locks after power loss.

---

## Controls

Every prompt operates with zero-Enter single-key and mouse controls (plus `Enter` mapped to confirm on `Y` prompts):

| Action | Keyboard | Mouse |
| :--- | :--- | :--- |
| **Confirm / Option 1** | <kbd>Y</kbd> · <kbd>Enter</kbd> · <kbd>1</kbd> | Left-Click |
| **Decline / Option 2** | <kbd>N</kbd> · <kbd>2</kbd> | Right-Click |
| **Skip Phase / Cancel Loader** | <kbd>Space</kbd> · <kbd>Esc</kbd> | Middle-Click |
| **Go Back** | <kbd>Backspace</kbd> | — |
| **Pick Match (Menu)** | <kbd>1</kbd>–<kbd>9</kbd> · <kbd>↑</kbd> <kbd>↓</kbd> | Right-Click (cycle) · Left-Click (select) |
| **Paste (Textboxes)** | <kbd>Ctrl</kbd>+<kbd>V</kbd> | Right-Click |

---

## Build & Deployment

### Requirements
* Windows 10 or Windows 11 (64-bit)
* Administrator privileges (handled automatically via UAC manifest)
* No SDK, Visual Studio, or external PowerShell modules required

### Compile & Self-Sign from Source
Place `tessera.ps1`, `Build-TesseraExe.ps1`, and an optional multi-resolution `icon.ico` in the same folder, then run:

```powershell
powershell -ExecutionPolicy Bypass -File .\Build-TesseraExe.ps1
```

The builder runs preflight UTF-8/AST/duplicate checks, forcefully cleans stale outputs, pre-compiles `TesseraCore`, embeds and signs `Tessera.exe` with a 4096-bit RSA SHA-256 certificate (timestamped via RFC 3161), and outputs the release **SHA-256** checksum.

### Run Standalone (Script Mode)
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tessera.ps1
```

<details>
<summary><strong>Trusting the Self-Signed Binary on Other Machines &amp; Verifying Checksums</strong></summary>

`Build-TesseraExe.ps1` automatically trusts the generated certificate on the build machine and exports the public-only `Tessera_PublicCert.cer`. To trust `Tessera.exe` on another machine you manage (run as Administrator once):

```powershell
Import-Certificate -FilePath .\Tessera_PublicCert.cer -CertStoreLocation Cert:\LocalMachine\Root
Import-Certificate -FilePath .\Tessera_PublicCert.cer -CertStoreLocation Cert:\LocalMachine\TrustedPublisher
```

Verify binary integrity and Authenticode signature:

```powershell
Get-FileHash .\Tessera.exe -Algorithm SHA256
Get-AuthenticodeSignature .\Tessera.exe | Format-List Status, SignerCertificate, TimeStamperCertificate
```

</details>

---

## Safety & Rollback

> [!WARNING]
> **MachineGuid Rotation (Step 06):** Changing `HKLM\SOFTWARE\Microsoft\Cryptography\MachineGuid` can invalidate machine-bound software licenses or DRM tokens. Tessera enforces a red double-confirmation screen and refuses to write until an atomic backup is verified on disk.

Every rotation writes `tessera.guid.<YYYY-MM-DD>.txt` next to `Tessera.exe` (falling back to Desktop if run from a read-only path) containing the original GUID and a one-line restore command:

```powershell
Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name 'MachineGuid' -Value '<ORIGINAL-GUID>'
```

> [!NOTE]
> Intended strictly for systems you own or are authorized to administer (workstation setup, privacy hardening, localization testing, and VM/lab resets).

---

<div align="center">
  <sub>Built by <strong>Ankush Gupta</strong> (<a href="https://github.com/iBrokenShadow">@iBrokenShadow</a>) · <a href="https://github.com/iBrokenShadow/tessera">github.com/iBrokenShadow/tessera</a></sub>
</div>
```

---