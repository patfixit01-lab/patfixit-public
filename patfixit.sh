#!/usr/bin/env bash
# ==============================================================================
#  PatFixIt — one-script self-hosted homelab manager
#
#  Deploys and manages 30+ self-hosted apps with Docker Compose, from an
#  interactive menu or straight from the command line.
#
#  Usage:   sudo ./patfixit.sh            (interactive menu)
#           sudo ./patfixit.sh help       (all commands)
#
#  License: MIT — see LICENSE
# ==============================================================================

# No `set -e`: this is an interactive tool, and errors are handled where they
# happen so one failed app never kills the whole menu.
set -Euo pipefail

readonly VERSION="20.0.0"

# ========================= COLORS =========================
if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then
    RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
    CYAN=$'\033[0;36m'; BOLD=$'\033[1m'; NC=$'\033[0m'
else
    RED=""; GREEN=""; YELLOW=""; CYAN=""; BOLD=""; NC=""
fi

# ========================= PATHS & DEFAULTS =========================
REAL_USER="${SUDO_USER:-${USER:-root}}"
HOME_DIR="$(getent passwd "$REAL_USER" 2>/dev/null | cut -d: -f6)"
[[ -n "$HOME_DIR" ]] || HOME_DIR="/root"

BASE="${PATFIXIT_HOME:-$HOME_DIR/patfixit}"
DATA="$BASE/data"
CFG="$BASE/config"
LOG_DIR="$BASE/logs"
BACKUP="$BASE/backups"
SECRETS="$BASE/secrets"

ENV_FILE="$CFG/patfixit.env"      # user-editable settings
APPS_FILE="$CFG/apps.map"         # "name port" for every deployed app
PORTS_FILE="$CFG/ports.map"       # "name:port" reserved host ports
CREDS_FILE="$SECRETS/credentials.env"
LOG_FILE="$LOG_DIR/patfixit.log"

NETWORK="patfixit_net"
NON_INTERACTIVE="${NON_INTERACTIVE:-false}"
STARTUP_WAIT="${PATFIXIT_STARTUP_WAIT:-15}"  # seconds to watch a new container for crashes (x4 if it has a healthcheck)
[[ "$STARTUP_WAIT" =~ ^[0-9]+$ ]] || STARTUP_WAIT=15
COMPOSE=()

SERVER_IP=""; NETWORK_TYPE=""
# Defaults, overridden by $ENV_FILE
TZ="UTC"; PUID=1000; PGID=1000
BIND_ADDR="0.0.0.0"; DB_BIND="127.0.0.1"; ADMIN_BIND="127.0.0.1"; PROXY_BIND="0.0.0.0"; MEM_LIMIT="2g"; KEEP_BACKUPS=7
AUTO_UPDATE="false"; SOCKET_PROXY="true"; SERVER_IP_OVERRIDE=""; BACKUP_COPY_DIR=""
BACKUP_COPY_ENCRYPT=""; BACKUP_COPY_RECIPIENT=""; BACKUP_COPY_KEEP=""
DOCKER_STORE="classic"; JOURNAL_MAX="500M"; NOTIFY_URL=""; NOTIFY_TOKEN=""
LOG_MAX_KB=5120; LOG_KEEP=3   # a log in logs/ over this size is moved to .1, and this many older ones are kept
MIN_FREE_GB=10   # each app's image is pulled only with at least this much free on $BASE
DOCKER_DAEMON_JSON="${PATFIXIT_DOCKER_DAEMON_JSON:-/etc/docker/daemon.json}"
JOURNALD_DROPIN="${PATFIXIT_JOURNALD_DROPIN:-/etc/systemd/journald.conf.d/patfixit.conf}"
DOCKER_ROOT="${PATFIXIT_DOCKER_ROOT:-/var/lib/docker}"
CONTAINERD_ROOT="${PATFIXIT_CONTAINERD_ROOT:-/var/lib/containerd}"
LOCK_FILE="${PATFIXIT_LOCK:-/run/patfixit.lock}"   # one for the machine, not for each PATFIXIT_HOME: container names are shared
HEALTH_CRON="${PATFIXIT_HEALTH_CRON:-/etc/cron.d/patfixit-health}"
HEALTH_BIN="${PATFIXIT_HEALTH_BIN:-/usr/local/bin/patfixit-health}"
# Apps that control Docker or the host, or have no login of their own. They listen on ADMIN_BIND.
ADMIN_APPS=" portainer yacht dockhand dozzle glances cadvisor termix nginx-proxy-manager guacamole "

# ========================= LOGGING =========================
_log() {
    local color=$1; shift
    local line; line="$(date '+%F %T') | $*"
    printf '%s%s%s\n' "$color" "$line" "$NC" >&2
    if [[ -d "$LOG_DIR" ]]; then printf '%s\n' "$line" >> "$LOG_FILE"; fi
}
log_lines() {  # stdin -> stderr and, when it exists, the log file (for container logs shown after a failure)
    if [[ -d "$LOG_DIR" ]]; then tee -a "$LOG_FILE" >&2; else cat >&2; fi
}
log()   { _log "$GREEN"  "$@"; }
info()  { _log "$CYAN"   "$@"; }
warn()  { _log "$YELLOW" "$@"; }
error() { _log "$RED"    "$@"; }
die()   { error "$@"; exit 1; }

pause() {
    [[ "$NON_INTERACTIVE" == "true" ]] && return 0
    read -rp "Press Enter to continue..." _ || true
}

have() { command -v "$1" >/dev/null 2>&1; }

require_root() {
    [[ $EUID -eq 0 ]] || die "⛔ PatFixIt needs root. Run: sudo $0 ${*:-}"
}

