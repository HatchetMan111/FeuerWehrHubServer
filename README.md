# FeuerWehrHubServer

Proxmox-VE-LXC-One-Liner-Installer für **[FeuerwehrHub](https://github.com/Scharxi/FeuerwehrHub)** —
die modulare Verwaltungsplattform für Freiwillige Feuerwehren (Rust/Axum-Backend,
nginx-Frontend, PostgreSQL 17, wird vom Upstream als Docker-Compose-Stack mit
GHCR-Images ausgeliefert).

Dieses Repo enthält **nur den Installer** (kein Fork der App). Er läuft als `root`
in der Proxmox-Shell auf dem **Host** (nicht im Container), erstellt einen
unprivilegierten LXC-Container und startet darin FeuerwehrHub per Docker Compose
mit den offiziellen Upstream-Images (`ghcr.io/xpatrick096/feuerwehrhub-*`).
Für Community-Scripts (`community-scripts/ProxmoxVE`) existiert kein
FeuerwehrHub-Installer (geprüft: 404) — daher dieses eigenständige Script.

## Installation (One-Liner)

> ⚠️ **Sicherheitshinweis:** Kein blindes `curl | bash` auf unbekannte Quellen.
> Lade das Script zuerst herunter, lies es durch und prüfe die Syntax
> (`bash -n`), und führe es dann aus. Der One-Liner lädt nur dieses eine
> Script — die App-Images kommen danach direkt vom offiziellen Upstream (GHCR).

```bash
# Empfohlen: erst herunterladen, prüfen, dann ausführen
curl -fsSLO https://raw.githubusercontent.com/HatchetMan111/FeuerWehrHubServer/main/feuerwehrhub-lxc-installer.sh
bash -n feuerwehrhub-lxc-installer.sh
chmod +x feuerwehrhub-lxc-installer.sh
bash feuerwehrhub-lxc-installer.sh            # interaktiv mit Menü
```

Direktstart (nur, wenn du dem Script vertraust):

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/FeuerWehrHubServer/main/feuerwehrhub-lxc-installer.sh)"
```

**Vorher:** Snapshot/Backup des Proxmox-Hosts bzw. betroffener Container erstellen.
Das Script ändert auf dem Host außer Template-Download + neuem Container nichts.

### Was passiert?

1. Abfragen mit Defaults (Container-ID, RAM, Cores, Disk, Hostname, Storage,
   Bridge, Frontend-Port, Feuerwehr-Name, Image-Tag, unprivileged, optional
   statische IP) — oder alles per Flag/Env vorgeben (siehe `--help`).
2. Validierung aller Eingaben (freie CTID, Storage-Content `rootdir`/`vztmpl`,
   Bridge existiert, IP-CIDR, GHCR-Tag existiert).
3. Debian-12-Template (Fallback: 13) laden, unprivilegierten LXC mit
   `--features nesting=1,keyctl=1` erstellen (für Docker im CT), Autostart an.
4. Im CT: Docker CE (offizielles Docker-Apt-Repo) installieren,
   `/opt/feuerwehrhub/docker-compose.yml` + `.env` schreiben
   (`DB_PASSWORD`/`JWT_SECRET` werden zufällig generiert, Datei `0600`),
   `docker compose up -d`, Healthcheck.
5. Zusammenfassung mit URL. **Der Admin-Account wird beim ersten Aufruf im
   Einrichtungs-Assistenten der App angelegt** — es gibt kein Default-Passwort.

Danach ist FeuerwehrHub unter `http://<CT-IP>:8080` erreichbar
(Backend nur intern auf `127.0.0.1:3000` im CT).

### Optionen

```bash
bash feuerwehrhub-lxc-installer.sh --install \
  --static-ip 192.168.1.50/24 --gateway 192.168.1.1 \
  --ff-name "Freiwillige Feuerwehr Musterstadt" \
  --ref 1.2.0                    # GHCR-Image-Tag pinnen (Default: latest)
bash feuerwehrhub-lxc-installer.sh --help   # alle Flags
```

| Profil | CPU | RAM | Disk |
|---|---|---|---|
| Minimal | 1 | 2.048 MB | 16 GB |
| Empfohlen | 2 | 4.096 MB | 32 GB |

Defaults: Storage `local-lvm` (Template: `local`), Bridge `vmbr0`, DHCP,
unprivileged, Frontend-Port `8080`.

## Update · Status · Deinstall

```bash
bash feuerwehrhub-lxc-installer.sh --update    --id <CTID>            # auf latest
bash feuerwehrhub-lxc-installer.sh --update    --id <CTID> --ref 1.2.0
bash feuerwehrhub-lxc-installer.sh --status    --id <CTID>
bash feuerwehrhub-lxc-installer.sh --uninstall --id <CTID>
```

Das Update sichert **zuerst** die Datenbank (`pg_dump` nach
`/var/backups/feuerwehrhub/` im CT) und bricht bei leerem Backup ab.
Im CT liegt außerdem `/usr/local/bin/feuerwehrhub-update [Tag]` bereit.
⚠️ Das `ff-data`-Volume wird vom Dump **nicht** mitgesichert — zusätzlich
CT-Snapshot/Backup einplanen. Bei gepinntem Tag den In-App-Updater der App
nicht nutzen (der zieht immer `latest`), sondern `--update` des Installers.

## Hinweise / Stolpersteine

- **Docker-in-LXC:** braucht `nesting=1,keyctl=1` (setzt der Installer).
  Schlägt Docker im CT fehl, Alternativen: `--privileged` (nur mit Begründung)
  oder VM statt LXC.
- **Docker-Socket:** Upstream mountet `/var/run/docker.sock` ins Backend
  (In-App-Updater) — Root-Äquivalent im CT. Dedizierten CT im LAN/VLAN
  betreiben; für HTTPS/Zugriff von außen Reverse-Proxy (z. B. nginx Proxy
  Manager) vorschalten. Bei Reverse-Proxy `FRONTEND_URL` in
  `/opt/feuerwehrhub/.env` auf die öffentliche Origin anpassen.
- **Versionen:** Upstream veröffentlicht keine GitHub-Releases; Versionierung
  läuft über GHCR-Tags (`latest`, `1.2.0`, …). Produktiv mit `--ref` pinnen —
  der installierte Digest steht in `/opt/feuerwehrhub/.install-info`.
- **Externes PostgreSQL** (Upstream-Modus B) wird nicht abgedeckt; der
  Installer fährt den Standalone-Modus A (PostgreSQL im CT).
- **Bind-Mounts** im unprivilegierten CT erscheinen hostseitig als `nobody` —
  Rechte entsprechend anpassen bzw. Volumes im CT nutzen.

## Links

- App-Upstream: <https://github.com/Scharxi/FeuerwehrHub> (AGPLv3; die App ist
  nicht Teil dieses Repos)
- Images: `ghcr.io/xpatrick096/feuerwehrhub-backend` / `-frontend`
- Vorlage des Installers: Proxmox-VE-Community-Script-Stil (kein offizielles
  Community-Script vorhanden)

## Lizenz

Dieser Installer wird ohne Garantie „wie besehen“ bereitgestellt.
FeuerwehrHub selbst steht unter der GNU Affero General Public License v3
(AGPLv3) — siehe Upstream-Repo.
