# PRTG-Monitoring für non-persistente AVD Session Hosts

Überwachung von **Azure Virtual Desktop (AVD) Session Hosts**, die ständig neu gebaut werden (neue Namen, neue IPs), mit **PRTG Network Monitor**. Es werden keine Host-Devices in PRTG angelegt und ein Host, der gerade nicht existiert, macht nichts rot.

Erfasst werden pro Host und als Pool-Aggregat: **CPU, RAM, Festplatte (frei %/GB), Sessions (aktiv/getrennt/gesamt), Uptime** sowie eine **Pool-Übersicht** (Hosts online, kürzlich verschwundene Hosts, defekte Daten, Zustand des Empfängers).

> Hostnamen-Schema: `AVD-SH-<Zahl>` (z. B. `AVD-SH-01`, `AVD-SH-05`). Nur Hosts mit diesem Präfix werden erfasst (`-NamePattern`, anpassbar).

---

## Das Problem und die Idee

In PRTG hängen Sensoren normalerweise an einem Device = einem Host. Bei Hosts, die jeden Tag neu entstehen, bricht das:
Host weg → Sensoren rot, neuer Host → manuell anlegen.

**Lösung: Aggregator-Pattern.** Die Hosts **melden sich selbst** (Push). Die PRTG-Probe liest nur noch **Dateien** und baut daraus die Sensor-Kanäle. Es gibt **ein einziges virtuelles Device** „AVD Session Host Pool“. Wer sich nicht meldet, ist „nicht da“, aber das ist kein Fehler.

```
 AVD Session Hosts (Golden Image)             PRTG Probe                         PRTG Core/Master
 ┌──────────────────────────┐   Variante A    ┌──────────────────────────┐
 │ Scheduled Task (SYSTEM)  │ ── SMB-Share ─▶ │  Ordner/Share mit        │
 │ Collect-AVDMetrics.ps1   │                 │  AVD-SH-xx.json          │
 │ jede Minute              │   Variante B    │      ▲                   │
 │                          │ ─ HTTPS-POST ─▶ │  Receive-AVDMetrics.ps1  │
 └──────────────────────────┘                 │  (nur Variante B)        │
                                              │      │ liest             │        ┌────────────────────────┐
                                              │  Get-AVDPoolMetrics.ps1 ─ JSON ──▶│ 1 Device "AVD Pool"    │
                                              │  (EXE/Script Advanced)   │        │ 5 Sensoren, Lookup .ovl│
                                              └──────────────────────────┘        └────────────────────────┘
```

| Variante | Wann | Wie kommen die Daten zur Probe? |
|---|---|---|
| **A: SMB-Share** | Hosts sind in einer AD-Domäne (Computerkonto kann auf die Share schreiben) | Hosts schreiben `<HOSTNAME>.json` auf eine Freigabe |
| **B: HTTP-Push** | Hosts sind **Entra-joined** (kein Kerberos/SMB) oder keine Share gewünscht | Hosts senden per HTTPS-POST an einen kleinen Empfänger auf der Probe, der dieselben Dateien lokal ablegt |

Die Probe-Seite ist in beiden Varianten **identisch**; sie liest nur einen Ordner (`-SharePath`).

---

## Was liegt wo

| Ordner / Datei | Läuft auf | Aufgabe |
|---|---|---|
| `host/Collect-AVDMetrics.ps1` | **AVD-Hosts** | Sammelt CPU/RAM/Disk/Sessions/Uptime, schreibt JSON auf die Share (A) oder pusht per HTTPS (B) |
| `host/Install-AVDCollectorTask.ps1` | **AVD-Hosts** (im Image-Build) | Legt den Scheduled Task an (jede Minute + beim Start), sichert den Ordner |
| `receiver/Receive-AVDMetrics.ps1` | **Probe** (nur B) | HTTPS-Empfänger: prüft Token + Inhalt, schreibt `<HOST>.json` in den Posteingang |
| `receiver/Install-AVDReceiver.ps1` | **Probe** (nur B) | Richtet Empfänger ein: Rechte, Token, TLS-Bindung, Firewall, Task |
| `probe/Get-AVDPoolMetrics.ps1` | **Probe** | Der PRTG-Sensor: liest den Ordner, ignoriert veraltete Hosts, liefert PRTG-JSON |
| `master/prtg.customlookup.avd.poolstate.ovl` | **PRTG Core** | Lookup „Pool Status“ (Keine Hosts online = neutral, nicht rot) |

Auf dem **Master** läuft kein Skript, dort liegt nur die Lookup-Datei.

---

## Anleitung

