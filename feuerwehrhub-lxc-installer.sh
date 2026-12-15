#!/usr/bin/env bash
# =============================================================================
#  FeuerwehrHub – Proxmox-VE LXC-Installer (Host-Script, als root ausführen)
# =============================================================================
#  Kein Community-Script vorhanden (community-scripts/ProxmoxVE geprüft:
#  ct/feuerwehrhub.sh = 404, Stand 2026-12-15) – daher eigenständiger Installer.
#
#  Was er tut: erstellt einen unprivilegierten LXC (Debian-Template,
#  nesting+keyctl für Docker), installiert darin Docker CE (offizielles
#  Docker-Apt-Repo) und startet FeuerwehrHub per Docker Compose mit den
#  offiziellen GHCR-Images des Upstreams
#  (ghcr.io/xpatrick096/feuerwehrhub-backend / -frontend, PostgreSQL 17).
#  Modus: Standalone inkl. PostgreSQL (Upstream-Modus A). Der erste Start
#  öffnet den Einrichtungs-Assistenten der App – dort wird der Admin-Account
#  angelegt (kein Default-Passwort, keine festen Secrets in diesem Script;
#  DB_PASSWORD/JWT_SECRET/ENCRYPTION_KEY werden frisch generiert und nur im CT in
#  /opt/feuerwehrhub/.env mit 0600 gespeichert).
#
#  Vorher auf dem Host ein Backup/Snapshot machen. Kein "curl | bash" ohne
#  vorheriges Lesen: Script herunterladen, `bash -n` + lesen, dann ausführen.
#
#  Aufruf:
#    bash feuerwehrhub-lxc-installer.sh                 (interaktiv, Menü)
#    bash feuerwehrhub-lxc-installer.sh --install --static-ip 192.168.1.50/24 --gateway 192.168.1.1
#    bash feuerwehrhub-lxc-installer.sh --install --ref 1.2.0   (Image-Tag pinnen)
#    bash feuerwehrhub-lxc-installer.sh --update --id <CTID> [--ref <Tag>]
#    bash feuerwehrhub-lxc-installer.sh --status --id <CTID>
#    bash feuerwehrhub-lxc-installer.sh --uninstall --id <CTID>
#  Flags schlagen Env (CTID=…, STORAGE=…, FF_NAME=…, FRONTEND_PORT=…),
#  Env schlägt interaktive Abfrage.
#  One-Liner (als root in der Proxmox-Shell; vorher Script lesen wird empfohlen):
#    bash -c "$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/FeuerWehrHubServer/main/feuerwehrhub-lxc-installer.sh)"
# =============================================================================
set -Eeuo pipefail

APP_NAME="FeuerwehrHub"
# shellcheck disable=SC2034 # Doku/Konstante (CT-Pfade im Setup sind bewusst hartcodiert)
APP_SLUG="feuerwehrhub"
APP_PORT="${APP_PORT:-8080}"            # öffentlicher Frontend-Port (Token: :8080 -> nginx :80)
# shellcheck disable=SC2034 # Doku/Default, wird in Summary/Healthcheck verwendet
APP_USER="docker"                       # kein App-System-User: Upstream läuft per Docker-Compose
UPSTREAM_REPO="Scharxi/FeuerwehrHub"    # Repo, von dem der User den Installer bezogen hat
GHCR_NS="ghcr.io/xpatrick096"           # offizielle Images laut Upstream docker-compose.yml
MIN_RAM=2048; MIN_DISK=16               # Docker-CE + 3 Container (PG, Rust-Backend, nginx-Frontend)

CTID="${CTID:-}"; HOSTNAME_CT="${HOSTNAME_CT:-feuerwehrhub}"
MEMORY="${MEMORY:-2048}"; CORES="${CORES:-2}"; DISK="${DISK:-16}"; SWAP="${SWAP:-512}"
STORAGE="${STORAGE:-local-lvm}"; TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
BRIDGE="${BRIDGE:-vmbr0}"; STATIC_IP="${STATIC_IP:-}"; GATEWAY="${GATEWAY:-}"
UNPRIVILEGED=1; REF="${REF:-latest}"    # GHCR-Tag (keine GitHub-Releases); z. B. 1.2.0 pinnen
FF_NAME="${FF_NAME:-Freiwillige Feuerwehr}"
DB_PASSWORD="${DB_PASSWORD:-}"; JWT_SECRET="${JWT_SECRET:-}"; ENCRYPTION_KEY="${ENCRYPTION_KEY:-}"
MODE="install"; ORIG_ARGS=$#
WORKDIR=""

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[FEHLER]\033[0m %s\n' "$*" >&2; exit 1; }

cleanup() { [ -n "$WORKDIR" ] && rm -rf "$WORKDIR"; return 0; }
trap cleanup EXIT
trap 'die "Abbruch bei Zeile $LINENO (CTID=${CTID:-?}). Debug: pct exec ${CTID:-<id>} -- bash -c \"cd /opt/feuerwehrhub && docker compose ps && docker compose logs --tail=50\""' ERR

usage() { sed -n '2,33p' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --install) MODE="install" ;;
    --update) MODE="update" ;;
    --status) MODE="status" ;;
    --uninstall) MODE="uninstall" ;;
    --id) shift; CTID="${1:?--id braucht einen Wert}" ;;
    --memory|--ram) shift; MEMORY="${1:?--memory braucht MB}" ;;
    --cores) shift; CORES="${1:?--cores braucht eine Zahl}" ;;
    --disk) shift; DISK="${1:?--disk braucht GB}" ;;
    --swap) shift; SWAP="${1:?--swap braucht MB}" ;;
    --storage) shift; STORAGE="${1:?}" ;;
    --template-storage) shift; TEMPLATE_STORAGE="${1:?}" ;;
    --bridge) shift; BRIDGE="${1:?}" ;;
    --hostname) shift; HOSTNAME_CT="${1:?}" ;;
    --port) shift; APP_PORT="${1:?--port braucht eine Zahl (Frontend)}" ;;
    --ff-name) shift; FF_NAME="${1:?--ff-name braucht einen Wert}" ;;
    --dhcp) STATIC_IP="" ;;
    --static-ip) shift; STATIC_IP="${1:?CIDR, z. B. 192.168.1.50/24}" ;;
    --gateway) shift; GATEWAY="${1:?}" ;;
    --privileged) UNPRIVILEGED=0; warn "Privileged gewählt! FeuerwehrHub braucht das nicht zwingend (Docker in unprivileged LXC mit nesting/keyctl). Nur mit Begründung (siehe Stolpersteine) verwenden." ;;
    --ref) shift; REF="${1:?GHCR-Tag, z. B. latest oder 1.2.0}" ;;
    --db-password) shift; DB_PASSWORD="${1:?}" ;;
    --jwt-secret) shift; JWT_SECRET="${1:?}" ;;
    --encryption-key) shift; ENCRYPTION_KEY="${1:?}" ;;
    --help|-h) usage; exit 0 ;;
    *) die "Unbekannte Option: $1 (siehe --help)" ;;
  esac
  shift
