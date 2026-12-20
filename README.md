# 🐼 BambuMqttProxy-Proxmox

**Installer-Repo:** [github.com/HatchetMan111/BambuMqttProxyServer](https://github.com/HatchetMan111/BambuMqttProxyServer) · **Upstream:** [bradsjm/bambu-mqtt-proxy](https://github.com/bradsjm/bambu-mqtt-proxy) (MIT)

**Ein MQTT-/Kamera-Gateway für alle Bambu-Lab-Clients:** Bambu Studio, Home Assistant, xTouch, OctoPrint & Co. verbinden sich mit **einem** Proxy statt direkt mit dem Drucker. Der Proxy hält pro Drucker nur **eine** Upstream-Verbindung und umgeht so die Verbindungsgrenze der Bambu-Firmware (bei P1/X1 ca. 4 MQTT-Clients, beim A1 deutlich weniger).

Der Installer erstellt einen **unprivilegierten Proxmox-LXC** (Debian 13, Fallback 12), baut den Proxy aus dem Upstream-Quellcode (Go, statisch, mit der von `go.mod` gepinnten Toolchain inkl. SHA-256-Prüfung), richtet einen gehärteten systemd-Dienst ein und verifiziert den Health-Endpunkt.

| | |
|---|---|
| **Container** | Debian 13 (Fallback 12), unprivileged, 2 vCPU · 1024 MB RAM · 8 GB Disk (Default) |
| **Dienst** | `bambu-mqtt-proxy.service`, Systemuser `bambu-mqtt-proxy`, Binary `/usr/local/bin/bambu-mqtt-proxy` |
| **Quellcode / Build** | `/opt/bambu-mqtt-proxy/src`, Build mit Go-Toolchain laut `go.mod` (`scripts/setup-toolchain.sh` des Upstreams) |
| **Konfiguration** | `/opt/bambu-mqtt-proxy/config/bambu-mqtt-proxy.yaml` (0700, Serviceuser); Web-Konfig unter `/config` |
| **HTTP** | Port **8080**: `/config`, `/camwall`, `/livez`, `/readyz`, `/status`, `/mcp`, Kamera-API |
| **MQTT / Kamera** | **8883/tcp** MQTT-TLS (Proxy-Eingang), **6000/tcp** Raw-Kamera (TLS) – starten erst, sobald ein Drucker angelegt ist |
| **Sicherheit** | Unprivileged LXC, eigener Systemuser, `CAP_NET_BIND_SERVICE` für 8883/6000, `ProtectSystem=strict`, `NoNewPrivileges` |
| **Modi** | Install / `--update` / `--status` / `--uninstall` / `--debug` |

---

## Inhaltsverzeichnis

- [Schnellstart](#schnellstart)
- [Was ist bambu-mqtt-proxy?](#was-ist-bambu-mqtt-proxy)
- [Ressourcen](#ressourcen)
- [Optionen](#optionen)
- [Wie der Installer arbeitet](#wie-der-installer-arbeitet)
- [Erste Schritte nach der Installation](#erste-schritte-nach-der-installation)
- [Wichtig: kein FTP-Upload](#wichtig-kein-ftp-upload)
- [Ports & Firewall](#ports--firewall)
- [Sicherheit](#sicherheit)
- [Update, Status, Deinstallieren](#update-status-deinstallieren)
- [Bekannte Stolpersteine (LXC)](#bekannte-stolpersteine-lxc)
- [Tests & Live-Nachweis](#tests--live-nachweis)
- [Lizenzhinweise](#lizenzhinweise)

---

## Schnellstart

Auf dem Proxmox-VE-Host als root (Proxmox 8/9, x86_64 oder arm64):

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/BambuMqttProxyServer/main/install/bambu-mqtt-proxy.sh)"
```

Der Installer fragt nach Container-ID, CPU, RAM, Disk, HTTP-Port, unprivileged, optional statischer IP und Root-Passwort (Enter = Defaults). Ohne Rückfragen (Automation):

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/BambuMqttProxyServer/main/install/bambu-mqtt-proxy.sh)" -- --non-interactive
```

Mit eigener ID, Storage und statischer IP:

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/BambuMqttProxyServer/main/install/bambu-mqtt-proxy.sh)" \
  -- --id 210 --storage local --ip 192.168.1.50/24 --gateway 192.168.1.1 --port 8080
```

Am Ende zeigt der Installer **Konfigurations-URL** (`http://<CT-IP>:8080/config`), Kamera-Wall, Client-Endpunkte (MQTT `:8883`, Kamera `:6000`), Version und Root-Passwort.

> **Hinweis zur Storage-Wahl:** Der Installer bevorzugt Thin-Pools (`lvmthin`/`zfspool`/`btrfs`), aber nur wenn dort genug Platz für die Wunsch-Disk ist. Sonst nimmt er einen anderen Storage mit genug Platz; hat keiner genug, warnt er und nimmt den größten. Mit `--storage NAME` überschreibst du die Wahl (z. B. `local`, wenn der Thin-Pool voll ist).

---

## Was ist bambu-mqtt-proxy?

Upstream ist ein kleiner, zustandsloser **Multiplex-Proxy** für Bambu-Lab-Drucker:

- **Ein Eingang für viele Clients:** beliebig viele TLS-Clients verbinden sich mit `<proxy>:8883` (User `bblp`, Passwort = Zugangscode eines konfigurierten Druckers); der Proxy hält pro Drucker genau **eine** Upstream-MQTT-Verbindung.
- **Mehrere Drucker:** MQTT-Topics routen über die Seriennummer (`device/{serial}/report`, `device/{serial}/request`) bzw. einen optionalen Alias; ein Endpunkt für die ganze Flotte.
- **Kamera-Fan-out:** Kamera-Wall/HTTP-Snapshots im Browser; Raw-Kamera-Passthrough auf `:6000` (P1/A1; Zugangscode wählt den Drucker). RTSPS-Modelle (X1/P2S/H2-Serie) wandelt der Proxy per **FFmpeg** in JPEG-Frames um.
- **Robust:** automatischer Reconnect/Resubscribe und `pushall`-Warmup; Payloads werden byteweise weitergegeben (kompatibel mit signierter Firmware).
- **Optional:** Pushover-Benachrichtigungen, Überhitzungs-Not-Stopp, AI-Fehlererkennung (OctoEverywhere, opt-in), Build-Plate-Check, MCP-Endpunkt für KI-Agenten (`/mcp`).

**Upstream-Doku:** <https://github.com/bradsjm/bambu-mqtt-proxy> · Lizenz MIT.

---

## Ressourcen

| Lastprofil | vCPU | RAM | Disk | Bemerkung |
|---|---|---|---|---|
| leicht (1–2 Drucker, wenige Clients) | 1 | 512–1024 MB | 4–8 GB | Proxy idle ~20–40 MB; Go-Toolchain + Build-Cache brauchen Platz |
| **Default (Heimnetz, Kamera-Wall, FFmpeg)** | **2** | **1024 MB** | **8 GB** | FFmpeg für RTSPS-Kameras; Build im CT |
| viele RTSPS-Kameras / Dauer-Streams | 2–4 | 2048 MB | 8 GB | FFmpeg-Umwandlung ist CPU-lastig |

- **Disk:** 8 GB decken Debian, Go-Toolchain (~250 MB), FFmpeg inkl. Abhängigkeiten und Build-Cache ab (live gemessen: 1,9 GB belegt). Mit `--no-ffmpeg` (nur nötig für X1/P2S/H2-RTSPS-Kameras) sparst du die FFmpeg-Pakete (~200 Pakete, Installationszeit).
- **RAM:** Der Build mit 2 vCPUs läuft in 1024 MB (plus 512 MB Swap) komfortabel; bei sehr vielen Kamera-Streams `--memory 2048` wählen.

---

## Optionen

Optionen werden direkt hinter dem schließenden Anführungszeichen des Einzeilers angehängt (`... " --id 210`).

| Option | Default | Bedeutung |
|---|---|---|
| `--id ID` | nächste freie ID (`pvesh nextid`, Fallback ab 200) | Container-ID (prüft `pct` **und** `qm`) |
| `--hostname NAME` | `bambu-mqtt-proxy` | Container-Hostname |
| `--storage NAME` | automatisch | Storage für rootfs (Thin-Pool zuerst, mit Platzprüfung) |
| `--rootfs GB` | `8` | Disk-Größe in GB (>= 4) |
| `--cores N` | `2` | vCPUs |
| `--memory MB` | `1024` | RAM in MB (>= 512) |
| `--swap MB` | `512` | Swap in MB |
| `--bridge BR` | `vmbr0` | Netzwerk-Bridge |
| `--ip CIDR` | `dhcp` | statische IP, z. B. `192.168.1.50/24` |
| `--gateway GW` | – | Gateway (Pflicht bei statischer IP) |
| `--password PW` | automatisch generiert | Root-Passwort des Containers |
| `--sshkey PFAD\|URL` | – | Public-Key-Datei/-URL für SSH-Login als root |
| `--port PORT` | `8080` | HTTP-Port für `/config`, `/camwall`, Health, MCP (nicht 8883/6000) |
| `--tz ZONE` | Host-Zeitzone, sonst `Europe/Berlin` | Zeitzone im Container |
| `--version REF` | `main` | Upstream-Ref zum Bauen: Branch oder Tag (`v1.0.0`, `1.0.0` wird zu `v1.0.0`) |
| `--no-ffmpeg` / `--ffmpeg` | FFmpeg an | FFmpeg aus lassen (P1/A1-Kameras gehen ohne) / aktivieren |
| `--privileged` | aus | Privileged Container (nicht empfohlen) |
| `--force` | aus | vorhandenen Container mit gleichem Hostname löschen und neu anlegen |
| `--yes` / `-y` | aus | Rückfragen überspringen |
| `--non-interactive` | aus | wie `--yes` (Automation ohne TTY) |
| `--update` | – | Quellcode aktualisieren, neu bauen, Dienst neu starten (Konfiguration bleibt) |
| `--uninstall` | – | Container stoppen und löschen (Konfiguration/Zugangscodes verloren!) |
| `--status` | – | Service, Version, Health-Check und URLs anzeigen |
| `--debug` | – | vollständiges `bash -x`-Trace |

Zusätzlich werden Umgebungsvariablen als Defaults akzeptiert: `CT_ID`/`CTID`, `CT_HOSTNAME`, `CT_STORAGE`/`STORAGE`, `CT_ROOTFS`/`DISK`, `CT_CORES`/`CPU`, `CT_MEMORY`/`RAM`, `CT_SWAP`, `CT_BRIDGE`/`BRIDGE`, `CT_IP`/`STATIC_IP`, `CT_GATEWAY`/`GATEWAY`, `CT_PASSWORD`, `CT_SSHKEY`, `APP_PORT`/`PORT`, `TZ_NAME`, `BAMBU_REF`.

> `--port` gilt nur beim **Install**. Ein späterer Portwechsel geht komfortabel auf der `/config`-Seite (Speichern prüft den neuen Port und startet den Proxy neu) oder per Bearbeiten der YAML inkl. Neustart; `--update` übernimmt den bestehenden Port aus der Konfiguration. Bei abweichendem `--hostname` müssen `--update`/`--status`/`--uninstall` denselben `--hostname` (oder `--id`) mitbekommen.

---

## Wie der Installer arbeitet

1. **Template & Container:** wählt das neueste lokale `debian-13-standard`/`debian-12-standard`-Template passend zur Host-Architektur (`amd64`/`arm64`), lädt es bei Bedarf via `pveam`, legt einen unprivilegierten LXC an (`nesting=1,keyctl=1`, `onboot=1`, `firewall=0`, `--start 1`) und prüft, dass er wirklich läuft.
2. **Netzwerk:** wartet auf DHCP/statische IP, prüft DNS 3× (mit Fallback-Nameservern + dhclient-Hook).
3. **Abhängigkeiten im CT:** installiert `curl`, `ca-certificates`, `git` und (Default) `ffmpeg`; mit `--no-ffmpeg` ohne FFmpeg.
4. **Quellcode & Build:** klont/fetcht `bradsjm/bambu-mqtt-proxy` auf die gewünschte Ref; führt `scripts/setup-toolchain.sh` des Upstreams aus (lädt das exakt in `go.mod` gepinnte Go-Tarball von `dl.google.com` und prüft die `.sha256`); baut statisch mit `CGO_ENABLED=0 go build -trimpath -ldflags="-s -w"`.
5. **Installation:** legt den Systemuser `bambu-mqtt-proxy` an, installiert das Binary atomar nach `/usr/local/bin/bambu-mqtt-proxy`, schreibt eine initiale YAML nach `/opt/bambu-mqtt-proxy/config/bambu-mqtt-proxy.yaml` (nur wenn keine existiert) und eine gehärtete systemd-Unit.
6. **Service:** `Restart=always`, `AmbientCapabilities=CAP_NET_BIND_SERVICE` (8883/6000 < 1024), `ProtectSystem=strict`, `ReadWritePaths` nur auf den Config-Ordner, `PrivateTmp`, `PrivateDevices`, `NoNewPrivileges`, `LimitNOFILE=65536`.
7. **Verifikation:** `systemctl is-active`, HTTP 200 auf `/livez` im CT und vom Host, HTTP 200 auf `/config`. Schreibt `main @ <commit>` nach `/opt/bambu-mqtt-proxy/VERSION`.

**Setup-Modus:** Solange kein Drucker konfiguriert ist (`printers: []`), liefert der Proxy nur `/config` und die Health-Endpunkte auf dem HTTP-Port; MQTT 8883 und Kamera 6000 öffnen sich erst nach dem ersten Speichern — das ist Upstream-Verhalten und verhindert einen sinnlosen Listener.

**Update** (`--update`): startet den CT bei Bedarf, liest HTTP-Port und Version aus der bestehenden Konfiguration, holt die Ref (Default `main`; `--version` pinnt), baut neu und ersetzt das Binary erst nach erfolgreichem Build. Konfiguration, Zertifikate und HMS-Cache in `/opt/bambu-mqtt-proxy/config` bleiben unangetastet.

---

## Erste Schritte nach der Installation

1. **`http://<CT-IP>:8080/config` öffnen** und Drucker hinzufügen:
   - **Seriennummer** (z. B. `01P00A123456789`),
   - **IP-Adresse** des Druckers im LAN,
   - **Zugangscode** (8 Zeichen, Drucker → Einstellungen → Netzwerk),
   - optional Name/Modell/Alias. Der Proxy nutzt `bblp` + Zugangscode als Zugangsdaten.
   - **Save**: schreibt die YAML atomar und startet den Prozess neu (MQTT 8883 + Kamera 6000 gehen online).
2. **Clients umstellen** (alle auf die **Proxy-IP**, nicht auf den Drucker):
   - **Home Assistant** (`ha-bambulab`, LAN-Modus): Seriennummer, Proxy-IP, Zugangscode des Druckers; in den Advanced Options ggf. **„Disable SSL verification“** aktivieren (Proxy nutzt ein selbstsigniertes Zertifikat). Optional `ha-bambulab` Cloud-Modus parallel möglich.
   - **Bambu Studio / OrcaSlicer** (Status/Steuerung): MQTT `http://<proxy>:8883` mit Access Code — siehe Hinweis unten zum Druck-Senden.
   - **xTouch, OctoPrint-BambuPrinter, Node-RED**: Host = Proxy-IP, User `bblp`, Passwort = Zugangscode.
   - **Kamera-Wall:** `http://<CT-IP>:8080/camwall`; **Raw-Kamera:** `<CT-IP>:6000` (P1/A1, TLS, Zugangscode wählt den Drucker). RTSPS-Modelle (X1/P2S/H2) brauchen FFmpeg + ggf. „LAN Mode Liveview“ am Drucker.
3. **Health prüfen:** `curl http://<CT-IP>:8080/livez` → `ok`; `curl http://<CT-IP>:8080/status` zeigt pro Drucker den Upstream-Status als JSON.
4. **DHCP:** Bei DHCP eine Reservierung im Router setzen, damit die Client-Endpunkte stabil bleiben.

---

## Wichtig: kein FTP-Upload

Der Proxy bündelt **MQTT + Kamera**, aber **kein FTP/FTPS und keinen Dateiupload**. Konkret:

- ✅ Status, Steuerung (Pause/Resume/Stop, Licht, Speed), AMS-Daten, Kamera-Wall, Rohkamera, Benachrichtigungen, MCP.
- ❌ **Drucke senden aus Bambu Studio über die Proxy-IP** funktioniert nicht (Bambu Studio lädt die `.3mf` per FTPS auf den Drucker; dieser Kanal fehlt dem Proxy). Dafür müsste Studio weiter direkt zum Drucker bzw. ein anderes Gateway (z. B. Bambuddy im Queue-Modus) verwendet werden.

Wenn du mehrere Bambu-Studio-PCs nur **überwachen/steuern** willst, ist dieser Proxy genau richtig. Sollen mehrere PCs auch **Drucke senden**, braucht es zusätzlich einen Datei-/FTP-Weg (oder Cloud-Modus / Bambuddy).

---

## Ports & Firewall

| Port | Protokoll | Zweck | Hinweis |
|---|---|---|---|
| `8080/tcp` | HTTP | `/config`, `/camwall`, `/livez`, `/readyz`, `/status`, `/mcp`, Kamera-API | konfigurierbar mit `--port`; **unauthentifiziert** |
| `8883/tcp` | MQTT over TLS | Proxy-Eingang für Bambu Studio, HA, xTouch … | startet erst ab konfiguriertem Drucker; Zertifikat selbstsigniert |
| `6000/tcp` | TLS (Raw-Kamera) | Kamera-Passthrough für P1/A1 | startet erst ab konfiguriertem Drucker; Auth per Zugangscode |

- Der LXC wird mit `firewall=0` angelegt; Ports sind im LAN erreichbar. Keine Ports ins Internet weiterleiten.
- Clients müssen die Proxy-IP erreichen können (gleiches LAN/VLAN; bei getrennten VLANs PVE-/Router-Firewall-Regeln für 8883/6000/8080 setzen).

---

## Sicherheit

- **HTTP 8080 ist unauthentifiziert:** `/config` (Einstellungen ändern), `/camwall`, `/mcp` und die Steuer-Endpunkte der Kamera-Wall (Pause/Resume/Stop/Licht/Speed) sind ohne Login erreichbar; Zugangscodes werden von der Config-API nie zurückgegeben. **Nur im vertrauenswürdigen Heim-LAN/VPN betreiben, nie ins Internet öffnen.** Bei Bedarf `mcp.enabled: false` setzen oder den Config-Ordner nicht freigeben.
- **Zugangsdaten:** Drucker-Zugangscodes (und ggf. Pushover/OctoEverywhere/Cloudflare-Keys) stehen in `/opt/bambu-mqtt-proxy/config/bambu-mqtt-proxy.yaml` — Datei `0600`, Ordner `0700`, Besitzer `bambu-mqtt-proxy`.
- **TLS:** Upstream-TLS wird wie bei Bambu üblich nicht verifiziert; der Proxy ist fürs vertrauenswürdige LAN gedacht. Client-seitig nutzt der Proxy ein selbstsigniertes ECDSA-Zertifikat (wird bei Bedarf unter `config/certs/` erzeugt).
- **Diensthardening:** eigener Systemuser, `NoNewPrivileges`, `ProtectSystem=strict`, `ProtectHome`, `PrivateTmp`, `PrivateDevices`, `RestrictNamespaces`, `RestrictAddressFamilies`, `LockPersonality`, `CapabilityBoundingSet=CAP_NET_BIND_SERVICE`.
- Kein Internet-Exposure der Ports; für Fernzugriff VPN (Tailscale/WireGuard) nutzen.
- Vor Änderungen an bestehenden CTs/VMs: Backup/Snapshot der Proxmox-Konfiguration.

---

## Update, Status, Deinstallieren

```bash
# Update (Quellcode holen, neu bauen, Dienst neu starten; Konfiguration bleibt)
... " --update

# Bestimmte Upstream-Version bauen (Branch/Tag)
... " --update --version v1.0.0

# Status (Service, Version, Health, Endpunkte)
... " --status

# Deinstallieren (Container stoppen + löschen; Konfiguration/Zugangscodes weg!)
... " --uninstall
```

`--update` liest den aktuellen HTTP-Port aus der YAML; `--port` wird dabei ignoriert (Hinweis im Log). Bei Build-Fehlern bleibt das alte Binary aktiv, die Konfiguration unverändert.

---

## Bekannte Stolpersteine (LXC)

| Thema | Problem | Lösung im Installer |
|---|---|---|
| Ports < 1024 | 8883/6000 darf ein Non-root-Service nicht binden | systemd `AmbientCapabilities=CAP_NET_BIND_SERVICE` + `CapabilityBoundingSet` |
| Selbstsigniertes TLS | Clients (HA/Studio) prüfen das Proxy-Zertifikat | HA: in den Advanced Options „Disable SSL verification“; Clients nutzen wie beim Drucker unverifiziertes TLS |
| Setup-Modus | 8883/6000 antworten vor dem ersten Drucker nicht | Hinweis in Summary/README; erst Drucker auf `/config` speichern |
| FFmpeg fehlt | X1/P2S/H2-Kameras zeigen „FFmpeg is not installed“ | Standardmäßig installiert; `--no-ffmpeg` nur für P1/A1 |
| Schreibrechte Config | `/config`-Speichern braucht beschreibbaren Ordner (atomic rename) | `/opt/bambu-mqtt-proxy/config` gehört dem Serviceuser (`0700`), `ReadWritePaths` in der Unit |
| Zeit/Zone | Template oft UTC, Logs/Zeitstempel | `TZ` aus Host übernommen, `Environment=TZ=…` |
| DNS im CT | DHCP-DNS kann flaky sein | 3×-Check + Fallback-Nameserver + dhclient-Hook |
| Speicherplatz | `local-lvm` kann voll sein | platzbewusste Storage-Wahl; `--storage local` oder `--rootfs` anpassen |
| Static IP | Proxmox `net0` erwartet `gw=`, nicht `gateway=` | Installer setzt `ip=<CIDR>,gw=<GW>` |

**Grenzen des Upstreams:** kein FTP-Upload (siehe oben); HTTP/MCP/Config unauthentifiziert; P1/A1-Kamera nativ, X1/P2S/H2 via FFmpeg/RTSPS; Raw-Kamera-Port 6000 nur für Chamber-Protokoll-Modelle (P1/A1).

---

## Tests & Live-Nachweis

- **Mock-Harness:** `bash harness/run.sh` — **48 Testfälle, 222 Assertions, 0 Fehler** (Stand 20.12.2026):
  - Argument-/Optionsvalidierung, `$0`-Fallback (`bash -c`-Muster), Storage-/Template-/Arch-Auswahl, DNS-Fehlerpfade
  - Install End-to-End (nacktes Debian: curl/git/ffmpeg-Bootstrap, git clone, Go-Toolchain-Stub, Build, Config-YAML 0600, systemd-Unit, Rechte, Health/Config-Checks, Summary)
  - Optionen (statische IP mit `gw=`, `--version v1.0.0`, `--no-ffmpeg`, `--sshkey`, `--port`, `--tz`, Env-Variablen)
  - `--update` (Fetch/Rebuild, Konfigurationserhalt, Port aus YAML, gestoppter CT, Build-/Git-Fehler lassen altes Binary intakt)
  - `--status`, `--uninstall` (Bestätigung/ohne CT/`--yes`), `--force`, bestehender CT, fehlgeschlagener Health-Check, `spawn_fail`, kein Template lokal
- **Echter Proxmox-Lauf (ProxSmartHome, Proxmox VE 9.1.1, 20.12.2026):**
  - **Frisch installiert mit dem veröffentlichten README-One-Liner** (`--non-interactive`, von `raw.githubusercontent.com/HatchetMan111/BambuMqttProxyServer/main/...` geladen) → Exit 0
  - Früheren leeren Test-CT 125 vorher über den veröffentlichten `--uninstall --id 125 --yes` entfernt (Exit 0); neuer **CT 121 `bambu-mqtt-proxy`** @ `10.120.1.73`, Debian 13, unprivileged, 2 vCPU / 1024 MB / 8 GB, Storage automatisch `local-lvm` (Thin-Pool), DHCP, `onboot=1`
  - Install: Template `debian-13-standard_13.6-1_amd64` + CT + apt (curl/git/ffmpeg) + Go 1.26.5 (offizielles Tarball, SHA-256) + Build aus `bradsjm/bambu-mqtt-proxy@1208254` (main) + initiale YAML + gehärtete systemd-Unit ✔; Disk-Belegung danach 1,9 GB von 8 GB
  - Verifikation: Service `active`, `/livez` HTTP 200 im CT und vom Host (Port 8080), `/config` HTTP 200, `/status` → `{"status":"ok","upstreams":{}}`; Rechte `0700`/`0600` und User `bambu-mqtt-proxy`, Unit mit `CAP_NET_BIND_SERVICE`, `ProtectSystem=strict`, `NoNewPrivileges=yes`, `Restart=always`
  - `--status` über den veröffentlichten One-Liner: Exit 0, alle Checks grün
  - `--update` über den veröffentlichten One-Liner: Exit 0, Rebuild/Restart + Verifikation ✔, SHA-256 der YAML vorher/nachher identisch (Konfiguration erhalten)
  - **Reboot-Test:** `pct reboot 121` → neuer Boot, Service wieder `active`, `/livez` und `/config` vom Host HTTP 200 (Ports 8080 lauscht; 8883/6000 erwartungsgemäß erst nach Drucker-Anlage)
  - **Port-Bindung als Serviceuser:** im vorherigen Lauf mit Dummy-Drucker über `systemd-run` geprüft → `ss -ltn` zeigt **8883, 6000, 8081**; `/status` meldet den Dummy-Upstream als offline; danach aufgeräumt
  - Hinweis: Die Debian-`ffmpeg`-Installation zieht ~200 Pakete und braucht auf langsamen Hosts einige Minuten; `--no-ffmpeg` überspringt das (P1/A1-Kameras gehen ohne).

---

## Lizenzhinweise

- **Upstream `bradsjm/bambu-mqtt-proxy`:** MIT License, siehe [LICENSE](https://github.com/bradsjm/bambu-mqtt-proxy/blob/main/LICENSE). Der Installer lädt den Quellcode zur Laufzeit aus diesem Repo und baut ihn im Container.
- **Dieser Installer:** MIT License, siehe [LICENSE](LICENSE).
- „Bambu Lab“, „Bambu Studio“ und Modellnamen sind Marken ihrer jeweiligen Inhaber; dieses Projekt ist nicht mit Bambu Lab verbunden.