### 0. Gemeinsam: Master (einmalig)
`master/prtg.customlookup.avd.poolstate.ovl` nach `C:\Program Files (x86)\PRTG Network Monitor\lookups\custom\` kopieren (bei einem Cluster auf **jeden** Core-Knoten), dann
**Setup → System Administration → Administrative Tools → „Load Lookups and File Lists“** (deutsch: Setup → Systemverwaltung → Verwaltungswerkzeuge; Bezeichnung je PRTG-Version).

### Variante A: SMB-Share

**1. Share anlegen** (z. B. auf einem Fileserver)
```powershell
New-Item D:\Shares\PRTG-AVD -ItemType Directory
New-SmbShare -Name 'PRTG-AVD$' -Path D:\Shares\PRTG-AVD -ChangeAccess 'DOMAIN\GRP-AVD-SessionHosts' -ReadAccess 'DOMAIN\<PROBE-RECHNER>$'
# NTFS: GRP-AVD-SessionHosts = Ändern, Probe-Computerkonto (oder Dienstkonto) = Lesen
```
Die Hosts schreiben als SYSTEM, also als **Computerkonto**, es sind keine Passwörter im Image. Bewusst **nicht** „Domain Computers“ verwenden, sonst kann jeder Domänenrechner Dateien fälschen oder löschen. Die Computerkonten der Hosts in eine eigene AD-Gruppe aufnehmen.

**2. Image:** beim Image-Build einmalig als Admin
```powershell
.\Install-AVDCollectorTask.ps1 -SharePath '\\fileserver\PRTG-AVD$'
```
Danach liegt der Collector unter `C:\ProgramData\AVD-PRTG\`, und der Task `AVD-PRTG-Collector` läuft nach jedem Neubau von selbst. Log: `C:\ProgramData\AVD-PRTG\collector.log`.

**3. Probe:** Sensor-Skript einrichten (siehe unten) mit `-SharePath '\\fileserver\PRTG-AVD$'`.

### Variante B: HTTP-Push (Entra-joined)

Voraussetzungen: ein **TLS-Zertifikat** in `LocalMachine\My` der Probe, dessen Name (CN/SAN) die Hosts verwenden und dem die Hosts **vertrauen** (interne CA per Intune verteilen oder öffentliches Zertifikat), sowie Netzverbindung der Hosts zur Probe auf Port 8443.

**1. Empfänger auf der Probe** (als Admin)
```powershell
.\Install-AVDReceiver.ps1 -CertThumbprint 'A1B2C3...' -AllowedSource '10.20.0.0/24'
```
Das Skript legt an: Posteingang `C:\ProgramData\AVD-PRTG\inbox`, **Token** `C:\ProgramData\AVD-PRTG\receiver.key` (zufällig, nur SYSTEM/Admins/Network Service lesbar), URL-Reservierung und TLS-Bindung, eine Firewall-Regel (nur das AVD-Subnetz) und den Task `AVD-PRTG-Receiver` (Start beim Boot, Neustart bei Absturz).

**2. Image:** den Token (Inhalt von `receiver.key`) ins Golden-Image-Build geben, einmalig als Admin
```powershell
.\Install-AVDCollectorTask.ps1 -PushUrl 'https://prtg-probe01.contoso.local:8443/avd/metrics' -TokenSourceFile .\receiver.key
```
Der Token liegt auf den Hosts in `C:\ProgramData\AVD-PRTG\collector.key`, **nur für SYSTEM und Administratoren** lesbar (normale Benutzer der Multi-Session-Hosts nicht).

**3. Probe:** Sensor-Skript einrichten (siehe unten) mit `-SharePath 'C:\ProgramData\AVD-PRTG\inbox'`.

Wie der Empfänger Daten behandelt: Token-Prüfung (zeitkonstant), Hostname nur nach `-NamePattern` und Zeichen-Whitelist (kein Path-Traversal), nur bekannte Felder werden übernommen, max. 64 KB, und der **Zeitstempel setzt der Empfänger** (die Uhr der Hosts spielt keine Rolle). Ein Heartbeat (`_receiver.json`) zeigt in PRTG, ob der Empfänger lebt.

### Probe: Sensor-Skript und PRTG-Objekte (beide Varianten)

1. `probe/Get-AVDPoolMetrics.ps1` nach `C:\Program Files (x86)\PRTG Network Monitor\Custom Sensors\EXEXML\` **auf der Probe** kopieren und `Unblock-File` ausführen.
2. Ausführungsrichtlinie: `Set-ExecutionPolicy RemoteSigned -Scope LocalMachine`. Je nach PRTG-Version läuft PowerShell 32- oder 64-bittig, die Richtlinie für beide setzen (`SysWOW64\WindowsPowerShell\v1.0\powershell.exe`).
3. Die Probe liest den Ordner als ihr Dienstkonto (Standard: SYSTEM). Dieses Konto braucht Leserecht.
4. In PRTG ein **Device „AVD Session Host Pool“** auf der Probe anlegen (Adresse `127.0.0.1`), **ohne Ping-/Auto-Discovery-Sensor**.
5. Fünf Sensoren vom Typ **EXE/Script Advanced** (Intervall 60 s, Timeout ≥ 30 s):

| Sensor | Parameter |
|---|---|
| AVD Pool Übersicht | `-Metric Overview -SharePath '<Ordner>'` |
| AVD CPU | `-Metric CPU -PerHost -SharePath '<Ordner>'` |
| AVD RAM | `-Metric RAM -PerHost -SharePath '<Ordner>'` |
| AVD Disk C: | `-Metric Disk -Drive C: -PerHost -SharePath '<Ordner>'` |
| AVD Sessions | `-Metric Sessions -PerHost -SharePath '<Ordner>'` |

`-PerHost` erzeugt zusätzlich einen Kanal je Host (weglassen bei > 40 Hosts). Weitere Parameter: `-StaleMinutes` (Standard 3), `-NamePattern`. Den Ordner-Pfad alternativ im Skriptkopf als Standard setzen.

**Test ohne PRTG:** `.\Get-AVDPoolMetrics.ps1 -Metric CPU -SharePath <Ordner> -PerHost` gibt das PRTG-JSON aus.

---

## Verhalten und Grenzen

- **Rot nur bei echtem Fehler:** Der Ordner/die Share ist nicht lesbar. Keine oder wenige Hosts online → grün/neutral.
- **Stiller Totalausfall wird sichtbar:** Kanal **„Dateien defekt“** (Warnung bei > 0: unlesbare/unplausible Dateien, Zeitstempel in der Zukunft) und in Variante B **„Receiver Alter“** (Warnung > 120 s, Fehler > 300 s) und **„Receiver abgelehnt“**.
- **Alte Host-Kanäle:** Verschwindet ein Host, liefert sein Einzelkanal keinen Wert mehr, der Sensor bleibt grün. PRTG löscht Kanäle **nicht** automatisch. Bei oft wechselnden Namen sammeln sich mit `-PerHost` leere Kanäle an (dann `-PerHost` weglassen oder Sensor gelegentlich neu anlegen).
- **Leerer Pool:** Aggregate wie „CPU max“ fehlen dann absichtlich, sonst würde z. B. „Disk frei min = 0“ falschen Alarm auslösen. Bitte im Test prüfen, dass PRTG fehlende Kanäle ohne Fehler hinnimmt.
- **Limits** (CPU 80/95 %, RAM 85/95 %, Disk frei 15/10 %) übernimmt PRTG nur beim **Anlegen** eines Kanals.
- **Max. ~50 Kanäle je Sensor** (PRTG-Empfehlung); das Skript kappt Einzelkanäle bei 50 und weist im Sensortext darauf hin.
- **Uhrzeit:** Das Alter einer Datei ist der schlechtere Wert aus Zeitstempel im Inhalt und Änderungszeit der Datei; Zeitstempel in der Zukunft zählen als defekt. In Variante B setzt der Empfänger die Zeit.
- **Sessions:** kommen aus der WMI-Perf-Klasse `LocalSessionManager\TerminalServices`. Einmal mit `quser` auf einem Host vergleichen (Session 0/Konsole?). Direkt nach Sysprep kann die Klasse kurz fehlen.
- **Encoding:** Die `.ps1`-Dateien sind UTF-8 **mit BOM** (nötig für Windows PowerShell 5.1), beim Bearbeiten beibehalten. Die Sensorausgabe ist reines ASCII.
- **Sicherheit Variante B:** Der Token steckt im Golden Image (Admins können ihn lesen). Bei Verdacht Token erneuern (`receiver.key` löschen, `Install-AVDReceiver.ps1` erneut ausführen, Image neu bauen). Für höhere Anforderungen wären Client-Zertifikate (mTLS, z. B. per Intune) der nächste Schritt.
- **Nicht enthalten:** FSLogix-Profilcontainer, Dienste/Prozesse, AVD-Hostpool-Status aus Azure. Weitere Metriken lassen sich als zusätzlicher `-Metric`-Wert ergänzen.

## Teststatus

- `probe/Get-AVDPoolMetrics.ps1` wurde mit PowerShell 7 gegen Beispieldaten getestet: alle 5 Metriken, leerer Pool, fehlende Share, defekte Datei, kaputte Werte, Zeitstempel in der Zukunft, veraltete Hosts.
- `receiver/Receive-AVDMetrics.ps1` wurde live getestet (HTTP statt HTTPS, ohne Windows): gültige Requests, falsches/fehlendes Token, Path-Traversal im Hostnamen, fremder Hostname, kaputtes JSON, falsche Methode/Pfad, zu große Anfrage.
- Ein unabhängiger Review der Skripte wurde durchgeführt, die Befunde sind eingearbeitet.
- **Nicht** auf echtem Windows/PRTG getestet: `host/*` (Collector, Task-Installation), `receiver/Install-AVDReceiver.ps1` (netsh/Firewall/Task) und die Ausführung unter Windows PowerShell 5.1. Bitte vor dem Rollout auf einem Test-Host und der Probe prüfen.
