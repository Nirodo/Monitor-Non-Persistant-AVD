# Monitor non-persistent Azure Virtual Desktop session hosts with PRTG

Monitoring for **Azure Virtual Desktop (AVD) session hosts that are rebuilt all the time** (new names, new IPs) with **PRTG Network Monitor**. No per-host devices are needed in PRTG, and a host that does not exist right now never turns anything red.

Collected per host and as pool aggregate: **CPU, RAM, disk (free % / GB), sessions (active / disconnected / total), uptime**, plus a **pool overview** (hosts online, recently vanished hosts, corrupt data, health of the receiver).

> Host naming scheme: `AVD-SH-<number>` (e.g. `AVD-SH-01`, `AVD-SH-05`). Only hosts matching this pattern are collected (`-NamePattern`: pass the same value to the installer(s) and to every sensor).

---

## The problem and the idea

In PRTG, sensors normally belong to a device = one host. With hosts that are re-created every day this breaks down:
host gone → sensors red, new host → add it manually.

**Solution: aggregator pattern.** The hosts **report themselves** (push). The PRTG probe only reads **files** and turns them into sensor channels. There is exactly **one virtual device** ("AVD Session Host Pool"). A host that stops reporting is simply "not there", which is not an error.

**Variant A: SMB share**

```mermaid
flowchart LR
    subgraph H["Session hosts (AD domain)"]
        C["AVD-SH-n<br>Collect-AVDMetrics.ps1<br>SYSTEM, every minute"]
    end
    subgraph P["File server / PRTG probe"]
        S[("Share PRTG-AVD$<br>HOST.json")]
        G["Get-AVDPoolMetrics.ps1<br>every 60 s, stale after 3 min"]
    end
    subgraph M["PRTG core"]
        D["Device AVD Pool<br>5 sensors + lookup"]
    end
    C -- "SMB write<br>(computer account)" --> S
    S -- "read by" --> G
    G -- "JSON result" --> D
```

**Variant B: HTTP push**

```mermaid
flowchart LR
    subgraph H["Session hosts (Entra-joined)"]
        C["AVD-SH-n<br>Collect-AVDMetrics.ps1<br>SYSTEM, every minute"]
    end
    subgraph P["PRTG probe"]
        R["Receive-AVDMetrics.ps1<br>NETWORK SERVICE<br>checks token, host name, values"]
        I[("inbox<br>HOST.json<br>_receiver.json")]
        G["Get-AVDPoolMetrics.ps1<br>every 60 s, stale after 3 min"]
    end
    subgraph M["PRTG core"]
        D["Device AVD Pool<br>5 sensors + lookup"]
    end
    C -- "HTTPS POST :8443<br>+ token" --> R
    R -- writes --> I
    I -- "read by" --> G
    G -- "JSON result" --> D
```

A host without new data for 3 minutes drops out of "Hosts online", counts as "gone" for up to 1 h, and its file is deleted after 24 h.

| Variant | When to use | How does the data reach the probe? |
|---|---|---|
| **A: SMB share** | Hosts are joined to an AD domain (computer account can write to the share) | Hosts write `<HOSTNAME>.json` to a share |
| **B: HTTP push** | Hosts are **Entra-joined** (no Kerberos/SMB) or you do not want a share | Hosts send an HTTPS POST to a small receiver on the probe, which stores the same files locally |

The probe side is **identical** for both variants; it only reads a folder (`-SharePath`).

---

## What goes where

| Folder / file | Runs on | Purpose |
|---|---|---|
| `host/Collect-AVDMetrics.ps1` | **AVD hosts** | Collects CPU/RAM/disk/sessions/uptime, writes JSON to the share (A) or pushes it via HTTPS (B) |
| `host/Install-AVDCollectorTask.ps1` | **AVD hosts** (during image build) | Registers the scheduled task (every minute + at startup), locks down the folder |
| `receiver/Receive-AVDMetrics.ps1` | **Probe** (B only) | HTTPS receiver: validates token + content, writes `<HOST>.json` to the inbox |
| `receiver/Install-AVDReceiver.ps1` | **Probe** (B only) | Sets up the receiver: permissions, token, TLS binding, firewall, task |
| `probe/Get-AVDPoolMetrics.ps1` | **Probe** | The PRTG sensor: reads the folder, ignores stale hosts, returns PRTG JSON |
| `master/prtg.customlookup.avd.poolstate.ovl` | **PRTG core** | Value lookup "Pool state" (no hosts online = neutral, not red) |