ask_tty() {  # ask_tty QUESTION -> for destructive CLI commands; scripts and cron are not asked
    [[ "$NON_INTERACTIVE" == "true" || ! -t 0 ]] && return 0
    local reply
    read -rp "$1 [y/N] " reply || return 1
    [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

validate_base() {  # PATFIXIT_HOME gets deleted on uninstall, so never accept a system folder
    local path
    [[ "$BASE" == /* ]] || die "PATFIXIT_HOME must be an absolute path (got: $BASE)"
    [[ "$BASE" =~ ^[A-Za-z0-9/._@+-]+$ ]] || die "PATFIXIT_HOME can't contain spaces or special characters (got: $BASE)"
    path=$(realpath -m -- "$BASE") || die "Can't resolve PATFIXIT_HOME: $BASE"
    case "$path" in
        /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/media|/mnt|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/usr/local|/var|/var/lib)
            die "PATFIXIT_HOME can't be $path — use a folder of its own, e.g. /opt/patfixit" ;;
    esac
    [[ "$path" != "$(realpath -m -- "$HOME_DIR")" ]] || die "PATFIXIT_HOME can't be your home folder — use e.g. $HOME_DIR/patfixit"
}

# ========================= APP CATALOG =========================
# One place to add, remove or change an app. Everything else reads from here.
declare -A APP_IMAGE=() APP_PORT=() APP_INTERNAL=() APP_CAT=() APP_DESC=()
APP_ORDER=()

# app  NAME  IMAGE  HOST_PORT  CONTAINER_PORT  CATEGORY  DESCRIPTION
# Use "-" as ports for apps with no web UI.
app() {
    APP_ORDER+=("$1")
    APP_IMAGE[$1]=$2; APP_PORT[$1]=$3; APP_INTERNAL[$1]=$4
    APP_CAT[$1]=$5;   APP_DESC[$1]=$6
}

# Dashboards & management
app homarr        ghcr.io/homarr-labs/homarr:latest                 8004  7575  dashboards    "Homelab start page"
app portainer     portainer/portainer-ce:latest                     9000  9000  dashboards    "Docker management UI"
app yacht         selfhostedpro/yacht:latest                        8001  8000  dashboards    "Docker web UI (abandoned upstream — prefer Dockhand)"
app dockhand      fnsys/dockhand:latest                             3010  3000  dashboards    "Docker web UI"
app homepage      ghcr.io/gethomepage/homepage:latest               3003  3000  dashboards    "YAML-configured dashboard"
# Monitoring
app dozzle        amir20/dozzle:latest                              8888  8080  monitoring    "Live container logs"
app uptime-kuma   louislam/uptime-kuma:1                            3001  3001  monitoring    "Uptime monitoring"
app glances       nicolargo/glances:latest                          61208 61208 monitoring    "System monitor"
app beszel        henrygd/beszel:latest                             8090  8090  monitoring    "Lightweight server monitoring"
app scrutiny      ghcr.io/analogj/scrutiny:master-omnibus           8086  8080  monitoring    "Disk S.M.A.R.T. monitoring"
# Security apps
app vaultwarden   vaultwarden/server:latest                         8012  80    security      "Password manager (needs HTTPS)"
app wazuh         wazuh/wazuh-manager:4.14.12                       1515  1515  security      "Wazuh manager (agents: 1514 events, 1515 enrollment)"
# Files
app filebrowser   filebrowser/filebrowser:latest                    8031  80    files         "Web file manager (archived upstream — prefer FileRise)"
app filerise      error311/filerise-docker:latest                   3005  80    files         "File sharing"
app nextcloud     nextcloud:latest                                  8006  80    files         "Cloud storage suite"
app paperless     ghcr.io/paperless-ngx/paperless-ngx:latest        8010  8000  files         "Documents (needs redis)"
# Media
app jellyfin      jellyfin/jellyfin:latest                          8096  8096  media         "Movies & TV"
app navidrome     deluan/navidrome:latest                           4533  4533  media         "Music streaming"
app immich        ghcr.io/immich-app/immich-server:release          2283  2283  media         "Photos (with its own database, Redis and ML)"
# Tools
app it-tools      corentinth/it-tools:latest                        8085  80    tools         "Developer utilities"
app stirling-pdf  stirlingtools/stirling-pdf:latest                 8088  8080  tools         "PDF toolbox"
app termix        ghcr.io/termix-ssh/termix:latest                  9292  8080  tools         "Web SSH terminal"
# Automation
app homeassistant ghcr.io/home-assistant/home-assistant:stable      8123  8123  automation    "Home automation"
app activepieces  activepieces/activepieces:latest                  8032  80    automation    "Workflow automation"
# Communication
app ntfy          binwiederhier/ntfy:latest                         8087  80    communication "Push notifications"
app kuku-relay    ghcr.io/kukuvm/kuku-relay:v0.1.9.042              17690 17690 communication "Relay for KuKu Remote (remote desktop)"   # fixed: new releases almost daily
# Maintenance
app watchtower    nickfedor/watchtower:latest                       -     -     maintenance   "Nightly automatic image updates"
# Metrics (optional extras)
app grafana       grafana/grafana:latest                            3000  3000  metrics       "Dashboards & graphs"
app cadvisor      ghcr.io/google/cadvisor:latest                    8080  8080  metrics       "Per-container resource usage"
# Databases (bound to 127.0.0.1 by default)
app postgres      postgres:16-alpine                                5432  5432  databases     "PostgreSQL"
app mariadb       mariadb:lts                                       3306  3306  databases     "MariaDB"
app redis         redis:alpine                                      6379  6379  databases     "Redis"
app mongodb       mongo:latest                                      27017 27017 databases     "MongoDB"
# Backup
app duplicati     lscr.io/linuxserver/duplicati:latest              8200  8200  backup        "Backup UI (to cloud/NAS)"

# Remote access (not part of the complete stack: the proxy takes ports 80 and 443)
app nginx-proxy-manager jc21/nginx-proxy-manager:2                  81    81    access        "Reverse proxy with HTTPS (needs ports 80 and 443)"
app guacamole     guacamole/guacamole:1.6.0                         8089  8080  access        "Remote desktop in the browser: RDP, VNC, SSH (with its own database)"

# Apps that can't work without another app. Added automatically on deploy.
declare -A APP_NEEDS=([paperless]="redis")

# Extra host ports an app publishes besides its main one. Clients expect exactly these numbers, so they
# are never moved: a deploy stops when one is taken, and no other app is ever given one.
declare -A APP_FIXED_PORTS=(
    [wazuh]="1514/tcp 55000/tcp"
    [kuku-relay]="17690/udp"
    [nginx-proxy-manager]="80/tcp 443/tcp"   # routers forward these, and Let's Encrypt calls back on 80
)
FIXED_MAIN_APPS=" wazuh kuku-relay "   # the main port of these can't move either

# Images that change with the host or with what's already installed
HOMARR_LEGACY_IMAGE="ghcr.io/ajnart/homarr:latest"   # 0.x, archived; kept only for existing installs
IMMICH_ML_IMAGE="ghcr.io/immich-app/immich-machine-learning:release"
IMMICH_REDIS_IMAGE="docker.io/valkey/valkey:9"
IMMICH_DB_IMAGE="ghcr.io/immich-app/postgres:14-vectorchord0.4.3-pgvectors0.2.0"
# Pinned: Guacamole's :latest images are x86 only, and a new version can need a manual database upgrade
GUACD_IMAGE="guacamole/guacd:1.6.0"
SOCKET_PROXY_IMAGE="wollomatic/socket-proxy:1.14.0"   # fixed: the only container of its app that holds the real Docker socket
GUACAMOLE_DB_IMAGE="postgres:16-alpine"
HOMARR_LEGACY=false   # set by write_compose for the homarr app
# Wazuh keeps agent keys, rules and alerts in these folders (wazuh-docker single-node list).
# Empty folders are filled from the image on first start.
WAZUH_DIRS=(api/configuration:/var/ossec/api/configuration etc:/var/ossec/etc logs:/var/ossec/logs
    queue:/var/ossec/queue var-multigroups:/var/ossec/var/multigroups integrations:/var/ossec/integrations
    active-response:/var/ossec/active-response/bin agentless:/var/ossec/agentless wodles:/var/ossec/wodles
    filebeat-etc:/etc/filebeat filebeat-var:/var/lib/filebeat)
WAZUH_API_PORT=55000
IF_INET6="${PATFIXIT_IF_INET6:-/proc/net/if_inet6}"   # exists only while the kernel has IPv6 on

host_arch() { uname -m; }
cpu_flags() { awk -F: '/^(flags|Features)/ {print $2; exit}' /proc/cpuinfo 2>/dev/null; }

# Versions pinned in the settings file: PIN_UPTIME_KUMA=1.23.16 -> APP_PINS[uptime-kuma]. "!" = not a valid version
declare -A APP_PINS=()

read_pin() {  # read_pin KEY VALUE WHERE -> stores a PIN_... setting
    local app name=""
    for app in "${APP_ORDER[@]}"; do
        [[ "$1" == "PIN_$(tr 'a-z-' 'A-Z_' <<< "$app")" ]] && { name=$app; break; }
    done
    [[ -n "$name" ]] || { warn "⚠️ $3: $1 doesn't match an app (e.g. PIN_UPTIME_KUMA for uptime-kuma) — ignored"; return 0; }
    [[ -n "$2" ]] || return 0
    if [[ "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then APP_PINS[$name]=$2
    else warn "⚠️ $3: $1 isn't a version tag — $name isn't deployed or updated until it's fixed"; APP_PINS[$name]="!"; fi
}

pin_ok() {  # pin_ok NAME -> never fall back to the newest version when a pin can't be read
    [[ "${APP_PINS[$1]:-}" != "!" ]] || { error "❌ $1: its PIN_ setting in $ENV_FILE isn't a version tag. Nothing was changed."; return 1; }
}

pinned() {  # pinned NAME IMAGE -> IMAGE, with the pinned version if NAME has one
    local pin=${APP_PINS[$1]:-}
    if [[ -n "$pin" && "$pin" != "!" ]]; then echo "${2%:*}:$pin"; else echo "$2"; fi
}

mongo_image() {  # MongoDB 5+ needs AVX (x86) or ARMv8.2 (ARM, e.g. not a Pi 4) and crashes with "Illegal instruction" without it
    local flags; flags=" $(cpu_flags) "
    case "$(host_arch)" in
        x86_64|amd64)
            [[ "$flags" == *" avx "* ]] && { echo "${APP_IMAGE[mongodb]}"; return; }
            warn "⚠️ This CPU has no AVX, which MongoDB 5+ needs — using mongo:4.4 (no longer updated)."
            warn "   On a Proxmox VM, set the CPU type to 'host' to get AVX, then redeploy mongodb."
            echo "mongo:4.4" ;;
        aarch64|arm64)
            [[ "$flags" == *" atomics "* && "$flags" == *" dcpop "* ]] && { echo "${APP_IMAGE[mongodb]}"; return; }
            warn "⚠️ This CPU is older than ARMv8.2 (e.g. Raspberry Pi 4), which MongoDB 5+ needs — using mongo:4.4.18."
            echo "mongo:4.4.18" ;;
        *)  echo "${APP_IMAGE[mongodb]}" ;;
    esac
}

homarr_is_legacy() {  # homarr_is_legacy DIR -> an existing Homarr 0.x install, which 1.x can't read
    [[ -f "$1/docker-compose.yml" ]] && grep -q 'ajnart/homarr' "$1/docker-compose.yml" && [[ ! -d "$1/appdata" ]]
}

app_image() {  # app_image NAME -> image to deploy on this host
    case "$1" in
        mongodb) if [[ -n "${APP_PINS[mongodb]:-}" ]]; then pinned mongodb "${APP_IMAGE[mongodb]}"; else mongo_image; fi ;;
        homarr)  if [[ "$HOMARR_LEGACY" == true ]]; then echo "$HOMARR_LEGACY_IMAGE"; else pinned homarr "${APP_IMAGE[homarr]}"; fi ;;
        *)       pinned "$1" "${APP_IMAGE[$1]}" ;;
    esac
}

app_images() {  # app_images NAME -> every image that has the app's own version, so a pin moves them together
    app_image "$1"
    case "$1" in
        immich)    pinned immich "$IMMICH_ML_IMAGE" ;;
        guacamole) pinned guacamole "$GUACD_IMAGE" ;;
    esac
}

apply_pin() {  # apply_pin NAME COMPOSE_FILE -> puts the pinned version in the file, or the usual one back after a pin was removed
    local name=$1 file=$2 pin=${APP_PINS[$1]:-} had ref repo HOMARR_LEGACY=false
    had=$(sed -n 's/^# Pinned: //p' "$file")
    [[ -n "$pin$had" ]] || return 0
    if [[ "$name" == homarr ]] && homarr_is_legacy "$(dirname "$file")"; then HOMARR_LEGACY=true; fi
    while IFS= read -r ref; do
        repo=${ref%:*}
        if ! grep -qE "^    image: ${repo//./\\.}:" "$file"; then
            error "❌ $name runs another image than $repo, so its version can't be set here. Run: sudo $0 deploy $name"; return 1
        fi
        sed -i -E "s|^    image: ${repo//./\\.}:.*|    image: $ref|" "$file"
    done < <(app_images "$name" 2>/dev/null)
    sed -i '/^# Pinned: /d' "$file"
    [[ -z "$pin" ]] || sed -i "1a # Pinned: $pin" "$file"
}

CORE_CATEGORIES=(dashboards monitoring security files media tools automation communication maintenance)
declare -A CAT_LABEL=(
    [dashboards]="Dashboards & Management"
    [monitoring]="Monitoring"
    [security]="Security apps (Vaultwarden, Wazuh)"
    [files]="File Management"
    [media]="Media Servers"
    [tools]="Developer Tools"
    [automation]="Automation"
    [communication]="Communication"
    [maintenance]="Maintenance"
    [metrics]="Metrics (Grafana + cAdvisor)"
    [databases]="Databases"
    [backup]="Backup"
    [access]="Remote Access"
)

apps_in() {  # apps_in CATEGORY... -> prints app names
    local name cat
    for name in "${APP_ORDER[@]}"; do
        for cat in "$@"; do
            [[ "${APP_CAT[$name]}" == "$cat" ]] && { echo "$name"; break; }
        done
    done
}

is_known_app() { [[ -n "${1:-}" && -n "${APP_IMAGE[$1]:-}" ]]; }

# No longer in the catalog. A new one can't be deployed; an existing one keeps its own compose file and still works
RETIRED_APPS=" rustdesk "
is_retired_app() { [[ -n "${1:-}" && "$RETIRED_APPS" == *" $1 "* && -f "$DATA/$1/docker-compose.yml" ]]; }

is_managed_app() {  # deployed now, or removed with its data kept. Guards every rm -rf "$DATA/<name>"
    [[ "${1:-}" =~ ^[a-z0-9][a-z0-9-]*$ ]] || return 1
    [[ -n "$(app_port_of "$1")" || -f "$DATA/$1/docker-compose.yml" ]]
}

check_app_names() {  # check_app_names APP... -> reports every unknown name at once
    local name bad=()
    for name in "$@"; do is_known_app "$name" || is_retired_app "$name" || bad+=("'$name'"); done
    [[ ${#bad[@]} -gt 0 ]] || return 0
    error "❌ Unknown app: ${bad[*]} (see: $0 list)"
    [[ " ${bad[*]} " != *" 'rustdesk' "* ]] || error "   rustdesk is no longer in the catalog. For remote desktop: kuku-relay or guacamole."
    return 1
}

with_needed_apps() {  # with_needed_apps APP... -> the same apps, with requirements first
    local name need
    local -A seen=()
    for name in "$@"; do
        for need in ${APP_NEEDS[$name]:-}; do
            [[ -n "${seen[$need]:-}" ]] && continue
            # Already running and not asked for: leave it alone
            if [[ " $* " != *" $need "* && -n "$(app_port_of "$need")" ]]; then continue; fi
            seen[$need]=1; echo "$need"
        done
        [[ -n "${seen[$name]:-}" ]] || { seen[$name]=1; echo "$name"; }
    done
}

# ========================= PER-APP SETTINGS =========================
# Extra environment variables (printed as compose map entries).
env_line() { while (( $# > 1 )); do printf '      %s: "%s"\n' "$1" "$2"; shift 2; done; }   # env_line KEY VALUE [KEY VALUE]...

app_env() {
    local name=$1 port=$2
    if uses_socket_proxy "$name"; then
        case "$name" in
            # Single quotes: the value is JSON. "inventory" alone tells Homarr it can only look
            homarr) printf "      DOCKER_ENDPOINTS: '%s'\n" "[{\"id\": \"local\", \"name\": \"Local Docker\", \"transport\": {\"type\": \"socket\", \"path\": \"$APP_SOCKET\"}, \"capabilities\": [\"inventory\"]}]" ;;
            dozzle|glances) env_line DOCKER_HOST "unix://$APP_SOCKET" ;;
        esac
    fi
    case "$name" in
        nginx-proxy-manager)
            # nginx in this image listens on [::] too, and won't start on a host with IPv6 turned off
            [[ -e "$IF_INET6" ]] || env_line DISABLE_IPV6 "true" ;;
        glances)      env_line GLANCES_OPT "-w" ;;
        homepage)     env_line HOMEPAGE_ALLOWED_HOSTS "*" ;;
        paperless)
            env_line PAPERLESS_REDIS "redis://patfixit_redis:6379"
            env_line PAPERLESS_SECRET_KEY "$(get_secret PAPERLESS_SECRET_KEY 32)"
            env_line USERMAP_UID "$PUID"
            env_line USERMAP_GID "$PGID" ;;
        homarr)
            [[ "$HOMARR_LEGACY" == true ]] || env_line SECRET_ENCRYPTION_KEY "$(get_secret HOMARR_SECRET_ENCRYPTION_KEY 32)" ;;
        activepieces)
            # Single-container mode: embedded Postgres (PGLite) and in-process queue, no Redis needed
            env_line AP_DB_TYPE "PGLITE"
            env_line AP_REDIS_TYPE "MEMORY"
            env_line AP_ENCRYPTION_KEY "$(get_secret AP_ENCRYPTION_KEY 16)"
            env_line AP_JWT_SECRET "$(get_secret AP_JWT_SECRET 32)"
            env_line AP_FRONTEND_URL "http://$SERVER_IP:$port" ;;
        watchtower)
            # nickfedor/watchtower negotiates the Docker API version itself (the archived
            # containrrr image asked for 1.25, which Docker 29 rejects), so no DOCKER_API_VERSION
            env_line WATCHTOWER_CLEANUP "true"
            # Report new images only, unless AUTO_UPDATE=true: unreviewed :latest images shouldn't go live overnight
            [[ "$AUTO_UPDATE" == true ]] || env_line WATCHTOWER_MONITOR_ONLY "true"
            env_line WATCHTOWER_SCHEDULE "0 0 4 * * *" ;;
        kuku-relay)
            # Private mode: without it, or with an enroll token, the relay would serve the developer's public network
            env_line RELAY_MODE "self-hosted" RELAY_AUTO_UPDATE "false" RELAY_PUBLIC_IP "$SERVER_IP"
            env_line KUKU_RELAY_KEY "$(get_secret KUKU_RELAY_KEY)" ;;
        grafana)      env_line GF_SECURITY_ADMIN_PASSWORD "$(get_secret GRAFANA_ADMIN_PASSWORD)" ;;
        postgres)
            env_line POSTGRES_PASSWORD "$(get_secret POSTGRES_PASSWORD)"
            env_line POSTGRES_DB "patfixit" ;;
        mariadb)
            env_line MARIADB_ROOT_PASSWORD "$(get_secret MARIADB_ROOT_PASSWORD)"
            env_line MARIADB_DATABASE "patfixit" ;;
        mongodb)
            env_line MONGO_INITDB_ROOT_USERNAME "admin"
            env_line MONGO_INITDB_ROOT_PASSWORD "$(get_secret MONGODB_ROOT_PASSWORD)" ;;
        duplicati)
            env_line SETTINGS_ENCRYPTION_KEY "$(get_secret DUPLICATI_SETTINGS_KEY 32)"
            # Without this a new install gets the image's published password, "changeme"
            env_line DUPLICATI__WEBSERVICE_PASSWORD "$(get_secret DUPLICATI_PASSWORD)" ;;
        wazuh)
            # Replaces the image's published default API password. The API listens on ADMIN_BIND only.
            env_line API_USERNAME "wazuh-wui"
            env_line API_PASSWORD "$(wazuh_api_password)" ;;
    esac
}

wazuh_api_password() {  # stored like other secrets; the Wz/.9 wrapper meets Wazuh's password rules
    local val
    val=$(grep -m1 "^WAZUH_API_PASSWORD=" "$CREDS_FILE" 2>/dev/null | cut -d= -f2-)
    [[ -n "$val" ]] || { val="Wz$(gen_secret 12).9"; echo "WAZUH_API_PASSWORD=$val" >> "$CREDS_FILE"; }
    printf '%s' "$val"
}

# Volumes, commands and other service options. Every app keeps its data in
# $DATA/<app>/ so it survives updates and is included in backups.
vols() { echo "    volumes:"; printf '      - %s\n' "$@"; }
ports() { printf '      - "%s"\n' "$@"; }
healthcheck() {  # healthcheck TEST INTERVAL RETRIES [START_PERIOD]
    printf '    healthcheck:\n      test: %s\n      interval: %s\n      timeout: 5s\n      retries: %s\n' "$1" "$2" "$3"
    [[ -z "${4:-}" ]] || echo "      start_period: $4"
}
service() {  # service NAME IMAGE NETWORKS [CONTAINER] -> the first lines of a compose service
    printf '  %s:\n    image: %s\n    container_name: patfixit_%s\n    restart: unless-stopped\n    networks: [%s]\n' "$1" "$2" "${4:-$1}" "$3"
    [[ "$REPORT_ONLY" != true ]] || printf '    labels:\n      %s: "true"\n' "$REPORT_ONLY_LABEL"
}
# Homarr, Homepage, Dozzle and Glances don't get the Docker socket, but one that a small proxy of their own
# filters. The two share a volume and nothing else, so no other container can reach it.
APP_SOCKET=/run/patfixit/docker.sock
uses_socket_proxy() {  # uses_socket_proxy NAME (after write_compose has set HOMARR_LEGACY)
    [[ "$SOCKET_PROXY" == true ]] || return 1
    case "$1" in
        homarr) [[ "$HOMARR_LEGACY" != true ]] ;;
        homepage|dozzle|glances) ;;
        *) return 1 ;;
    esac
}
socket_rules() {  # socket_rules NAME -> the only Docker API paths it may GET, one per line. The proxy matches the whole path
    local v='(/v[0-9.]+)?' id='[a-zA-Z0-9][a-zA-Z0-9_.-]*'
    echo "$v/containers/json"
    echo "$v/containers/$id/stats"
    case "$1" in
        dozzle)  printf '%s\n' /_ping "$v/version" "$v/info" "$v/events" "$v/containers/$id/json" "$v/containers/$id/logs" ;;
        glances) printf '%s\n' "$v/version" "$v/containers/$id/json" "$v/images/(sha256:)?[a-f0-9]+/json" ;;
    esac
}
socket_proxy_service() {  # socket_proxy_service NAME -> the proxy, as a second service of the app
    local rule n=0
    cat <<EOF
  $1-socket:
    image: $SOCKET_PROXY_IMAGE
    container_name: patfixit_$1_socket
    restart: unless-stopped
    network_mode: none
    user: "0:0"
    read_only: true
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
EOF
    healthcheck '["CMD", "/healthcheck"]' 5s 12
    echo "    environment:"
    env_line SP_PROXYSOCKETENDPOINT "$APP_SOCKET" SP_PROXYSOCKETENDPOINTFILEMODE 0666 SP_ALLOWHEALTHCHECK true SP_LOGLEVEL WARN
    [[ "$1" != dozzle ]] || env_line SP_ALLOW_HEAD /_ping
    while IFS= read -r rule; do env_line "SP_ALLOW_GET_$n" "$rule"; n=$((n + 1)); done < <(socket_rules "$1")
    vols "/var/run/docker.sock:/var/run/docker.sock:ro" "socket:${APP_SOCKET%/*}"
    service_limits
}
drop_unused_proxy() {  # drop_unused_proxy NAME -> Compose keeps the proxy's container after it's gone from the file (its volume stays)
    case "$1" in homarr|homepage|dozzle|glances) ;; *) return 0 ;; esac
    grep -qs "container_name: patfixit_$1_socket" "$DATA/$1/docker-compose.yml" || docker rm -f "patfixit_$1_socket" >/dev/null 2>&1 || true
}
REPORT_ONLY_LABEL="com.centurylinklabs.watchtower.monitor-only"   # Watchtower reports new images of this container, but doesn't install them
REPORT_ONLY=false   # set by write_compose

app_opts() {
    local name=$1 d=$2
    local sock="/var/run/docker.sock:/var/run/docker.sock" look
    look="$sock:ro"   # for the apps that only look
    if uses_socket_proxy "$name"; then
        look="socket:${APP_SOCKET%/*}:ro"
        printf '    depends_on:\n      %s-socket:\n        condition: service_healthy\n' "$name"
    fi

    case "$name" in
        homarr)       if [[ "$HOMARR_LEGACY" == true ]]; then vols "$look" "$d/configs:/app/data/configs" "$d/icons:/app/public/icons" "$d/data:/data"
                      else vols "$look" "$d/appdata:/appdata"; fi ;;
        portainer)    vols "$sock" "$d/data:/data" ;;
        yacht)        vols "$sock" "$d/config:/config" ;;
        dockhand)     vols "$sock" "$d/data:/app/data" ;;
        homepage)     vols "$look" "$d/config:/app/config" ;;
        dozzle)       vols "$look" ;;
        uptime-kuma)  vols "$d/data:/app/data" ;;
        glances)      echo "    pid: host"; vols "$look" ;;
        beszel)       vols "$d/data:/beszel_data" ;;
        scrutiny)
            echo "    cap_add: [SYS_RAWIO]"
            vols "/run/udev:/run/udev:ro" "$d/config:/opt/scrutiny/config" "$d/influxdb:/opt/scrutiny/influxdb" ;;
        vaultwarden)  vols "$d/data:/data" ;;
        wazuh)
            printf '    ulimits:\n      nofile: {soft: 655360, hard: 655360}\n'
            local w wv=()
            for w in "${WAZUH_DIRS[@]}"; do wv+=("$d/${w%%:*}:${w#*:}"); done
            vols "${wv[@]}" ;;
        filebrowser)  echo "    user: \"$PUID:$PGID\""; vols "$d/srv:/srv" "$d/database:/database" "$d/config:/config" ;;
        filerise)     vols "$d/uploads:/var/www/uploads" "$d/users:/var/www/users" "$d/metadata:/var/www/metadata" ;;
        nextcloud)    vols "$d/html:/var/www/html" ;;
        paperless)    vols "$d/data:/usr/src/paperless/data" "$d/media:/usr/src/paperless/media" "$d/consume:/usr/src/paperless/consume" ;;
        jellyfin)     vols "$d/config:/config" "$d/cache:/cache" "$d/media:/media" ;;
        navidrome)    vols "$d/data:/data" "$d/music:/music:ro" ;;
        stirling-pdf) vols "$d/configs:/configs" ;;
        termix)       vols "$d/data:/app/data" ;;
        homeassistant) vols "$d/config:/config" "/etc/localtime:/etc/localtime:ro" ;;
        activepieces) vols "$d/data:/root/.activepieces" ;;
        ntfy)         echo "    command: serve"; vols "$d/cache:/var/cache/ntfy" "$d/etc:/etc/ntfy" ;;
        kuku-relay)   printf '    read_only: true\n    cap_drop: [ALL]\n    security_opt: ["no-new-privileges:true"]\n' ;;
        watchtower)   vols "$sock" ;;
        grafana)      echo "    user: \"$PUID:$PGID\""; vols "$d/data:/var/lib/grafana" ;;
        cadvisor)     vols "/:/rootfs:ro" "/var/run:/var/run:ro" "/sys:/sys:ro" "/var/lib/docker/:/var/lib/docker:ro" "/dev/disk/:/dev/disk:ro" ;;
        postgres)     vols "$d/data:/var/lib/postgresql/data" ;;
        mariadb)      vols "$d/data:/var/lib/mysql" ;;
        redis)        echo "    command: redis-server --appendonly yes"; vols "$d/data:/data" ;;
        mongodb)      vols "$d/data:/data/db" ;;
        nginx-proxy-manager)
            healthcheck '["CMD", "/usr/bin/check-health"]' 10s 6 60s
            vols "$d/data:/data" "$d/letsencrypt:/etc/letsencrypt" ;;
        duplicati)    vols "$d/config:/config" "$BACKUP:/backups" "$DATA:/source:ro" ;;
    esac
}

app_prepare_dirs() {  # fix ownership for images that don't run as root
    local name=$1 d=$2
    case "$name" in
        grafana) mkdir -p "$d/data"; chown -R "$PUID:$PGID" "$d/data" ;;
        wazuh)   local w; for w in "${WAZUH_DIRS[@]}"; do mkdir -p "$d/${w%%:*}"; done ;;
        # Filebrowser 2.33+ runs as a normal user and copies settings.json into /config on start
        filebrowser) mkdir -p "$d/srv" "$d/database" "$d/config"
                     chown -R "$PUID:$PGID" "$d/database" "$d/config"; chown "$PUID:$PGID" "$d/srv" ;;
    esac
}

# ========================= SECRETS & CONFIG =========================
gen_secret() {  # gen_secret BYTES -> hex string
    local bytes=${1:-16}
    openssl rand -hex "$bytes" 2>/dev/null \
        || head -c 256 /dev/urandom | sha256sum | cut -c1-$((bytes * 2))
}

get_secret() {  # get_secret KEY [BYTES] -> existing or newly generated value
    local key=$1 val
    val=$(grep -m1 "^${key}=" "$CREDS_FILE" 2>/dev/null | cut -d= -f2-)
    if [[ -z "$val" ]]; then
        val=$(gen_secret "${2:-16}")
        echo "${key}=${val}" >> "$CREDS_FILE"
    fi
    printf '%s' "$val"
}

set_config() {  # set_config KEY VALUE
    local key=$1 val=$2
    if grep -q "^${key}=" "$ENV_FILE" 2>/dev/null; then
        sed -i "s|^${key}=.*|${key}=${val}|" "$ENV_FILE"
    else
        echo "${key}=${val}" >> "$ENV_FILE"
    fi
}

rotate_logs() {  # rotate_logs -> each log in $LOG_DIR over LOG_MAX_KB becomes .1, .1 becomes .2 and so on; the oldest is deleted
    # Renamed, not emptied: a job that is still writing keeps writing to the renamed file, so no line gets lost
    (
        if command -v flock >/dev/null 2>&1; then exec 8> "$LOG_DIR/.rotate.lock" && flock -n 8 || exit 0; fi
        for f in "$LOG_DIR"/*.log; do
            [[ -f "$f" ]] || continue   # a link stays: stat gives the size of the link itself
            (( $(stat -c %s "$f") > LOG_MAX_KB * 1024 )) || continue
            for (( i = LOG_KEEP - 1; i > 0; i-- )); do
                [[ ! -e "$f.$i" ]] || mv -fT "$f.$i" "$f.$((i + 1))" || continue 2
            done
            mv -T "$f" "$f.1" && touch "$f" && chmod --reference="$f.1" "$f" && chown --reference="$f.1" "$f"
        done
    ) 2>/dev/null || true
}

ensure_layout() {
    mkdir -p "$DATA" "$CFG" "$LOG_DIR" "$BACKUP" "$SECRETS"
    rotate_logs
    touch "$APPS_FILE" "$PORTS_FILE" "$LOG_FILE" "$CREDS_FILE"
    chmod 700 "$SECRETS" "$BACKUP"
    chmod 600 "$CREDS_FILE"
}

detect_network() {
    SERVER_IP="${PATFIXIT_IP:-}"
    if [[ -z "$SERVER_IP" ]] && have ip; then
        SERVER_IP=$(ip -4 route get 1.1.1.1 2>/dev/null \
            | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}')
    fi
    [[ -z "$SERVER_IP" ]] && SERVER_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
    [[ -z "$SERVER_IP" ]] && SERVER_IP="127.0.0.1"

    if [[ "$SERVER_IP" =~ ^(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|127\.) ]]; then
        NETWORK_TYPE="local"
    else
        NETWORK_TYPE="public"
    fi
}

default_ids() {  # default_ids -> "UID GID" of the user apps should run as; never root
    local uid="" gid=""
    if [[ "$REAL_USER" != root ]]; then
        uid=$(id -u "$REAL_USER" 2>/dev/null); gid=$(id -g "$REAL_USER" 2>/dev/null)
    fi
    if [[ -z "$uid" || "$uid" == 0 ]]; then   # logged in as root: use the first normal user, e.g. pi or ubuntu
        read -r uid gid < <(getent passwd 2>/dev/null | awk -F: '$3 >= 1000 && $3 < 65534 {print $3, $4; exit}')
    fi
    echo "${uid:-1000} ${gid:-1000}"
}

is_ipv4() { [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] \
    && (( BASH_REMATCH[1] < 256 && BASH_REMATCH[2] < 256 && BASH_REMATCH[3] < 256 && BASH_REMATCH[4] < 256 )); }

read_env_file() {  # read_env_file FILE -> sets known KEY=VALUE settings; never runs the file as code
    local line key val n=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        if ! [[ "$line" =~ ^[[:space:]]*([A-Z_][A-Z0-9_]*)=(.*)$ ]]; then
            warn "⚠️ $1 line $n isn't KEY=VALUE — ignored"; continue
        fi
        key=${BASH_REMATCH[1]}; val=${BASH_REMATCH[2]}
        val=${val%%[[:space:]]#*}                       # trailing comment
        val=${val%"${val##*[![:space:]]}"}              # trailing spaces
        if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then val=${BASH_REMATCH[1]}
        elif [[ "$val" == [\"\']* ]]; then die "❌ $1 line $n: unclosed quote in $key. Fix the file and run again."; fi
        case "$key" in
            TZ|PUID|PGID|BIND_ADDR|ADMIN_BIND|DB_BIND|PROXY_BIND|MEM_LIMIT|KEEP_BACKUPS|SERVER_IP_OVERRIDE|AUTO_UPDATE|SOCKET_PROXY|BACKUP_COPY_DIR|BACKUP_COPY_ENCRYPT|BACKUP_COPY_RECIPIENT|BACKUP_COPY_KEEP|DOCKER_STORE|JOURNAL_MAX|NOTIFY_URL|NOTIFY_TOKEN)
                printf -v "$key" '%s' "$val" ;;
            PIN_*) read_pin "$key" "$val" "$1 line $n" ;;
            *) warn "⚠️ $1 line $n: unknown setting $key — ignored" ;;
        esac
    done < "$1"
}

load_config() {
    local ids
    detect_network
    if [[ ! -s "$ENV_FILE" ]]; then
        local tz
        read -r -a ids < <(default_ids)
        tz=$(timedatectl show --property=Timezone --value 2>/dev/null || true)
        [[ -n "$tz" ]] || tz=$(cat /etc/timezone 2>/dev/null || echo UTC)
        cat > "$ENV_FILE" <<EOF
# PatFixIt configuration — generated $(date '+%F %T')
# Edit freely; changes apply the next time an app is (re)deployed.
TZ=$tz
PUID=${ids[0]}
PGID=${ids[1]}
# Address app ports listen on (0.0.0.0 = all interfaces, 127.0.0.1 = this machine only)
BIND_ADDR=${PATFIXIT_BIND:-0.0.0.0}
# Admin apps that can control Docker or the host (Portainer, Yacht, Dockhand, Dozzle,
# Glances, cAdvisor, Termix) or grant remote access. Reach them via Nginx Proxy Manager or an SSH tunnel.
ADMIN_BIND=127.0.0.1
# Databases listen on this address (keep 127.0.0.1 unless you know you need more)
DB_BIND=127.0.0.1
# Ports 80 and 443 of Nginx Proxy Manager. Separate from BIND_ADDR, so the proxy stays reachable
# when BIND_ADDR=127.0.0.1 hides the apps behind it.
PROXY_BIND=0.0.0.0
# Watchtower: false = only report new images, true = install them nightly
# (apps with a database are only reported either way: "update" makes a backup first, Watchtower doesn't)
AUTO_UPDATE=false
# Homarr, Homepage, Dozzle and Glances: true = a filtered, read-only Docker socket for each,
# false = the direct Docker socket, which gives the app full control over this server
SOCKET_PROXY=true
# Keep an app on one version: PIN_ and its name in capitals, with _ for -. Applied by the next update or deploy.
#PIN_UPTIME_KUMA=1.23.16
# Memory limit per container
MEM_LIMIT=2g
# How many backups to keep
KEEP_BACKUPS=7
# Optional second location for every backup (absolute path, e.g. a mounted NAS share).
# Each backup is copied, checksum-verified, and never overwrites an existing file.
BACKUP_COPY_DIR=
# Encrypt that second copy: age or gpg (empty = plain copy). RECIPIENT is a PUBLIC key (age1..., or a gpg
# fingerprint or e-mail). Keep the private key off this server: docs/BACKUP-RESTORE.md
BACKUP_COPY_ENCRYPT=
BACKUP_COPY_RECIPIENT=
# How many second copies to keep; older ones are DELETED from BACKUP_COPY_DIR (empty = never delete any)
BACKUP_COPY_KEEP=
# Set to show a different IP in URLs (empty = auto-detect)
SERVER_IP_OVERRIDE=
# Docker image store on a NEW host (no images yet): classic = one copy of each image,
# default = Docker 29's containerd store, which also keeps a compressed copy (more disk).
# Hosts that already have images are never switched.
DOCKER_STORE=classic
# Cap for the system journal, e.g. 500M (empty = leave journald alone)
JOURNAL_MAX=500M
# Push alerts (failed nightly backup or copy, failed update, health changes) to an ntfy
# topic, e.g. https://ntfy.sh/your-secret-topic or http://192.168.1.10:8087/patfixit.
# Empty = no alerts. NOTIFY_TOKEN = ntfy access token, if the topic needs one.
NOTIFY_URL=
NOTIFY_TOKEN=
EOF
        chmod 600 "$ENV_FILE"
        log "📝 Created $ENV_FILE"
    fi
    APP_PINS=()
    read_env_file "$ENV_FILE"
    local var
    for var in BIND_ADDR ADMIN_BIND DB_BIND PROXY_BIND; do
        if ! is_ipv4 "${!var}"; then
            warn "⚠️ $var='${!var}' isn't an IPv4 address — using 127.0.0.1"
            printf -v "$var" '%s' 127.0.0.1
        fi
    done
    [[ "$AUTO_UPDATE" == true || "$AUTO_UPDATE" == false ]] || { warn "⚠️ AUTO_UPDATE='$AUTO_UPDATE' must be true or false — using false"; AUTO_UPDATE=false; }
    [[ "$SOCKET_PROXY" == true || "$SOCKET_PROXY" == false ]] || { warn "⚠️ SOCKET_PROXY='$SOCKET_PROXY' must be true or false — using true"; SOCKET_PROXY=true; }
    [[ "$KEEP_BACKUPS" =~ ^[1-9][0-9]*$ ]] || { warn "⚠️ KEEP_BACKUPS='$KEEP_BACKUPS' isn't a number above 0 — using 7"; KEEP_BACKUPS=7; }
    if [[ -n "$BACKUP_COPY_DIR" ]] && ! [[ "$BACKUP_COPY_DIR" == /* && "$BACKUP_COPY_DIR" != *..* && "$BACKUP_COPY_DIR" =~ ^[A-Za-z0-9_./@+:-]+$ ]]; then
        warn "⚠️ BACKUP_COPY_DIR='$BACKUP_COPY_DIR' must be a plain absolute path (no spaces or '..') — copy disabled"
        BACKUP_COPY_DIR=""
    fi
    # Not reset to empty: that would send a plain copy where an encrypted one was asked for
    [[ "$BACKUP_COPY_ENCRYPT" =~ ^(age|gpg)?$ ]] || warn "⚠️ BACKUP_COPY_ENCRYPT='$BACKUP_COPY_ENCRYPT' must be age, gpg or empty — no second copy is made until it's fixed"
    [[ "$BACKUP_COPY_KEEP" =~ ^([1-9][0-9]*)?$ ]] || { warn "⚠️ BACKUP_COPY_KEEP='$BACKUP_COPY_KEEP' isn't a number above 0 — no second copy is deleted"; BACKUP_COPY_KEEP=""; }
    [[ "$DOCKER_STORE" == classic || "$DOCKER_STORE" == default ]] || { warn "⚠️ DOCKER_STORE='$DOCKER_STORE' must be classic or default — using classic"; DOCKER_STORE=classic; }
    [[ -z "$JOURNAL_MAX" || "$JOURNAL_MAX" =~ ^[1-9][0-9]*[KMG]$ ]] || { warn "⚠️ JOURNAL_MAX='$JOURNAL_MAX' isn't a size like 500M or 1G — using 500M"; JOURNAL_MAX=500M; }
    if [[ -n "$NOTIFY_URL" ]] && ! [[ "$NOTIFY_URL" =~ ^https?://[A-Za-z0-9._~:/?#@!\$\&()*+,\;=%-]+$ ]]; then
        warn "⚠️ NOTIFY_URL must be an http(s) URL without spaces or quotes — alerts disabled"; NOTIFY_URL=""
    fi
    [[ "$NOTIFY_TOKEN" =~ ^[A-Za-z0-9_.-]*$ ]] || { warn "⚠️ NOTIFY_TOKEN has characters a token can't have — alerts sent without it"; NOTIFY_TOKEN=""; }
    [[ "$MEM_LIMIT" =~ ^[0-9]+[mMgG]$ ]] || { warn "⚠️ MEM_LIMIT='$MEM_LIMIT' isn't valid (e.g. 512m, 2g) — using 2g"; MEM_LIMIT=2g; }
    if ! [[ "$PUID" =~ ^[1-9][0-9]*$ && "$PGID" =~ ^[1-9][0-9]*$ ]]; then
        read -r -a ids < <(default_ids)
        warn "⚠️ PUID/PGID '$PUID:$PGID' would run apps as root, which breaks FileRise, Filebrowser and others — using ${ids[0]}:${ids[1]} (saved in $ENV_FILE)"
        set_config PUID "${ids[0]}"; set_config PGID "${ids[1]}"
        PUID=${ids[0]}; PGID=${ids[1]}
    fi
    [[ -n "${PATFIXIT_BIND:-}" ]] && BIND_ADDR=$PATFIXIT_BIND
    [[ -n "${SERVER_IP_OVERRIDE:-}" ]] && SERVER_IP=$SERVER_IP_OVERRIDE
    refresh_nightly_script
    refresh_health_script
    return 0
}

# Keeps the installed cron scripts in step with this version and its settings
refresh_nightly_script() { refresh_installed_script /usr/local/bin/patfixit-backup nightly_backup_script "nightly backup script"; }
refresh_health_script()  { refresh_installed_script "$HEALTH_BIN" health_check_script "health check script"; }

refresh_installed_script() {  # refresh_installed_script FILE GENERATOR LABEL -> rewrites FILE only if its content changed
    local f=$1 gen=$2 label=$3
    [[ -f "$f" && -w "$f" ]] || return 0
    grep -qxF "BASE=\"$BASE\"" "$f" || return 0          # belongs to another PATFIXIT_HOME
    if ! "$gen" > "$f.new" || cmp -s "$f" "$f.new"; then rm -f "$f.new"; return 0; fi
    # 700: the script can hold NOTIFY_TOKEN, and only root's cron runs it
    if chmod 700 "$f.new" && mv "$f.new" "$f"; then log "🔄 Updated the $label ($VERSION, current settings)"
    else rm -f "$f.new"; fi
}

# ========================= HOST SETUP =========================
detect_pkg_manager() {
    local pm
    for pm in apt-get dnf yum pacman apk zypper; do
        have "$pm" && { echo "$pm"; return; }
    done
    echo none
}

pkg_install() {
    case "$(detect_pkg_manager)" in
        apt-get) DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" ;;
        dnf)     dnf install -y "$@" ;;
        yum)     yum install -y "$@" ;;
        pacman)  pacman -Sy --noconfirm --needed "$@" ;;
        apk)     apk add --no-cache "$@" ;;
        zypper)  zypper --non-interactive install "$@" ;;
        *)       warn "No supported package manager — install manually: $*"; return 1 ;;
    esac
}

bootstrap_os() {
    local missing=() cmd
    for cmd in curl openssl tar whiptail ip ss; do
        have "$cmd" || missing+=("$cmd")
    done
    [[ ${#missing[@]} -eq 0 ]] && return 0

    log "📦 Installing system packages (missing: ${missing[*]})..."
    local pm; pm=$(detect_pkg_manager)
    case "$pm" in
        apt-get) apt-get update -qq; pkg_install curl openssl tar whiptail iproute2 ca-certificates cron ;;
        dnf|yum) pkg_install curl openssl tar newt iproute ca-certificates cronie ;;
        pacman)  pkg_install curl openssl tar libnewt iproute2 ca-certificates cronie ;;
        apk)     pkg_install curl openssl tar newt iproute2 ca-certificates ;;
        zypper)  pkg_install curl openssl tar newt iproute2 ca-certificates cron ;;
        *)       warn "Please install: ${missing[*]}" ;;
    esac
}

check_prerequisites() {  # check_prerequisites [menu] -> the menu still opens on a full disk, so you can clean up
    local avail_gb mem_mb
    avail_gb=$(free_gb); avail_gb=${avail_gb:-0}
    if (( avail_gb < 10 )) && [[ "${1:-}" == "menu" ]]; then
        warn "⚠️ Only ${avail_gb}GB free on $BASE — free up space before deploying (Maintenance → Clean up Docker)"
    elif (( avail_gb < 10 )); then
        die "❌ Only ${avail_gb}GB free on $BASE — at least 10GB needed (20GB+ recommended)."
    elif (( avail_gb < 20 )); then
        warn "⚠️ ${avail_gb}GB free — 20GB+ recommended for the full stack"
    else
        log "✅ Disk: ${avail_gb}GB free"
    fi

    mem_mb=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo 2>/dev/null)
    mem_mb=${mem_mb:-0}
    if (( mem_mb < 3800 )); then
        warn "⚠️ ${mem_mb}MB RAM — 4GB+ recommended; deploy fewer apps on small machines"
    else
        log "✅ Memory: ${mem_mb}MB"
    fi
}

detect_compose() {
    if docker compose version >/dev/null 2>&1; then
        COMPOSE=(docker compose)
    elif have docker-compose; then
        COMPOSE=(docker-compose)
    else
        return 1
    fi
}

install_compose_plugin() {
    log "📦 Installing Docker Compose plugin..."
    local arch
    case "$(uname -m)" in
        x86_64)        arch=x86_64 ;;
        aarch64|arm64) arch=aarch64 ;;
        armv7l)        arch=armv7 ;;
        *)             arch=$(uname -m) ;;
    esac
    local url="https://github.com/docker/compose/releases/latest/download/docker-compose-linux-${arch}"
    local dir=/usr/local/lib/docker/cli-plugins tmp want got
    tmp=$(mktemp) || return 1
    want=$(curl -fsSL "$url.sha256" | awk '{print $1; exit}')
    if ! curl -fsSL "$url" -o "$tmp"; then rm -f "$tmp"; error "❌ Could not download Docker Compose"; return 1; fi
    got=$(sha256sum "$tmp" | awk '{print $1}')
    if [[ -z "$want" || "$want" != "$got" ]]; then
        rm -f "$tmp"; error "❌ Docker Compose download failed its checksum — not installed"; return 1
    fi
    mkdir -p "$dir" && install -m 755 "$tmp" "$dir/docker-compose"
    local rc=$?; rm -f "$tmp"; return "$rc"
}

install_docker() {
    if have docker; then
        log "✅ Docker $(docker --version | awk '{print $3}' | tr -d ',') found"
    else
        log "📦 Installing Docker..."
        if [[ "$(detect_pkg_manager)" == "pacman" ]]; then
            pkg_install docker docker-compose || return 1
        else
            # Official convenience script: Debian, Ubuntu, Raspberry Pi OS, Fedora, CentOS, RHEL
            local installer; installer=$(mktemp) || return 1
            if ! { curl -fsSL https://get.docker.com -o "$installer" && sh "$installer"; }; then
                rm -f "$installer"; return 1
            fi
            rm -f "$installer"
        fi
    fi

    systemctl enable --now docker >/dev/null 2>&1 || true
    if [[ "$REAL_USER" != "root" ]] && ! grep -qw docker <<< "$(id -nG "$REAL_USER" 2>/dev/null)"; then
        usermod -aG docker "$REAL_USER" 2>/dev/null \
            && info "ℹ️ Added $REAL_USER to the docker group (log out and back in to use docker without sudo)"
    fi

    detect_compose || { install_compose_plugin && detect_compose; } || return 1
    log "✅ Using: ${COMPOSE[*]}"
}

ensure_network() {
    docker network inspect "$NETWORK" >/dev/null 2>&1 && return 0
    docker network create "$NETWORK" >/dev/null && log "✅ Docker network $NETWORK created"
}

setup_host() {  # setup_host [menu]
    check_prerequisites "${1:-}"
    bootstrap_os
    install_docker || die "❌ Docker installation failed — see $LOG_FILE"
    docker info >/dev/null 2>&1 || die "❌ Docker is installed but not running (try: systemctl start docker)"
    apply_docker_store
    docker info >/dev/null 2>&1 || die "❌ Docker isn't running after the image store change (try: systemctl start docker)"
    apply_journal_cap
    ensure_network || die "❌ Could not create Docker network $NETWORK"
}

# ========================= DISK SPACE =========================
docker_store_type() {  # -> containerd | classic | unknown
    local status
    status=$(docker info --format '{{.Driver}} {{json .DriverStatus}}' 2>/dev/null) || { echo unknown; return 0; }
    if [[ "$status" == *io.containerd.snapshotter* || "$status" == overlayfs* ]]; then echo containerd
    elif [[ -n "${status// /}" ]]; then echo classic
    else echo unknown; fi
}

docker_has_content() {  # any images or containers? (switching the image store would hide them)
    [[ -n "$(docker images -q 2>/dev/null)$(docker ps -aq 2>/dev/null)" ]]
}

restart_docker() {  # restart_docker -> 0 once the daemon answers again
    systemctl restart docker >/dev/null 2>&1 || return 1
    for _ in $(seq 1 20); do docker info >/dev/null 2>&1 && return 0; sleep 1; done
    return 1
}

apply_docker_store() {  # new hosts only: Docker 29's containerd store keeps a compressed copy of every layer as well
    [[ "$DOCKER_STORE" == classic ]] || return 0
    [[ "$(docker_store_type)" == containerd ]] || return 0
    if docker_has_content; then
        info "ℹ️ Docker uses the containerd image store, which also keeps a compressed copy of every image."
        info "   Not switching: this host already has images or containers, and switching would hide them. See: $0 diagnose"
        return 0
    fi
    if [[ -s "$DOCKER_DAEMON_JSON" ]] && ! grep -qE '^[[:space:]]*\{[[:space:]]*\}[[:space:]]*$' "$DOCKER_DAEMON_JSON"; then
        warn "⚠️ $DOCKER_DAEMON_JSON already has settings, so PatFixIt won't edit it. To use less disk, add"
        warn "   \"features\": {\"containerd-snapshotter\": false} to it and restart Docker (before pulling any images)."
        return 0
    fi
    local had=false
    if [[ -e "$DOCKER_DAEMON_JSON" ]]; then had=true; cp -p "$DOCKER_DAEMON_JSON" "$DOCKER_DAEMON_JSON.patfixit-bak"; fi
    mkdir -p "$(dirname "$DOCKER_DAEMON_JSON")"
    printf '{\n  "features": { "containerd-snapshotter": false }\n}\n' > "$DOCKER_DAEMON_JSON"
    if restart_docker && [[ "$(docker_store_type)" == classic ]]; then
        rm -f "$DOCKER_DAEMON_JSON.patfixit-bak"
        log "✅ Docker uses the classic image store (one copy of each image): $DOCKER_DAEMON_JSON"
        return 0
    fi
    if [[ "$had" == true ]]; then mv -f "$DOCKER_DAEMON_JSON.patfixit-bak" "$DOCKER_DAEMON_JSON"; else rm -f "$DOCKER_DAEMON_JSON"; fi
    restart_docker || true
    warn "⚠️ Docker didn't switch to the classic image store — left Docker as it was."
    warn "   To stop trying, set DOCKER_STORE=default in $ENV_FILE"
}

# ========================= IMAGE STORE MIGRATION =========================
# Moves a host that already has apps from Docker 29's containerd image store to the classic one.
# Switching only HIDES the old images and containers, so until `migrate-store --cleanup` runs,
# switching back brings everything back as it was.
have_jq() { have jq; }

free_kb() { df -Pk "$1" 2>/dev/null | awk 'NR == 2 {print $4}'; }   # empty if unknown
mem_free_mb() { awk '/^MemAvailable:/ {print int($2 / 1024)}' /proc/meminfo 2>/dev/null; }

free_gb_at() {  # free_gb_at PATH -> whole GB free on the filesystem holding PATH (or its nearest existing parent)
    local p=$1 kb
    while [[ ! -e "$p" && "$p" != / ]]; do p=$(dirname "$p"); done
    kb=$(free_kb "$p"); [[ -z "$kb" ]] || echo $((kb / 1048576))
}

store_sizes_kb() {  # -> "UNPACKED_KB COMPRESSED_KB" of Docker's containerd image store
    local u c
    u=$(du -sk "$CONTAINERD_ROOT/io.containerd.snapshotter.v1.overlayfs" 2>/dev/null | cut -f1)
    c=$(du -sk "$CONTAINERD_ROOT/io.containerd.content.v1.content" 2>/dev/null | cut -f1)
    echo "${u:-0} ${c:-0}"
}

foreign_containers() {  # containers PatFixIt didn't create: they would disappear during the move
    docker ps -a --format '{{.Names}}' 2>/dev/null | grep -v '^patfixit_' || true
}

migrate_need_gb() {  # GB free needed: the images PatFixIt's containers use, downloaded again, plus the deploy minimum
    local ids bytes
    ids=$(docker ps -a --filter name=^patfixit_ --format '{{.Image}}' 2>/dev/null | sort -u)
    bytes=0
    if [[ -n "$ids" ]]; then
        # shellcheck disable=SC2086  # one image reference per word
        bytes=$(docker image inspect --format '{{.Size}}' $ids 2>/dev/null | awk '{s += $1} END {print s + 0}')
    fi
    echo $(( bytes / 1073741824 + MIN_FREE_GB + 1 ))
}

daemon_json_empty() {  # missing, empty or just {}
    [[ ! -s "$DOCKER_DAEMON_JSON" ]] || grep -qzE '^[[:space:]]*\{[[:space:]]*\}[[:space:]]*$' "$DOCKER_DAEMON_JSON"
}

ask_word() {  # ask_word WORD QUESTION -> the user must type WORD; scripts must set PATFIXIT_CONFIRM=WORD
    local reply
    if [[ "$NON_INTERACTIVE" == "true" || ! -t 0 ]]; then
        [[ "${PATFIXIT_CONFIRM:-}" == "$1" ]] && return 0
        error "❌ Not confirmed. To run this without a terminal, set PATFIXIT_CONFIRM=$1"
        return 1
    fi
    read -rp "$2 Type $1 to continue: " reply || return 1
    [[ "$reply" == "$1" ]]
}

set_store_classic() {  # writes "containerd-snapshotter": false into daemon.json, keeping any other settings
    mkdir -p "$(dirname "$DOCKER_DAEMON_JSON")" || return 1
    rm -f "$DOCKER_DAEMON_JSON.patfixit-bak"
    [[ -e "$DOCKER_DAEMON_JSON" ]] && { cp -p "$DOCKER_DAEMON_JSON" "$DOCKER_DAEMON_JSON.patfixit-bak" || return 1; }
    if daemon_json_empty; then
        printf '{\n  "features": { "containerd-snapshotter": false }\n}\n' > "$DOCKER_DAEMON_JSON"
    else
        local tmp; tmp=$(mktemp) || return 1
        jq '.features["containerd-snapshotter"] = false' "$DOCKER_DAEMON_JSON" > "$tmp" \
            && cat "$tmp" > "$DOCKER_DAEMON_JSON"   # cat keeps the file's owner and mode
        local rc=$?; rm -f "$tmp"; return "$rc"
    fi
}

restore_daemon_json() {  # puts daemon.json back as it was before set_store_classic
    if [[ -e "$DOCKER_DAEMON_JSON.patfixit-bak" ]]; then mv -f "$DOCKER_DAEMON_JSON.patfixit-bak" "$DOCKER_DAEMON_JSON"
    else rm -f "$DOCKER_DAEMON_JSON"; fi
}

drop_classic_content() {  # classic store only: removes what the migration created there (the old store stays hidden)
    local ids
    ids=$(docker ps -aq 2>/dev/null)
    # shellcheck disable=SC2086  # one container ID per word
    [[ -n "$ids" ]] && docker rm -f $ids >/dev/null 2>&1
    docker image prune -af >/dev/null 2>&1 || true
}

store_switch_back() {  # back to the containerd store: the old images and containers reappear
    drop_classic_content
    restore_daemon_json
    if restart_docker && [[ "$(docker_store_type)" == containerd ]]; then
        error "   Docker was switched back to the containerd image store; your apps run on their old containers again."
        return 0
    fi
    error "   ❌ Docker did not come back on the containerd store. Check: sudo systemctl status docker; then: sudo $0 diagnose"
    return 1
}

migrate_store() {  # migrate_store -> containerd image store to classic, for a host that already has apps
    local store foreign need avail apps=() unpacked compressed others
    store=$(docker_store_type)
    case "$store" in
        classic)    log "✅ Docker already uses the classic image store — nothing to do"; return 0 ;;
        containerd) ;;
        *)          error "❌ Can't tell which image store Docker uses (is Docker running? try: sudo $0 diagnose)"; return 1 ;;
    esac
    foreign=$(foreign_containers)
    if [[ -n "$foreign" ]]; then
        error "❌ These containers weren't created by PatFixIt and would disappear during the move:"
        printf '%s\n' "$foreign" | sed 's/^/     /' >&2
        error "   Remove them first, or move them to the classic store yourself. Nothing was changed."
        return 1
    fi
    if ! daemon_json_empty && ! have_jq; then
        error "❌ $DOCKER_DAEMON_JSON has settings of its own, and jq (needed to edit it safely) isn't installed."
        error "   Install jq (apt install jq), or add \"features\": {\"containerd-snapshotter\": false} yourself. Nothing was changed."
        return 1
    fi
    mapfile -t apps < <(deployed_apps)
    read -r unpacked compressed < <(store_sizes_kb)
    need=$(migrate_need_gb); avail=$(free_gb_at "$DOCKER_ROOT"); avail=${avail:-0}
    others=$(docker images -q 2>/dev/null | sort -u | wc -l)
    info "=== Move Docker to the classic image store ==="
    info "   Apps to redeploy : ${#apps[@]} (${apps[*]:-none})"
    info "   Old image store  : $((unpacked / 1048576))GB unpacked + $((compressed / 1048576))GB compressed copies ($others images)"
    info "   Free space       : ${avail}GB; needed during the move: about ${need}GB"
    if (( avail < need )); then
        error "❌ Not enough free space: about ${need}GB is needed while the images are downloaded again next to the old ones."
        error "   Grow the disk or remove apps first. Nothing was changed."
        return 1
    fi
    info "   This will: back up, switch Docker's image store, restart Docker (all apps stop),"
    info "   download every app's images again and redeploy them. If any app doesn't come back,"
    info "   Docker is switched back and your apps run on their old containers again."
    info "   Images no PatFixIt app uses are hidden now and deleted later by: $0 migrate-store --cleanup"
    ask_word MIGRATE "Move Docker to the classic image store?" || { error "Cancelled. Nothing was changed."; return 1; }

    backup_now || { error "❌ The backup failed, so nothing was changed."; return 1; }
    log "🔁 Switching Docker to the classic image store..."
    if ! set_store_classic; then
        restore_daemon_json; error "❌ Could not write $DOCKER_DAEMON_JSON. Nothing was changed."; return 1
    fi
    if ! restart_docker || [[ "$(docker_store_type)" != classic ]]; then
        restore_daemon_json; restart_docker || true
        error "❌ Docker didn't switch to the classic image store; $DOCKER_DAEMON_JSON was put back."
        return 1
    fi
    if docker_has_content; then   # images from before Docker 29 would get mixed in, and the rollback would delete them
        restore_daemon_json; restart_docker || true
        error "❌ The classic store already holds images from an earlier Docker. Not mixing them; switched back."
        return 1
    fi
    ensure_network || { store_switch_back; return 1; }
    log "🚀 Redeploying ${#apps[@]} app(s) on the classic image store..."
    if (( ${#apps[@]} > 0 )) && ! deploy_many "${apps[@]}"; then
        error "❌ Not every app came back on the classic image store."
        store_switch_back
        return 1
    fi
    # Keep the user's own settings file as it was, for a manual switch back later
    [[ -e "$DOCKER_DAEMON_JSON.patfixit-bak" ]] && mv -f "$DOCKER_DAEMON_JSON.patfixit-bak" "$DOCKER_DAEMON_JSON.before-migrate-store"
    date '+%F %T' > "$CFG/store-migrated"
    log "✅ Docker uses the classic image store and all ${#apps[@]} app(s) are running."
    info "   The old copies (about $(( (unpacked + compressed) / 1048576 ))GB) are still on disk, hidden. Once you're happy:"
    info "   sudo $0 migrate-store --cleanup"
}

settle_containerd() {  # containerd frees deleted layers in the background: wait until its folder stops shrinking (max ~60s)
    local prev=-1 now _
    for _ in $(seq 1 20); do
        now=$(du -sk "$CONTAINERD_ROOT" 2>/dev/null | cut -f1)
        [[ "$now" == "$prev" ]] && return 0
        prev=$now; sleep 3
    done
}

migrate_cleanup() {  # deletes the old containerd copies after migrate_store. From here, switching back means downloading again.
    local imgs=() snaps=() left before unpacked compressed pass n
    [[ -f "$CFG/store-migrated" ]] || { error "❌ No finished migrate-store on record here ($CFG/store-migrated). Nothing was changed."; return 1; }
    [[ "$(docker_store_type)" == classic ]] || { error "❌ Docker isn't on the classic image store, so the old copies are in use. Nothing was changed."; return 1; }
    have ctr || { error "❌ ctr (part of containerd) isn't installed. Nothing was changed."; return 1; }
    mapfile -t imgs < <(ctr -n moby images ls -q 2>/dev/null)
    read -r unpacked compressed < <(store_sizes_kb)
    info "Old containerd image store: ${#imgs[@]} image(s), about $(( (unpacked + compressed) / 1048576 ))GB"
    info "Only Docker's namespace (moby) is touched; your apps run on the classic store and are not affected."
    ask_word DELETE "Delete the old copies? Switching back to the containerd store would then need every image downloaded again." \
        || { error "Cancelled. Nothing was deleted."; return 1; }
    before=$(free_gb_at "$CONTAINERD_ROOT")
    (( ${#imgs[@]} > 0 )) && ctr -n moby images rm "${imgs[@]}" >/dev/null 2>&1
    # Snapshots are layered: a parent can only go after its children, so repeat until none are left
    for pass in $(seq 1 30); do
        mapfile -t snaps < <(ctr -n moby snapshots --snapshotter overlayfs ls 2>/dev/null | awk 'NR > 1 {print $1}')
        (( ${#snaps[@]} == 0 )) && break
        n=0
        for left in "${snaps[@]}"; do ctr -n moby snapshots --snapshotter overlayfs rm "$left" >/dev/null 2>&1 && n=$((n + 1)); done
        (( n == 0 )) && break
    done
    mapfile -t left < <(ctr -n moby content ls -q 2>/dev/null)
    (( ${#left[@]} > 0 )) && ctr -n moby content rm "${left[@]}" >/dev/null 2>&1
    rm -f "$CFG/store-migrated"
    settle_containerd
    log "✅ Old image copies deleted: ${before:-?}GB free before, $(free_gb_at "$CONTAINERD_ROOT")GB now (after $pass pass(es))."
    mapfile -t snaps < <(ctr -n moby snapshots --snapshotter overlayfs ls 2>/dev/null | awk 'NR > 1 {print $1}')
    (( ${#snaps[@]} == 0 )) || warn "⚠️ ${#snaps[@]} snapshot(s) are still referenced and were kept. See: sudo ctr -n moby snapshots ls"
}

apply_journal_cap() {  # cap the systemd journal; a crash-looping app can grow it by GBs
    [[ -n "$JOURNAL_MAX" ]] || return 0
    have systemctl || return 0
    local want
    want=$(printf '# Written by PatFixIt from JOURNAL_MAX in %s. Delete this file to undo.\n[Journal]\nSystemMaxUse=%s' "$ENV_FILE" "$JOURNAL_MAX")
    [[ -f "$JOURNALD_DROPIN" && "$(cat "$JOURNALD_DROPIN" 2>/dev/null)" == "$want" ]] && return 0
    if ! { mkdir -p "$(dirname "$JOURNALD_DROPIN")" && printf '%s\n' "$want" > "$JOURNALD_DROPIN"; }; then
        warn "⚠️ Could not write $JOURNALD_DROPIN — journal size left as it was"; return 0
    fi
    systemctl restart systemd-journald >/dev/null 2>&1 || true
    log "✅ System journal capped at $JOURNAL_MAX ($JOURNALD_DROPIN)"
}

need_docker() {
    have docker || die "Docker isn't installed yet. Run: sudo $0 install"
    docker info >/dev/null 2>&1 || die "❌ Docker is installed but its daemon isn't reachable (try: sudo systemctl start docker)"
    detect_compose || die "Docker Compose not found. Run: sudo $0 install"
}

# ========================= THERMAL GUARD =========================
thermal_guard() {  # pause on hot single-board computers (e.g. Raspberry Pi)
    local zone="/sys/class/thermal/thermal_zone0/temp" temp
    [[ -r "$zone" ]] || return 0
    temp=$(( $(cat "$zone" 2>/dev/null || echo 0) / 1000 ))
    if (( temp > 75 )); then
        warn "🔥 CPU at ${temp}°C — cooling down for 45s..."
        sleep 45
    fi
}

# ========================= PORTS =========================
port_in_use() {  # port_in_use PORT [tcp|udp] [BIND] -> does a listener on this host clash with BIND:PORT? (default: any protocol and address)
    ss -Htuln 2>/dev/null | awk -v p="$1" -v proto="${2:-}" -v bind="${3:-0.0.0.0}" '
        { addr = port = $5; sub(/.*:/, "", port); sub(/:[^:]*$/, "", addr); sub(/%.*/, "", addr) }
        port != p || (proto != "" && $1 != proto) { next }
        bind == "0.0.0.0" || addr == bind || addr == "0.0.0.0" || addr == "*" || addr == "[::]" { found = 1 }
        END { exit !found }'
}
port_reserved() { awk -F: -v p="$1" '$2 == p {found = 1} END {exit !found}' "$PORTS_FILE"; }

saved_port() { awk -F: -v n="$1" '$1 == n {print $2; exit}' "$PORTS_FILE"; }

app_holds_port() {  # app_holds_port NAME PORT PROTO -> is it the app's own running container that uses the port?
    local names
    names=$(docker ps --filter "publish=$2/$3" --format '{{.Names}}' 2>/dev/null) || return 0   # can't tell: leave the port alone
    grep -qxF "patfixit_$1" <<< "$names"
}

port_holder() {  # port_holder PORT PROTO -> who uses the port, for messages
    local who
    who=$(docker ps --filter "publish=$1/$2" --format '{{.Names}}' 2>/dev/null | xargs)
    [[ -n "$who" ]] && { echo "container $who"; return; }
    who=$(ss -Htulnp 2>/dev/null | awk -v p="$1" -v proto="$2" '
        $1 == proto && $5 ~ (":" p "$") && match($0, /\(\("[^"]+"/) { print substr($0, RSTART + 3, RLENGTH - 4); exit }')
    echo "${who:-another program}"
}

is_fixed_port() {  # is_fixed_port PORT -> kept free for the app that can only use this number
    local name
    [[ " ${APP_FIXED_PORTS[*]} " == *" $1/"* ]] && return 0
    for name in $FIXED_MAIN_APPS; do [[ "${APP_PORT[$name]}" == "$1" ]] && return 0; done
    return 1
}

fixed_port_bind() {  # fixed_port_bind NAME PORT -> address that fixed port listens on
    case "$1:$2" in
        "wazuh:$WAZUH_API_PORT") echo "$ADMIN_BIND" ;;
        nginx-proxy-manager:*)   echo "$PROXY_BIND" ;;
        *)                       app_bind "$1" ;;
    esac
}

check_fixed_ports() {  # check_fixed_ports NAME -> 1 if a port that can't move is used by something else
    local name=$1 spec port proto main rc=0 specs=()
    read -r -a specs <<< "${APP_FIXED_PORTS[$name]:-}"
    if [[ "$FIXED_MAIN_APPS" == *" $name "* ]]; then
        main=$(saved_port "$name"); specs+=("${main:-${APP_PORT[$name]}}/tcp")
    fi
    for spec in "${specs[@]}"; do
        port=${spec%/*}; proto=${spec#*/}
        port_in_use "$port" "$proto" "$(fixed_port_bind "$name" "$port")" || continue
        app_holds_port "$name" "$port" "$proto" && continue
        error "❌ $name needs port $port/$proto, which is used by $(port_holder "$port" "$proto")"
        rc=1
    done
    (( rc == 0 )) || error "   $name can't use another port, so nothing was changed. Free the port, then deploy again."
    return "$rc"
}

get_port() {  # get_port NAME BASE_PORT -> stable host port for this app; moves only when something else took it
    local name=$1 p=$2 existing
    existing=$(saved_port "$name")
    if [[ "$FIXED_MAIN_APPS" == *" $name "* ]]; then   # already checked by check_fixed_ports
        [[ -n "$existing" ]] || { existing=$p; echo "$name:$p" >> "$PORTS_FILE"; }
        echo "$existing"; return
    fi
    if [[ -n "$existing" ]]; then
        if ! port_in_use "$existing" tcp "$(app_bind "$name")" || app_holds_port "$name" "$existing" tcp; then
            echo "$existing"; return
        fi
    fi
    while port_in_use "$p" || port_reserved "$p" || is_fixed_port "$p"; do
        p=$((p + 1))
        (( p <= 65535 )) || { error "❌ No free port for $name (searched from $2)"; return 1; }
    done
    if [[ -n "$existing" ]]; then
        warn "⚠️ $name: port $existing is now used by $(port_holder "$existing" tcp) — moved to $p."
        warn "   Update bookmarks, dashboards and proxy hosts that use the old port."
        sed -i "s/^$name:.*/$name:$p/" "$PORTS_FILE"
    else
        echo "$name:$p" >> "$PORTS_FILE"
    fi
    echo "$p"
}

app_bind() {  # app_bind NAME -> address the app's port listens on
    if [[ "${APP_CAT[$1]:-}" == "databases" ]]; then echo "$DB_BIND"
    elif [[ "$ADMIN_APPS" == *" $1 "* ]]; then echo "$ADMIN_BIND"
    else echo "$BIND_ADDR"; fi
}

app_url() {  # app_url NAME PORT
    local name=$1 port=$2 bind
    [[ "$port" == "-" || -z "$port" ]] && { echo "(no web UI)"; return; }
    bind=$(app_bind "$name")
    case "${APP_CAT[$name]:-}" in
        databases) echo "$bind:$port" ;;
        *) if [[ "$bind" == "127.0.0.1" ]]; then echo "http://127.0.0.1:$port (this machine only — ssh -L $port:127.0.0.1:$port)"
           else echo "http://$SERVER_IP:$port"; fi ;;
    esac
}