done

valid_ip() { # Oktett-Prüfung ohne Zusatz-Abhängigkeiten
  local IFS=. a b c d; read -r a b c d <<<"$1"
  [ -n "$a$b$c$d" ] || return 1
  for o in "$a" "$b" "$c" "$d"; do
    case "$o" in (*[!0-9]*|"") return 1 ;; esac
    [ "$o" -le 255 ] || return 1
  done
}

ip_to_int() {
  local IFS=. a b c d; read -r a b c d <<<"$1"
  echo $(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
}

gateway_subnet_warn() { # nur Warnung, wenn Gateway außerhalb des statischen Subnetzes liegt
  [ -n "$STATIC_IP" ] && [ -n "$GATEWAY" ] || return 0
  local prefix="${STATIC_IP##*/}" ip="${STATIC_IP%/*}" mask ipn gwn
  case "$prefix" in (*[!0-9]*|"") return 0 ;; esac
  [ "$prefix" -ge 1 ] && [ "$prefix" -le 31 ] || return 0
  mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
  ipn=$(ip_to_int "$ip"); gwn=$(ip_to_int "$GATEWAY")
  [ $(( ipn & mask )) -eq $(( gwn & mask )) ] || warn "Gateway $GATEWAY liegt außerhalb des Subnetzes von $STATIC_IP – statische IP so evtl. nicht erreichbar."
}

validate_existing_ct() {
  [ "$(id -u)" -eq 0 ] || die "Als root auf dem Proxmox-Host ausführen."
  command -v pct >/dev/null || die "pct nicht gefunden – kein Proxmox-Host?"
  case "$CTID" in (*[!0-9]*|"") die "--$MODE braucht eine numerische --id (oder CTID-Env)." ;; esac
  pct status "$CTID" >/dev/null 2>&1 || die "CT $CTID existiert nicht."
  pct exec "$CTID" -- test -f /opt/feuerwehrhub/docker-compose.yml 2>/dev/null \
    || die "Kein FeuerwehrHub unter /opt/feuerwehrhub im CT $CTID gefunden."
}

STORAGE_CONTENT=""
storage_allows_content() { # $1=Storage $2=Content-Typ (rootdir/vztmpl); 0=erlaubt/nicht feststellbar, 1=nicht erlaubt
  # ACHTUNG Format-Fallen: pvesm config gibt Eigenschaften eingerueckt aus
  # ("    content rootdir,images"), aeltere Ausgaben mit Doppelpunkt moeglich.
  # Daher: fuehrende Spaces + optionales ':' tolerieren, Fallback ueber pvesh-API.
  local storage="$1" type="$2" line=""
  STORAGE_CONTENT=""
  line="$(pvesm config "$storage" 2>/dev/null | grep -E '^[[:space:]]*content[:[:space:]]' | head -1 || true)"
  STORAGE_CONTENT="$(printf '%s' "$line" | sed -E 's/^[[:space:]]*content[:[:space:]]+//; s/[[:space:]]*$//' || true)"
  if [ -z "$STORAGE_CONTENT" ]; then
    STORAGE_CONTENT="$(pvesh get "/storage/$storage" --output-format json 2>/dev/null | grep -o '"content"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/.*"([^"]*)"$/\1/' || true)"
  fi
  if [ -z "$STORAGE_CONTENT" ]; then
    warn "Content-Typen von Storage '$storage' nicht ermittelbar (pvesm config/pvesh) – pct create prueft final."
    return 0
  fi
  case ",$STORAGE_CONTENT," in
    *",$type,"*) return 0 ;;
    *) return 1 ;;
  esac
}

validate() {
  log "Validiere Eingaben …"
  [ "$(id -u)" -eq 0 ] || die "Als root auf dem Proxmox-Host ausführen."
  command -v pct >/dev/null || die "pct nicht gefunden – kein Proxmox-Host?"
  case "$CTID" in (*[!0-9]*|"") die "Container-ID muss eine Zahl sein: $CTID" ;; esac
  [ "$CTID" -ge 100 ] && [ "$CTID" -le 999999 ] || die "CTID außerhalb 100..999999: $CTID"
  pct status "$CTID" >/dev/null 2>&1 && die "CTID $CTID existiert bereits (pct)."
  qm  status "$CTID" >/dev/null 2>&1 && die "ID $CTID ist eine VM (qm) – doppelbelegt."
  [ "$MEMORY" -ge "$MIN_RAM" ] 2>/dev/null || die "RAM muss >= $MIN_RAM MB sein (Docker + PostgreSQL + Backend + Frontend)."
  [ "$CORES" -ge 1 ] 2>/dev/null && [ "$CORES" -le "$(nproc)" ] || die "Cores: 1..$(nproc)."
  [ "$DISK" -ge "$MIN_DISK" ] 2>/dev/null || die "Disk muss >= ${MIN_DISK} GB sein (Debian + Docker CE + Images + PG-Volume)."
  case "$APP_PORT" in (*[!0-9]*|"") die "Frontend-Port muss eine Zahl sein: $APP_PORT" ;; esac
  [ "$APP_PORT" -ge 1 ] && [ "$APP_PORT" -le 65535 ] || die "Frontend-Port außerhalb 1..65535: $APP_PORT"
  [[ "$HOSTNAME_CT" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "Hostname ungültig: $HOSTNAME_CT"
  [[ "$REF" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || die "Ungültiger Image-Tag: $REF"
  case "$FF_NAME" in (*$'\n'*|*'"'*|*'$'*|*"'"*) die "FF_NAME enthält ungültige Zeichen (Zeilenumbruch, Quotes, \$): $FF_NAME" ;; esac
  [ -n "$FF_NAME" ] || die "FF_NAME darf nicht leer sein."
  pvesm status 2>/dev/null | awk '{print $1}' | grep -qx "$STORAGE" || die "Storage '$STORAGE' unbekannt (pvesm status)."
  storage_allows_content "$STORAGE" rootdir || die "Storage '$STORAGE' kann kein rootdir-Content (erkannt: content=${STORAGE_CONTENT:-?}; 'pvesm config $STORAGE' prüfen oder anderes Rootfs-Storage wählen, z. B. --storage local)."
  pvesm status 2>/dev/null | awk '{print $1}' | grep -qx "$TEMPLATE_STORAGE" || die "Template-Storage '$TEMPLATE_STORAGE' unbekannt (pvesm status)."
  storage_allows_content "$TEMPLATE_STORAGE" vztmpl || die "Template-Storage '$TEMPLATE_STORAGE' kann kein vztmpl-Content (erkannt: content=${STORAGE_CONTENT:-?}; 'pvesm config $TEMPLATE_STORAGE' prüfen oder anderes Template-Storage wählen, z. B. --template-storage local)."
  ip -br link show type bridge 2>/dev/null | awk '{print $1}' | grep -qx "$BRIDGE" || die "Bridge '$BRIDGE' existiert nicht."
  if [ -n "$STATIC_IP" ]; then
    local cidr="${STATIC_IP##*/}" ip="${STATIC_IP%/*}"
    valid_ip "$ip" || die "Statische IP ungültig: $STATIC_IP"
    case "$cidr" in (*[!0-9]*|"") die "CIDR-Prefix ungültig: /$cidr" ;; esac
    [ "$cidr" -ge 8 ] && [ "$cidr" -le 32 ] || die "CIDR-Prefix außerhalb 8..32: /$cidr"
    [ -n "$GATEWAY" ] && { valid_ip "$GATEWAY" || die "Gateway ungültig: $GATEWAY"; }
    gateway_subnet_warn
  fi
}

prompt_defaults() { # Interaktiv nur bei TTY; Env/Flags haben Vorrang
  [ -t 0 ] || return 0
  [ -n "$CTID" ] || CTID="$(pvesh get /cluster/nextid 2>/dev/null || echo 100)"
  read -rp "Container-ID [$CTID]: " i && [ -n "$i" ] && CTID="$i"
  read -rp "RAM MB [$MEMORY]: " i && [ -n "$i" ] && MEMORY="$i"
  read -rp "CPU-Kerne [$CORES]: " i && [ -n "$i" ] && CORES="$i"
  read -rp "Disk GB [$DISK]: " i && [ -n "$i" ] && DISK="$i"
  read -rp "Hostname [$HOSTNAME_CT]: " i && [ -n "$i" ] && HOSTNAME_CT="$i"
  read -rp "Rootfs-Storage [$STORAGE]: " i && [ -n "$i" ] && STORAGE="$i"
  read -rp "Template-Storage [$TEMPLATE_STORAGE]: " i && [ -n "$i" ] && TEMPLATE_STORAGE="$i"
  read -rp "Bridge [$BRIDGE]: " i && [ -n "$i" ] && BRIDGE="$i"
  read -rp "Öffentlicher Frontend-Port [$APP_PORT]: " i && [ -n "$i" ] && APP_PORT="$i"
  read -rp "Feuerwehr-Name (FF_NAME) [$FF_NAME]: " i && [ -n "$i" ] && FF_NAME="$i"
  read -rp "Image-Tag (latest oder z. B. 1.2.0) [$REF]: " i && [ -n "$i" ] && REF="$i"
  read -rp "Unprivileged? (j/n) [j]: " i && [ "$i" = "n" ] && { UNPRIVILEGED=0; warn "Privileged gewählt – nur mit Begründung, siehe Kopf des Scripts."; }
  read -rp "Statische IP als CIDR oder leer=DHCP [$STATIC_IP]: " i && [ -n "$i" ] && STATIC_IP="$i"
  if [ -n "$STATIC_IP" ] && [ -z "$GATEWAY" ]; then
    read -rp "Gateway [$GATEWAY]: " i && [ -n "$i" ] && GATEWAY="$i"
  fi
  return 0  # wichtig: sonst liefert der DHCP-Pfad (STATIC_IP leer) Status 1 -> set -e Abbruch
}

validate_ref() { # GHCR-Tag des offiziellen Upstream-Images früh prüfen (kein Ratespiel)
  local token tags
  log "Prüfe Image-Tag '$REF' bei ${GHCR_NS}/feuerwehrhub-backend …"
  token="$(curl -fsSL "https://ghcr.io/token?service=ghcr.io&scope=repository:xpatrick096/feuerwehrhub-backend:pull" 2>/dev/null | grep -o '"token":"[^"]*"' | cut -d'"' -f4 || true)"
  [ -n "$token" ] || { warn "GHCR nicht erreichbar – Tag-Prüfung übersprungen (Fehler käme sonst erst beim Pull im CT)."; return 0; }
  tags="$(curl -fsSL -H "Authorization: Bearer ${token}" "https://ghcr.io/v2/xpatrick096/feuerwehrhub-backend/tags/list" 2>/dev/null || true)"
  [ -n "$tags" ] || { warn "GHCR-Tagliste nicht ladbar – Prüfung übersprungen."; return 0; }
  grep -q "\"${REF}\"" <<<"$tags" || die "Image-Tag '$REF' existiert nicht bei ${GHCR_NS}/feuerwehrhub-backend. Verfügbare Tags: $(printf '%s' "$tags" | sed -E 's/.*"tags":\[//; s/\].*//' | tr -d '"' | tr ',' ' ')"
}

render_files() { # Compose + .env.new + CT-Scripts in temp. Arbeitsverzeichnis rendern
  [ -n "$WORKDIR" ] && rm -rf "$WORKDIR"
  WORKDIR="$(mktemp -d)"
  chmod 700 "$WORKDIR"

  cat > "$WORKDIR/docker-compose.yml" <<'COMPOSE_EOF'
services:
  postgres:
    image: postgres:17-alpine
    container_name: feuerwehrhub-db
    restart: unless-stopped
    environment:
      POSTGRES_DB: ${DB_NAME:-feuerwehrhub}
      POSTGRES_USER: ${DB_USER:-feuerwehrhub}
      POSTGRES_PASSWORD: ${DB_PASSWORD:?DB_PASSWORD in .env fehlt}
    volumes:
      - pg-data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${DB_USER:-feuerwehrhub} -d ${DB_NAME:-feuerwehrhub}"]
      interval: 5s
      timeout: 5s
      retries: 10
    networks:
      - ff-net

  backend:
    image: ghcr.io/xpatrick096/feuerwehrhub-backend:__IMAGE_TAG__
    container_name: feuerwehrhub-backend
    restart: unless-stopped
    depends_on:
      postgres:
        condition: service_healthy
    environment:
      DB_HOST: ${DB_HOST:-postgres}
      DB_PORT: ${DB_PORT:-5432}
      DB_NAME: ${DB_NAME:-feuerwehrhub}
      DB_USER: ${DB_USER:-feuerwehrhub}
      DB_PASSWORD: ${DB_PASSWORD:?DB_PASSWORD in .env fehlt}
      APP_HOST: ${APP_HOST:-0.0.0.0}
      APP_PORT: ${APP_PORT:-3000}
      JWT_SECRET: ${JWT_SECRET:?JWT_SECRET in .env fehlt}
      ENCRYPTION_KEY: ${ENCRYPTION_KEY:?ENCRYPTION_KEY in .env fehlt}
      JWT_EXPIRY_HOURS: ${JWT_EXPIRY_HOURS:-8}
      FF_NAME: ${FF_NAME:-Freiwillige Feuerwehr}
      DATA_DIR: /data
      FRONTEND_URL: ${FRONTEND_URL:-http://localhost:8080}
      LOGIN_MAX_ATTEMPTS: ${LOGIN_MAX_ATTEMPTS:-5}
      LOCKOUT_MINUTES: ${LOCKOUT_MINUTES:-15}
      CONTAINER_BACKEND: feuerwehrhub-backend
      CONTAINER_FRONTEND: feuerwehrhub-frontend
      CONTAINER_DB: feuerwehrhub-db
    volumes:
      - ff-data:/data
      # Upstream: Docker-Socket für den In-App-Updater. Gibt dem Backend
      # Root-Äquivalent im CT – nur in diesem dedizierten CT betreiben,
      # CT-Zugriff strikt beschränken (siehe Installer-Kopf/Stolpersteine).
      - /var/run/docker.sock:/var/run/docker.sock
    ports:
      - "127.0.0.1:3000:3000"
    networks:
      - ff-net
    extra_hosts:
      - "host.docker.internal:host-gateway"

  frontend:
    image: ghcr.io/xpatrick096/feuerwehrhub-frontend:__IMAGE_TAG__
    container_name: feuerwehrhub-frontend
    restart: unless-stopped
    ports:
      - "__FRONTEND_PORT__:80"
    depends_on:
      - backend
    networks:
      - ff-net

networks:
  ff-net:
    driver: bridge

volumes:
  pg-data:
    name: feuerwehrhub-pg-data
  ff-data:
    name: feuerwehrhub-ff-data
COMPOSE_EOF
  sed -i "s/__IMAGE_TAG__/${REF}/g; s/__FRONTEND_PORT__/${APP_PORT}/g" "$WORKDIR/docker-compose.yml"

  { # .env.new – FRONTEND_URL wird erst im CT gesetzt (IP dort bekannt)
    printf 'DB_HOST=postgres\nDB_PORT=5432\nDB_NAME=feuerwehrhub\nDB_USER=feuerwehrhub\n'
    printf 'DB_PASSWORD=%s\n' "$DB_PASSWORD"
    printf 'APP_HOST=0.0.0.0\nAPP_PORT=3000\n'
    printf 'JWT_SECRET=%s\nJWT_EXPIRY_HOURS=8\n' "$JWT_SECRET"
    printf 'ENCRYPTION_KEY=%s\n' "$ENCRYPTION_KEY"
    printf 'FF_NAME=%s\n' "$FF_NAME"
    printf 'FRONTEND_URL=http://localhost:%s\n' "$APP_PORT"
    printf 'LOGIN_MAX_ATTEMPTS=5\nLOCKOUT_MINUTES=15\n'
    printf 'CONTAINER_BACKEND=feuerwehrhub-backend\nCONTAINER_FRONTEND=feuerwehrhub-frontend\nCONTAINER_DB=feuerwehrhub-db\n'
  } > "$WORKDIR/.env.new"
  chmod 600 "$WORKDIR/.env.new"

  cat > "$WORKDIR/feuerwehrhub-setup.sh" <<'SETUP_EOF'
#!/usr/bin/env bash
# Läuft IM CT (via pct push + pct exec). $1=Image-Tag $2=Frontend-Port $3=Router-IP(optional)
set -Eeuo pipefail
REF="$1"; FRONTEND_PORT="$2"; PREFERRED_IP="${3:-}"
APP_DIR=/opt/feuerwehrhub
export DEBIAN_FRONTEND=noninteractive

echo "==> Docker CE installieren (offizielles Docker-Apt-Repo) …"
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates curl gnupg
  install -m 0755 -d /etc/apt/keyrings
  [ -f /etc/apt/keyrings/docker.asc ] || curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  # shellcheck disable=SC1091
  . /etc/os-release
  [ -n "${VERSION_CODENAME:-}" ] || { echo "VERSION_CODENAME aus /etc/os-release fehlt"; exit 1; }
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian %s stable\n' \
    "$(dpkg --print-architecture)" "$VERSION_CODENAME" > /etc/apt/sources.list.d/docker.list
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
systemctl enable --now docker || systemctl restart docker
docker --version; docker compose version

cd "$APP_DIR"
echo "==> .env finalisieren …"
IP="$PREFERRED_IP"
[ -n "$IP" ] || IP="$(hostname -I | awk '{for(i=1;i<=NF;i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {print $i; exit}}')"
[ -n "$IP" ] || { echo "Keine IPv4-Adresse im CT ermittelbar (ip a prüfen)"; exit 1; }
URL="http://${IP}:${FRONTEND_PORT}"
if [ -f .env ]; then
  echo "    Vorhandene .env behalten (Secrets/FF_NAME), nur FRONTEND_URL aktualisieren."
  grep -v '^FRONTEND_URL=' .env > .env.tmp || true
else
  grep -v '^FRONTEND_URL=' .env.new > .env.tmp
fi
printf 'FRONTEND_URL=%s\n' "$URL" >> .env.tmp
# ENCRYPTION_KEY: neuere Backend-Versionen verlangen einen eigenen Wert (weder leer/Default noch = JWT_SECRET).
# Bei bestehender .env ergaenzen/ersetzen, falls fehlt oder gleich dem JWT_SECRET ist.
ENC_NEW="$(grep '^ENCRYPTION_KEY=' .env.new | cut -d= -f2- || true)"
ENC_OLD="$(grep '^ENCRYPTION_KEY=' .env.tmp | cut -d= -f2- || true)"
JWT_OLD="$(grep '^JWT_SECRET=' .env.tmp | cut -d= -f2- || true)"
if [ -z "$ENC_OLD" ] || [ "$ENC_OLD" = "$JWT_OLD" ]; then
  echo "    ENCRYPTION_KEY fehlt/ungueltig in vorhandener .env -> aus neuer Vorlage ergaenzen."
  grep -v '^ENCRYPTION_KEY=' .env.tmp > .env.tmp2 || true
  mv .env.tmp2 .env.tmp
  printf 'ENCRYPTION_KEY=%s\n' "$ENC_NEW" >> .env.tmp
fi
chmod 600 .env.tmp && mv .env.tmp .env && chmod 600 .env

cat > /usr/local/bin/feuerwehrhub-update <<'UEOF'
#!/usr/bin/env bash
# FeuerwehrHub-Update im CT: DB-Backup (pg_dump) -> Images ziehen -> Healthcheck.
# Aufruf: feuerwehrhub-update [Image-Tag]  (Default: Tag aus .install-info, sonst latest)
set -Eeuo pipefail
cd /opt/feuerwehrhub
REF="${1:-$(grep '^IMAGE_TAG=' .install-info 2>/dev/null | cut -d= -f2 || true)}"
REF="${REF:-latest}"
PORT="$(grep '^FRONTEND_PORT=' .install-info 2>/dev/null | cut -d= -f2 || true)"; PORT="${PORT:-8080}"
ts="$(date +%Y%m%d-%H%M%S)"; DIR="/var/backups/feuerwehrhub"
mkdir -p "$DIR"
echo "==> DB-Backup nach $DIR/db-$ts.sql …"
docker compose exec -T postgres sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB"' > "$DIR/db-$ts.sql"
[ -s "$DIR/db-$ts.sql" ] || { echo "Backup leer – Update abgebrochen"; exit 1; }
cp .env docker-compose.yml "$DIR/" 2>/dev/null || true
# Hinweis: ff-data-Volume (DATA_DIR) wird hier NICHT mitgesichert – zusätzlich CT-Snapshot/Backup nutzen.
sed -i -E "s|(ghcr.io/xpatrick096/feuerwehrhub-backend):[^[:space:]\"']+|\1:${REF}|g" docker-compose.yml
sed -i -E "s|(ghcr.io/xpatrick096/feuerwehrhub-frontend):[^[:space:]\"']+|\1:${REF}|g" docker-compose.yml
echo "==> Images ziehen (Tag: $REF) und starten …"
docker compose pull
docker compose up -d
for i in $(seq 1 60); do
  curl -fsS "http://127.0.0.1:${PORT}/" >/dev/null 2>&1 && { OUT_URL="$(sed -n 's/^FRONTEND_URL=//p' .env | head -1)"; [ -n "$OUT_URL" ] || OUT_URL="http://127.0.0.1:${PORT}/"; echo "OK: $OUT_URL"; exit 0; }
  [ "$i" -eq 60 ] && { docker compose ps; docker compose logs --tail=50 backend frontend; echo "Healthcheck fehlgeschlagen. Rollback: Backup $DIR/db-$ts.sql + alten Tag in docker-compose.yml wiederherstellen, dann docker compose up -d"; exit 1; }
  sleep 2
done
UEOF
chmod +x /usr/local/bin/feuerwehrhub-update

echo "==> Images holen und Container starten (Tag: $REF) …"
docker compose pull
docker compose up -d

echo "==> Healthcheck http://127.0.0.1:${FRONTEND_PORT}/ …"
ok=""
for i in $(seq 1 60); do
  curl -fsS "http://127.0.0.1:${FRONTEND_PORT}/" >/dev/null 2>&1 && { ok=1; break; }
  sleep 2
done
if [ -z "$ok" ]; then
  docker compose ps || true
  docker compose logs --tail=50 backend frontend || true
  echo "FEHLER: Frontend antwortet nicht auf Port ${FRONTEND_PORT}. CT bleibt bestehen (Debugging, kein Auto-Delete)."
  exit 1
fi
echo "==> FeuerwehrHub erreichbar unter: $URL  (IP: $IP, Port: $FRONTEND_PORT)"

{
  printf 'APP=FeuerwehrHub\nIMAGE_TAG=%s\nFRONTEND_PORT=%s\nFRONTEND_URL=%s\n' "$REF" "$FRONTEND_PORT" "$URL"
  docker inspect --format 'BACKEND_IMAGE={{.RepoTags}} {{.Id}}' "ghcr.io/xpatrick096/feuerwehrhub-backend:${REF}" 2>/dev/null || true
  docker inspect --format 'FRONTEND_IMAGE={{.RepoTags}} {{.Id}}' "ghcr.io/xpatrick096/feuerwehrhub-frontend:${REF}" 2>/dev/null || true
} > "$APP_DIR/.install-info" || true
docker compose ps
SETUP_EOF

  cat > "$WORKDIR/feuerwehrhub-backup.sh" <<'BACKUP_EOF'
#!/usr/bin/env bash
# Läuft IM CT (vor einem Update). Gibt den Backup-Pfad aus.
set -Eeuo pipefail
cd /opt/feuerwehrhub
[ -f .env ] || { echo "Keine .env in /opt/feuerwehrhub – Abbruch"; exit 1; }
docker compose ps postgres 2>/dev/null | grep -q 'feuerwehrhub-db' \
  || { echo "Postgres-Container läuft nicht – Update abgebrochen, erst --status prüfen"; exit 1; }
ts="$(date +%Y%m%d-%H%M%S)"; DIR="/var/backups/feuerwehrhub"
mkdir -p "$DIR"
docker compose exec -T postgres sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB"' > "$DIR/db-$ts.sql"
[ -s "$DIR/db-$ts.sql" ] || { echo "DB-Backup leer/truncated – Update abgebrochen"; exit 1; }
cp .env docker-compose.yml "$DIR/" 2>/dev/null || true
docker compose images > "$DIR/images-$ts.txt" 2>/dev/null || true
echo "BACKUP=$DIR/db-$ts.sql"
BACKUP_EOF
}

ct_ip() { # erste IPv4 des CT ausgeben (statisch > hostname -I > FRONTEND_URL aus .install-info)
  local ip=""
  if [ -n "$STATIC_IP" ]; then
    printf '%s' "${STATIC_IP%/*}"
    return 0
  fi
  ip="$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{for(i=1;i<=NF;i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {print $i; exit}}' || true)"
  if [ -z "$ip" ]; then
    ip="$(pct exec "$CTID" -- bash -c "sed -n 's/^FRONTEND_URL=https\\?:\\/\\/\\([^\\/:]*\\).*/\\1/p' /opt/feuerwehrhub/.install-info 2>/dev/null | head -1" || true)"
  fi
  printf '%s' "$ip"
}

install_in_ct() { # $1 = Image-Tag/Ref
  local version="$1" router_ip=""
  [ -n "$STATIC_IP" ] && router_ip="${STATIC_IP%/*}"
  log "Installiere FeuerwehrHub im CT …"
  pct exec "$CTID" -- mkdir -p /opt/feuerwehrhub /var/backups/feuerwehrhub
  pct push "$CTID" "$WORKDIR/docker-compose.yml" "/opt/feuerwehrhub/docker-compose.yml"
  pct push "$CTID" "$WORKDIR/.env.new" "/opt/feuerwehrhub/.env.new"
  pct push "$CTID" "$WORKDIR/feuerwehrhub-setup.sh" "/root/feuerwehrhub-setup.sh"
  pct exec "$CTID" -- chmod 600 /opt/feuerwehrhub/.env.new
  pct exec "$CTID" -- bash /root/feuerwehrhub-setup.sh "$version" "$APP_PORT" "$router_ip"
}

ensure_secrets() { # DB_PASSWORD/JWT_SECRET/ENCRYPTION_KEY frisch generieren, falls nicht gegeben
  [ -n "$DB_PASSWORD" ] || DB_PASSWORD="$(openssl rand -hex 32)"
  [ -n "$JWT_SECRET" ] || JWT_SECRET="$(openssl rand -hex 64)"
  [ -n "$ENCRYPTION_KEY" ] || ENCRYPTION_KEY="$(openssl rand -hex 64)"
  [ "${#ENCRYPTION_KEY}" -ge 32 ] || die "ENCRYPTION_KEY zu kurz (mind. 32 Zeichen, z. B. 'openssl rand -hex 64')."
  [ "$ENCRYPTION_KEY" != "$JWT_SECRET" ] || die "ENCRYPTION_KEY darf nicht identisch mit JWT_SECRET sein."
}

update_script() { # Pflicht: Backup vor Update, sonst kein Update
  validate_existing_ct
  ensure_secrets
  [ -n "$WORKDIR" ] || render_files
  log "Backup im CT (pg_dump) – vor jedem Update …"
  pct push "$CTID" "$WORKDIR/feuerwehrhub-backup.sh" "/root/feuerwehrhub-backup.sh"
  pct exec "$CTID" -- bash /root/feuerwehrhub-backup.sh
  validate_ref
  log "Update auf GHCR-Tag: $REF (vorheriges Backup unter /var/backups/feuerwehrhub im CT)"
  render_files
  install_in_ct "$REF"
  log "Update fertig."
  local uip=""; uip="$(ct_ip)"
  if [ -n "$uip" ]; then
    printf '\n============================================================\n'
    printf ' %s aktualisiert\n' "$APP_NAME"
    printf ' CTID:       %s\n' "$CTID"
    printf ' IP-Adresse: %s\n' "$uip"
    printf ' URL:        http://%s:%s\n' "$uip" "$APP_PORT"
    printf ' Image-Tag:  %s\n' "$REF"
    printf ' Status:     bash feuerwehrhub-lxc-installer.sh --status --id %s\n' "$CTID"
    printf ' Logs:       pct exec %s -- bash -c "cd /opt/feuerwehrhub && docker compose logs -f"\n' "$CTID"
    printf '============================================================\n\n'
  else
    warn "IP-Adresse nicht ermittelbar – bitte anzeigen mit: pct exec $CTID -- hostname -I"
  fi
  log "Rollback: alten Tag mit --ref wiederherstellen + DB-Backup aus /var/backups/feuerwehrhub zurückspielen (docker compose exec -T postgres psql … < db-*.sql)."
}

do_install() {
  prompt_defaults; validate
  ensure_secrets
  validate_ref
  log "${APP_NAME} Image-Tag: $REF (offizieller Upstream: github.com/${UPSTREAM_REPO}, Images: ${GHCR_NS})"

  log "Template aktualisieren …"
  pveam update
  tmpl="$(pveam available | grep -oE 'debian-12-standard[^[:space:]]*' | tail -1 || true)"
  [ -n "$tmpl" ] || tmpl="$(pveam available | grep -oE 'debian-13-standard[^[:space:]]*' | tail -1 || true)"
  [ -n "$tmpl" ] || die "Kein debian-12/13-standard Template gefunden: pveam available prüfen."
  pveam list "$TEMPLATE_STORAGE" 2>/dev/null | grep -q "${tmpl##*/}" || pveam download "$TEMPLATE_STORAGE" "$tmpl"

  net="name=eth0,bridge=${BRIDGE}"
  if [ -n "$STATIC_IP" ]; then
    net="${net},ip=${STATIC_IP}"
    [ -n "$GATEWAY" ] && net="${net},gw=${GATEWAY}"
  else
    net="${net},ip=dhcp"
  fi

  feature_args=()
  if [ "$UNPRIVILEGED" -eq 1 ]; then
    # Docker im unprivilegierten LXC braucht nesting+keyctl (Docker-Daemon/cgroups im CT).
    feature_args=(--features "nesting=1,keyctl=1")
  fi

  log "Erstelle CT $CTID (unprivileged=$UNPRIVILEGED) …"
  pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${tmpl##*/}" \
    -hostname "$HOSTNAME_CT" -memory "$MEMORY" -cores "$CORES" -swap "$SWAP" \
    -rootfs "${STORAGE}:${DISK}" -net0 "$net" -unprivileged "$UNPRIVILEGED" -onboot 1 \
    "${feature_args[@]}"

  pct start "$CTID"
  ip=""; for _ in $(seq 1 30); do
    ip="$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{for(i=1;i<=NF;i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {print $i; exit}}' || true)"
    [ -n "$ip" ] && break; sleep 2
  done
  [ -n "$ip" ] || die "CT gestartet, aber keine IPv4 ermittelt (DHCP ok?). Debug: pct exec $CTID -- ip a"
  [ -n "$STATIC_IP" ] && ip="${STATIC_IP%/*}"

  render_files
  install_in_ct "$REF"

  digests="$(pct exec "$CTID" -- bash -c "grep -E '^(BACKEND|FRONTEND)_IMAGE=' /opt/feuerwehrhub/.install-info 2>/dev/null" || true)"
  script_name="$(basename "$0")"
  case "$script_name" in bash|sh|-bash|-sh|"") script_name="feuerwehrhub-lxc-installer.sh" ;; esac

  cat <<SUMMARY

============================================================
 ${APP_NAME} erfolgreich installiert – Dienst läuft (Healthcheck OK)
============================================================
 CTID:            $CTID
 Hostname:        $HOSTNAME_CT
 IP-Adresse:      $ip
 URL:             http://$ip:$APP_PORT
 Frontend-Port:   $APP_PORT (Backend nur intern 127.0.0.1:3000 im CT)
 Ressourcen:      $CORES Cores, $MEMORY MB RAM, $DISK GB Disk ($STORAGE)
 Modus:           unprivileged=$UNPRIVILEGED, Autostart an (onboot)
 Feuerwehr:       $FF_NAME
 Image-Tag:       $REF
------------------------------------------------------------
 Erster Start:    URL im Browser oeffnen -> Einrichtungs-Assistent
                  ausfuehren -> Admin-Account anlegen.
                  (Kein Default-Admin/-Passwort, keine festen Secrets.)
 Secrets:         DB_PASSWORD/JWT_SECRET/ENCRYPTION_KEY zufaellig
                  generiert, nur in /opt/feuerwehrhub/.env im CT (0600).
 Details/Digests: /opt/feuerwehrhub/.install-info im CT
------------------------------------------------------------
 Logs ansehen:    pct exec $CTID -- bash -c "cd /opt/feuerwehrhub && docker compose logs -f"
 Status:          bash $script_name --status --id $CTID
 Update:          bash $script_name --update --id $CTID [--ref <Tag>]
                  oder im CT: /usr/local/bin/feuerwehrhub-update [Tag]
 Deinstallieren:  bash $script_name --uninstall --id $CTID
============================================================
SUMMARY
  if [ -n "$digests" ]; then
    printf ' Installierte Images:\n'
    printf '%s\n' "$digests" | sed 's/^/   /'
    printf '============================================================\n\n'
  fi
}

status_ct() {
  validate_existing_ct
  local info="" sport="$APP_PORT" sip=""
  info="$(pct exec "$CTID" -- cat /opt/feuerwehrhub/.install-info 2>/dev/null || true)"
  sport="$(printf '%s\n' "$info" | sed -n 's/^FRONTEND_PORT=//p' | head -1)"
  [ -n "$sport" ] || sport="$APP_PORT"
  sip="$(ct_ip)"
  if [ -n "$sip" ]; then
    log "IP-Adresse: $sip"
    log "URL:        http://$sip:$sport"
  else
    warn "IP-Adresse nicht ermittelbar – bitte anzeigen mit: pct exec $CTID -- hostname -I"
  fi
  pct status "$CTID"
  pct exec "$CTID" -- bash -c 'cd /opt/feuerwehrhub && docker compose ps; echo ---; cat .install-info 2>/dev/null || true'
}

uninstall_ct() {
  [ -n "$CTID" ] || die "--uninstall braucht --id"
  [ "$(id -u)" -eq 0 ] || die "Als root auf dem Proxmox-Host ausführen."
  pct status "$CTID" >/dev/null 2>&1 || die "CT $CTID existiert nicht."
  warn "Löscht CT $CTID inkl. aller Daten darin (PostgreSQL-Volume feuerwehrhub-pg-data, ff-data). Vorher Backup prüfen: /var/backups/feuerwehrhub im CT."
  read -rp "CT $CTID wirklich löschen? (ja) " a; [ "$a" = "ja" ] && { pct stop "$CTID" 2>/dev/null || true; pct destroy "$CTID"; } || echo "Abgebrochen."
}

if [ "$ORIG_ARGS" -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
  printf '1 Install\n2 Update\n3 Status\n4 Deinstall\n0 Abbruch\n'
  read -rp "Auswahl: " sel || sel=0
  case "$sel" in
    1) MODE="install" ;;
    2) MODE="update" ;;
    3) MODE="status" ;;
    4) MODE="uninstall" ;;
    0) echo "Abbruch."; exit 0 ;;
    *) die "Ungültige Auswahl: $sel" ;;
  esac
  if [ "$MODE" != "install" ] && [ -z "$CTID" ]; then
    read -rp "Container-ID: " i && CTID="$i"
  fi
fi

case "$MODE" in
  install) do_install ;;
  update) update_script ;;
  status) status_ct ;;
  uninstall) uninstall_ct ;;
  *) die "Unbekannter Modus: $MODE" ;;
esac