Nothing runs on the **master** (core server); it only needs the lookup file.

---

## Setup guide

Scripts downloaded as a ZIP are blocked by Windows: run `Get-ChildItem -Recurse *.ps1 | Unblock-File` in the unpacked folder first. If the execution policy still blocks them, start them with `powershell -ExecutionPolicy Bypass -File <script> ...`.

### 0. Both variants: master (once)
Copy `master/prtg.customlookup.avd.poolstate.ovl` to `C:\Program Files (x86)\PRTG Network Monitor\lookups\custom\` (on **every** core node in a cluster), then run
**Setup → System Administration → Administrative Tools → "Load Lookups and File Lists"** (exact name depends on the PRTG version).

### Variant A: SMB share

**1. Create the share** (e.g. on a file server)
```powershell
New-Item D:\Shares\PRTG-AVD -ItemType Directory
New-SmbShare -Name 'PRTG-AVD$' -Path D:\Shares\PRTG-AVD -ChangeAccess 'DOMAIN\GRP-AVD-SessionHosts' -ReadAccess 'DOMAIN\<PROBE-COMPUTER>$'
# NTFS: GRP-AVD-SessionHosts = Modify, probe computer account (or service account) = Read
```
The hosts write as SYSTEM, i.e. as their **computer account**, so no passwords are stored in the image. Deliberately do **not** use "Domain Computers", otherwise any domain computer could forge or delete files. Put the computer accounts of the hosts into a dedicated AD group. A rebuilt host must be a member **before** its reboot after the domain join (pre-staged computer object or automation). Otherwise its Kerberos ticket lacks the group and it cannot write until the next reboot or ticket renewal; `klist -li 0x3e7 purge` renews it at once.

**2. Image:** run once as administrator while building the image
```powershell
.\Install-AVDCollectorTask.ps1 -SharePath '\\fileserver\PRTG-AVD$'
```
The collector is installed to `C:\ProgramData\AVD-PRTG\` and the task `AVD-PRTG-Collector` runs by itself after every rebuild. Each run waits a random 0–20 s (`-MaxJitterSec`) so that the hosts do not all send at once. Log: `C:\ProgramData\AVD-PRTG\collector.log`.

**3. Probe:** set up the sensor script (see below) with `-SharePath '\\fileserver\PRTG-AVD$'`.

### Variant B: HTTP push (Entra-joined hosts)

Prerequisites: a **TLS certificate** in `LocalMachine\My` on the probe whose name (CN/SAN) is the one the hosts use and which the hosts **trust** (distribute an internal CA via Intune, or use a public certificate), and network connectivity from the hosts to the probe on port 8443.

**1. Receiver on the probe** (as administrator)
```powershell
.\Install-AVDReceiver.ps1 -CertThumbprint 'A1B2C3...' -AllowedSource '10.20.0.0/24'
```
This creates: the inbox `C:\ProgramData\AVD-PRTG\inbox`, a random **token** `C:\ProgramData\AVD-PRTG\receiver.key` (readable only by SYSTEM / admins / Network Service), the URL reservation and TLS binding, a firewall rule (AVD subnet only) and the task `AVD-PRTG-Receiver` (starts at boot, restarted within a minute if it stops). The receiver logs to `C:\ProgramData\AVD-PRTG\logs\receiver.log`. The installer stops with an error if the port already has a certificate binding of another application.

**2. Image:** pass the token (content of `receiver.key`) to the golden image build and run once as administrator
```powershell
.\Install-AVDCollectorTask.ps1 -PushUrl 'https://prtg-probe01.contoso.local:8443/avd/metrics' -TokenSourceFile .\receiver.key
```
On the hosts the token is stored in `C:\ProgramData\AVD-PRTG\collector.key`, readable **only by SYSTEM and administrators** (not by normal users of the multi-session hosts).

**3. Probe:** set up the sensor script (see below) with `-SharePath 'C:\ProgramData\AVD-PRTG\inbox'`.

How the receiver treats data: token check (constant-time), host name only according to `-NamePattern` and a character whitelist (no path traversal), only known fields are kept, values outside their plausible range are dropped, max. 64 KB per request, max. 500 hosts active within the last 10 minutes (`-MaxHosts`, also a parameter of the installer), and the **receiver sets the timestamp** (the clock of the hosts is irrelevant). A heartbeat (`_receiver.json`) shows in PRTG whether the receiver is alive.

### Probe: sensor script and PRTG objects (both variants)

1. Copy `probe/Get-AVDPoolMetrics.ps1` to `C:\Program Files (x86)\PRTG Network Monitor\Custom Sensors\EXEXML\` **on the probe** and run `Unblock-File` on it.
2. Execution policy: `Set-ExecutionPolicy RemoteSigned -Scope LocalMachine`. Depending on the PRTG version, PowerShell runs 32-bit or 64-bit; set the policy for both (`SysWOW64\WindowsPowerShell\v1.0\powershell.exe`).
3. The probe reads the folder as its service account (default: SYSTEM). That account needs read access.
4. In PRTG create a **device "AVD Session Host Pool"** on the probe (address `127.0.0.1`), **without ping / auto-discovery sensors**.
5. Add five sensors of type **EXE/Script Advanced** (interval 60 s, timeout ≥ 30 s):

| Sensor | Parameters |
|---|---|
| AVD pool overview | `-Metric Overview -SharePath '<folder>'` |
| AVD CPU | `-Metric CPU -PerHost -SharePath '<folder>'` |
| AVD RAM | `-Metric RAM -PerHost -SharePath '<folder>'` |
| AVD disk C: | `-Metric Disk -Drive C: -PerHost -SharePath '<folder>'` |
| AVD sessions | `-Metric Sessions -PerHost -SharePath '<folder>'` |

`-PerHost` additionally creates one channel per host (omit it for more than 40 hosts). Other parameters: `-StaleMinutes` (default 3), `-NamePattern`. Alternatively set the default folder in the script header.

**Test without PRTG:** `.\Get-AVDPoolMetrics.ps1 -Metric CPU -SharePath <folder> -PerHost` prints the PRTG JSON.

---

## Alternatives (not implemented here)

Neither option is part of this repository, and neither has been tested.

### C: Host pool sensor via the Azure API

Useful **in addition** to A or B: it shows Azure's view (available hosts, drain mode, session usage), but no CPU, RAM or disk.

```mermaid
flowchart LR
    subgraph AZ["Azure"]
        API["AVD host pool API<br>host status, drain mode, sessions"]
    end
    subgraph P["PRTG probe"]
        S["Host pool script<br>EXE/Script Advanced<br>service principal, read only"]
    end
    subgraph M["PRTG core"]
        D["Pool device<br>1 additional sensor"]
    end
    API -- "HTTPS 443" --> S
    S -- "XML result" --> D