record_app() {
    sed -i "/^$1 /d" "$APPS_FILE"
    echo "$1 $2" >> "$APPS_FILE"
}

deployed_apps() { awk 'NF {print $1}' "$APPS_FILE"; }
app_port_of() { awk -v n="$1" '$1 == n {print $2; exit}' "$APPS_FILE"; }

# ========================= DEPLOY =========================
service_limits() {  # memory limit and log rotation, the same for every service
    cat <<EOF
    deploy:
      resources:
        limits:
          memory: $MEM_LIMIT
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
EOF
}

immich_services() {  # immich_services BIND PORT DIR -> server + ML + Redis + Postgres, as in Immich's own compose file
    local bind=$1 port=$2 d=$3 pw
    pw=$(get_secret IMMICH_DB_PASSWORD 16)   # hex only, as Immich requires
    service immich "$(app_image immich)" "$NETWORK, immich_internal"
    echo "    ports:"; ports "$bind:$port:2283"
    echo "    environment:"
    env_line TZ "$TZ" DB_HOSTNAME immich-db DB_USERNAME postgres DB_PASSWORD "$pw" DB_DATABASE_NAME immich \
        REDIS_HOSTNAME immich-redis IMMICH_MACHINE_LEARNING_URL "http://immich-ml:3003"
    vols "$d/library:/data" "/etc/localtime:/etc/localtime:ro"
    # "started" is not "ready": without these conditions Immich races Postgres on a cold start and crashes once
    cat <<EOF
    depends_on:
      immich-db:
        condition: service_healthy
      immich-redis:
        condition: service_healthy
EOF
    service_limits
    service immich-ml "$(pinned immich "$IMMICH_ML_IMAGE")" immich_internal immich_ml
    echo "    environment:"; env_line TZ "$TZ"
    vols "$d/model-cache:/cache"
    service_limits
    service immich-redis "$IMMICH_REDIS_IMAGE" immich_internal immich_redis
    healthcheck "redis-cli ping | grep -q PONG || exit 1" 5s 30
    service_limits
    service immich-db "$IMMICH_DB_IMAGE" immich_internal immich_db
    echo "    shm_size: 128mb"
    healthcheck "pg_isready --username=postgres --dbname=immich || exit 1" 5s 60
    echo "    environment:"
    env_line POSTGRES_PASSWORD "$pw" POSTGRES_USER postgres POSTGRES_DB immich POSTGRES_INITDB_ARGS "--data-checksums"
    vols "$d/postgres:/var/lib/postgresql/data"
    service_limits
}

guacamole_services() {  # guacamole_services BIND PORT DIR -> web app + guacd + Postgres
    local bind=$1 port=$2 d=$3 pw
    pw=$(get_secret GUACAMOLE_DB_PASSWORD 16)
    service guacamole "$(app_image guacamole)" "$NETWORK, guacamole_internal"
    echo "    ports:"; ports "$bind:$port:8080"
    echo "    environment:"
    # WEBAPP_CONTEXT ROOT: serve at / instead of /guacamole. REMOTE_IP_VALVE: behind a proxy, block the visitor
    # who guesses passwords instead of the proxy (that would lock everyone out)
    env_line TZ "$TZ" WEBAPP_CONTEXT ROOT GUACD_HOSTNAME guacamole-guacd POSTGRESQL_HOSTNAME guacamole-db \
        POSTGRESQL_DATABASE guacamole POSTGRESQL_USERNAME guacamole POSTGRESQL_PASSWORD "$pw" REMOTE_IP_VALVE_ENABLED true
    cat <<EOF
    depends_on:
      guacamole-db:
        condition: service_healthy
      guacamole-guacd:
        condition: service_started
EOF
    service_limits
    # guacd has no login of its own, so only the web app can reach it
    service guacamole-guacd "$(pinned guacamole "$GUACD_IMAGE")" guacamole_internal guacamole_guacd
    echo "    environment:"; env_line TZ "$TZ"
    service_limits
    service guacamole-db "$GUACAMOLE_DB_IMAGE" guacamole_internal guacamole_db
    # Over TCP, which Postgres opens only after its first-time setup, and with a real table:
    # a setup that broke halfway must not count as healthy
    healthcheck "psql -h 127.0.0.1 -U guacamole -d guacamole -tAc 'SELECT count(*) FROM guacamole_user' || exit 1" 5s 60
    echo "    environment:"
    env_line POSTGRES_PASSWORD "$pw" POSTGRES_USER guacamole POSTGRES_DB guacamole
    vols "$d/postgres:/var/lib/postgresql/data" "$d/initdb:/docker-entrypoint-initdb.d:ro"
    service_limits
}

guacamole_init_db() {  # guacamole_init_db DIR -> writes the first-time database setup; an existing database is left alone
    local d=$1 file="$1/initdb/001-guacamole.sql" pw salt hash
    [[ -e "$d/postgres/PG_VERSION" ]] && return 0
    mkdir -p "$d/initdb"
    info "📦 Preparing Guacamole's database (downloads its image first)..."
    if ! docker run --rm --network none "$(app_image guacamole)" /opt/guacamole/bin/initdb.sh --postgresql > "$file.partial" 2>> "$LOG_FILE" \
        || ! grep -q 'CREATE TABLE guacamole_user ' "$file.partial" || ! grep -q "'guacadmin'" "$file.partial"; then
        rm -f "$file.partial"
        error "❌ Could not get Guacamole's database schema from its image — details in $LOG_FILE"
        return 1
    fi
    # Guacamole ships with guacadmin/guacadmin. Replace that password before the database ever starts.
    # Its format: SHA-256 of the password followed by the salt in uppercase hex.
    pw=$(get_secret GUACAMOLE_ADMIN_PASSWORD 16)
    salt=$(gen_secret 32); salt=${salt^^}
    hash=$(printf '%s%s' "$pw" "$salt" | sha256sum | cut -d' ' -f1)
    if ! [[ -n "$pw" && "$salt" =~ ^[0-9A-F]{64}$ && "$hash" =~ ^[0-9a-f]{64}$ ]]; then
        rm -f "$file.partial"; error "❌ Could not generate Guacamole's admin password"; return 1
    fi
    {
        echo "BEGIN;"
        cat "$file.partial"
        cat <<EOF

-- Added by PatFixIt: replaces the published default password
DO \$\$ BEGIN
    UPDATE guacamole_user
    SET password_hash = decode('$hash', 'hex'), password_salt = decode('$salt', 'hex'), password_date = CURRENT_TIMESTAMP
    WHERE entity_id = (SELECT entity_id FROM guacamole_entity WHERE name = 'guacadmin' AND type = 'USER');
    IF NOT FOUND THEN RAISE EXCEPTION 'guacadmin not found, default password not replaced'; END IF;
END \$\$;
COMMIT;
EOF
    } > "$file" || { rm -f "$file" "$file.partial"; error "❌ Could not write $file"; return 1; }
    rm -f "$file.partial"
    chmod 755 "$d/initdb"; chmod 644 "$file"   # read by the container's postgres user; holds only a salted hash of a random password
}

write_compose() {
    local name=$1 bind=$2 port=$3 dir=$4
    local internal=${APP_INTERNAL[$name]} image
    HOMARR_LEGACY=false; REPORT_ONLY=false
    if [[ "$AUTO_UPDATE" == true ]] && needs_backup "$name"; then REPORT_ONLY=true; fi
    if [[ "$name" == homarr ]] && homarr_is_legacy "$dir"; then
        HOMARR_LEGACY=true
        warn "⚠️ Keeping Homarr 0.x (archived): your dashboards are in its old format. To move to Homarr 1.x:"
        warn "   sudo $0 remove homarr && sudo mv $dir $dir-0.x && sudo $0 deploy homarr"
        warn "   then import $dir-0.x/configs in Homarr's setup screen."
        [[ "$SOCKET_PROXY" != true ]] || warn "   Until then it keeps the direct Docker socket: Homarr 0.x can't use a filtered one."
    fi
    image=$(app_image "$name")
    (
        umask 077   # compose files can contain generated passwords
        {
            echo "# Generated by PatFixIt $VERSION — redeploying the app overwrites this file."
            [[ -z "${APP_PINS[$name]:-}" ]] || echo "# Pinned: ${APP_PINS[$name]}"
            echo "# Your own changes go in docker-compose.override.yml next to it; Compose merges it in."
            echo "services:"
            case "$name" in
                immich)    immich_services "$bind" "$port" "$dir" ;;
                guacamole) guacamole_services "$bind" "$port" "$dir" ;;
                *)
                    service "$name" "$image" "$NETWORK"
                    if [[ "$port" != "-" ]]; then
                        echo "    ports:"; ports "$bind:$port:$internal"
                        case "$name" in
                            wazuh)    ports "$bind:1514:1514" "$ADMIN_BIND:$WAZUH_API_PORT:55000" ;;
                            nginx-proxy-manager) ports "$PROXY_BIND:80:80" "$PROXY_BIND:443:443" ;;
                            kuku-relay) ports "$bind:$port:$internal/udp" ;;
                        esac
                    fi
                    echo "    environment:"
                    env_line TZ "$TZ" PUID "$PUID" PGID "$PGID"
                    app_env "$name" "$port"
                    app_opts "$name" "$dir"
                    service_limits
                    if uses_socket_proxy "$name"; then socket_proxy_service "$name"; fi ;;
            esac
            if uses_socket_proxy "$name"; then printf '\nvolumes:\n  socket: {}\n'; fi
            printf '\nnetworks:\n  %s:\n    external: true\n' "$NETWORK"
            case "$name" in immich|guacamole) echo "  ${name}_internal: {}" ;; esac
        } > "$dir/docker-compose.yml"
    )
}

app_state() {  # app_state NAME -> running, unhealthy, restarting, exited, missing...
    local out
    out=$(docker inspect -f '{{.State.Status}}{{if .State.Health}} {{.State.Health.Status}}{{end}}' "patfixit_$1" 2>/dev/null) \
        || { echo missing; return; }
    case "$out" in
        "running unhealthy") echo unhealthy ;;
        "running starting")  echo starting ;;
        *)                   echo "${out%% *}" ;;
    esac
}

container_names() { docker ps -a --format '{{.Names}}' 2>/dev/null; }

app_helpers() {  # app_helpers NAME LIST -> the app's other containers in LIST (from container_names), without the prefix, e.g. immich_db
    sed -n "s/^patfixit_\($1_.*\)/\1/p" <<< "$2" | sort
}

down_containers() {  # -> "NAME STATE" for each deployed app, and each of its helper containers, that isn't up
    local name c state all paused; all=$(container_names); paused=$(paused_apps)
    for name in $(deployed_apps); do
        [[ $'\n'"$paused"$'\n' == *$'\n'"$name"$'\n'* ]] && continue   # a running backup starts it again in a moment
        for c in "$name" $(app_helpers "$name" "$all"); do
            state=$(app_state "$c")
            case "$state" in running|starting) ;; *) echo "$c $state" ;; esac
        done
    done
}

# Menus only use emoji that whiptail measures correctly; newer ones push the box border out of line
state_icon() { case "$1" in running) echo "✅" ;; starting) echo "⏳" ;; *) echo "🔴" ;; esac; }

stays_up() {  # stays_up NAME -> false if the container stops, restarts or turns unhealthy while watched
    local c="patfixit_$1" first now waited=0 limit=$STARTUP_WAIT health
    first=$(docker inspect -f '{{.RestartCount}}' "$c" 2>/dev/null) || return 1
    health=$(docker inspect -f '{{if .State.Health}}yes{{end}}' "$c" 2>/dev/null)
    [[ "$health" == yes ]] && limit=$((STARTUP_WAIT * 4))   # wait for the image's own healthcheck verdict
    while (( waited < limit )); do
        sleep 2; waited=$((waited + 2))
        now=$(docker inspect -f '{{.RestartCount}}' "$c" 2>/dev/null) || return 1
        [[ "$now" == "$first" ]] || return 1
        case "$(app_state "$1")" in
            restarting|exited|dead|missing|unhealthy) return 1 ;;
            running) if [[ "$health" == yes ]]; then return 0; fi ;;   # healthcheck passed
        esac
    done
    return 0   # stayed up for the whole watch
}

keep_edited_compose() {  # keep_edited_compose OLD NEW -> saves OLD if redeploying changed anything in it
    local old=$1 new=$2 saved
    if diff -q <(grep -v '^#' "$old") <(grep -v '^#' "$new") >/dev/null; then rm -f "$old"; return 0; fi
    saved="$new.bak-$(date +%F_%H%M%S)"
    mv "$old" "$saved"
    warn "⚠️ The compose file changed. Previous version, with any edits of yours: $saved"
    warn "   Put your own changes in $(dirname "$new")/docker-compose.override.yml — redeploys never touch it."
}

show_crash_log() { docker logs --tail 15 "patfixit_$1" 2>&1 | sed 's/^/    /' | log_lines; }

app_hint() {  # app_hint NAME -> a one-time setup step that can't be automated, shown right after the deploy
    case "$1" in
        filebrowser)
            warn "   ⚠️ File Browser was archived upstream on 2026-09-01: no more releases or security fixes."
            warn "      Keep it off the internet, or move to FileRise (files category): $0 deploy filerise" ;;
        yacht)
            warn "   ⚠️ Yacht is abandoned upstream (last release January 2023). Dockhand does the same job: $0 deploy dockhand" ;;
        wazuh)
            info "   ℹ️ Point agents at $SERVER_IP (ports 1514 and 1515). This is the manager only, without the"
            info "      indexer and dashboard, so alerts are kept in $DATA/wazuh/logs/alerts/. Filebeat inside"
            info "      the container logs connection errors because there is no indexer; that is expected."
            info "      API (this machine only): https://127.0.0.1:$WAZUH_API_PORT, user wazuh-wui, password in $CREDS_FILE" ;;
        nginx-proxy-manager)
            warn "   ⚠️ Open the admin page now: the first visitor creates the admin account."
            if [[ "$ADMIN_BIND" == 127.0.0.1 ]]; then
                info "      From your computer: ssh -L 8181:127.0.0.1:$(app_port_of "$1") ${REAL_USER}@$SERVER_IP, then http://127.0.0.1:8181"
            fi
            info "   ℹ️ Forward only ports 80 and 443 on your router, never the admin page."
            info "      Proxy hosts reach PatFixIt apps by container name and container port, e.g. patfixit_jellyfin and 8096." ;;
        guacamole)
            info "   ℹ️ First login: user guacadmin, password in $CREDS_FILE (GUACAMOLE_ADMIN_PASSWORD)."
            info "      It is set once, when the database is created. Changing it in Guacamole doesn't update that file."
            info "      Through a reverse proxy: forward to patfixit_guacamole port 8080, turn on websockets, and add an access list." ;;
        homarr)
            info "   ℹ️ Homarr can't know this server's address: when it asks for the \"Usual server address\", enter http://$SERVER_IP"
            info "      (otherwise apps imported from Docker get http://localhost URLs). Already imported? Edit each app's address."
            info "      The full list of your app addresses: $0 urls" ;;
        homepage)
            if uses_socket_proxy homepage && grep -qsE '^[^#]*/var/run/docker\.sock' "$DATA/homepage/config/docker.yaml"; then
                warn "   ⚠️ Homepage no longer gets the direct Docker socket. In $DATA/homepage/config/docker.yaml,"
                warn "      change /var/run/docker.sock to $APP_SOCKET, then: docker restart patfixit_homepage"
            fi ;;
        kuku-relay)
            info "   ℹ️ In the KuKu Remote app, add your own relay: $SERVER_IP, port $(app_port_of "$1")."
            info "      Its access key is KUKU_RELAY_KEY in $CREDS_FILE. The relay also writes it to its own log."
            warn "   ⚠️ Keep it on your network or a VPN: don't forward this port on your router." ;;
        duplicati)
            info "   ℹ️ Password: DUPLICATI_PASSWORD in $CREDS_FILE. It is set again on every start, so"
            info "      one changed in Duplicati's own settings doesn't last." ;;
    esac
}

# ========================= BACKUP BEFORE AN UPDATE =========================
# A new version can change an app's database so that the old version can't read it any more. Rolling back
# the image doesn't undo that; only a backup does. So before an app with data gets another image, there
# must be a backup of it from the last 24 hours that passes verify-backup. Otherwise one is made.
# These apps keep nothing worth restoring. Every other app needs the backup, so a new one is covered too.
NO_DATABASE_APPS=" it-tools dozzle glances homepage cadvisor watchtower filerise kuku-relay "
GATE_VERIFIED=""     # backup that passed verify-backup in this run
GATE_FAILED=false    # a new backup didn't help: don't try again for every app
BACKUP_MAX_AGE_MIN=1440

needs_backup() { [[ "$NO_DATABASE_APPS" != *" $1 "* ]]; }

app_has_data() {  # app_has_data NAME -> is there anything besides its compose files?
    [[ -n "$(find "$DATA/$1" -mindepth 1 -maxdepth 1 ! -name 'docker-compose*' -print -quit 2>/dev/null)" ]]
}

backup_covers() {  # backup_covers ARCHIVE NAME -> recent, and with a good copy of this app, going by its manifest
    local m="$1.manifest" name=$2
    [[ -f "$m" && -n "$(find "$1" -mmin "-$BACKUP_MAX_AGE_MIN" 2>/dev/null)" ]] || return 1
    grep -qxF "data=$name" "$m" || return 1
    if grep -qE "^(live=$name|dump_failed=patfixit_$name(_.*)?)\$" "$m"; then return 1; fi
    # The backup must say how these were copied. One from an older PatFixIt doesn't
    if [[ " $(consistent_apps) " == *" $name "* ]]; then grep -qE "^(consistent=$name |stopped=$name\$)" "$m"; fi
}

usable_backup() {  # usable_backup NAME -> name of the newest backup, if it covers the app (not verified yet)
    local newest; newest=$(list_backups | head -n 1)
    [[ -n "$newest" ]] && backup_covers "$BACKUP/$newest" "$1" && echo "$newest"
}

ensure_backup() {  # ensure_backup NAME -> 0 once there is a verified backup of the app from the last 24 hours; makes one if needed
    local name=$1 file
    file=$(usable_backup "$name")
    if [[ -n "$file" && "$file" == "$GATE_VERIFIED" ]]; then return 0; fi
    if [[ -n "$file" ]] && verify_backup "$file"; then
        GATE_VERIFIED=$file; info "💾 Using the backup $file for $name"; return 0
    fi
    [[ "$GATE_FAILED" == false ]] || return 1
    info "💾 $name has a database, so a backup is made before its version changes..."
    backup_now || warn "⚠️ The backup reported a problem; checking whether it can still be used"
    file=$(usable_backup "$name")
    if [[ -n "$file" ]] && verify_backup "$file"; then GATE_VERIFIED=$file; return 0; fi
    GATE_FAILED=true
    error "❌ No verified backup of $name from the last 24 hours, and a new one couldn't be made. See $LOG_FILE"
    return 1
}

compose_ref() { awk -v c="$2" '$1 == "image:" {i = $2} $1 == "container_name:" && $2 == c {print i; exit}' "$1"; }   # compose_ref FILE CONTAINER -> its image