```

- Existing community script: [kkuderko/Azure-AVD-Host-Pool-Status](https://github.com/kkuderko/Azure-AVD-Host-Pool-Status). Last commit June 2022 and no license file when checked in December 2026.
- Needs the Az modules on the probe, outbound access to Azure and a service principal. The role "Desktop Virtualization Reader" covers the read access.
- Its limits: error at 0 available hosts, warning for any host in drain mode, session usage warning at 75 % and error at 95 %.
- The client secret is passed as a sensor parameter. The usage calculation is not guarded against 0 available hosts.

### D: Query every VM directly via WMI

Only sensible if host names stay the same after a rebuild. A and B already deliver CPU, RAM and disk without one PRTG device per VM.

```mermaid
flowchart LR
    subgraph H["Session hosts with stable names"]
        V["AVD-01 to AVD-n<br>WMI and firewall enabled in the image"]
    end
    subgraph P["PRTG probe"]
        W["One device per VM<br>Ping as master object<br>WMI sensors"]
        A["Auto-pause script (optional)<br>Get-AzVM -Status"]
    end
    subgraph M["PRTG core"]
        D["Devices, alarms"]
    end
    V -- "Ping + WMI" --> W
    W -- results --> D
    A -- "API pause.htm" --> D
```

- With Ping as master object, the other sensors pause while a VM is off. The Ping sensor itself still shows "Down" unless the device is paused through the PRTG API. No setting that turns it into a warning was found in the [Ping sensor manual](https://www.paessler.com/manuals/prtg/ping_sensor).
- Whether PRTG's WMI sensors work against Entra-joined hosts has not been verified.
- Do not put a PRTG API key into the session host image (for example in a shutdown script): every host would carry it.

---

## Behavior and limitations

- **Red only for real errors:** the folder/share is not readable. No or few hosts online → green / neutral.
- **A silent total failure becomes visible:** channel **"Corrupt files"** (warning if > 0: unreadable/implausible files, timestamps in the future, missing read permission) and, in variant B, **"Receiver age"** (warning > 120 s, error > 300 s) and **"Receiver rejected (5 min)"** (warning if > 0: wrong token, bad data or too many hosts). Not visible to the sensors: hosts that cannot reach the receiver at all (expired certificate, firewall, DNS) or, in variant A, cannot write to the share. That looks like an empty pool. Add a PRTG **SSL certificate sensor** on port 8443 and, if hosts must always run, a lower limit on **"Hosts online"**.
- **Old host channels:** when a host disappears, its per-host channel simply stops delivering values and the sensor stays green. PRTG does **not** delete channels automatically. With frequently changing names, empty channels accumulate when using `-PerHost` (then omit `-PerHost` or re-create the sensor now and then).
- **Empty pool:** aggregates such as "CPU max" are deliberately omitted in that case, otherwise e.g. "disk free min = 0" would raise a false alarm. Please verify in a test that PRTG accepts missing channels without an error.
- **Limits** (CPU 80/95 %, RAM 85/95 %, disk free 15/10 %) are only applied by PRTG when a channel is **created**.
- **Max. ~50 channels per sensor** (PRTG recommendation); the script caps per-host channels at 50 and says so in the sensor message.
- **Time:** the age of a file is the worse of the timestamp inside the file and the file's modification time; timestamps in the future count as corrupt. In variant B the receiver sets the time.
- **Sessions** come from the WMI performance class `LocalSessionManager\TerminalServices`. Session 0 (services) is subtracted. Compare once with `quser` on a multi-session host. Right after sysprep the class may be briefly missing.
- **Unicode / international:** the sensor output is pure ASCII (non-ASCII characters are `\uXXXX`-escaped), so umlauts and other Unicode characters in paths (e.g. `-SharePath '\\server\Freigabe-Übersicht'`) or messages work regardless of console encoding, and the collectors/receiver are language independent (no localized counter names). Channel names and messages are in English. Host names are limited to ASCII by `-NamePattern` and the receiver's whitelist.
- **File encoding:** the `.ps1` files are UTF-8 **with BOM** (required by Windows PowerShell 5.1); keep it when editing.
- **Security of variant B:** the token is part of the golden image (administrators can read it). If in doubt, rotate it (delete `receiver.key`, run `Install-AVDReceiver.ps1` again, rebuild the image). For stricter requirements, client certificates (mTLS, e.g. via Intune) would be the next step.
- **Trust between hosts:** anyone holding the token (B) or write access to the share (A) can write data for any host name. The data is monitoring input, not proof.
- **Not included:** FSLogix profile containers, services/processes, AVD host pool status from Azure. More metrics can be added as additional `-Metric` values.

## Test status

- Tested on German Windows 11 with Windows PowerShell 5.1 and PowerShell 7: collector to folder and via HTTP (localhost, no TLS) to the receiver including repeated writes, implausible values, heartbeat under load, host limit, all 5 sensor metrics, pool with a single host, logging of a failed receiver start.
- **Not** tested: both install scripts for real (task, netsh, firewall, permissions), HTTPS binding, PRTG itself, AVD multi-session hosts. Please verify on a test host and the probe before rolling out.

## License

[MIT](LICENSE)