next_ref() {  # next_ref CONTAINER RUNNING_REF NEW_FILE -> the image it gets from NEW_FILE; your override file goes first
    local ref override app=${1#patfixit_}
    override="$DATA/${app%%_*}/docker-compose.override.yml"   # helpers are named APP_helper
    ref=$(compose_ref "$3" "$1")
    if [[ -z "$ref" ]] || grep -qE '^[[:space:]]+image:' "$override" 2>/dev/null; then ref=$2; fi
    echo "$ref"
}

images_changed() {  # images_changed FILE SAVED... -> would any container get another image? Unknown counts as yes
    local file=$1 s cname ref img; shift
    (( $# > 0 )) || return 0
    for s in "$@"; do
        IFS='|' read -r cname ref img <<< "$s"
        [[ "$(docker image inspect -f '{{.Id}}' "$(next_ref "$cname" "$ref" "$file")" 2>/dev/null)" == "$img" ]] || return 0
    done
    return 1
}

keep_old_images() {  # keep_old_images SAVED... -> the pulled image must not go live at the next restart of the app
    local s cname ref img
    for s in "$@"; do IFS='|' read -r cname ref img <<< "$s"; docker tag "$img" "$ref" >/dev/null 2>&1 || true; done
}

redeploy_retired() {  # redeploy_retired NAME -> newest image, with the compose file it already has
    local name=$1 dir="$DATA/$1" port
    port=$(app_port_of "$name"); port=${port:-$(saved_port "$name")}
    info "🚀 Redeploying $name (no longer in the catalog, so its settings stay as they are)..."
    pull_images "$name" || warn "⚠️ Could not pull the image for $name — trying a cached copy"
    (cd "$dir" && "${COMPOSE[@]}" up -d >> "$LOG_FILE" 2>&1) || { error "❌ $name failed to start — details in $LOG_FILE"; return 1; }
    record_app "$name" "${port:--}"
    stays_up "$name" || { error "❌ $name started but keeps crashing. Its last log lines:"; show_crash_log "$name"; return 1; }
    log "✅ $name is running"
}

CHANGE_LOCKED=false
with_change_lock() {  # with_change_lock CMD... -> one run at a time deploys, updates, removes or restores. Fleet takes the same lock
    if [[ "$CHANGE_LOCKED" == true ]] || ! have flock; then "$@"; return; fi
    local rc
    if ! { exec 7>> "$LOCK_FILE"; } 2>/dev/null; then error "❌ Can't open $LOCK_FILE. Nothing was changed."; return 1; fi
    if ! flock -n 7; then
        exec 7>&-
        error "❌ Another PatFixIt run is changing apps on this machine ($(head -c 300 "$LOCK_FILE" 2>/dev/null | tr -cd '[:print:]')). Nothing was changed."
        error "   Try again when it has finished."
        return 1
    fi
    echo "PID $$ in $BASE, since $(date '+%F %T')" > "$LOCK_FILE"
    CHANGE_LOCKED=true
    "$@"; rc=$?
    CHANGE_LOCKED=false
    exec 7>&-   # a compose that still runs after a kill keeps the lock until it ends
    return "$rc"
}

PULL_EVERY=10   # seconds between two lines about a download

pull_images() (  # pull_images NAME -> downloads the images of the app, and says how far it is
    cd "$DATA/$1" || exit 1
    if [[ "${COMPOSE[0]}" == docker ]] && grep -q 'json' <<< "$(docker compose --help 2>/dev/null)"; then
        "${COMPOSE[@]}" --progress json pull 2>&1 | pull_progress "$1"
        exit "${PIPESTATUS[0]}"
    fi
    "${COMPOSE[@]}" pull -q >> "$LOG_FILE" 2>&1
)

pull_progress() {  # pull_progress NAME < what 'docker compose --progress json pull' says
    local line part="" id key bytes done_ rc last=$SECONDS heard=$SECONDS
    local -A got=() size_of=() over=()
    while true; do
        IFS= read -r -t "$(( PULL_EVERY > 0 ? PULL_EVERY : 1 ))" line; rc=$?
        if (( rc > 128 )); then part+=$line; line=""   # nothing new for a while, maybe half a line
        elif (( rc != 0 )) && [[ -z "$part$line" ]]; then break
        else line=$part$line; part=""; heard=$SECONDS; fi
        id=""; [[ "$line" =~ \"id\":\"([^\"]+)\" ]] && id=${BASH_REMATCH[1]}
        case "$line" in
            *'"error":true'*|*'"status":"Error"'*|*'"text":"Pulled"'*) printf '%s\n' "$line" >> "$LOG_FILE" ;;
            *'"text":"Pulling fs layer"'*) size_of[$id]=${size_of[$id]:-0} ;;
            *'"text":"Downloading"'*)
                [[ "$line" =~ \"current\":([0-9]+) ]] && got[$id]=${BASH_REMATCH[1]}
                [[ "$line" =~ \"total\":([0-9]+) ]] && size_of[$id]=${BASH_REMATCH[1]} ;;
            *'"text":"Download complete"'*|*'"text":"Pull complete"'*) got[$id]=${size_of[$id]:-0}; over[$id]=1 ;;
        esac
        (( SECONDS - last >= PULL_EVERY && ${#size_of[@]} > 0 )) || continue
        last=$SECONDS; bytes=0; done_=0
        for key in "${!size_of[@]}"; do bytes=$((bytes + ${got[$key]:-0})); done_=$((done_ + ${over[$key]:-0})); done
        line="⬇️ $1: $((bytes / 1000000)) MB downloaded, $done_ of ${#size_of[@]} parts done"
        (( SECONDS - heard < PULL_EVERY || rc <= 128 )) || line+=" (nothing new for $((SECONDS - heard)) seconds)"
        info "$line"
    done
}

made_elsewhere() {  # made_elsewhere CONTAINER -> its app folder when another PATFIXIT_HOME made it; 1 if not
    local dir; dir=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$1" 2>/dev/null) || return 1
    [[ "$dir" == /* && "$dir" != "$DATA"/* && ! "$(dirname "$dir")" -ef "$DATA" ]] && echo "$dir"
}

foreign_owner() {  # foreign_owner NAME -> "CONTAINER FOLDER" when another PATFIXIT_HOME made one of the app's containers; 1 if none
    local c dir
    for c in "$1" $(app_helpers "$1" "$(container_names)"); do
        if dir=$(made_elsewhere "patfixit_$c"); then echo "patfixit_$c $dir"; return 0; fi
    done
    return 1
}

not_foreign() {  # not_foreign NAME -> 1 with a message when the app belongs to another PATFIXIT_HOME
    local owner; owner=$(foreign_owner "$1") || return 0
    # Names are the same in every PATFIXIT_HOME: going on would replace that container and start with this folder's data
    error "❌ $1 was left alone: the container ${owner%% *} belongs to another PatFixIt folder, ${owner#* }"
    error "   To work on it there: sudo env PATFIXIT_HOME=$(dirname "$(dirname "${owner#* }")") $0 ...   More: docs/TROUBLESHOOTING.md"
    return 1
}

deploy_app() {
    local name=$1
    not_foreign "$name" || return 1
    if is_retired_app "$name"; then redeploy_retired "$name"; return; fi
    is_known_app "$name" || { error "❌ Unknown app: $name (see: $0 list)"; return 1; }
    pin_ok "$name" || return 1
    thermal_guard
    check_fixed_ports "$name" || return 1

    local dir="$DATA/$name" port="-" bind saved=() guarded=false
    if needs_backup "$name" && app_has_data "$name"; then guarded=true; fi
    bind=$(app_bind "$name")
    if [[ "${APP_INTERNAL[$name]}" != "-" ]]; then
        port=$(get_port "$name" "${APP_PORT[$name]}") || return 1
    fi

    mkdir -p "$dir"
    app_prepare_dirs "$name" "$dir"
    if [[ "$name" == guacamole ]]; then guacamole_init_db "$dir" || return 1; fi
    local file="$dir/docker-compose.yml"
    if [[ -f "$file" ]]; then mapfile -t saved < <(app_containers "$name"); cp -p "$file" "$file.previous"; fi
    write_compose "$name" "$bind" "$port" "$dir" || { error "❌ Could not write $file"; return 1; }

    info "🚀 Deploying $name..."
    if ! pull_images "$name"; then
        warn "⚠️ Could not pull the image for $name — trying a cached copy"
    fi
    if [[ "$guarded" == true ]] && images_changed "$file" "${saved[@]}" && ! ensure_backup "$name"; then
        [[ -f "$file.previous" ]] && mv "$file.previous" "$file"
        keep_old_images "${saved[@]}"
        error "❌ $name was left as it was: no change of version without a verified backup"
        return 1
    fi
    [[ -f "$file.previous" ]] && keep_edited_compose "$file.previous" "$file"
    if (cd "$dir" && "${COMPOSE[@]}" up -d >> "$LOG_FILE" 2>&1); then
        record_app "$name" "$port"
        drop_unused_proxy "$name"
        if ! stays_up "$name"; then
            error "❌ $name started but keeps crashing. Its last log lines:"
            show_crash_log "$name"
            return 1
        fi
        log "✅ $name → $(app_url "$name" "$port")"
        app_hint "$name"
        return 0
    fi
    error "❌ $name failed to start — details in $LOG_FILE"
    return 1
}

free_gb() {  # free_gb -> whole GB free on $BASE (empty if unknown)
    local kb; kb=$(free_kb "$BASE"); [[ -z "$kb" ]] || echo $((kb / 1048576))
}

deploy_free_gb() {  # -> "GB PATH": the fuller of $BASE and Docker's image store, where a deploy writes ("" if unknown)
    local root gb where best="" best_where=""
    if [[ "$(docker_store_type)" == containerd ]]; then root=$CONTAINERD_ROOT; else root=$DOCKER_ROOT; fi
    for where in "$BASE" "$root"; do
        if [[ "$where" == "$BASE" ]]; then gb=$(free_gb); else gb=$(free_gb_at "$where"); fi
        [[ "$gb" =~ ^[0-9]+$ ]] || continue
        if [[ -z "$best" ]] || (( gb < best )); then best=$gb; best_where=$where; fi
    done
    [[ -n "$best" ]] && echo "$best $best_where"
    return 0
}

image_download_kb() {  # image_download_kb IMAGE -> compressed KB of its layers for this CPU (empty if unknown)
    have_jq || return 0
    local arch json
    case "$(uname -m)" in
        x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; armv7l|armv6l) arch=arm ;; *) return 0 ;;
    esac
    json=$(timeout 30 docker manifest inspect -v "$1" 2>/dev/null) || return 0
    jq -r --arg a "$arch" '
        [ (if type == "array" then .[] else . end)
          | select((.Descriptor.platform.os // "linux") == "linux"
                   and (.Descriptor.platform.architecture // $a) == $a) ]
        | first // empty
        | [ (.OCIManifest // .SchemaV2Manifest).layers[]?.size ] | add // empty
        | . / 1024 | floor' <<< "$json" 2>/dev/null || true
}

deploy_need_gb() {  # deploy_need_gb NAME -> GB that must be free before deploying NAME
    local img kb factor
    if is_retired_app "$1"; then echo "$MIN_FREE_GB"; return 0; fi
    img=$(app_image "$1")
    # Already here: a pull only fetches changed layers, and the old version is removed right after
    if docker image inspect "$img" >/dev/null 2>&1; then echo "$MIN_FREE_GB"; return 0; fi
    kb=$(image_download_kb "$img")
    [[ "$kb" =~ ^[0-9]+$ ]] || { echo "$MIN_FREE_GB"; return 0; }   # size unknown: the plain minimum
    # Unpacked layers take about 2.5x the download; the containerd store also keeps the download itself
    if [[ "$(docker_store_type)" == containerd ]]; then factor=4; else factor=3; fi
    echo $(( kb * factor / 1048576 + MIN_FREE_GB + 1 ))
}

deploy_many() {  # deploy_many APP... ; returns 1 if any failed
    local name ok=0 failed=() n=0 apps total avail space where need
    check_app_names "$@" || return 1
    GATE_FAILED=false
    space=$(deploy_free_gb); avail=${space%% *}
    mapfile -t apps < <(with_needed_apps "$@")
    total=${#apps[@]}
    if [[ "$avail" =~ ^[0-9]+$ ]] && (( total >= 10 && avail < 40 )); then
        warn "⚠️ ${avail}GB free for $total apps. A fresh full stack downloads about 32GB of images; 40GB+ free is recommended."
        warn "   Redeploying apps whose images are already here needs much less. Deploying stops below 10GB free."
    fi
    for name in "${apps[@]}"; do
        n=$((n + 1))
        # Checked before every app, on $BASE and on Docker's image store: the menu opens on a full
        # disk so you can clean up, and a long run must stop before an image pull fills the disk
        space=$(deploy_free_gb); avail=${space%% *}; where=${space#* }
        if [[ "$avail" =~ ^[0-9]+$ ]] && (( avail < MIN_FREE_GB )); then
            if (( n == 1 )); then
                error "❌ Only ${avail}GB free on $where — at least ${MIN_FREE_GB}GB needed to deploy. Nothing was changed."
            else
                error "❌ Only ${avail}GB free on $where. Stopped before $name; not deployed: ${apps[*]:n-1}"
            fi
            error "   Free up space first: Maintenance → Clean up Docker, or: docker system df"
            failed+=("${apps[@]:n-1}")
            break
        fi
        # A big image can fill the disk on its own: skip it, smaller apps may still fit
        if [[ "$avail" =~ ^[0-9]+$ ]]; then
            need=$(deploy_need_gb "$name")
            if (( avail < need )); then
                error "❌ Skipped $name: its image needs about ${need}GB free (download, unpacked copy and the ${MIN_FREE_GB}GB margin); ${avail}GB free on $where"
                failed+=("$name")
                continue
            fi
        fi
        info "[$n/$total] $name"
        if deploy_app "$name"; then ok=$((ok + 1)); else failed+=("$name"); fi
        # A redeploy leaves the replaced image untagged: free it now, not at the end of a long run.
        # Rollback images are tagged, so they stay.
        docker image prune -f >/dev/null 2>&1 || true
    done
    echo >&2
    log "Done: ${ok}/${total} deployed"
    if [[ ${#failed[@]} -gt 0 ]]; then
        error "Failed: ${failed[*]}"
        return 1
    fi
}

remove_app() {  # remove_app NAME [purge]
    local name=$1 purge=${2:-} dir="$DATA/$1"
    is_managed_app "$name" || { error "❌ '$name' isn't deployed here (see: $0 status)"; return 1; }
    if ! not_foreign "$name"; then
        [[ "$purge" != purge ]] || return 1
        sed -i "/^$name /d" "$APPS_FILE"
        log "🗑️ $name is no longer listed here. Its container goes on running, and the data in $dir is kept"
        return 0
    fi
    if [[ -f "$dir/docker-compose.yml" ]]; then
        (cd "$dir" && "${COMPOSE[@]}" down >> "$LOG_FILE" 2>&1) || docker rm -f "patfixit_$name" >/dev/null 2>&1
    else
        docker rm -f "patfixit_$name" >/dev/null 2>&1
    fi
    sed -i "/^$name /d" "$APPS_FILE"
    if [[ "$purge" == "purge" ]]; then
        rm -rf "${DATA:?}/${name:?}" || { error "❌ Could not delete all of $dir"; return 1; }
        sed -i "/^$name:/d" "$PORTS_FILE"
        log "🗑️ Removed $name and deleted its data"
    else
        log "🗑️ Removed $name (data kept in $dir)"
    fi
}

remove_many() {  # remove_many "purge"|"" APP...
    local mode=$1 name rc=0; shift
    for name in "$@"; do is_managed_app "$name" || { error "❌ '$name' isn't deployed here — nothing was removed"; return 1; }; done
    for name in "$@"; do remove_app "$name" "$mode" || rc=1; done
    return "$rc"
}

compose_each() {  # compose_each ARGS... -> run compose in every deployed app's folder; 1 if any failed
    local name failed=()
    for name in $(deployed_apps); do
        [[ -f "$DATA/$name/docker-compose.yml" ]] || continue
        not_foreign "$name" || { failed+=("$name"); continue; }   # compose finds containers by the app's name, also those of another folder
        info "→ $name: ${COMPOSE[*]} $*"
        (cd "$DATA/$name" && "${COMPOSE[@]}" "$@" >> "$LOG_FILE" 2>&1) || { warn "⚠️ $name: '$*' failed"; failed+=("$name"); }
    done
    [[ ${#failed[@]} -eq 0 ]]
}

# Images an app ran before its last update are tagged here, so clean-ups keep them and a
# failed update can go back to them. One tag per container: each update replaces the last.
PREVIOUS_REPO="patfixit-previous"

app_containers() {  # app_containers NAME -> "container|image ref|image id" for each of the app's containers
    local id cname ref img
    while read -r id; do
        [[ -n "$id" ]] || continue
        cname=$(docker inspect -f '{{.Name}}' "$id" 2>/dev/null) || continue
        ref=$(docker inspect -f '{{.Config.Image}}' "$id" 2>/dev/null) || continue
        img=$(docker inspect -f '{{.Image}}' "$id" 2>/dev/null) || continue
        printf '%s|%s|%s\n' "${cname#/}" "$ref" "$img"
    done < <(cd "$DATA/$1" && "${COMPOSE[@]}" ps -aq 2>/dev/null)
}

rollback_app_images() {  # rollback_app_images NAME SAVED... -> 1 back on the previous images, 2 still broken
    local name=$1 s cname ref img; shift
    for s in "$@"; do
        IFS='|' read -r cname ref img <<< "$s"
        docker tag "$img" "$ref" >/dev/null 2>&1 || { error "   $cname: previous image $img is gone — can't roll back"; return 2; }
    done
    local up=(up -d --force-recreate)
    [[ "${COMPOSE[0]}" == docker ]] && up+=(--pull never)
    if (cd "$DATA/$name" && "${COMPOSE[@]}" "${up[@]}" >> "$LOG_FILE" 2>&1) && stays_up "$name"; then
        warn "⏪ $name is back on its previous image"; return 1
    fi
    error "❌ $name didn't come back after the rollback — check: docker logs patfixit_$name"
    return 2
}

update_app() {  # update_app NAME -> 0 updated or already current, 1 failed and rolled back, 2 broken, 3 not updated (pull failed), 4 not updated (no verified backup)
    local name=$1 dir="$DATA/$1" s cname ref img saved=() rc file="$DATA/$1/docker-compose.yml"
    [[ -f "$file" ]] || { warn "⚠️ $name: no compose file — skipped"; return 0; }
    not_foreign "$name" || return 3
    pin_ok "$name" || return 3
    mapfile -t saved < <(app_containers "$name")
    for s in "${saved[@]}"; do
        IFS='|' read -r cname ref img <<< "$s"
        docker tag "$img" "$PREVIOUS_REPO/${cname#patfixit_}:latest" >/dev/null 2>&1 || true
    done
    cp -p "$file" "$file.previous" || return 3
    apply_pin "$name" "$file" || { mv "$file.previous" "$file"; return 3; }
    if ! pull_images "$name"; then
        mv "$file.previous" "$file"
        warn "⚠️ $name: could not pull new images — left as it was${APP_PINS[$name]:+ (does version ${APP_PINS[$name]} exist?)}"; return 3
    fi
    if (( ${#saved[@]} > 0 )) && ! images_changed "$file" "${saved[@]}"; then
        rm -f -- "${file:?}.previous"; info "   $name: already up to date"; return 0
    fi
    if needs_backup "$name" && app_has_data "$name" && ! ensure_backup "$name"; then
        mv "$file.previous" "$file"; keep_old_images "${saved[@]}"; return 4
    fi

    info "🔄 Updating $name..."
    if (cd "$dir" && "${COMPOSE[@]}" up -d >> "$LOG_FILE" 2>&1) && stays_up "$name"; then
        rm -f -- "${file:?}.previous"; log "✅ $name updated"; return 0
    fi
    error "❌ $name failed after the update. Its last log lines:"
    show_crash_log "$name"
    mv "$file.previous" "$file"
    (( ${#saved[@]} > 0 )) || { error "   $name had no containers before the update, so there's nothing to roll back to"; return 2; }
    rollback_app_images "$name" "${saved[@]}"; rc=$?
    if needs_backup "$name" && [[ -n "$GATE_VERIFIED" ]]; then
        warn "   The new version may already have changed its database. If $name misbehaves: sudo $0 restore $GATE_VERIFIED"
        warn "   (that puts back every app as it was in that backup)"
    fi
    return "$rc"
}

remote_version() {  # remote_version IMAGE -> version label of the registry's image for this CPU (empty if it has none)
    have_jq || return 0
    local arch
    case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; armv7l|armv6l) arch=arm ;; *) return 0 ;; esac
    timeout 30 docker buildx imagetools inspect --format '{{json .Image}}' "$1" 2>/dev/null | jq -r --arg p "linux/$arch" '
        (if has("config") then . else (to_entries | map(select(.key | startswith($p))) | first // {} | .value) end)
        | .config.Labels["org.opencontainers.image.version"] // empty' 2>/dev/null || true
}

update_check() {  # update_check [APP...] -> what update would change. 0 nothing, 10 something, 1 can't tell for every app. Pulls and changes nothing
    local name s cname ref img new have_digests digest from to cur=0 newer=() unknown=() gated=() names=("$@") tmp file rc=0
    for name in "$@"; do [[ -n "$(app_port_of "$name")" ]] || { error "❌ '$name' isn't deployed here (see: $0 status)"; return 1; }; done
    docker buildx version >/dev/null 2>&1 || { error "❌ update --check needs docker buildx to ask the registry (Debian/Ubuntu: sudo apt install docker-buildx-plugin, or docker-buildx)"; return 1; }
    (( $# > 0 )) || mapfile -t names < <(deployed_apps)
    tmp=$(mktemp -d) || return 1
    echo "What update would change — $(hostname) — $(date '+%F %T')   (nothing is pulled or changed)"
    for name in "${names[@]}"; do
        file="$tmp/$name.yml"
        cp "$DATA/$name/docker-compose.yml" "$file" 2>/dev/null || { echo "  ?  $name: no compose file"; unknown+=("$name"); continue; }
        if ! pin_ok "$name" || ! apply_pin "$name" "$file"; then unknown+=("$name"); continue; fi
        while IFS= read -r s; do
            IFS='|' read -r cname ref img <<< "$s"
            new=$(next_ref "$cname" "$ref" "$file"); cname=${cname#patfixit_}
            digest=$(timeout 30 docker buildx imagetools inspect --format '{{.Manifest.Digest}}' "$new" 2>/dev/null | head -n 1)
            have_digests=$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$img" 2>/dev/null)
            if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then echo "  ?  $cname: the registry didn't answer for $new"; unknown+=("$cname"); continue; fi
            if grep -q "@$digest$" <<< "$have_digests"; then echo "  =  $cname: $new"; cur=$((cur + 1)); continue; fi
            from=$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}' "$img" 2>/dev/null); to=$(remote_version "$new")
            if [[ "$ref" == "$new" ]]; then echo "  ↑  $cname: newer image of $new${to:+ (${from:-?} → $to)}"
            else echo "  ↑  $cname: $ref → $new${APP_PINS[$name]:+ (pinned)}"; fi
            newer+=("$cname")
            if needs_backup "$name" && [[ " ${gated[*]:-} " != *" $name "* ]]; then gated+=("$name"); fi
        done < <(app_containers "$name")
    done
    rm -rf -- "${tmp:?}"
    echo
    echo "$cur up to date, ${#newer[@]} would change, ${#unknown[@]} unknown."
    for name in "${gated[@]}"; do
        s=$(usable_backup "$name") || s=""
        [[ -n "$s" ]] || { echo "A new backup would be made first (some apps are offline for a moment): ${gated[*]} need one from the last 24 hours."; break; }
    done
    if (( ${#gated[@]} > 0 )) && [[ -n "$s" ]]; then echo "The backup $s would be checked and used."; fi
    if (( ${#newer[@]} > 0 )); then rc=10; elif (( ${#unknown[@]} > 0 )); then rc=1; fi
    return "$rc"
}

update_containers() {  # update_containers [APP...] -> one app at a time (default: all): pull, back up if needed, recreate, watch, roll back on failure
    local name rc ok=0 rolled=() still_down=() skipped=() no_backup=() names=("$@")
    for name in "$@"; do [[ -n "$(app_port_of "$name")" ]] || { error "❌ '$name' isn't deployed here (see: $0 status). Nothing was updated."; return 1; }; done
    (( $# > 0 )) || mapfile -t names < <(deployed_apps)
    GATE_FAILED=false
    log "🔄 Updating apps one at a time. A failed update is rolled back to the previous image."
    for name in "${names[@]}"; do
        update_app "$name"; rc=$?
        case $rc in
            0) ok=$((ok + 1)) ;;
            1) rolled+=("$name") ;;
            3) skipped+=("$name") ;;
            4) no_backup+=("$name") ;;
            *) still_down+=("$name") ;;
        esac
    done
    # Only dangling images: the previous ones are tagged $PREVIOUS_REPO/* and kept
    docker image prune -f >/dev/null 2>&1 || true
    echo >&2
    log "Done: $ok app(s) up to date"
    [[ ${#rolled[@]} -eq 0 ]]  || warn "⏪ Rolled back (new image failed): ${rolled[*]}"
    [[ ${#skipped[@]} -eq 0 ]] || warn "⚠️ Not updated (pull failed, a wrong PIN_ setting, or it belongs to another PatFixIt folder): ${skipped[*]}"
    [[ ${#no_backup[@]} -eq 0 ]] || error "❌ Not updated without a verified backup: ${no_backup[*]}"
    [[ ${#still_down[@]} -eq 0 ]]  || error "❌ Not running after update and rollback: ${still_down[*]} — see $LOG_FILE"
    if [[ ${#rolled[@]} -gt 0 || ${#still_down[@]} -gt 0 || ${#no_backup[@]} -gt 0 ]]; then
        notify "update needs attention" "Rolled back: ${rolled[*]:-none}. Down after rollback: ${still_down[*]:-none}. Not updated, no backup: ${no_backup[*]:-none}. Log: $LOG_FILE" high \
            || warn "⚠️ The alert could not be sent to NOTIFY_URL"
    fi
    [[ ${#rolled[@]} -eq 0 && ${#skipped[@]} -eq 0 && ${#still_down[@]} -eq 0 && ${#no_backup[@]} -eq 0 ]]
}

update_os() {
    log "🔄 Updating system packages..."
    case "$(detect_pkg_manager)" in
        apt-get) apt-get update && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y ;;
        dnf)     dnf upgrade -y ;;
        yum)     yum update -y ;;
        pacman)  pacman -Syu --noconfirm ;;
        apk)     apk upgrade ;;
        zypper)  zypper --non-interactive update ;;
        *)       error "❌ No supported package manager"; return 1 ;;
    esac || { error "❌ System update failed"; return 1; }
    log "✅ System packages updated"
}

# ========================= BACKUPS =========================
backup_listing_ok() {  # backup_listing_ok [LISTING_FILE] -> a backup's file list has the folders data/, config/ and secrets/ (not just a link by that name)
    awk -F/ 'NF > 1 {seen[$1] = 1} END {exit !(seen["data"] && seen["config"] && seen["secrets"])}' "$@"
}

backup_is_valid() {  # backup_is_valid FILE -> reads the whole archive, checks all three folders are in it
    tar -tzf "$1" 2>> "$LOG_FILE" | backup_listing_ok
}

backup_checksum() {  # backup_checksum FILE -> 0 matches FILE.sha256, 1 doesn't, 2 no checksum file (made before 19.4.0)
    [[ -f "$1.sha256" ]] || return 2
    (cd "$(dirname "$1")" && sha256sum --status -c "$(basename "$1").sha256" 2>/dev/null)
}

# Checksum and manifest written next to each archive. Copied into the nightly script, so it
# uses nothing but its arguments.
write_backup_sidecars() {  # write_backup_sidecars ARCHIVE LISTING_FILE PATFIXIT_HOME VERSION [NOTES]
    local archive=$1 listing=$2 base=$3 version=$4 notes=${5:-} name dir
    name=$(basename "$archive"); dir=$(dirname "$archive")
    (cd "$dir" && sha256sum "$name" > "$name.sha256.partial" && mv "$name.sha256.partial" "$name.sha256") || return 1
    {
        echo "# PatFixIt backup manifest. Check the archive with: sha256sum -c $name.sha256"
        echo "archive=$name"
        echo "created=$(date '+%FT%T%z')"
        echo "host=$(hostname)"
        echo "patfixit_version=$version"
        echo "size_bytes=$(stat -c %s "$archive")"
        echo "sha256=$(cut -d' ' -f1 "$archive.sha256")"
        echo "entries=$(wc -l < "$listing")"
        awk 'NF {print "app=" $1 " port=" $2}' "$base/config/apps.map" 2>/dev/null
        awk -F/ '$1 == "data" && $3 == "dumps" && $4 != "" {print "dump=" $0}' "$listing"
        awk -F/ '$1 == "data" && $2 != "" && !seen[$2]++ {print "data=" $2}' "$listing"
        [[ -z "$notes" ]] || printf '%s\n' "$notes"
        docker ps -a --filter name=patfixit_ --format 'container={{.Names}} image={{.Image}} state={{.State}}' 2>/dev/null || true  # informational: Docker being down must not drop the manifest
    } > "$archive.manifest.partial" && mv "$archive.manifest.partial" "$archive.manifest"
}

backup_warnings() {  # backup_warnings ARCHIVE -> warns about what went wrong while it was made; 1 if nothing did
    local line found=1
    while IFS= read -r line; do
        case "$line" in
            dump_failed=*) warn "⚠️ The dump of ${line#*=} failed when this backup was made; a dump in it is older"; found=0 ;;
            live=*)        warn "⚠️ ${line#*=} was copied while it was running, so its database may be inconsistent"; found=0 ;;
        esac
    done < <(cat "$1.manifest" 2>/dev/null)
    return "$found"
}

find_backup() {  # find_backup FILE_OR_NAME -> full path
    if [[ -f "$1" ]]; then echo "$1"
    elif [[ -f "$BACKUP/$1" ]]; then echo "$BACKUP/$1"
    else error "Backup not found: $1"; return 1; fi
}

# Encrypted second copies: FILE.tar.gz.age or .gpg, with its own .sha256 and an encrypted manifest.
# They are decrypted to a root-only folder next to the backups, which is removed again.
DECRYPT_DIR=""; DECRYPTED=""
is_encrypted() { [[ "$1" == *.tar.gz.age || "$1" == *.tar.gz.gpg ]]; }
drop_decrypted() { [[ "$DECRYPT_DIR" == "$BACKUP"/.decrypt.* ]] && rm -rf -- "${DECRYPT_DIR:?}"; DECRYPT_DIR=""; }

decrypt_file() {  # decrypt_file FILE OUT KEY_FILE
    local ask=(--quiet)
    case "$1" in
        *.age) age -d -i "$3" -o "$2" "$1" ;;
        *.gpg) [[ -t 0 ]] || ask+=(--batch); gpg "${ask[@]}" --output "$2" --decrypt "$1" ;;
    esac
}

decrypt_backup() {  # decrypt_backup FILE KEY_FILE -> sets DECRYPTED; clean up with drop_decrypted. gpg takes the key from root's keyring
    local file=$1 key=$2 tool=${1##*.} manifest sum avail
    have "$tool" || { error "❌ $tool isn't installed, so this copy can't be decrypted"; return 1; }
    if [[ "$tool" == age && ! ( -f "$key" && -r "$key" ) ]]; then error "❌ Can't read the key file: ${key:-none given} (use: --identity KEY_FILE)"; return 1; fi
    avail=$(free_kb "$BACKUP")
    if [[ "$avail" =~ ^[0-9]+$ ]] && (( avail < $(stat -c %s "$file") / 1024 + 1024 )); then error "❌ Not enough free space in $BACKUP to decrypt the copy"; return 1; fi
    find "$BACKUP" -maxdepth 1 -type d -name '.decrypt.*' -mmin +60 -exec rm -rf {} + 2>/dev/null   # left by a killed run
    DECRYPT_DIR=$(mktemp -d "$BACKUP/.decrypt.XXXXXX") || return 1
    DECRYPTED="$DECRYPT_DIR/$(basename "${file%.*}")"
    if ! (umask 077; decrypt_file "$file" "$DECRYPTED" "$key"); then
        drop_decrypted; error "❌ Could not decrypt $file (wrong key, or a damaged copy)"; return 1
    fi
    manifest="${file%.*}.manifest.$tool"
    if [[ -f "$manifest" ]] && (umask 077; decrypt_file "$manifest" "$DECRYPTED.manifest" "$key"); then
        sum=$(sed -n 's/^sha256=//p' "$DECRYPTED.manifest")
        printf '%s  %s\n' "$sum" "$(basename "$DECRYPTED")" > "$DECRYPTED.sha256"
    else warn "⚠️ No readable $(basename "$manifest") next to it — checking the contents only"; fi
    log "🔓 Decrypted $(basename "$file")"
}

check_encrypted() {  # check_encrypted FILE -> 1 if the encrypted file doesn't match its checksum
    local rc=0
    backup_checksum "$1" || rc=$?
    case $rc in
        0) log "✅ Checksum matches $(basename "$1").sha256" ;;
        2) warn "⚠️ No checksum file next to $(basename "$1")" ;;
        *) error "❌ Checksum MISMATCH: the encrypted copy changed or is damaged since it was made: $1"; return 1 ;;
    esac
}

verify_encrypted() {  # verify_encrypted FILE KEY_FILE [--full]
    local file=$1 key=$2 rc=0; shift 2
    info "🔍 Checking $file ..."
    check_encrypted "$file" || return 1
    if [[ "$file" == *.age && -z "$key" ]]; then
        info "ℹ️ Decryption was not tested: add --identity KEY_FILE for that"; return 0
    fi
    trap 'drop_decrypted; exit 130' INT TERM HUP
    if decrypt_backup "$file" "$key"; then verify_backup "$DECRYPTED" "$@" || rc=1; else rc=1; fi
    drop_decrypted
    trap - INT TERM HUP
    return "$rc"
}

verify_backup() {  # verify_backup [FILE] [--full] [--identity KEY_FILE] -> newest backup by default; --full also unpacks it to a scratch folder
    local file="" full=false key="" listing tmp dump rc=0 n
    while (( $# > 0 )); do
        case "$1" in
            --full) full=true ;;
            --identity) key=${2:-}; [[ -n "$key" ]] || { error "❌ --identity needs a key file"; return 1; }; shift ;;
            -*) error "Unknown option: $1"; return 1 ;;
            *)  file=$1 ;;
        esac
        shift
    done
    if [[ -z "$file" ]]; then
        file=$(list_backups | head -n 1)
        [[ -n "$file" ]] || { error "No backups yet."; return 1; }
    fi
    file=$(find_backup "$file") || return 1
    if is_encrypted "$file"; then
        if [[ "$full" == true ]]; then verify_encrypted "$file" "$key" --full; else verify_encrypted "$file" "$key"; fi
        return
    fi
    info "🔍 Checking $file ..."

    backup_checksum "$file"; rc=$?
    case $rc in
        0) log "✅ Checksum matches $(basename "$file").sha256" ;;
        2) warn "⚠️ No checksum file (backups made before 19.4.0 have none) — checking the contents only" ;;
        *) error "❌ Checksum MISMATCH: the archive changed or is damaged since it was made: $file"; return 1 ;;
    esac

    listing=$(mktemp) || return 1
    if ! tar -tzf "$file" > "$listing" 2>> "$LOG_FILE" || ! backup_listing_ok "$listing"; then
        rm -f "$listing"; error "❌ Backup is damaged or incomplete: $file"; return 1
    fi
    n=$(wc -l < "$listing")

    # Database dumps must decompress: a dump is what you restore from if the raw files are inconsistent
    # Scratch space next to the backups (same disk, root-only); leftovers of an interrupted check are removed
    find "$BACKUP" -maxdepth 1 -type d -name '.verify.*' -mmin +60 -exec rm -rf {} + 2>/dev/null
    tmp=$(mktemp -d "$BACKUP/.verify.XXXXXX") || { rm -f "$listing"; return 1; }
    rc=0
    if grep -qE '^data/[^/]+/dumps/[^/]+$' "$listing"; then
        if tar -xzf "$file" -C "$tmp" --wildcards 'data/*/dumps/*' 2>> "$LOG_FILE"; then
            while IFS= read -r dump; do
                if [[ -s "$tmp/$dump" ]] && gzip -t "$tmp/$dump" 2>/dev/null; then log "✅ Dump readable: $dump"
                else error "❌ Dump damaged or empty: $dump"; rc=1; fi
            done < <(grep -E '^data/[^/]+/dumps/[^/]+\.gz$' "$listing")
        else
            error "❌ Could not unpack the database dumps"; rc=1
        fi
    fi

    if [[ "$full" == true && $rc -eq 0 ]]; then
        local need free
        need=$(( $(stat -c %s "$file") * 3 / 1024 )); free=$(free_kb "$BACKUP"); free=${free:-0}
        if (( free < need )); then
            error "❌ Not enough space for a test restore in $BACKUP: ~$((need / 1048576 + 1))GB needed, $((free / 1048576))GB free"
            rm -rf "${tmp:?}"; rm -f "$listing"; return 1
        fi
        info "📦 Test restore: unpacking all $n entries into a scratch folder (nothing live is touched)..."
        rm -rf "${tmp:?}"/data
        if tar --numeric-owner -xzf "$file" -C "$tmp" 2>> "$LOG_FILE" \
           && [[ -f "$tmp/config/apps.map" && -f "$tmp/secrets/credentials.env" ]]; then
            log "✅ Test restore unpacked cleanly ($(du -sh "$tmp" 2>/dev/null | cut -f1))"
        else
            error "❌ Test restore failed — see $LOG_FILE"; rc=1
        fi
    fi
    rm -rf "${tmp:?}"; rm -f "$listing"

    if (( rc == 0 )) && backup_warnings "$file"; then
        warn "⚠️ Backup is readable, but see the warning(s) above: $(basename "$file") ($n entries)"
    elif (( rc == 0 )); then log "✅ Backup is readable and complete: $(basename "$file") ($n entries)"
    else error "❌ Backup has problems: $file"; fi
    return "$rc"
}

# Database dumps, written next to each database's files before every backup, so a backup
# can be restored even if the live files were mid-write. Copied into the nightly script.
# shellcheck disable=SC2016  # the commands are expanded inside the database container, on purpose
dump_databases() {  # dump_databases DATA_DIR -> 1 if any running database failed to dump (names in DUMPS_FAILED)
    local data=$1 rc=0 c out
    DUMPS_FAILED=()
    running() { [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == true ]]; }
    dump() {  # dump CONTAINER FILE COMMAND
        local c=$1 file=$2; shift 2
        mkdir -p "$(dirname "$file")"
        if ( umask 077; docker exec "$c" sh -c "$*" | gzip > "$file.partial" ) && [[ -s "$file.partial" ]]; then
            mv "$file.partial" "$file"
        else
            rm -f "$file.partial"; echo "database dump FAILED: $c" >&2; DUMPS_FAILED+=("$c"); return 1
        fi
    }
    for c in postgres immich_db guacamole_db; do
        running "patfixit_$c" || continue
        out="$data/${c%%_db}/dumps/$c.sql.gz"
        dump "patfixit_$c" "$out" 'pg_dumpall -U "${POSTGRES_USER:-postgres}"' || rc=1
    done
    if running patfixit_mariadb; then
        dump patfixit_mariadb "$data/mariadb/dumps/mariadb.sql.gz" \
            'MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb-dump --all-databases --single-transaction -uroot' || rc=1
    fi
    if running patfixit_mongodb; then
        dump patfixit_mongodb "$data/mongodb/dumps/mongodb.archive.gz" \
            'mongodump --quiet --archive -u "$MONGO_INITDB_ROOT_USERNAME" -p "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin' || rc=1
    fi
    return $rc
}

# ------------------------- consistent copies -------------------------
# These apps keep a database inside their own folder, and copying that while it is being written can give
# a copy that doesn't open. Vaultwarden has a backup command and Nextcloud a maintenance mode; the others
# are stopped for as long as their copy takes. One app at a time. All of this goes into the nightly script
# too, so it uses only $BASE, $DATA, $BACKUP and the log functions.
#
# $BASE/.backup.paused lists the apps that are offline right now ("NAME METHOD"). If a backup is killed or
# the power fails, Docker doesn't start a stopped container again, so the next backup or health check does.
consistent_apps() { echo "vaultwarden nextcloud uptime-kuma homeassistant activepieces nginx-proxy-manager paperless homarr"; }
APP_SETTLE=5          # seconds to let Nextcloud finish requests that were under way
STAGE_DIR=""          # copies made while an app was offline; tar takes them instead of the live files
STAGE_EXCLUDES=(); STAGE_MEMBERS=(); BACKUP_NOTES=(); COPIED_LIVE=(); NOT_RESTARTED=(); DUMPS_FAILED=()

container_up() { [[ "$(docker inspect -f '{{.State.Running}}' "patfixit_$1" 2>/dev/null)" == true ]]; }
nextcloud_maintenance() { docker exec -u www-data patfixit_nextcloud php occ maintenance:mode "$@" 2>/dev/null; }

pause_app() {  # pause_app NAME METHOD -> takes the app offline; written down first, so it is never forgotten
    echo "$1 $2" >> "$BASE/.backup.paused" || return 1
    case "$2" in
        maintenance) nextcloud_maintenance --on >/dev/null && sleep "$APP_SETTLE" ;;
        stop)        docker stop -t 60 "patfixit_$1" >/dev/null 2>&1 && ! container_up "$1" ;;
    esac
}

resume_app() {  # resume_app NAME METHOD -> back online; 1 if it didn't come back
    case "$2" in
        maintenance) nextcloud_maintenance --off >/dev/null ;;
        stop)        docker start "patfixit_$1" >/dev/null 2>&1; container_up "$1" ;;
    esac || { error "❌ $1 did not start again after its backup copy. Check: docker logs patfixit_$1"; return 1; }
    sed -i "/^$1 /d" "$BASE/.backup.paused"
}

resume_all() {  # every app that is still written down as offline
    local name method list=()
    [[ -s "$BASE/.backup.paused" ]] || return 0
    mapfile -t list < "$BASE/.backup.paused"
    while read -r name method; do
        [[ "$name" =~ ^[a-z0-9-]+$ ]] || continue
        # An interrupted "docker stop" goes on in the background: let it finish, or it would undo the start
        if [[ "$method" == stop ]]; then docker stop -t 60 "patfixit_$name" >/dev/null 2>&1; fi
        if resume_app "$name" "$method"; then log "✅ $name is online again (an earlier backup was interrupted)"; fi
    done < <(printf '%s\n' "${list[@]}")
}

recover_paused() {  # outside a backup: brings back what an interrupted one left offline
    [[ -s "$BASE/.backup.paused" ]] && command -v flock >/dev/null 2>&1 || return 0
    ( flock -n 9 || exit 0; resume_all ) 9>> "$BASE/.backup.lock"
}

paused_apps() {  # apps that a backup, running right now, has taken offline
    [[ -s "$BASE/.backup.paused" ]] && command -v flock >/dev/null 2>&1 || return 0
    if ! ( flock -n 9 ) 9>> "$BASE/.backup.lock"; then cut -d' ' -f1 "$BASE/.backup.paused"; fi
}

backup_interrupted() {  # signal handler while a backup runs
    trap '' INT TERM HUP
    error "❌ Backup interrupted. Starting apps again..."
    resume_all
    drop_stage
    rm -f "$BACKUP"/patfixit_*.tar.gz.partial
    exit 130
}

drop_stage() { [[ "$STAGE_DIR" == "$BACKUP"/.stage.* ]] && rm -rf -- "${STAGE_DIR:?}"; STAGE_DIR=""; }

stage_kb() {  # extra space the copies of offline apps need
    local name kb total=0
    for name in $(consistent_apps); do
        container_up "$name" || continue
        kb=$(du -sk "$DATA/$name" 2>/dev/null | cut -f1); total=$((total + ${kb:-0}))
    done
    echo "$total"
}

stage_vaultwarden() {  # its backup command writes a new database file next to the live one; no downtime
    local dir="$DATA/vaultwarden/data" to="$STAGE_DIR/.stage/data/vaultwarden/data" before f new=""
    [[ -f "$dir/db.sqlite3" ]] || return 1
    before=$(find "$dir" -maxdepth 1 -name 'db_*.sqlite3')
    docker exec patfixit_vaultwarden /vaultwarden backup >/dev/null 2>&1 || return 1
    for f in "$dir"/db_*.sqlite3; do
        [[ -f "$f" && $'\n'"$before"$'\n' != *$'\n'"$f"$'\n'* ]] && new=$f
    done
    [[ -n "$new" && "$(head -c 15 "$new" | tr -d '\0')" == "SQLite format 3" ]] || return 1
    mkdir -p "$to" && chown --reference="$dir/db.sqlite3" "$new" && chmod --reference="$dir/db.sqlite3" "$new" \
        && mv -- "$new" "$to/db.sqlite3" || return 1
    for f in "" -wal -shm -journal; do STAGE_EXCLUDES+=("--exclude=data/vaultwarden/data/db.sqlite3$f"); done
    STAGE_MEMBERS+=(".stage/data/vaultwarden/data/db.sqlite3")
}

stage_app() {  # stage_app NAME METHOD -> offline, copy, online. 1 if the copy failed; the app is started either way
    local name=$1 method=$2 rc=0 t=$SECONDS conf="$STAGE_DIR/.stage/data/$1/html/config/config.php"
    if pause_app "$name" "$method"; then
        mkdir -p "$STAGE_DIR/.stage/data" && cp -a --reflink=auto "$DATA/$name" "$STAGE_DIR/.stage/data/" || rc=1
    else rc=1; fi
    resume_app "$name" "$method" || NOT_RESTARTED+=("$name")
    # The copied settings say "in maintenance mode"; restored like that, Nextcloud would stay closed
    if [[ "$method" == maintenance && $rc -eq 0 ]]; then sed -i "s/'maintenance' => true/'maintenance' => false/" "$conf" || rc=1; fi
    if (( rc != 0 )); then rm -rf -- "${STAGE_DIR:?}/.stage/data/$name"; return 1; fi
    STAGE_EXCLUDES+=("--exclude=data/$name"); STAGE_MEMBERS+=(".stage/data/$name")
    t=$((SECONDS - t))
    BACKUP_NOTES+=("consistent=$name method=$method downtime_s=$t")
    log "   $name: consistent copy, offline ${t}s"
}

stage_apps() {  # consistent copies of every running app in consistent_apps
    local name ok
    STAGE_EXCLUDES=(); STAGE_MEMBERS=(); BACKUP_NOTES=(); COPIED_LIVE=(); NOT_RESTARTED=()
    find "$BACKUP" -maxdepth 1 -type d -name '.stage.*' -mmin +60 -exec rm -rf {} + 2>/dev/null   # left by a killed backup
    STAGE_DIR=$(mktemp -d "$BACKUP/.stage.XXXXXX") || return 1
    for name in $(consistent_apps); do
        if ! container_up "$name"; then   # not running: nothing writes to its files
            [[ ! -d "$DATA/$name" ]] || BACKUP_NOTES+=("stopped=$name")
            continue
        fi
        ok=true
        case "$name" in
            vaultwarden)
                if stage_vaultwarden; then
                    BACKUP_NOTES+=("consistent=$name method=own-command downtime_s=0")
                    log "   $name: consistent copy by its own backup command, no downtime"
                else stage_app "$name" stop || ok=false; fi ;;
            nextcloud)
                case "$(nextcloud_maintenance)" in
                    *"currently enabled"*)  BACKUP_NOTES+=("consistent=$name method=already-in-maintenance downtime_s=0") ;;
                    *"currently disabled"*) stage_app "$name" maintenance || ok=false ;;
                    *)                      stage_app "$name" stop || ok=false ;;   # not set up yet, or occ doesn't work
                esac ;;
            *) stage_app "$name" stop || ok=false ;;
        esac
        [[ "$ok" == true ]] && continue
        warn "⚠️ $name: no consistent copy could be made, so it is copied while it runs"
        COPIED_LIVE+=("$name"); BACKUP_NOTES+=("live=$name")
    done
}

write_archive() {  # write_archive FILE -> tar's exit code; 1 = some files changed while being read (normal for running apps)
    local staged=()
    if (( ${#STAGE_MEMBERS[@]} > 0 )); then staged=(-C "$STAGE_DIR" "${STAGE_MEMBERS[@]}"); fi
    tar -czf "$1" --anchored --no-wildcards ${STAGE_EXCLUDES[@]+"${STAGE_EXCLUDES[@]}"} --transform 's,^\.stage/,,' \
        -C "$BASE" data config secrets ${staged[@]+"${staged[@]}"}
}

backup_notes() {  # the manifest lines about how this backup was made
    printf '%s\n' ${BACKUP_NOTES[@]+"${BACKUP_NOTES[@]}"} ${DUMPS_FAILED[@]+"${DUMPS_FAILED[@]/#/dump_failed=}"} | sed '/^$/d'
}

backup_space_ok() {  # enough free space in $BACKUP for an uncompressed copy of data+config+secrets?
    local need avail
    need=$(du -sk "$BASE/data" "$BASE/config" "$BASE/secrets" 2>/dev/null | awk '{s += $1} END {print s + 0}')
    need=$((need + $(stage_kb)))
    avail=$(free_kb "$BACKUP")
    [[ "$avail" =~ ^[0-9]+$ ]] || return 0   # can't tell: don't block the backup
    if (( avail < need + 102400 )); then
        error "❌ Not enough free space in $BACKUP: need about $((need / 1024)) MiB (+100 MiB spare), have $((avail / 1024)) MiB. Nothing was written."
        return 1
    fi
}

recipient_ok() {  # recipient_ok age|gpg RECIPIENT -> a public key that is safe to pass on. Never prints it: it could be a private one
    case "$1:$2" in
        *:AGE-SECRET-KEY-*|*:AGE-PLUGIN-*) error "❌ BACKUP_COPY_RECIPIENT holds a PRIVATE key. Take it out of the settings file, and use the public one (age-keygen -y KEY_FILE)"; return 1 ;;
        *:)    error "❌ BACKUP_COPY_ENCRYPT=$1 needs BACKUP_COPY_RECIPIENT, the public key to encrypt to"; return 1 ;;
        age:*) [[ "$2" =~ ^age1[a-z0-9]+$ ]] || { error "❌ BACKUP_COPY_RECIPIENT isn't an age public key (age1...)"; return 1; } ;;
        gpg:*) [[ "$2" =~ ^[A-Za-z0-9][A-Za-z0-9@._+-]+$ ]] || { error "❌ BACKUP_COPY_RECIPIENT isn't a gpg fingerprint or e-mail address"; return 1; } ;;
        *)     error "❌ BACKUP_COPY_ENCRYPT must be age or gpg"; return 1 ;;
    esac
}

encrypt_stream() {  # encrypt_stream age|gpg RECIPIENT: stdin -> stdout
    case "$1" in
        age) age -r "$2" ;;
        gpg) gpg --batch --quiet --trust-model always --compress-algo none -r "$2" --encrypt ;;
        *)   return 1 ;;
    esac
}

copy_backup_offsite() {  # copy_backup_offsite ARCHIVE -> (encrypted) copy + sidecars to $BACKUP_COPY_DIR, verified, never overwrites
    local src=$1 dest=${BACKUP_COPY_DIR:-} enc=${BACKUP_COPY_ENCRYPT:-} rcp=${BACKUP_COPY_RECIPIENT:-} base out ext srcsum dstsum need avail
    [[ -n "$dest" ]] || return 0
    base=$(basename "$src"); out=$base
    if [[ -n "$enc" ]]; then
        recipient_ok "$enc" "$rcp" || { error "   No second copy was made, not even a plain one"; return 1; }
        command -v "$enc" >/dev/null 2>&1 || { error "❌ $enc isn't installed, so no second copy was made (Debian/Ubuntu: sudo apt install $enc)"; return 1; }
        out="$base.$enc"
    fi
    [[ -d "$dest" && -w "$dest" ]] || { error "❌ Backup copy destination $dest is missing or not writable — is the share mounted?"; return 1; }
    [[ "$(cd "$dest" && pwd -P)" != "$(cd "$BACKUP" && pwd -P)" ]] || { error "❌ BACKUP_COPY_DIR is the same folder as the backups"; return 1; }
    if command -v mountpoint >/dev/null 2>&1 && ! mountpoint -q "$dest"; then
        warn "⚠️ $dest isn't a mount point. If it should be a NAS/USB share and it's unmounted, the copy lands on this disk."
    fi
    [[ ! -e "$dest/$out" ]] || { error "❌ $dest/$out already exists — refusing to overwrite it"; return 1; }
    need=$(( $(stat -c %s "$src") / 1024 + 1024 ))
    avail=$(free_kb "$dest")
    if [[ "$avail" =~ ^[0-9]+$ ]] && (( avail < need )); then
        error "❌ Not enough free space in $dest for the copy"; return 1
    fi
    if [[ -n "$enc" ]]; then   # the checksum is taken before the data reaches the share, and compared with what arrived
        srcsum=$(umask 077; encrypt_stream "$enc" "$rcp" < "$src" | tee "$dest/$out.partial" | sha256sum | cut -d' ' -f1) \
            || { rm -f -- "${dest:?}/${out:?}.partial"; error "❌ $enc could not encrypt the copy (is BACKUP_COPY_RECIPIENT right? For gpg, root's keyring needs that public key)"; return 1; }
    else
        (umask 077; cp -- "$src" "$dest/$out.partial") || { rm -f -- "${dest:?}/${out:?}.partial"; error "❌ Copy to $dest failed"; return 1; }
        srcsum=$(sha256sum "$src" | cut -d' ' -f1)
    fi
    dstsum=$(sha256sum "$dest/$out.partial" | cut -d' ' -f1)
    if [[ "$srcsum" != "$dstsum" ]]; then
        rm -f -- "${dest:?}/${out:?}.partial"; error "❌ Copy in $dest does not match the original (checksum) — removed it"; return 1
    fi
    mv -- "$dest/$out.partial" "$dest/$out" || { rm -f -- "${dest:?}/${out:?}.partial"; return 1; }
    if [[ -n "$enc" ]]; then   # the manifest names your apps, images and host, so it is encrypted too
        [[ ! -f "$src.manifest" ]] || (umask 077; encrypt_stream "$enc" "$rcp" < "$src.manifest" > "$dest/$base.manifest.$enc") \
            || { rm -f -- "${dest:?}/${base:?}.manifest.$enc"; warn "⚠️ The copy is fine, but its manifest couldn't be encrypted, so it was left out"; }
    else
        for ext in sha256 manifest; do
            [[ -f "$src.$ext" ]] && (umask 077; cp -- "$src.$ext" "$dest/$base.$ext")
        done
    fi
    [[ -f "$dest/$out.sha256" ]] || (umask 077; printf '%s  %s\n' "$srcsum" "$out" > "$dest/$out.sha256")
    # A share or folder can have default rights of its own that go over umask
    chmod 600 "$dest/$out" "$dest/$out.sha256" 2>/dev/null || true
    if [[ -n "$enc" ]]; then chmod 600 "$dest/$base.manifest.$enc" 2>/dev/null || true; else chmod 600 "$dest/$base.manifest" 2>/dev/null || true; fi
    log "📤 Copied${enc:+, encrypted with $enc,} and verified: $dest/$out"
    prune_backup_copies "$dest" "$out"
}

prune_backup_copies() {  # prune_backup_copies DIR NEWEST -> only with BACKUP_COPY_KEEP set: deletes older copies. Goes by the date in the name, as file dates on a share can be wrong
    local dir=$1 newest=$2 f side n=0
    [[ "${BACKUP_COPY_KEEP:-}" =~ ^[1-9][0-9]*$ ]] || return 0
    while IFS= read -r f; do
        [[ "$f" != "$newest" ]] || continue
        case "$f" in *.gz) side="$f.manifest" ;; *) side="${f%.*}.manifest.${f##*.}" ;; esac
        if rm -f -- "${dir:?}/${f:?}" "${dir:?}/${f:?}.sha256" "${dir:?}/${side:?}"; then n=$((n + 1)); else warn "⚠️ Could not delete the old copy $f"; fi
    done < <(find "$dir" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null \
        | grep -E '^patfixit_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}\.tar\.gz(\.age|\.gpg)?$' | LC_ALL=C sort -r | tail -n +$((BACKUP_COPY_KEEP + 1)))
    (( n == 0 )) || log "🧹 Deleted $n older second copies in $dir (BACKUP_COPY_KEEP=$BACKUP_COPY_KEEP)"
}

with_backup_lock() {  # with_backup_lock CMD... -> one backup or restore at a time: two would write the same dump files
    if ! have flock; then "$@"; return; fi
    # No subshell: a signal must reach the shell that starts the apps again, and the command must not end before that
    local rc
    exec 9> "$BASE/.backup.lock"
    if ! flock -n 9; then exec 9>&-; error "❌ Another backup or restore is running. Try again when it has finished."; return 1; fi
    "$@"; rc=$?
    exec 9>&-
    return "$rc"
}

backup_now() { with_backup_lock backup_guarded; }

backup_guarded() {  # an interrupted backup must not leave apps offline
    local rc
    trap backup_interrupted INT TERM HUP
    resume_all   # from an earlier backup that was killed
    backup_run; rc=$?
    drop_stage
    trap - INT TERM HUP
    return "$rc"
}

backup_run() {
    local archive rc listing copy_rc=0 part
    for part in data config secrets; do
        [[ ! -L "$BASE/$part" ]] || { error "❌ $BASE/$part is a symbolic link, so a backup would hold only the link, not your files. Move the whole folder with PATFIXIT_HOME, or use a mount."; return 1; }
    done
    backup_space_ok || return 1
    log "🗄️ Dumping databases..."
    dump_databases "$DATA" 2>> "$LOG_FILE" || warn "⚠️ A database dump failed — the backup has its raw files, and maybe an older dump. See $LOG_FILE"
    log "📸 Copying apps that keep their own database..."
    stage_apps || { error "❌ Can't write to $BACKUP"; return 1; }
    archive="$BACKUP/patfixit_$(date +%F_%H%M%S).tar.gz"
    log "💾 Creating backup (data, config, secrets)..."
    # Written as .partial and renamed once checked, so a bad backup never replaces a good one
    (umask 077; write_archive "$archive.partial" 2>> "$LOG_FILE")
    rc=$?
    drop_stage
    listing=$(mktemp) || return 1
    # tar exit code 1 = some files changed while being read (normal for running apps)
    if (( rc > 1 )) || ! tar -tzf "$archive.partial" > "$listing" 2>> "$LOG_FILE" \
       || ! backup_listing_ok "$listing" || ! mv "$archive.partial" "$archive"; then
        rm -f "$archive.partial" "$listing"
        error "❌ Backup failed, older backups were kept — see $LOG_FILE"
        return 1
    fi
    (umask 077; write_backup_sidecars "$archive" "$listing" "$BASE" "$VERSION" "$(backup_notes)") 2>> "$LOG_FILE" \
        || warn "⚠️ Backup is fine, but its checksum/manifest couldn't be written — see $LOG_FILE"
    rm -f "$listing"
    (( rc == 1 )) && info "ℹ️ Some files changed while being read (normal for running apps); databases are covered by their dumps or consistent copies."
    prune_backups "$KEEP_BACKUPS"
    log "✅ Backup created and checked: $archive ($(du -h "$archive" | cut -f1))"
    log "   Checksum: $archive.sha256   Manifest: $archive.manifest"
    copy_backup_offsite "$archive" || copy_rc=1
    (( ${#NOT_RESTARTED[@]} == 0 )) || error "❌ The backup is fine, but still offline: ${NOT_RESTARTED[*]}"
    (( copy_rc == 0 )) || error "❌ The local backup is fine, but copying it to $BACKUP_COPY_DIR failed"
    (( copy_rc == 0 && ${#NOT_RESTARTED[@]} == 0 ))
}

remove_backup_files() {  # remove_backup_files -> reads archive paths on stdin; deletes each with its checksum and manifest
    local f
    while IFS= read -r f; do
        [[ "$(basename "$f")" == patfixit_*.tar.gz ]] || continue
        rm -f -- "$f" "$f.sha256" "$f.manifest"
    done
}

prune_backups() {
    local keep=${1:-$KEEP_BACKUPS}
    [[ "$keep" =~ ^[1-9][0-9]*$ ]] || { error "Refusing to prune: keep count '$keep' must be 1 or more"; return 1; }
    find "$BACKUP" -maxdepth 1 -name 'patfixit_*.tar.gz' -printf '%T@ %p\n' 2>/dev/null \
        | sort -rn | tail -n +$((keep + 1)) | cut -d' ' -f2- | remove_backup_files
}

list_backups() {
    find "$BACKUP" -maxdepth 1 -name 'patfixit_*.tar.gz' -printf '%T@ %f\n' 2>/dev/null \
        | sort -rn | cut -d' ' -f2-
}

cron_path_line() {  # cron's PATH is only /usr/bin:/bin: a docker elsewhere would look like "no databases running"
    # shellcheck disable=SC2016  # expanded by the generated script, not here
    printf '%s\n' 'PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"'
}

nightly_backup_script() {
    cat <<EOF
#!/usr/bin/env bash
# Installed by PatFixIt $VERSION — nightly backup of $BASE
set -uo pipefail
umask 077
$(cron_path_line)
BASE="$BASE"
DATA="$DATA"
BACKUP="$BACKUP"
LOG_DIR="$LOG_DIR"; LOG_MAX_KB=$LOG_MAX_KB; LOG_KEEP=$LOG_KEEP
$(declare -f rotate_logs)
rotate_logs
KEEP=$KEEP_BACKUPS
ARCHIVE="\$BACKUP/patfixit_\$(date +%F_%H%M%S).tar.gz"
LISTING=\$(mktemp) || exit 1
trap 'rm -f "\$LISTING"; drop_stage' EXIT
NOTIFY_URL=$(printf '%q' "$NOTIFY_URL")
NOTIFY_TOKEN=$(printf '%q' "$NOTIFY_TOKEN")
$(declare -f notify)
fail() { rm -f "\$ARCHIVE.partial"; echo "\$(date '+%F %T') backup FAILED: \$1 (older backups kept)"; notify "nightly backup FAILED" "\$1. Older backups were kept." high; exit 1; }
$(declare -f dump_databases)
$(declare -f backup_listing_ok)
$(declare -f write_backup_sidecars)
$(declare -f remove_backup_files)
$(declare -f consistent_apps container_up nextcloud_maintenance pause_app resume_app resume_all backup_interrupted drop_stage stage_kb stage_vaultwarden stage_app stage_apps write_archive backup_notes)
APP_SETTLE=$APP_SETTLE; STAGE_DIR=""
STAGE_EXCLUDES=(); STAGE_MEMBERS=(); BACKUP_NOTES=(); COPIED_LIVE=(); NOT_RESTARTED=(); DUMPS_FAILED=()
BACKUP_COPY_DIR=$(printf '%q' "$BACKUP_COPY_DIR")
BACKUP_COPY_ENCRYPT=$(printf '%q' "$BACKUP_COPY_ENCRYPT")
BACKUP_COPY_RECIPIENT=$(printf '%q' "$BACKUP_COPY_RECIPIENT")
BACKUP_COPY_KEEP=$(printf '%q' "$BACKUP_COPY_KEEP")
log() { echo "\$(date '+%F %T') \$*"; }; warn() { log "\$@"; }; error() { log "\$@"; }
$(declare -f free_kb recipient_ok encrypt_stream copy_backup_offsite prune_backup_copies)
if command -v flock >/dev/null 2>&1; then
    exec 9> "\$BASE/.backup.lock"
    flock -w 3600 9 || fail "another backup or restore was still running after an hour"
fi
trap backup_interrupted INT TERM HUP
resume_all   # from an earlier backup that was killed
# About as much room as the newest backup took, plus the copies of offline apps; a full disk would stop the databases too
last=\$(find "\$BACKUP" -maxdepth 1 -name 'patfixit_*.tar.gz' -printf '%T@ %s\n' | sort -rn | awk 'NR == 1 {print int(\$2 / 1024)}')
avail=\$(free_kb "\$BACKUP"); stage=\$(stage_kb)
if [[ -n "\$last" && "\$avail" =~ ^[0-9]+\$ ]] && (( avail < last + last / 10 + 1024 + stage )); then
    fail "not enough free space in \$BACKUP: \$((avail / 1024)) MiB free, the newest backup is \$((last / 1024)) MiB, and copies of apps with their own database need \$((stage / 1024)) MiB"
fi
if ! dump_databases "\$BASE/data"; then
    echo "\$(date '+%F %T') WARNING: a database dump failed; raw files are still backed up, maybe with an older dump"
    notify "database dump FAILED" "The nightly backup has the raw database files, and maybe an older dump. See $LOG_DIR/backup.log" high
fi
stage_apps || fail "can't write to \$BACKUP"
write_archive "\$ARCHIVE.partial"
rc=\$?
drop_stage
if (( \${#COPIED_LIVE[@]} > 0 )); then
    notify "backup copy may be inconsistent" "Copied while running: \${COPIED_LIVE[*]}. See $LOG_DIR/backup.log" high
fi
if (( \${#NOT_RESTARTED[@]} > 0 )); then
    notify "app still offline after the backup" "\${NOT_RESTARTED[*]}. Check: docker logs patfixit_\${NOT_RESTARTED[0]}" high
fi
(( rc > 1 )) && fail "tar exit \$rc"
tar -tzf "\$ARCHIVE.partial" > "\$LISTING" && backup_listing_ok "\$LISTING" || fail "archive check"
mv "\$ARCHIVE.partial" "\$ARCHIVE" || fail "rename"
write_backup_sidecars "\$ARCHIVE" "\$LISTING" "\$BASE" "$VERSION" "\$(backup_notes)" || echo "\$(date '+%F %T') WARNING: checksum/manifest not written"
find "\$BACKUP" -maxdepth 1 -name 'patfixit_*.tar.gz' -printf '%T@ %p\n' | sort -rn \\
    | tail -n +\$((KEEP + 1)) | cut -d' ' -f2- | remove_backup_files
echo "\$(date '+%F %T') backup OK: \$ARCHIVE"
copy_backup_offsite "\$ARCHIVE" || { echo "\$(date '+%F %T') backup copy to \$BACKUP_COPY_DIR FAILED (local backup kept)"; notify "backup copy FAILED" "The local backup is fine, but copying it to \$BACKUP_COPY_DIR failed." high; exit 1; }
(( \${#NOT_RESTARTED[@]} == 0 ))
EOF
}

setup_automated_backups() {
    log "💾 Setting up nightly backups..."
    (umask 077; nightly_backup_script > /usr/local/bin/patfixit-backup) || { error "❌ Could not write /usr/local/bin/patfixit-backup"; return 1; }
    chmod 700 /usr/local/bin/patfixit-backup   # can hold NOTIFY_TOKEN

    # /etc/cron.d is idempotent — re-running this never adds duplicate jobs
    echo "0 2 * * * root /usr/local/bin/patfixit-backup >> $LOG_DIR/backup.log 2>&1" > /etc/cron.d/patfixit
    chmod 644 /etc/cron.d/patfixit
    have crontab || warn "⚠️ cron doesn't seem to be installed — install it so the nightly job runs"

    log "✅ Nightly backup at 02:00 (keeps $KEEP_BACKUPS). Log: $LOG_DIR/backup.log"
    with_change_lock deploy_app duplicati || true
}

restore_backup() {  # restore_backup FILE [--identity KEY_FILE] -> an encrypted copy is decrypted first
    local file key="" rc=0
    [[ "${2:-}" == --identity ]] && key=${3:-}
    file=$(find_backup "$1") || return 1
    if ! is_encrypted "$file"; then with_backup_lock restore_guarded "$file"; return; fi
    if [[ "$file" == *.age && -z "$key" ]]; then error "❌ This copy is encrypted. Add the private key: restore FILE --identity KEY_FILE. Nothing was changed."; return 1; fi
    check_encrypted "$file" || { error "Nothing was changed."; return 1; }
    trap 'drop_decrypted; exit 130' INT TERM HUP
    if decrypt_backup "$file" "$key"; then with_backup_lock restore_guarded "$DECRYPTED" || rc=1
    else error "Nothing was changed."; rc=1; fi
    drop_decrypted
    trap - INT TERM HUP
    return "$rc"
}

restore_undo() {  # restore_undo DIR -> puts the folders that were moved to DIR back in place
    local part rc=0
    for part in data config secrets; do
        [[ -e "$1/$part" ]] || continue   # was never moved: don't touch the live one
        if ! { rm -rf "${BASE:?}/$part" && mv "$1/$part" "$BASE/$part"; }; then error "❌ Could not put $part back — it is in $1"; rc=1; fi
    done
    rmdir "$1" 2>/dev/null
    return "$rc"
}

rebase_compose_paths() {  # a backup from another PATFIXIT_HOME: its compose files would mount folders that aren't here
    local f app old text n=0
    for f in "$DATA"/*/docker-compose.yml; do
        [[ -f "$f" ]] || continue
        app=$(basename "$(dirname "$f")")
        old=$(sed -nE "s|^ *- (/[^:]*)/data/$app/[^:]*:.*|\1|p" "$f" | sort -u)
        [[ -n "$old" && "$old" != *$'\n'* && "$old" != "$BASE" ]] || continue
        text=$(<"$f"); text=${text//"- $old/"/"- $BASE/"}
        printf '%s\n' "$text" > "$f" || { error "❌ Could not update the paths in $f"; return 1; }
        n=$((n + 1))
        if grep -qF "$old/" "${f%.yml}.override.yml" 2>/dev/null; then warn "⚠️ ${f%.yml}.override.yml still points to $old — edit it yourself"; fi
    done
    (( n == 0 )) || info "ℹ️ This backup comes from another folder: updated the paths of $n app(s) to $BASE"
}

# How far a restore got, for when Ctrl-C or a lost SSH session stops it: "" nothing changed yet,
# "changing" apps are stopped or folders are being replaced, "starting" the restored data is complete
RESTORE_PHASE=""; RESTORE_OLD=""

restore_rollback() {  # restore_rollback PROBLEM -> the previous data back in place, and the apps started
    error "❌ $1 — putting the previous data back and starting the apps"
    [[ -z "$RESTORE_OLD" ]] || restore_undo "$RESTORE_OLD"
    compose_each up -d
}

restore_interrupted() {  # signal handler while a restore runs
    trap '' INT TERM HUP
    case "$RESTORE_PHASE" in
        changing) restore_rollback "Restore interrupted" ;;
        starting)
            error "❌ Interrupted while starting the apps. The data was restored; previous data is in $RESTORE_OLD"
            error "   Start the rest: Maintenance → Start all apps" ;;
        *)  error "❌ Restore interrupted. Nothing was changed." ;;
    esac
    drop_decrypted
    exit 130
}

restore_guarded() {  # restore_guarded FILE -> an interrupted restore must not leave half the data and stopped apps
    local rc
    RESTORE_PHASE=""; RESTORE_OLD=""
    trap restore_interrupted INT TERM HUP
    restore_run "$1"; rc=$?
    trap - INT TERM HUP
    return "$rc"
}

restore_run() {
    local file old need avail running part name before=() missing=()
    file=$(find_backup "$1") || return 1
    file=$(realpath -- "$file")
    verify_backup "$file" || { error "Nothing was changed."; return 1; }
    for name in $(deployed_apps); do not_foreign "$name" || missing+=("$name"); done
    if (( ${#missing[@]} > 0 )); then error "❌ Can't restore while these apps belong to another PatFixIt folder: ${missing[*]}. Nothing was changed."; return 1; fi
    old="$BASE/pre-restore_$(date +%F_%H%M%S)"

    # The current data stays next to the restored data, so both have to fit
    need=$(tar --numeric-owner -tvzf "$file" 2>/dev/null | awk '{s += $3} END {printf "%d", s / 1024}')
    avail=$(free_kb "$BASE")
    if [[ "$avail" =~ ^[0-9]+$ ]] && (( avail < need + 102400 )); then
        error "❌ Not enough free space in $BASE: the backup unpacks to $((need / 1024)) MiB (+100 MiB spare), $((avail / 1024)) MiB free. Nothing was changed."
        return 1
    fi

    mapfile -t before < <(deployed_apps)
    RESTORE_PHASE=changing
    log "🛑 Stopping apps..."
    compose_each stop
    # A container that keeps running would go on using the old folder after the move
    running=$(docker ps --filter name=^patfixit_ --format '{{.Names}}' 2>/dev/null) || running="(can't list containers)"
    if [[ -n "$running" ]]; then
        error "❌ Some containers are still running: $(xargs <<< "$running"). No data was changed; starting the apps again."
        compose_each start
        return 1
    fi
    log "📦 Moving current data to $old ..."
    mkdir -p "$old" || { restore_rollback "Could not create $old"; return 1; }
    RESTORE_OLD=$old
    for part in data config secrets; do
        [[ -e "$BASE/$part" ]] || continue
        mv "$BASE/$part" "$old/" || { restore_rollback "Could not move $BASE/$part (is it a mount point?)"; return 1; }
    done
    tar --numeric-owner -xzf "$file" -C "$BASE" || { restore_rollback "Restore failed: the backup could not be unpacked"; return 1; }
    # Apps must not start with paths that couldn't be updated: they would begin with empty folders somewhere else
    rebase_compose_paths || { restore_rollback "Restore failed: the paths in a compose file could not be updated"; return 1; }
    RESTORE_PHASE=starting
    for name in ${before[@]+"${before[@]}"}; do [[ -n "$(app_port_of "$name")" ]] || missing+=("$name"); done
    if (( ${#missing[@]} > 0 )); then
        warn "⚠️ Not in this backup, so now stopped and no longer listed: ${missing[*]}"
        warn "   Their data is in $old/data/ and their passwords in $old/secrets/. Getting one back: docs/BACKUP-RESTORE.md"
    fi
    ensure_network || warn "⚠️ Could not create the Docker network $NETWORK"
    log "🚀 Starting apps..."
    if ! compose_each up -d; then
        warn "⚠️ Data was restored, but some apps didn't start — check: sudo $0 status"
        warn "   Previous data is in $old"
        return 1
    fi
    for name in $(deployed_apps); do drop_unused_proxy "$name"; done   # a backup from before the proxies
    log "✅ Restored $(basename "$file"). Previous data kept in $old"
}

# ========================= REPORTS =========================
status_report() {
    local name port state
    echo "PatFixIt $VERSION — $(hostname) — $SERVER_IP ($NETWORK_TYPE)"
    echo
    printf '%-20s %-11s %s\n' "APP" "STATE" "URL"
    printf '%-20s %-11s %s\n' "---" "-----" "---"
    while read -r name port; do
        [[ -z "$name" ]] && continue
        state=$(app_state "$name")
        printf '%-20s %-11s %s\n' "$name" "$state" "$(app_url "$name" "$port")"
    done < "$APPS_FILE"
    [[ -s "$APPS_FILE" ]] || echo "(no apps deployed yet)"
}

inventory_report() {  # inventory_report [--tsv] -> every container on this host, read-only
    local tsv=false ids name state health project restarts image wdir version imgid managed n=0 ours=0
    [[ "${1:-}" == --tsv ]] && tsv=true
    mapfile -t ids < <(docker ps -aq 2>/dev/null)
    if [[ "$tsv" == true ]]; then
        printf 'container\tstate\thealth\tcompose_project\trestarts\timage\tmanaged\tworking_dir\tversion\timage_id\n'
    else
        echo "Docker inventory — $(hostname) — $(date '+%F %T')   (read-only)"
        echo
        printf '%-26s %-10s %-9s %-18s %-4s %-3s %-12s %s\n' CONTAINER STATE HEALTH PROJECT RST PF VERSION IMAGE
    fi
    [[ ${#ids[@]} -gt 0 ]] || { [[ "$tsv" == true ]] || echo "(no containers)"; return 0; }
    while IFS='|' read -r name state health project restarts image wdir version imgid; do
        name=${name#/}; [[ "$project" == "<no value>" || -z "$project" ]] && project=-
        [[ "$wdir" == "<no value>" ]] && wdir=""
        [[ "$version" == "<no value>" || -z "$version" ]] && version=-   # only set if the image publisher added the OCI label
        imgid=${imgid#sha256:}; imgid=${imgid:0:12}
        managed=no
        [[ "$name" == patfixit_* && "$wdir" == "$DATA"/* ]] && { managed=yes; ours=$((ours + 1)); }
        n=$((n + 1))
        if [[ "$tsv" == true ]]; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$state" "$health" "$project" "$restarts" "$image" "$managed" "${wdir:--}" "$version" "${imgid:--}"
        else
            printf '%-26s %-10s %-9s %-18s %-4s %-3s %-12s %s\n' "${name:0:26}" "$state" "$health" "${project:0:18}" "$restarts" "${managed:0:1}" "${version:0:12}" "$image"
        fi
    done < <(docker inspect -f '{{.Name}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}|{{index .Config.Labels "com.docker.compose.project"}}|{{.RestartCount}}|{{.Config.Image}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}|{{index .Config.Labels "org.opencontainers.image.version"}}|{{.Image}}' "${ids[@]}" 2>/dev/null | sort)
    [[ "$tsv" == true ]] && return 0
    echo
    echo "$n containers: $ours managed by PatFixIt (PF=y), $((n - ours)) not."
    echo "Images: $(docker images -q 2>/dev/null | sort -u | wc -l)   Volumes: $(docker volume ls -q 2>/dev/null | wc -l) ($(docker volume ls -qf dangling=true 2>/dev/null | wc -l) not used by any container — not removed by PatFixIt)"
}

# Images no container (running or stopped) uses, except the ones kept for rollbacks
cleanup_candidates() {  # -> "IMAGE_ID REF" lines; REF is <none> for untagged images
    local -A used=() keep=()
    local id ref out cids=()
    # Fail closed: if the in-use list can't be read, every image would look unused
    out=$(docker ps -aq 2>/dev/null) || { error "❌ Can't list containers — nothing will be removed"; return 1; }
    [[ -n "$out" ]] && mapfile -t cids <<< "$out"
    if [[ ${#cids[@]} -gt 0 ]]; then
        out=$(docker inspect -f '{{.Image}}' "${cids[@]}" 2>/dev/null) || { error "❌ Can't read which images containers use — nothing will be removed"; return 1; }
        while read -r id; do [[ -n "$id" ]] && used[$id]=1; done <<< "$out"
    fi
    while read -r id ref; do
        case "$ref" in "$PREVIOUS_REPO"/*|patfixit-rollback/*) keep[$id]=1 ;; esac
    done < <(docker images --no-trunc --format '{{.ID}} {{.Repository}}:{{.Tag}}' 2>/dev/null)
    while read -r id ref; do
        [[ -n "$id" && -z "${used[$id]:-}" && -z "${keep[$id]:-}" ]] || continue
        [[ "$ref" == "<none>:<none>" ]] && ref="<none>"
        echo "$id $ref"
    done < <(docker images --no-trunc --format '{{.ID}} {{.Repository}}:{{.Tag}}' 2>/dev/null)
}

cleanup_docker() {  # cleanup_docker [--dry-run] -> removes unused images and build cache; never containers, volumes or networks
    local dry=false lines id ref removed=0 not_removed=0
    [[ "${1:-}" == --dry-run ]] && dry=true
    local out; out=$(cleanup_candidates) || return 1
    lines=(); [[ -n "$out" ]] && mapfile -t lines <<< "$out"
    if [[ ${#lines[@]} -eq 0 ]]; then log "✅ No unused images to remove"
    else
        info "Unused images (not used by any container; rollback images are kept):"
        printf '   %s\n' "${lines[@]#* }" >&2
    fi
    if [[ "$dry" == true ]]; then info "ℹ️ Dry run: nothing was removed"; return 0; fi
    for ref in "${lines[@]}"; do
        id=${ref%% *}; ref=${ref#* }
        # Untagged images go by ID; tagged ones by name, so an ID with several names loses only these
        if [[ "$ref" == "<none>" ]]; then docker rmi "$id" >/dev/null 2>&1 || { not_removed=$((not_removed + 1)); continue; }
        else docker rmi "$ref" >/dev/null 2>&1 || { not_removed=$((not_removed + 1)); continue; }; fi
        removed=$((removed + 1))
    done
    docker builder prune -f >/dev/null 2>&1 || true
    log "✅ Removed $removed unused image(s) and the build cache. Containers, volumes and networks were not touched."
    (( not_removed == 0 )) || warn "⚠️ $not_removed image(s) couldn't be removed (still referenced); see: docker images"
}

list_catalog() {
    local name
    printf '%-20s %-14s %-6s %s\n' "APP" "CATEGORY" "PORT" "DESCRIPTION"
    for name in "${APP_ORDER[@]}"; do
        printf '%-20s %-14s %-6s %s\n' "$name" "${APP_CAT[$name]}" "${APP_PORT[$name]}" "${APP_DESC[$name]}"
    done
}

system_overview() {
    echo "=== System ==="
    echo "Hostname : $(hostname)"
    echo "IP       : $SERVER_IP ($NETWORK_TYPE)"
    echo "Uptime   : $(uptime -p 2>/dev/null)"
    echo "Load     : $(awk '{print $1, $2, $3}' /proc/loadavg 2>/dev/null)"
    free -h | awk '/^Mem:/ {print "Memory   : " $3 " used / " $2}'
    df -h "$BASE" | awk 'NR==2 {print "Disk     : " $3 " used / " $2 " (" $5 ")"}'
    if [[ -r /sys/class/thermal/thermal_zone0/temp ]]; then
        echo "CPU temp : $(( $(cat /sys/class/thermal/thermal_zone0/temp) / 1000 ))°C"
    fi
    echo
    echo "=== Docker ==="
    echo "Containers: $(docker ps -q | wc -l) running / $(docker ps -aq | wc -l) total"
    echo "Images    : $(docker images -q | wc -l)"
    echo
    echo "=== PatFixIt ==="
    echo "Apps deployed : $(deployed_apps | wc -l)"
    echo "Bind address  : $BIND_ADDR   (databases: $DB_BIND)"
    echo "Data folder   : $BASE"
}

# ========================= ALERTS =========================
notify() {  # notify TITLE MESSAGE [PRIORITY] -> push to NOTIFY_URL (ntfy). 0 = sent or alerts off, 1 = sending failed
    [[ -n "${NOTIFY_URL:-}" ]] || return 0
    local host; host=$(hostname -s 2>/dev/null | tr -cd 'A-Za-z0-9.-')
    # The token goes through curl's config on stdin, so it never shows up in the process list
    printf '%s\n' ${NOTIFY_TOKEN:+"header = \"Authorization: Bearer $NOTIFY_TOKEN\""} \
        | curl -fsS -m 15 --retry 2 --retry-delay 2 --retry-connrefused -o /dev/null -K - \
            -H "Title: PatFixIt ${host:-server}: $1" -H "Priority: ${3:-high}" -H "Tags: patfixit" \
            --data-binary "$2" "$NOTIFY_URL"
}

notify_target() {  # NOTIFY_URL without its last part: on ntfy.sh, whoever knows the topic can read the alerts
    echo "${NOTIFY_URL%/*}/…"
}

health_problems() {  # one line per problem (container not running, disk low). Lines stay the same while nothing changes
    local disk
    down_containers | sed 's/ / is /'
    disk=$(free_gb)
    (( ${disk:-0} > 10 )) || echo "disk: 10GB or less free in $BASE"
}

health_notify() {  # alerts only when the set of problems changes. Exit 1 while there are problems
    local now prev sent=true state="$CFG/health.state"
    recover_paused
    now=$(health_problems)
    prev=$(cat "$state" 2>/dev/null || true)
    if [[ "$now" != "$prev" ]]; then
        if [[ -n "$now" ]]; then
            echo "$(date '+%F %T') PROBLEM: ${now//$'\n'/; }"
            notify "health problem" "$now" high || sent=false
        else
            echo "$(date '+%F %T') all clear"
            notify "all clear" "Every app is running again and the disk has room." default || sent=false
        fi
        # Remembered only once the alert is out, so one that failed is sent at the next check
        if [[ "$sent" == true ]]; then printf '%s' "$now" > "$state.new" && mv "$state.new" "$state"
        else echo "$(date '+%F %T') alert could not be sent to NOTIFY_URL; trying again at the next check"; fi
    fi
    [[ -z "$now" ]]
}

health_check_script() {
    cat <<EOF
#!/usr/bin/env bash
# Installed by PatFixIt $VERSION — scheduled health check of $BASE. Logs and alerts only when something changes.
set -uo pipefail
$(cron_path_line)
BASE="$BASE"
CFG="$CFG"
APPS_FILE="$APPS_FILE"
LOG_DIR="$LOG_DIR"; LOG_MAX_KB=$LOG_MAX_KB; LOG_KEEP=$LOG_KEEP
$(declare -f rotate_logs)
rotate_logs
NOTIFY_URL=$(printf '%q' "$NOTIFY_URL")
NOTIFY_TOKEN=$(printf '%q' "$NOTIFY_TOKEN")
log() { echo "\$(date '+%F %T') \$*"; }; error() { log "\$@"; }
$(declare -f deployed_apps app_state container_names app_helpers down_containers free_kb free_gb notify health_problems health_notify)
$(declare -f container_up nextcloud_maintenance resume_app resume_all recover_paused paused_apps)
health_notify
EOF
}

health_schedule() {  # health_schedule MINUTES|off
    local every=${1:-} cron=$HEALTH_CRON bin=$HEALTH_BIN spec
    case "$every" in
        off) rm -f "$cron" "$bin" "$CFG/health.state"; log "✅ Scheduled health checks turned off"; return 0 ;;
        5|10|15|20|30) spec="*/$every * * * *" ;;
        60) spec="0 * * * *" ;;
        *) error "❌ Use: health --schedule 5|10|15|20|30|60 (minutes) or health --schedule off"; return 1 ;;
    esac
    (umask 077; health_check_script > "$bin") || { error "❌ Could not write $bin"; return 1; }
    chmod 700 "$bin"   # can hold NOTIFY_TOKEN
    echo "$spec root $bin >> $LOG_DIR/health.log 2>&1" > "$cron"
    chmod 644 "$cron"
    have crontab || warn "⚠️ cron doesn't seem to be installed — install it so the checks run"
    log "✅ Health check every $every minutes. Changes are logged in $LOG_DIR/health.log"
    if [[ -n "$NOTIFY_URL" ]]; then log "   Alerts go to $(notify_target) (try: sudo $0 notify-test)"
    else warn "⚠️ NOTIFY_URL is empty in $ENV_FILE, so problems are only logged, not pushed"; fi
}

notify_test() {
    [[ -n "$NOTIFY_URL" ]] || { error "❌ NOTIFY_URL is empty — set it in $ENV_FILE (e.g. https://ntfy.sh/your-secret-topic)"; return 1; }
    if notify "test" "Alerts from PatFixIt $VERSION reach this topic." default; then log "✅ Test alert sent to $(notify_target)"
    else error "❌ Could not send to $(notify_target) — check the URL, the token and that ntfy is reachable"; return 1; fi
}

health_report() {  # returns 1 if an app is down or the disk is nearly full (useful for monitoring)
    local name state total bad=() bad_helpers=() disk mem rc=0
    recover_paused
    total=$(deployed_apps | wc -l)
    while read -r name state; do   # only helper containers have a "_" in their name
        if [[ "$name" == *_* ]]; then bad_helpers+=("$name: $state"); else bad+=("$name: $state"); fi
    done < <(down_containers)
    disk=$(free_gb); disk=${disk:-0}
    mem=$(mem_free_mb); mem=${mem:-0}
    echo "=== Health check — $(date '+%F %T') ==="
    echo
    if (( total == 0 )); then echo "ℹ️ Apps: none deployed yet"
    elif [[ ${#bad[@]} -eq 0 ]]; then echo "✅ Apps: $total/$total running"
    else echo "⚠️ Apps: $((total - ${#bad[@]}))/$total running"; printf '   %s\n' "${bad[@]}"; rc=1
    fi
    if (( ${#bad_helpers[@]} > 0 )); then echo "⚠️ Helper containers not running:"; printf '   %s\n' "${bad_helpers[@]}"; rc=1; fi
    if (( disk > 10 )); then echo "✅ Disk: ${disk}GB free"; else echo "⚠️ Disk: only ${disk}GB free"; rc=1; fi
    if (( mem > 1024 )); then echo "✅ Memory: ${mem}MB available"; else echo "⚠️ Memory: only ${mem}MB available"; fi
    if ping -c1 -W3 1.1.1.1 >/dev/null 2>&1; then echo "✅ Internet reachable"; else echo "⚠️ Internet not reachable"; fi
    if [[ -f /etc/cron.d/patfixit ]]; then echo "✅ Nightly backups enabled"; else echo "ℹ️ Nightly backups not set up"; fi
    if [[ -f "$HEALTH_CRON" ]]; then echo "✅ Scheduled health checks enabled"; else echo "ℹ️ Scheduled health checks not set up (sudo $0 health --schedule 15)"; fi
    if [[ -n "$NOTIFY_URL" ]]; then echo "✅ Alerts go to $(notify_target)"; else echo "ℹ️ No alerts (set NOTIFY_URL in $ENV_FILE)"; fi
    return "$rc"
}

app_logs() {  # app_logs APP [N] [--all] -> recent log lines; --all adds the app's helper containers (Immich: db, redis, ml)
    local name=${1:-} tail_n=100 all=false arg c rc=0 cs=()
    shift || true
    for arg in "$@"; do
        if [[ "$arg" == --all ]]; then all=true
        elif [[ "$arg" =~ ^[0-9]{1,4}$ ]]; then tail_n=$((10#$arg))
        else error "❌ Unknown option '$arg' — use a number of lines (1-5000) and/or --all"; return 1; fi
    done
    (( tail_n >= 1 && tail_n <= 5000 )) || { error "❌ Lines must be between 1 and 5000"; return 1; }
    is_managed_app "$name" || { error "❌ '$name' isn't deployed here (see: $0 status)"; return 1; }
    cs=("patfixit_$name")
    if [[ "$all" == true ]]; then   # the name is validated above, so it is safe inside the pattern
        while read -r c; do [[ -n "$c" ]] && cs+=("$c"); done < <(docker ps -a --format '{{.Names}}' 2>/dev/null | grep -E "^patfixit_${name}_" | sort)
    fi
    for c in "${cs[@]}"; do
        [[ ${#cs[@]} -gt 1 ]] && echo "==> $c <=="
        docker logs --tail "$tail_n" "$c" 2>&1 || { error "❌ No logs for $c (is it deployed?)"; rc=1; }
    done
    return "$rc"
}

DIAG_PASS=0; DIAG_WARN=0; DIAG_FAIL=0
diag_ok()   { printf '  ✅ %s\n' "$1"; DIAG_PASS=$((DIAG_PASS + 1)); }
diag_warn() { printf '  ⚠️ %s\n' "$1"; DIAG_WARN=$((DIAG_WARN + 1)); }
diag_fail() { printf '  ❌ %s\n' "$1"; DIAG_FAIL=$((DIAG_FAIL + 1)); }
dns_ok() { timeout 5 getent hosts registry-1.docker.io >/dev/null 2>&1; }

diagnose_report() {  # read-only: Docker, apps, restart loops, disk, memory, DNS, backups, permissions. Exit 1 if anything FAILs
    local name h state all restarts disk mem newest sum mode
    DIAG_PASS=0; DIAG_WARN=0; DIAG_FAIL=0
    echo "=== PatFixIt $VERSION diagnostics — $(hostname) — $(date '+%F %T') (read-only) ==="
    echo
    echo "Docker"
    if have docker && docker info >/dev/null 2>&1; then
        diag_ok "Docker daemon is reachable"
        if detect_compose; then diag_ok "Compose: ${COMPOSE[*]}"; else diag_fail "Docker Compose not found (run: sudo $0 install)"; fi
        if docker network inspect "$NETWORK" >/dev/null 2>&1; then diag_ok "Network $NETWORK exists"
        else diag_warn "Network $NETWORK missing (created by the next deploy)"; fi
        echo
        echo "Apps"
        if [[ -z "$(deployed_apps)" ]]; then echo "  ℹ️ none deployed yet"; fi
        all=$(container_names)
        for name in $(deployed_apps); do
            state=$(app_state "$name")
            restarts=$(docker inspect -f '{{.RestartCount}}' "patfixit_$name" 2>/dev/null || echo 0)
            [[ "$restarts" =~ ^[0-9]+$ ]] || restarts=0
            [[ -f "$DATA/$name/docker-compose.yml" ]] || diag_warn "$name: its docker-compose.yml is missing in $DATA/$name"
            case "$state" in
                running)
                    if (( restarts > 3 )); then diag_warn "$name: running, but restarted $restarts times — possible restart loop (see: $0 logs $name)"
                    else diag_ok "$name: running"; fi ;;
                starting)  diag_warn "$name: still starting" ;;
                unhealthy) diag_fail "$name: unhealthy (see: $0 logs $name)" ;;
                *)         diag_fail "$name: $state (see: $0 logs $name)" ;;
            esac
            for h in $(app_helpers "$name" "$all"); do
                state=$(app_state "$h")
                case "$state" in
                    running)  ;;
                    starting) diag_warn "$h: still starting" ;;
                    *)        diag_fail "$h: $state (see: $0 logs $name --all)" ;;
                esac
            done
            stale_image_note "$name"
            if [[ "$AUTO_UPDATE" == true && -n "$(app_port_of watchtower)" ]] && needs_backup "$name" \
                && [[ "$(docker inspect -f "{{index .Config.Labels \"$REPORT_ONLY_LABEL\"}}" "patfixit_$name" 2>/dev/null)" != true ]]; then
                diag_warn "$name: Watchtower would update it without a backup (AUTO_UPDATE=true). Fix: sudo $0 deploy $name"
            fi
        done
    else
        diag_fail "Docker isn't installed or its daemon isn't reachable (try: sudo systemctl start docker)"
    fi
    echo
    echo "Host"
    disk=$(free_gb); disk=${disk:-0}
    if (( disk < 2 )); then diag_fail "Disk: only ${disk}GB free in $BASE"
    elif (( disk <= 10 )); then diag_warn "Disk: only ${disk}GB free in $BASE"
    else diag_ok "Disk: ${disk}GB free"; fi
    if [[ "$DOCKER_STORE" == classic && "$(docker_store_type)" == containerd ]]; then
        local content; content=$(du -sh /var/lib/containerd/io.containerd.content.v1.content 2>/dev/null | cut -f1)
        diag_warn "Docker's containerd image store keeps an extra compressed copy of every image (${content:-size unknown}). To move: sudo $0 migrate-store"
    fi
    mem=$(mem_free_mb); mem=${mem:-0}
    if (( mem > 1024 )); then diag_ok "Memory: ${mem}MB available"; else diag_warn "Memory: only ${mem}MB available"; fi
    if dns_ok; then diag_ok "DNS resolves registry-1.docker.io"; else diag_warn "DNS lookup of registry-1.docker.io failed (image pulls will fail)"; fi
    echo
    echo "Backups and secrets"
    newest=$(list_backups | head -n 1)
    if [[ -z "$newest" ]]; then diag_warn "No backups yet (run: sudo $0 backup)"
    else
        sum=0; backup_checksum "$BACKUP/$newest" || sum=$?
        case "$sum" in
            0) diag_ok "Newest backup $newest: checksum matches" ;;
            1) diag_fail "Newest backup $newest does NOT match its checksum — don't rely on it" ;;
            *) diag_warn "Newest backup $newest has no checksum file (made before 19.4.0)" ;;
        esac
        if [[ -n "$(find "$BACKUP/$newest" -mmin +2880 2>/dev/null)" ]]; then diag_warn "Newest backup is more than 2 days old"; fi
    fi
    if [[ -s "$BASE/.backup.paused" && -z "$(paused_apps)" ]]; then
        diag_warn "An interrupted backup left these offline: $(cut -d' ' -f1 "$BASE/.backup.paused" | xargs). Bring them back: sudo $0 health"
    fi
    if [[ -f /etc/cron.d/patfixit ]]; then diag_ok "Nightly backups are scheduled"; else diag_warn "Nightly backups are not set up"; fi
    if [[ -n "$BACKUP_COPY_DIR" ]]; then
        if [[ ! -d "$BACKUP_COPY_DIR" || ! -w "$BACKUP_COPY_DIR" ]]; then diag_fail "Second copy: $BACKUP_COPY_DIR is missing or not writable — is the share mounted?"
        elif have mountpoint && ! mountpoint -q "$BACKUP_COPY_DIR"; then diag_warn "Second copy: $BACKUP_COPY_DIR isn't a mount point, so it may be on this server's own disk"
        else diag_ok "Second copy: $BACKUP_COPY_DIR is available"; fi
        if [[ -z "$BACKUP_COPY_ENCRYPT" ]]; then diag_warn "The second copy is not encrypted, and it holds every generated password (see BACKUP_COPY_ENCRYPT)"
        elif ! recipient_ok "$BACKUP_COPY_ENCRYPT" "$BACKUP_COPY_RECIPIENT" 2>/dev/null; then diag_fail "Second copy: BACKUP_COPY_ENCRYPT or BACKUP_COPY_RECIPIENT is wrong, so no copy is made"
        elif ! have "$BACKUP_COPY_ENCRYPT"; then diag_fail "Second copy: $BACKUP_COPY_ENCRYPT isn't installed, so no copy is made"
        else diag_ok "The second copy is encrypted with $BACKUP_COPY_ENCRYPT"; fi
    fi
    for name in "$SECRETS:700" "$CREDS_FILE:600"; do
        [[ -e "${name%%:*}" ]] || continue
        mode=$(stat -c %a "${name%%:*}" 2>/dev/null)
        if [[ "$mode" == "${name##*:}" ]]; then diag_ok "${name%%:*} has mode $mode"
        else diag_warn "${name%%:*} has mode $mode, expected ${name##*:}"; fi
    done
    echo
    echo "Summary: $DIAG_PASS ok, $DIAG_WARN warnings, $DIAG_FAIL failed"
    (( DIAG_FAIL == 0 ))
}

stale_image_note() {  # stale_image_note APP -> a warning when the running container predates a catalog fix
    local img
    img=$(docker inspect -f '{{.Config.Image}}' "patfixit_$1" 2>/dev/null) || return 0
    case "$1:$img" in
        watchtower:containrrr/watchtower*)
            diag_warn "watchtower: still on containrrr/watchtower (archived, fails on Docker 29). Move to the maintained fork: sudo $0 deploy watchtower" ;;
        cadvisor:gcr.io/cadvisor/*)
            diag_warn "cadvisor: still on gcr.io, which gets no new releases. Move to ghcr.io/google/cadvisor: sudo $0 deploy cadvisor" ;;
        duplicati:*)
            img=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' patfixit_duplicati 2>/dev/null) || return 0
            grep -q '^DUPLICATI__WEBSERVICE_PASSWORD=.' <<< "$img" \
                || diag_warn "duplicati: deployed before 19.8.2, so its password is the published default (changeme) unless you changed it. Fix: sudo $0 deploy duplicati" ;;
        wazuh:*)
            [[ -d "$DATA/wazuh/etc" ]] || diag_warn "wazuh: deployed before 19.8.0, so agent keys live only inside the container and agents can't send events (port 1514). Redeploy: sudo $0 deploy wazuh, then re-enroll agents once" ;;
    esac
}

# ========================= UI HELPERS (whiptail) =========================
UI_H=24; UI_W=80
fit() {  # fit MAX_HEIGHT MAX_WIDTH -> sets UI_H/UI_W so the box always fits the terminal
    local rows cols
    read -r rows cols < <(stty size 2>/dev/null < /dev/tty) || true
    [[ "${rows:-0}" -gt 0 ]] || rows=24
    [[ "${cols:-0}" -gt 0 ]] || cols=80
    UI_H=$(( $1 < rows ? $1 : rows )); UI_W=$(( $2 < cols ? $2 : cols ))
}
list_rows() { local n=$((UI_H - 9)); echo $(( n > 1 ? n : 1 )); }  # room left for list items

menu() {  # menu TITLE PROMPT TAG ITEM...
    local title=$1 prompt=$2; shift 2
    fit 24 90
    whiptail --title "$title" --menu "$prompt" "$UI_H" "$UI_W" "$(list_rows)" "$@" 3>&1 1>&2 2>&3
}
checklist() {  # checklist TITLE PROMPT TAG ITEM STATE... -> one tag per line
    local title=$1 prompt=$2; shift 2
    fit 44 90
    whiptail --title "$title" --separate-output --checklist "$prompt" "$UI_H" "$UI_W" "$(list_rows)" "$@" 3>&1 1>&2 2>&3
}
msg() { fit 16 74; whiptail --title "$1" --msgbox "$2" "$UI_H" "$UI_W"; }
confirm() { [[ "$NON_INTERACTIVE" == "true" ]] && return 0; fit 15 74; whiptail --title "Confirm" --yesno "$1" "$UI_H" "$UI_W"; }
confirm_danger() {  # like confirm, but "No" is preselected so Enter never destroys anything
    [[ "$NON_INTERACTIVE" == "true" ]] && return 0
    fit 15 74
    whiptail --title "Please check" --defaultno --yesno "$1" "$UI_H" "$UI_W"
}
show_text() {  # cmd | show_text TITLE
    local tmp; tmp=$(mktemp)
    sed $'s/\033\\[[0-9;]*[A-Za-z]//g' > "$tmp"   # app logs contain color codes
    [[ -s "$tmp" ]] || echo "(nothing to show)" > "$tmp"
    fit 44 120
    whiptail --title "$1" --scrolltext --textbox "$tmp" "$UI_H" "$UI_W"
    rm -f "$tmp"
}
input() { fit 10 74; whiptail --title "$1" --inputbox "$2" "$UI_H" "$UI_W" "${3:-}" 3>&1 1>&2 2>&3; }

run_and_pause() {  # run a command in the terminal, then wait for Enter
    clear
    "$@"
    echo
    pause
}

app_checklist_items() {  # app_checklist_items APP... -> whiptail checklist args
    local name
    for name in "$@"; do
        printf '%s\n%s\n%s\n' "$name" "${APP_DESC[$name]}" "OFF"
    done
}

# ========================= MENUS =========================
main_menu() {
    local choice running total
    while true; do
        running=$(docker ps -q --filter "name=patfixit_" 2>/dev/null | wc -l)
        total=$(docker ps -aq --filter "name=patfixit_" 2>/dev/null | wc -l)
        choice=$(menu "PatFixIt $VERSION" "Server: $SERVER_IP    Apps running: $running/$total" \
            1  "🚀 Quick Deploy Wizard (recommended)" \
            2  "📦 Deploy Complete Stack (all core apps)" \
            3  "🎯 Deploy by Category" \
            4  "✅ Choose Apps to Deploy" \
            5  "📊 Metrics & Databases" \
            6  "💾 Backup & Recovery" \
            7  "🔧 Application Manager" \
            8  "📈 System Dashboard & Status" \
            9  "🔄 Maintenance & Updates" \
            10 "🔩 Advanced Settings" \
            11 "❓ Help" \
            0  "Exit") || choice=0

        case "$choice" in
            1)  quick_deploy_wizard ;;
            2)  if confirm "Deploy all $(apps_in "${CORE_CATEGORIES[@]}" | wc -l) core apps?\n\nThis can take a while and needs about 4GB+ RAM."; then
                    clear; mapfile -t _apps < <(apps_in "${CORE_CATEGORIES[@]}")
                    with_change_lock deploy_many "${_apps[@]}"; pause; deployment_summary
                fi ;;
            3)  category_menu ;;
            4)  custom_selection_menu ;;
            5)  metrics_db_menu ;;
            6)  backup_menu ;;
            7)  app_manager ;;
            8)  system_menu ;;
            9)  maintenance_menu ;;
            10) advanced_menu ;;
            11) show_help ;;
            0)  clear; log "👋 Bye!"; exit 0 ;;
        esac
    done
}

preset_apps() {  # preset_apps essential|media -> the apps of a Quick Deploy preset
    case "$1" in
        essential) printf '%s\n' homarr portainer filerise vaultwarden uptime-kuma ;;
        media)     printf '%s\n' homarr jellyfin navidrome immich ;;
    esac
}

quick_deploy_wizard() {
    local kind features apps=() f picked
    kind=$(menu "Quick Deploy — Step 1/3" "What do you want to set up?" \
        essential "Essentials: dashboard, Portainer, files, passwords, uptime" \
        media     "Media server: Jellyfin, Navidrome, Immich + Homarr" \
        complete  "Complete homelab (all core apps)" \
        custom    "Let me pick the apps") || return 0

    case "$kind" in
        essential|media) mapfile -t apps < <(preset_apps "$kind") ;;
        complete)  mapfile -t apps < <(apps_in "${CORE_CATEGORIES[@]}") ;;
        custom)
            local items core; mapfile -t core < <(apps_in "${CORE_CATEGORIES[@]}")
            mapfile -t items < <(app_checklist_items "${core[@]}")
            picked=$(checklist "Quick Deploy — Step 1/3" "SPACE selects, ENTER confirms" "${items[@]}") || return 0
            [[ -n "$picked" ]] && mapfile -t apps <<< "$picked" ;;
    esac

    features=$(checklist "Quick Deploy — Step 2/3" "Optional extras (SPACE selects, ENTER confirms)" \
        metrics   "Metrics: Grafana + cAdvisor" ON \
        databases "Databases: PostgreSQL, MariaDB, Redis, MongoDB" OFF \
        backups   "Nightly backups + Duplicati" ON) || return 0

    for f in $features; do
        case "$f" in
            metrics)   mapfile -t -O "${#apps[@]}" apps < <(apps_in metrics) ;;
            databases) mapfile -t -O "${#apps[@]}" apps < <(apps_in databases) ;;
        esac
    done
    [[ ${#apps[@]} -gt 0 ]] || { msg "Quick Deploy" "Nothing selected."; return 0; }
    mapfile -t apps < <(with_needed_apps "${apps[@]}")   # so the next screen shows everything
    confirm "Step 3/3 — Ready to deploy ${#apps[@]} apps:\n\n$(printf '%s ' "${apps[@]}")\n\nBackups: $([[ $features == *backups* ]] && echo yes || echo no)\n\nContinue?" || return 0

    clear
    with_change_lock deploy_many "${apps[@]}"
    [[ "$features" == *backups* ]] && setup_automated_backups
    pause
    deployment_summary
}

deployment_summary() {
    {
        status_report
        echo
        echo "=== Next steps ==="
        echo "1. Open each app and create its admin account (first visitor usually becomes admin)."
        echo "2. Generated passwords are in: $CREDS_FILE"
        echo "3. Set up backups (menu 6) if you haven't."
        echo "4. Don't expose these ports to the internet without a reverse proxy + HTTPS."
        echo
        echo "Config: $ENV_FILE"
        echo "Log:    $LOG_FILE"
    } | show_text "Deployment Summary"
}

category_menu() {
    local items=() cat choice apps
    for cat in "${CORE_CATEGORIES[@]}" access; do
        items+=("$cat" "${CAT_LABEL[$cat]} ($(apps_in "$cat" | tr '\n' ' ' | sed 's/ $//'))")
    done
    choice=$(menu "Deploy by Category" "Pick a category:" "${items[@]}") || return 0
    mapfile -t apps < <(apps_in "$choice")
    confirm "Deploy ${CAT_LABEL[$choice]}?\n\n${apps[*]}" || return 0
    clear; with_change_lock deploy_many "${apps[@]}"; pause
}

custom_selection_menu() {
    local items apps picked
    mapfile -t items < <(app_checklist_items "${APP_ORDER[@]}")
    picked=$(checklist "Choose Apps" "SPACE selects, ENTER confirms" "${items[@]}") || return 0
    [[ -n "$picked" ]] || { msg "Choose Apps" "Nothing selected. Press SPACE on an app to select it."; return 0; }
    mapfile -t apps <<< "$picked"
    clear; with_change_lock deploy_many "${apps[@]}"; pause
}

metrics_db_menu() {
    local items=(metrics "Metrics stack: Grafana + cAdvisor" databases "All databases") name choice apps
    for name in $(apps_in metrics databases); do items+=("$name" "Only ${APP_DESC[$name]}"); done
    choice=$(menu "Metrics & Databases" "Databases listen on $DB_BIND only (change in Advanced Settings)." "${items[@]}") || return 0
    case "$choice" in
        metrics|databases) mapfile -t apps < <(apps_in "$choice") ;;
        *) apps=("$choice") ;;
    esac
    clear; with_change_lock deploy_many "${apps[@]}"
    echo; info "Generated passwords are stored in $CREDS_FILE"
    pause
}

backup_menu() {
    local choice items=() f keep
    choice=$(menu "Backup & Recovery" "Backups are stored in $BACKUP" \
        1 "💾 Create backup now" \
        2 "⏰ Set up nightly backups (+ Duplicati UI)" \
        3 "📋 List backups" \
        4 "📂 Restore a backup" \
        5 "❌ Delete old backups" \
        6 "🔍 Check the newest backup") || return 0
    case "$choice" in
        1) run_and_pause backup_now ;;
        2) run_and_pause setup_automated_backups ;;
        3) { list_backups; [[ -n "$(list_backups)" ]] || echo "No backups yet."; } | show_text "Backups" ;;
        4)
            while read -r f; do [[ -n "$f" ]] && items+=("$f" ""); done < <(list_backups)
            [[ ${#items[@]} -gt 0 ]] || { msg "Restore" "No backups available."; return 0; }
            f=$(menu "Restore" "Pick a backup (newest first):" "${items[@]}") || return 0
            confirm_danger "Restore $f?\n\nAll apps stop, current data is moved aside (not deleted), then the backup is unpacked and apps restart." \
                && run_and_pause with_change_lock restore_backup "$f" ;;
        5)
            keep=$(input "Delete old backups" "Keep how many recent backups?" "$KEEP_BACKUPS") || return 0
            [[ "$keep" =~ ^[1-9][0-9]*$ ]] || { msg "Error" "Please enter a number, 1 or more."; return 0; }
            local extra=$(( $(list_backups | wc -l) - keep ))
            (( extra > 0 )) || { msg "Nothing to delete" "You have $keep or fewer backups."; return 0; }
            confirm_danger "Delete the $extra oldest backup(s)?\n\nThis cannot be undone." || return 0
            prune_backups "$keep"; msg "Done" "Kept the $keep most recent backups." ;;
        6) run_and_pause verify_backup ;;
    esac
}

app_manager() {
    local items name port status choice
    while true; do
        items=()
        while read -r name port; do
            [[ -z "$name" ]] && continue
            status=$(app_state "$name")
            items+=("$name" "$(state_icon "$status") $(printf '%-11s' "$status") $(app_url "$name" "$port")")
        done < "$APPS_FILE"
        [[ ${#items[@]} -gt 0 ]] || { msg "Application Manager" "No apps deployed yet."; return 0; }
        choice=$(menu "Application Manager" "Pick an app:" "${items[@]}") || return 0
        manage_app "$choice"
    done
}

manage_app() {
    local name=$1 action c="patfixit_$1"
    while true; do
        action=$(menu "Manage: $name" "$(app_state "$name")   $(app_url "$name" "$(app_port_of "$name")")" \
            logs    "View logs (last 200 lines)" \
            restart "Restart" \
            stop    "Stop" \
            start   "Start" \
            update  "Pull latest image & recreate" \
            stats   "Resource usage" \
            remove  "Remove container (keep data)" \
            purge   "Remove container AND delete its data") || return 0
        case "$action" in
            logs)    docker logs --tail 200 "$c" 2>&1 | show_text "Logs: $name" ;;
            restart|stop|start)
                if docker "$action" "$c" >/dev/null 2>&1; then msg "$name" "Done: $action"
                else msg "$name" "Could not $action $name — check its logs."; fi ;;
            update)  clear; with_change_lock deploy_many "$name"; pause ;;
            stats)   docker stats --no-stream "$c" 2>&1 | show_text "Stats: $name" ;;
            remove)  confirm "Remove $name? Its data stays in $DATA/$name." && { with_change_lock remove_app "$name"; return 0; } ;;
            purge)   confirm_danger "Remove $name and DELETE $DATA/$name?\n\nThis cannot be undone." && { with_change_lock remove_app "$name" purge; return 0; } ;;
        esac
    done
}

system_menu() {
    local choice
    choice=$(menu "System Dashboard & Status" "" \
        1 "📊 System overview" \
        2 "🌐 App status & URLs" \
        3 "🐳 Container resource usage" \
        4 "📡 Network & listening ports" \
        5 "💾 Disk usage" \
        6 "💓 Health check" \
        7 "🐳 Docker inventory (all containers on this host)") || return 0
    case "$choice" in
        1) system_overview | show_text "System Overview" ;;
        2) status_report | show_text "Apps" ;;
        3) docker stats --no-stream --format "table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.NetIO}}" | show_text "Container Usage" ;;
        4) { echo "Server IP : $SERVER_IP ($NETWORK_TYPE)"
             echo "Public IP : $(curl -s4 --max-time 3 https://ifconfig.me 2>/dev/null || echo unknown)"
             echo; echo "=== Listening ports ==="; ss -tulpn 2>/dev/null | grep LISTEN
           } | show_text "Network" ;;
        5) { df -h -x tmpfs -x devtmpfs -x overlay 2>/dev/null; echo; echo "=== PatFixIt ==="
             du -sh "$DATA"/* "$BACKUP" 2>/dev/null | sort -h; } | show_text "Disk Usage" ;;
        6) health_report | show_text "Health Check" ;;
        7) inventory_report | show_text "Docker Inventory" ;;
    esac
}

maintenance_menu() {
    local choice
    choice=$(menu "Maintenance & Updates" "" \
        1 "🔄 Update all apps (rolls back any that fail)" \
        2 "💻 Update system packages" \
        3 "🔁 Restart all apps" \
        4 "🛑 Stop all apps" \
        5 "🚀 Start all apps" \
        6 "✨ Clean up Docker (unused images only; keeps containers and volumes)" \
        7 "📋 View PatFixIt log") || return 0
    case "$choice" in
        1) run_and_pause with_change_lock update_containers ;;
        2) run_and_pause update_os ;;
        3) run_and_pause with_change_lock compose_each restart ;;
        4) run_and_pause with_change_lock compose_each stop ;;
        5) run_and_pause with_change_lock compose_each up -d ;;
        6) cleanup_docker --dry-run 2>&1 | show_text "Clean up: what would be removed"
           [[ -n "$(cleanup_candidates)" ]] || return 0
           confirm_danger "Remove the unused images listed?\n\nStopped containers, volumes, networks and the images kept for rollbacks are NOT touched. Removed images are downloaded again if needed." \
               && run_and_pause with_change_lock cleanup_docker ;;
        7) tail -n 300 "$LOG_FILE" | show_text "PatFixIt Log" ;;
    esac
}

advanced_menu() {
    local choice val
    choice=$(menu "Advanced Settings" "Settings file: $ENV_FILE" \
        1 "📝 Edit settings file" \
        2 "🔑 Show generated passwords" \
        3 "🌐 Change IP shown in URLs" \
        4 "🔌 Change bind address (who can reach apps)" \
        5 "📏 Change per-container memory limit" \
        6 "💣 Uninstall PatFixIt") || return 0
    case "$choice" in
        1) "${EDITOR:-nano}" "$ENV_FILE"; load_config ;;
        2) { echo "Stored in $CREDS_FILE (readable by root only)"; echo; cat "$CREDS_FILE"; } | show_text "Credentials" ;;
        3) val=$(input "Server IP" "IP or hostname to show in URLs (empty = auto-detect):" "$SERVER_IP_OVERRIDE") || return 0
           [[ "$val" =~ ^[A-Za-z0-9._:-]*$ ]] || { msg "Error" "Enter an IP address or hostname only."; return 0; }
           set_config SERVER_IP_OVERRIDE "$val"; load_config; msg "Saved" "URLs now use $SERVER_IP." ;;
        4) val=$(menu "Bind address" "Where should app ports listen?" \
               0.0.0.0   "All networks (LAN access)" \
               127.0.0.1 "This machine only" \
               "$SERVER_IP" "Only $SERVER_IP") || return 0
           set_config BIND_ADDR "$val"; load_config
           msg "Saved" "New bind address: $val\n\nRedeploy apps (Application Manager → update) to apply it." ;;
        5) val=$(input "Memory limit" "Per-container memory limit (e.g. 1g, 2g, 512m):" "$MEM_LIMIT") || return 0
           [[ "$val" =~ ^[0-9]+[mMgG]$ ]] || { msg "Error" "Use a format like 512m or 2g."; return 0; }
           set_config MEM_LIMIT "$val"; load_config; msg "Saved" "Applies when apps are next (re)deployed." ;;
        6) with_change_lock uninstall ;;
    esac
}

remove_own_containers() {  # what compose left over. Containers of another PATFIXIT_HOME stay
    local c
    for c in $(docker ps -a --filter name=^patfixit_ --format '{{.Names}}'); do
        if made_elsewhere "$c" >/dev/null; then warn "⚠️ $c belongs to another PatFixIt folder and stays"
        else docker rm -f "$c" >/dev/null; fi
    done
}

uninstall() {
    confirm_danger "Uninstall PatFixIt?\n\nAll PatFixIt containers and the Docker network will be removed." || return 0
    local wipe=false val
    fit 12 70
    if whiptail --title "Delete data?" --defaultno --yesno \
        "Also DELETE everything in $BASE?\n\nThis includes app data, passwords AND backups. It cannot be undone." "$UI_H" "$UI_W"; then
        val=$(input "Final check" "Type DELETE to permanently erase $BASE:" "") || return 0
        [[ "$val" == "DELETE" ]] && wipe=true
    fi
    clear
    compose_each down
    remove_own_containers
    docker network rm "$NETWORK" >/dev/null 2>&1 || true
    rm -f /etc/cron.d/patfixit /usr/local/bin/patfixit-backup "$HEALTH_CRON" "$HEALTH_BIN"
    if [[ "$wipe" == true ]]; then
        rm -rf "${BASE:?}"
        echo "💥 PatFixIt removed and $BASE deleted."
    else
        log "PatFixIt removed. Your data is still in $BASE."
    fi
    exit 0
}

show_help() {
    show_text "Help" <<EOF
PatFixIt $VERSION

QUICK START
  1. Run the Quick Deploy Wizard, or pick apps by category.
  2. Open the URLs shown at the end and create each app's admin account.
  3. Turn on nightly backups (Backup & Recovery).

WHERE THINGS ARE
  App data      $DATA/<app>/
  Settings      $ENV_FILE
  Passwords     $CREDS_FILE
  Backups       $BACKUP/
  Log           $LOG_FILE

COMMAND LINE (no menu)
  sudo $0 deploy jellyfin navidrome
  sudo $0 status | list | backup | verify-backup | update | health
  sudo $0 inventory | cleanup --dry-run
  sudo $0 help

SECURITY NOTES
  • Apps are served over plain HTTP on your LAN. Use a VPN or your own
    reverse proxy with HTTPS before exposing anything to the internet.
  • Vaultwarden's web vault only works over HTTPS.
  • Databases listen on $DB_BIND only by default.

APPS THAT NEED EXTRA SETUP
  immich    deploys 4 containers (server, ML, Redis, Postgres); photos are
            in $DATA/immich/library. The ML container needs ~2GB RAM.
  homarr    on first visit, set "Usual server address" to $SERVER_IP so
            apps imported from Docker don't get http://localhost URLs.
  paperless needs the redis app (added automatically).
  nginx-proxy-manager  needs ports 80 and 443. Create its admin account
            right after deploying: the first visitor becomes admin.
  guacamole deploys 3 containers (web, guacd, Postgres). Log in as guacadmin
            with GUACAMOLE_ADMIN_PASSWORD from the passwords file.
  scrutiny  needs your disks passed in (edit its docker-compose.yml).
  kuku-relay  only passes connections on; install KuKu Remote on your devices.
            Its key is KUKU_RELAY_KEY in the passwords file.
EOF
}

# ========================= HOST & NETWORK DIAGNOSTICS (read-only) =========================
sysinfo_line() { printf '  %-12s %s\n' "$1" "$2"; }

sysinfo_report() {  # read-only host overview; every optional tool is checked first
    local pretty="" upsecs="" secs d h m load1 load5 load15 key val rest total=0 avail=0 out
    echo "${BOLD}Host${NC}"
    local osr=${OS_RELEASE_FILE:-/etc/os-release}   # parsed, never sourced: it assigns VERSION, which is readonly here
    if [[ -r "$osr" ]]; then
        while IFS='=' read -r key val; do
            if [[ "$key" == PRETTY_NAME ]]; then val=${val#[\"\']}; pretty=${val%[\"\']}; break; fi
        done < "$osr"
    fi
    sysinfo_line "OS:" "${pretty:-not available}"
    if have uname; then sysinfo_line "Kernel:" "$(uname -sr) ($(uname -m))"; else sysinfo_line "Kernel:" "not available (uname)"; fi
    if [[ -r /proc/uptime ]]; then
        read -r upsecs _ < /proc/uptime; secs=${upsecs%.*}
        d=$((secs / 86400)); h=$((secs % 86400 / 3600)); m=$((secs % 3600 / 60))
        sysinfo_line "Uptime:" "${d}d ${h}h ${m}m"
    else sysinfo_line "Uptime:" "not available"; fi
    if [[ -r /proc/loadavg ]]; then
        read -r load1 load5 load15 _ < /proc/loadavg
        sysinfo_line "Load:" "$load1 $load5 $load15 (1/5/15 min)"
    else sysinfo_line "Load:" "not available"; fi
    if have nproc; then sysinfo_line "CPU cores:" "$(nproc)"; else sysinfo_line "CPU cores:" "not available (nproc)"; fi
    if [[ -r /proc/meminfo ]]; then
        while read -r key val rest; do
            case $key in MemTotal:) total=$val ;; MemAvailable:) avail=$val ;; esac
        done < /proc/meminfo
        sysinfo_line "Memory:" "$(((total - avail) / 1024)) MiB used of $((total / 1024)) MiB ($((avail / 1024)) MiB available)"
    else sysinfo_line "Memory:" "not available"; fi
    echo "${BOLD}Disk${NC}"
    if have df; then
        df -hT -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | sed 's/^/  /'
    else sysinfo_line "Disk usage:" "not available (df)"; fi
    echo "${BOLD}Network${NC}"
    if have ip; then
        ip -br addr 2>/dev/null | sed 's/^/  /'
        out=$(ip route show default 2>/dev/null | head -n1); sysinfo_line "Gateway:" "${out:-none}"
    else sysinfo_line "Interfaces:" "not available (ip)"; fi
    if [[ -r /etc/resolv.conf ]]; then
        out=$(awk '$1 == "nameserver" {printf "%s ", $2}' /etc/resolv.conf 2>/dev/null); sysinfo_line "DNS servers:" "${out:-none}"
    else sysinfo_line "DNS servers:" "not available"; fi
    if have ss && have awk; then
        echo "  Listening ports (TCP/UDP):"
        ss -H -tuln 2>/dev/null | awk '{print "    " $1, $5}' | sort -u | head -n 40
    else sysinfo_line "Listening:" "not available (ss)"; fi
    if have smartctl && have lsblk; then
        local dev health
        while read -r dev; do
            [[ "$dev" =~ ^[a-z0-9]+$ ]] || continue
            health=$(smartctl -H "/dev/$dev" 2>&1 | grep -iE 'overall-health|SMART Health Status' | head -n1)
            if [[ -n "$health" ]]; then sysinfo_line "SMART $dev:" "${health##*: }"
            else sysinfo_line "SMART $dev:" "no result (needs root, or no SMART support)"; fi
        done < <(lsblk -dno NAME,TYPE 2>/dev/null | awk '$2 == "disk" {print $1}')
    else sysinfo_line "SMART:" "not available (smartctl)"; fi
    echo "${BOLD}Services${NC}"
    if have systemctl && [[ -d /run/systemd/system ]]; then
        out=$(systemctl --failed --no-legend --plain 2>/dev/null)
        if [[ -n "$out" ]]; then echo "  Failed units:"; printf '    %s\n' "${out//$'\n'/$'\n'    }"; else sysinfo_line "Failed units:" "none"; fi
    else sysinfo_line "systemd:" "not available"; fi
    return 0
}

PVE_FULL=85   # percent used from which Proxmox storage gets a warning
proxmox_report() {  # proxmox_report [info|guests|storage|snapshots|backups]: read-only; needs a Proxmox VE host
    local what=${1:-info} node id
    case "$what" in info|guests|storage|snapshots|backups) ;; *) error "❌ Unknown proxmox view '$what' (info|guests|storage|snapshots|backups)"; return 1 ;; esac
    if ! have pvesh; then error "❌ Not a Proxmox VE host (pvesh not found). This command is optional and read-only."; return 1; fi
    node=$(hostname -s 2>/dev/null); valid_host "$node" || { error "❌ Can't determine a valid node name"; return 1; }
    case "$what" in
        info)
            echo "${BOLD}Proxmox${NC}"
            have pveversion && sysinfo_line "Version:" "$(pveversion 2>&1 | head -n1)"
            sysinfo_line "Node:" "$node"
            pvesh get "/nodes/$node/status" --output-format text 2>&1 | head -n 30 ;;
        guests)
            echo "${BOLD}VMs${NC}";  have qm && qm list 2>&1 || echo "  qm not available"
            echo "${BOLD}Containers${NC}"; have pct && pct list 2>&1 || echo "  pct not available" ;;
        storage)
            echo "${BOLD}Storage${NC}"; have pvesm && pvesm status 2>&1 || echo "  pvesm not available"
            if have pvesm; then   # columns: Name Type Status Total Used Available %
                pvesm status 2>/dev/null | awk -v max="$PVE_FULL" 'NR > 1 && $3 == "inactive" {print "  ⚠️ " $1 " is inactive"}
                    NR > 1 && $3 == "active" && $7 + 0 >= max {print "  ⚠️ " $1 " is " $7 " full"}'
            fi
            echo "${BOLD}Thin pools${NC}"
            if have lvs; then
                lvs --noheadings -o vg_name,lv_name,lv_size,data_percent,metadata_percent --select 'lv_attr =~ ^t' 2>&1 || true
                lvs --noheadings -o vg_name,lv_name,lv_size,data_percent,metadata_percent --select 'lv_attr =~ ^t' 2>/dev/null \
                    | awk -v max="$PVE_FULL" '$4 + 0 >= max || $5 + 0 >= max {print "  ⚠️ " $1 "/" $2 ": data " $4 "%, metadata " $5 "% used. A thin pool that fills up stops its guests"}'
            else echo "  lvs not available"; fi ;;
        snapshots)
            echo "${BOLD}Snapshots${NC}"
            if have qm; then while read -r id; do [[ "$id" =~ ^[0-9]+$ ]] || continue; echo "  VM $id:"; qm listsnapshot "$id" 2>&1 | sed 's/^/    /'; done < <(qm list 2>/dev/null | awk 'NR > 1 {print $1}'); fi
            if have pct; then while read -r id; do [[ "$id" =~ ^[0-9]+$ ]] || continue; echo "  CT $id:"; pct listsnapshot "$id" 2>&1 | sed 's/^/    /'; done < <(pct list 2>/dev/null | awk 'NR > 1 {print $1}'); fi ;;
        backups)
            echo "${BOLD}Backup jobs${NC}";  pvesh get /cluster/backup --output-format text 2>&1 | head -n 40
            echo "${BOLD}Recent backup tasks${NC}"; pvesh get "/nodes/$node/tasks" --typefilter vzdump --limit 10 --output-format text 2>&1 | head -n 30 ;;
    esac
    return 0
}

valid_host() { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]; }
valid_port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( $1 >= 1 && $1 <= 65535 )); }

nettest_run() {  # nettest_run dns HOST | tcp HOST PORT | http URL | tls HOST [PORT]
    local check=${1:-} host=${2:-} port=${3:-} url code secs out cert issuer enddate san end_ts days now trust name=(-verify_hostname)
    case "$check" in
        dns)
            valid_host "$host" || { error "❌ '$host' isn't a valid host name"; return 1; }
            if out=$(timeout 5 getent hosts "$host" 2>/dev/null) && [[ -n "$out" ]]; then
                log "✅ $host resolves:"; printf '   %s\n' "${out//$'\n'/$'\n'   }"
            else error "❌ $host does not resolve"; return 1; fi ;;
        tcp)
            valid_host "$host" || { error "❌ '$host' isn't a valid host name"; return 1; }
            valid_port "$port" || { error "❌ '$port' isn't a port (1-65535)"; return 1; }
            # Single quotes on purpose: the child shell expands $1/$2, so host and port are never parsed as code
            # shellcheck disable=SC2016
            if timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null; then
                log "✅ $host:$port accepts connections"
            else error "❌ Cannot connect to $host:$port (closed, filtered, or no route)"; return 1; fi ;;
        http)
            url=$host
            [[ "$url" =~ ^https?://[^[:space:]]+$ ]] || { error "❌ Give a full http:// or https:// URL"; return 1; }
            [[ "$url" != *://*@* ]] || { error "❌ Put no user name or password in the URL"; return 1; }
            have curl || { error "❌ curl isn't installed"; return 1; }
            read -r code secs < <(curl -sS -o /dev/null -m 10 -w '%{http_code} %{time_total}\n' -- "$url" 2>/dev/null || echo "000 0")
            if [[ "$code" == 000 ]]; then error "❌ No HTTP answer from $url"; return 1; fi
            if (( code >= 500 )); then error "❌ $url answered HTTP $code in ${secs}s"; return 1; fi
            log "✅ $url answered HTTP $code in ${secs}s" ;;
        tls)
            valid_host "$host" || { error "❌ '$host' isn't a valid host name"; return 1; }
            port=${port:-443}; valid_port "$port" || { error "❌ '$port' isn't a port (1-65535)"; return 1; }
            have openssl || { error "❌ openssl isn't installed"; return 1; }
            if is_ipv4 "$host"; then name=(-verify_ip); fi
            out=$(timeout 10 openssl s_client -connect "$host:$port" -servername "$host" "${name[@]}" "$host" </dev/null 2>/dev/null)
            cert=$(openssl x509 <<< "$out" 2>/dev/null)
            [[ -n "$cert" ]] || { error "❌ No TLS certificate from $host:$port"; return 1; }
            issuer=$(openssl x509 -noout -issuer <<< "$cert" | sed 's/^issuer= *//')
            enddate=$(openssl x509 -noout -enddate <<< "$cert" | cut -d= -f2)
            san=$(openssl x509 -noout -ext subjectAltName <<< "$cert" 2>/dev/null | tail -n +2 | sed 's/^ *//' | paste -sd' ' -)
            echo "  Subject:   $(openssl x509 -noout -subject <<< "$cert" | sed 's/^subject= *//')"
            echo "  Issuer:    $issuer"
            echo "  Expires:   $enddate"
            echo "  SAN:       ${san:-none}"
            end_ts=$(date -d "$enddate" +%s 2>/dev/null) || end_ts=0
            now=$(date +%s); days=$(( (end_ts - now) / 86400 ))
            if (( end_ts == 0 )); then warn "⚠️ Couldn't read the expiry date"
            elif (( end_ts <= now )); then error "❌ Certificate EXPIRED on $enddate"; return 1
            elif (( days < 14 )); then warn "⚠️ Certificate expires in $days day(s)"
            else log "✅ Certificate valid for $days more day(s)"; fi
            trust=$(sed -nE 's/^ *Verify return code: [0-9]+ \((.*)\)$/\1/p' <<< "$out" | tail -n 1)
            if [[ "$trust" == ok ]]; then log "✅ Trusted by this server, and valid for $host"
            else warn "⚠️ Not trusted for $host: ${trust:-unknown} (expected with a self-signed certificate)"; fi ;;
        *) error "❌ Unknown check '$check'. Use: dns HOST | tcp HOST PORT | http URL | tls HOST [PORT]"; return 1 ;;
    esac
}

or_none() {  # or_none -> stdin indented, or "none" if it is empty
    local out; out=$(cat)
    if [[ -n "$out" ]]; then printf '  %s\n' "${out//$'\n'/$'\n'  }"; else echo "  none"; fi
}

unused_networks() {
    local id name
    while read -r id name; do
        case "$name" in ""|bridge|host|none|"$NETWORK") continue ;; esac
        [[ "$(docker network inspect -f '{{len .Containers}}' "$id" 2>/dev/null)" == 0 ]] && echo "$name"
    done < <(docker network ls --format '{{.ID}} {{.Name}}' 2>/dev/null)
}

unused_report() {  # read-only: dangling images, unused volumes and networks, disk usage. Deletes nothing.
    echo "${BOLD}Dangling images${NC} (untagged; 'cleanup' handles unused images)"
    docker images -f dangling=true --format '{{.ID}}  {{.Size}}' 2>/dev/null | or_none
    echo "${BOLD}Unused volumes${NC} (no container uses them; may hold data — never removed automatically)"
    docker volume ls -q -f dangling=true 2>/dev/null | or_none
    echo "${BOLD}Unused networks${NC}"
    unused_networks | or_none
    echo "${BOLD}Docker disk usage${NC}"
    docker system df 2>/dev/null | sed 's/^/  /'
    info "Nothing was deleted. Review the lists, then remove items yourself (docker volume rm / docker network rm)."
    return 0
}

# ========================= CLI =========================
usage() {
    cat <<EOF
PatFixIt $VERSION — self-hosted homelab manager

Usage: sudo $0 [command] [args]

Commands:
  menu                 Interactive menu (default)
  install              Install Docker + dependencies only
  deploy <app>...      Deploy one or more apps
  deploy-all           Deploy every core app
  remove <app>...      Remove app containers (data kept)
  purge <app>...       Remove apps AND delete their data (asks first)
  list                 Show all available apps
  status | urls        Show deployed apps, state and URLs
  backup               Create a backup now
  verify-backup [file] [--full] [--identity KEY]
                       Check a backup: checksum, contents, database dumps (default: newest);
                       --full also test-restores it into a scratch folder; --identity decrypts a .age copy
  restore <file> [--identity KEY]
                       Restore a backup from $BACKUP, or an encrypted copy (asks first)
  update [--check] [app]...
                       Update apps one at a time (default: all); a failing update is rolled back. Apps with a
                       database get a verified backup first. --check only shows what would change
                       (exit code 0 = nothing, 10 = updates, 1 = couldn't tell)
  inventory [--tsv]    List every container on this host with its compose project (read-only)
  cleanup [--dry-run]  Remove images no container uses (keeps rollback images; asks first)
  health [--notify | --schedule MIN|off]
                       Run a health check (exit code 1 = app down or disk low); --notify alerts
                       NOTIFY_URL only when the result changes; --schedule runs that from cron
  notify-test          Send a test alert to NOTIFY_URL (ntfy)
  diagnose             Read-only diagnostics: Docker, apps, restart loops, disk, DNS, backups (exit 1 = a failure)
  sysinfo              Read-only host overview: OS, kernel, load, memory, disk, network, ports, failed services
  nettest <check>      Read-only network checks: dns HOST | tcp HOST PORT | http URL | tls HOST [PORT] (expiry, trust, host name)
  proxmox [view]       Read-only Proxmox VE view (Proxmox host only): info|guests|storage|snapshots|backups
  unused               List dangling images, unused volumes/networks and Docker disk usage (deletes nothing)
  migrate-store [--cleanup]
                       Move Docker to the classic image store (less disk): back up, switch, redeploy every
                       app, switch back automatically if one fails. --cleanup then deletes the old copies.
                       Both ask you to type a word; scripts set PATFIXIT_CONFIRM=MIGRATE or DELETE
  logs <app> [N] [--all]  Last N log lines (default 100) of an app; --all adds its helper containers
  version              Print version
  help                 Show this help

Environment variables:
  PATFIXIT_HOME        Where data lives (default: ~/patfixit of the sudo user)
  PATFIXIT_BIND        Bind address for app ports (default: 0.0.0.0)
  PATFIXIT_IP          IP to show in URLs (default: auto-detect)
  PATFIXIT_STARTUP_WAIT  Seconds to watch a new app for crashes (default: 15, x4 with a healthcheck, 0 = off)
  NON_INTERACTIVE      true = never prompt
  NO_COLOR             any value = no colors

Settings live in $ENV_FILE (alerts: NOTIFY_URL, NOTIFY_TOKEN).
EOF
}

main() {
    local cmd=${1:-menu}
    [[ $# -gt 0 ]] && shift
    case "$cmd" in
        -h|--help|help)       usage; exit 0 ;;
        -v|--version|version) echo "PatFixIt $VERSION"; exit 0 ;;
        list)                 list_catalog; exit 0 ;;
    esac

    # Catch typos before installing or changing anything
    case "$cmd" in
        menu|install|deploy-all|status|urls|backup|verify-backup|update|health|inventory|cleanup|diagnose|sysinfo|proxmox|unused|migrate-store|notify-test) ;;
        deploy|remove|purge|restore|logs|nettest) [[ $# -gt 0 ]] || { usage >&2; die "'$cmd' needs a name after it"; } ;;
        *) usage >&2; die "Unknown command: $cmd" ;;
    esac
    if [[ "$cmd" == "deploy" ]]; then check_app_names "$@" || exit 1; fi
    # A mistyped option must not be ignored: "cleanup --dryrun" would really clean up
    if [[ "$cmd" == restore ]] && ! { [[ $# -eq 1 && "$1" != -* ]] || [[ $# -eq 3 && "$1" != -* && "$2" == --identity && -n "$3" ]]; }; then
        die "Unknown option — use: restore FILE [--identity KEY_FILE]"
    fi
    case "$cmd:$*" in
        cleanup:|cleanup:--dry-run|inventory:|inventory:--tsv) ;;
        cleanup:*)   die "Unknown option '$*' — use: cleanup [--dry-run]" ;;
        inventory:*) die "Unknown option '$*' — use: inventory [--tsv]" ;;
        menu:?*|install:?*|deploy-all:?*|status:?*|urls:?*|backup:?*|diagnose:?*|sysinfo:?*|unused:?*|notify-test:?*)
            die "'$cmd' takes no options (got: $*)" ;;
    esac

    require_root "$cmd" "$@"
    validate_base
    ensure_layout
    load_config

    case "$cmd" in
        menu)
            [[ -t 0 && -t 1 ]] || die "The menu needs an interactive terminal. Try: $0 help"
            clear
            echo "${GREEN}${BOLD}PatFixIt $VERSION${NC} — preparing your server..." >&2
            setup_host menu
            main_menu ;;
        install)    setup_host; log "✅ Ready. Run: sudo $0" ;;
        deploy)     setup_host; with_change_lock deploy_many "$@" ;;
        deploy-all) setup_host; mapfile -t _apps < <(apps_in "${CORE_CATEGORIES[@]}"); with_change_lock deploy_many "${_apps[@]}" ;;
        remove)     need_docker; with_change_lock remove_many "" "$@" ;;
        purge)      need_docker
                    ask_tty "Delete $* and ALL of their data? This cannot be undone." || die "Cancelled."
                    with_change_lock remove_many purge "$@" ;;
        status|urls) need_docker; status_report ;;
        backup)     backup_now ;;
        verify-backup) verify_backup "$@" ;;
        restore)    need_docker
                    ask_tty "Restore $1? Apps stop, and current data is moved aside (not deleted)." || die "Cancelled."
                    with_change_lock restore_backup "$@" ;;
        update)     need_docker
                    if [[ "${1:-}" == --check ]]; then shift; update_check "$@"; else with_change_lock update_containers "$@"; fi ;;
        health)     case "${1:-}" in
                        "")         need_docker; health_report ;;
                        --notify)   need_docker; health_notify ;;
                        --schedule) health_schedule "${2:-}" ;;
                        *)          die "Unknown option '$1' — use: health [--notify | --schedule MIN|off]" ;;
                    esac ;;
        notify-test) notify_test ;;
        inventory)  need_docker; inventory_report "$@" ;;
        diagnose)   diagnose_report ;;
        logs)       need_docker; app_logs "$@" ;;
        sysinfo)    sysinfo_report ;;
        proxmox)    proxmox_report "$@" ;;
        nettest)    nettest_run "$@" ;;
        unused)     need_docker; unused_report ;;
        migrate-store) need_docker
                    case "${1:-}" in
                        "")        with_change_lock migrate_store ;;
                        --cleanup) with_change_lock migrate_cleanup ;;
                        *)         die "Unknown option '$1' — use: migrate-store [--cleanup]" ;;
                    esac ;;
        cleanup)    need_docker
                    if [[ "${1:-}" == --dry-run ]]; then cleanup_docker --dry-run
                    else
                        cleanup_docker --dry-run
                        [[ -n "$(cleanup_candidates)" ]] || exit 0
                        ask_tty "Remove these unused images?" || die "Cancelled."
                        with_change_lock cleanup_docker
                    fi ;;
    esac
}

# Run only when executed, not when sourced (lets tests load the functions)
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
