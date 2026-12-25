#!/usr/bin/env bash
# shellcheck disable=SC2015  # "test && chk PASS || chk FAIL" is safe here: chk always returns 0
# PatFixIt release tool: pre-flight checks, gated deploy, functional verification and rollback.
#
#   sudo tools/release.sh preflight            # read-only checklist (PASS / WARN / FAIL)
#   sudo tools/release.sh deploy               # preflight -> confirm -> snapshot + backup -> redeploy -> verify -> auto-rollback
#   sudo tools/release.sh verify               # functional checks for every deployed app
#   sudo tools/release.sh rollback [SNAPSHOT]  # put back the containers, compose files and settings of a snapshot
#   sudo tools/release.sh snapshots            # list snapshots
#   sudo tools/release.sh prune [KEEP]         # delete all but the newest KEEP snapshots and their images (default 3; asks first)
#
# Options (environment):
#   APPS="immich activepieces"  limit deploy/verify to these apps (default: every deployed app)
#   HTTPS_URLS="https://photos.example.com https://auto.example.com"  also check these over HTTPS
#   NO_ROLLBACK=1               keep the new version even if verification fails
#   VERIFY_TIMEOUT=180          seconds to wait for each app to pass its functional check
#
# Exit codes: 0 ok, 1 critical check failed / deploy rolled back, 2 usage, 3 not confirmed.
set -uo pipefail

TOOL_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$TOOL_DIR/.." && pwd)
SCRIPT="$REPO/patfixit.sh"
[[ -f "$SCRIPT" ]] || { echo "patfixit.sh not found next to tools/" >&2; exit 2; }
# shellcheck source=patfixit.sh source-path=SCRIPTDIR/..
source "$SCRIPT"

VERIFY_TIMEOUT=${VERIFY_TIMEOUT:-180}
[[ "$VERIFY_TIMEOUT" =~ ^[0-9]+$ ]] || VERIFY_TIMEOUT=180
RELEASES="$BASE/releases"
ROWS=()          # "STATUS|LEVEL|CHECK|DETAIL"
BLOCKED=0        # a critical check failed

# ========================= CHECKLIST =========================
chk() {  # chk LEVEL STATUS CHECK DETAIL  (LEVEL: critical|normal; STATUS: PASS|WARN|FAIL)
    ROWS+=("$2|$1|$3|$4")
    [[ "$2" == FAIL && "$1" == critical ]] && BLOCKED=1
    local color=$GREEN
    case "$2" in WARN) color=$YELLOW ;; FAIL) color=$RED ;; esac
    printf '%s%-4s%s %-9s %-34s %s\n' "$color" "$2" "$NC" "[$1]" "$3" "$4"
}

print_summary() {
    local p=0 w=0 f=0 r
    for r in "${ROWS[@]}"; do case "${r%%|*}" in PASS) p=$((p+1)) ;; WARN) w=$((w+1)) ;; FAIL) f=$((f+1)) ;; esac; done
    echo
    echo "${BOLD}Summary: $p PASS, $w WARN, $f FAIL${NC}"
    if (( BLOCKED )); then echo "${RED}${BOLD}NOT READY: a critical check failed. Do not deploy.${NC}"
    elif (( f > 0 )); then echo "${YELLOW}${BOLD}READY WITH ISSUES: no critical failures; review the FAIL/WARN lines.${NC}"
    else echo "${GREEN}${BOLD}READY: all critical checks passed.${NC}"; fi
}

check_selected_apps() {  # stops on a wrong name in APPS: selected_apps runs in a subshell and can't stop the tool itself
    local a bad=()
    for a in ${APPS:-}; do [[ -n "$(app_port_of "$a")" ]] || bad+=("$a"); done
    [[ ${#bad[@]} -eq 0 ]] || { error "Not deployed: ${bad[*]}"; exit 2; }
}

selected_apps() {
    # shellcheck disable=SC2086  # one app name per word
    if [[ -n "${APPS:-}" ]]; then printf '%s\n' $APPS; else deployed_apps; fi
}

newest_backup() {  # full path of the newest backup, or nothing
    local n; n=$(list_backups | head -n 1)
    [[ -n "$n" ]] && echo "$BACKUP/$n"
}

preview_compose() {  # preview_compose APP SCRATCH_DIR CREDS -> writes what a redeploy would generate, with real paths
    local a=$1 d=$2 creds=$3
    mkdir -p "$d"
    [[ -f "$DATA/$a/docker-compose.yml" ]] && cp "$DATA/$a/docker-compose.yml" "$d/"   # lets write_compose see an old Homarr
    local CREDS_FILE=$creds   # dynamic scope: write_compose reads the scratch copy, the real file is untouched
    write_compose "$a" "$(app_bind "$a")" "$(app_port_of "$a")" "$d" 2>/dev/null || return 1
    sed -i "s#$d#$DATA/$a#g" "$d/docker-compose.yml"   # volumes point at the real data folder, not the scratch copy
    [[ -f "$DATA/$a/docker-compose.override.yml" ]] && cp "$DATA/$a/docker-compose.override.yml" "$d/"
    return 0
}

arch_name() { case "$(uname -m)" in x86_64|amd64) echo amd64 ;; aarch64|arm64) echo arm64 ;; armv7l) echo arm ;; *) uname -m ;; esac; }

# Where a host-side check reaches the app: 0.0.0.0 -> 127.0.0.1
app_host() { local b; b=$(app_bind "$1"); [[ "$b" == 0.0.0.0 ]] && b=127.0.0.1; echo "$b"; }

http_code() { curl -s -o /dev/null -m 10 -w '%{http_code}' "$1" 2>/dev/null; }
http_body() { curl -s -m 10 "$1" 2>/dev/null; }

# ========================= FUNCTIONAL CHECKS =========================
# functional_check NAME -> prints a one-line result; 0 = works, 1 = broken, 2 = can't tell
functional_check() {
    local name=$1 port host url code body c="patfixit_$1"
    port=$(app_port_of "$name"); host=$(app_host "$name"); url="http://$host:$port"
    case "$(app_state "$name")" in
        running) ;;
        starting) echo "container still starting"; return 2 ;;
        *) echo "container is $(app_state "$name")"; return 1 ;;
    esac
    case "$name" in
        postgres) docker exec "$c" pg_isready -q && { echo "pg_isready: accepting connections"; return 0; }
                  echo "pg_isready failed"; return 1 ;;
        mariadb)  docker exec "$c" sh -c 'MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb-admin -uroot ping' >/dev/null 2>&1 \
                      && { echo "mariadb-admin ping: alive"; return 0; }
                  echo "mariadb-admin ping failed"; return 1 ;;
        redis)    [[ "$(docker exec "$c" redis-cli ping 2>/dev/null)" == PONG ]] && { echo "redis-cli ping: PONG"; return 0; }
                  echo "redis-cli ping failed"; return 1 ;;
        mongodb)  docker exec "$c" sh -c 'cmd=mongosh; command -v mongosh >/dev/null || cmd=mongo
                      $cmd --quiet -u "$MONGO_INITDB_ROOT_USERNAME" -p "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin --eval "db.adminCommand({ping:1}).ok"' 2>/dev/null \
                      | grep 1 >/dev/null && { echo "mongo ping: ok"; return 0; }
                  echo "mongo ping failed"; return 1 ;;
    esac
    [[ "$port" == "-" || -z "$port" ]] && { echo "no web UI; container running"; return 0; }
    case "$name" in
        immich)
            body=$(http_body "$url/api/server/ping")
            [[ "$body" == *pong* ]] || { echo "GET /api/server/ping -> '${body:0:60}'"; return 1; }
            local s; for s in immich_db immich_redis immich_ml; do
                [[ "$(docker inspect -f '{{.State.Running}}' "patfixit_$s" 2>/dev/null)" == true ]] || { echo "API up, but patfixit_$s isn't running"; return 1; }
            done
            echo "API answers pong; database, Redis and ML running"; return 0 ;;
        nginx-proxy-manager)
            body=$(http_body "$url/api/")
            [[ "$body" == *'"status":"OK"'* ]] || { echo "GET /api/ -> '${body:0:60}'"; return 1; }
            local proxy=$PROXY_BIND; [[ "$proxy" == 0.0.0.0 ]] && proxy=127.0.0.1
            code=$(http_code "http://$proxy:80/")
            [[ -n "$code" && "$code" != 000 ]] || { echo "admin API ok, but nothing answers on $proxy:80"; return 1; }
            echo "admin API ok, port 80 -> $code"; return 0 ;;
        guacamole)
            [[ "$(docker inspect -f '{{.State.Running}}' patfixit_guacamole_guacd 2>/dev/null)" == true ]] || { echo "patfixit_guacamole_guacd isn't running"; return 1; }
            [[ "$(app_state guacamole_db)" == running ]] || { echo "database is $(app_state guacamole_db)"; return 1; }
            code=$(http_code "$url/")
            [[ "$code" == 200 ]] && { echo "GET / -> 200; database and guacd running"; return 0; }
            echo "GET / -> $code"; return 1 ;;
        rustdesk) echo "no web UI; container running"; return 0 ;;   # retired, but may still be deployed
        kuku-relay)
            body=$(http_body "$url/healthz")
            [[ "$body" == *'"ok":true'* && "$body" == *'"mode":"self_hosted"'* ]] && { echo "GET /healthz -> ok, private mode"; return 0; }
            echo "GET /healthz -> '${body:0:60}'"; return 1 ;;
        activepieces)
            code=$(http_code "$url/api/v1/flags")
            [[ "$code" == 200 ]] && { echo "GET /api/v1/flags -> 200"; return 0; }
            echo "GET /api/v1/flags -> $code"; return 1 ;;
        vaultwarden)
            code=$(http_code "$url/alive"); [[ "$code" == 200 ]] && { echo "GET /alive -> 200"; return 0; }
            echo "GET /alive -> $code"; return 1 ;;
        jellyfin)
            body=$(http_body "$url/health"); [[ "$body" == Healthy ]] && { echo "GET /health -> Healthy"; return 0; }
            echo "GET /health -> '${body:0:40}'"; return 1 ;;
        filebrowser)
            body=$(http_body "$url/health"); [[ "$body" == *OK* ]] && { echo "GET /health -> OK"; return 0; }
            echo "GET /health -> '${body:0:40}'"; return 1 ;;
        grafana)
            body=$(http_body "$url/api/health"); [[ "$body" == *'"ok"'* ]] && { echo "GET /api/health -> database ok"; return 0; }
            echo "GET /api/health -> '${body:0:60}'"; return 1 ;;
        nextcloud)
            body=$(http_body "$url/status.php")
            [[ "$body" == *'"installed":true'* ]] && { echo "status.php -> installed"; return 0; }
            [[ "$body" == *'"installed":false'* ]] && { echo "status.php answers, but setup isn't finished"; return 2; }
            echo "status.php -> '${body:0:60}'"; return 1 ;;
    esac
    code=$(http_code "$url/")
    case "$code" in
        2??|3??|401) echo "GET / -> $code"; return 0 ;;
        000) echo "no answer on $url"; return 1 ;;
        *)   echo "GET / -> $code"; return 1 ;;
    esac
}

wait_functional() {  # wait_functional NAME -> keeps trying until it works or VERIFY_TIMEOUT runs out
    local name=$1 waited=0 out rc
    while :; do
        out=$(functional_check "$name"); rc=$?
        (( rc == 0 )) && { echo "$out"; return 0; }
        (( waited >= VERIFY_TIMEOUT )) && { echo "$out (after ${waited}s)"; return "$rc"; }
        sleep 5; waited=$((waited + 5))
    done
}

https_checks() {
    local u host port days end
    [[ -n "${HTTPS_URLS:-}" ]] || { chk normal WARN "HTTPS endpoints" "not checked; set HTTPS_URLS=\"https://app.example.com ...\""; return; }
    for u in $HTTPS_URLS; do
        if ! curl -sS -o /dev/null -m 15 "$u" 2>/dev/null; then chk normal FAIL "HTTPS $u" "no valid TLS answer"; continue; fi
        host=${u#https://}; host=${host%%/*}; port=443
        [[ "$host" == *:* ]] && { port=${host##*:}; host=${host%:*}; }
        end=$(echo | openssl s_client -servername "$host" -connect "$host:$port" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
        days=$(( ( $(date -d "$end" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))
        if (( days < 14 )); then chk normal WARN "HTTPS $u" "certificate expires in ${days} days"
        else chk normal PASS "HTTPS $u" "valid certificate, $days days left"; fi
    done
}

# ========================= PREFLIGHT =========================
preflight() {
    local apps a tmp img arch n out
    mapfile -t apps < <(selected_apps)
    echo "${BOLD}PatFixIt pre-deployment checklist — target $VERSION — $(date '+%F %T')${NC}"
    echo "Host: $(hostname)  arch: $(arch_name)  data: $BASE  apps: ${#apps[@]}"
    echo

    # 1-2. Version and release
    chk critical PASS "Script version" "$VERSION"
    if git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1; then
        local head remote dirty
        git -C "$REPO" fetch -q origin 2>/dev/null
        head=$(git -C "$REPO" rev-parse --short HEAD); remote=$(git -C "$REPO" rev-parse --short origin/main 2>/dev/null || echo "?")
        dirty=$(git -C "$REPO" status --porcelain --untracked-files=no)
        if [[ "$head" == "$remote" ]]; then chk critical PASS "Code matches origin/main" "$head"
        else chk critical FAIL "Code matches origin/main" "local $head, origin/main $remote — run git pull"; fi
        [[ -z "$dirty" ]] && chk critical PASS "No local code changes" "clean" \
                          || chk critical FAIL "No local code changes" "modified: $(echo "$dirty" | awk '{print $2}' | xargs)"
        if git -C "$REPO" ls-remote --exit-code --tags origin "v$VERSION" >/dev/null 2>&1; then chk normal PASS "Release tag v$VERSION" "exists"
        else chk normal WARN "Release tag v$VERSION" "not tagged; deploying commit $head"; fi
    else
        chk normal WARN "Git checkout" "not a git clone; can't confirm the code matches the release"
    fi

    # Host
    if docker info >/dev/null 2>&1; then chk critical PASS "Docker daemon" "$(docker version --format '{{.Server.Version}}')"
    else chk critical FAIL "Docker daemon" "not reachable"; print_summary; return 1; fi
    n=$(df -BG --output=avail "$BASE" | tail -1 | tr -dc 0-9)
    (( n >= MIN_FREE_GB )) && chk critical PASS "Free disk ($BASE)" "${n}GB" || chk critical FAIL "Free disk ($BASE)" "${n}GB (< ${MIN_FREE_GB}GB)"
    n=$(df -BG --output=avail "$(docker info -f '{{.DockerRootDir}}')" | tail -1 | tr -dc 0-9)
    (( n >= MIN_FREE_GB )) && chk critical PASS "Free disk (Docker images)" "${n}GB" || chk critical FAIL "Free disk (Docker images)" "${n}GB (< ${MIN_FREE_GB}GB)"

    # 4. Settings and secrets
    out=$(read_env_file "$ENV_FILE" 2>&1 >/dev/null)
    [[ -z "$out" ]] && chk normal PASS "Settings file parses" "$ENV_FILE" || chk normal WARN "Settings file parses" "$(echo "$out" | tail -1 | cut -c1-90)"
    [[ "$PUID" != 0 && "$PGID" != 0 ]] && chk critical PASS "Apps don't run as root" "PUID/PGID $PUID:$PGID" \
                                       || chk critical FAIL "Apps don't run as root" "PUID/PGID $PUID:$PGID"
    local admin_on_lan=""
    for a in "${apps[@]}"; do
        [[ "$ADMIN_APPS" == *" $a "* ]] || continue
        grep -q -- '-> 0\.0\.0\.0' <<< "$(docker port "patfixit_$a" 2>/dev/null)" && admin_on_lan+="$a "
    done
    if [[ -n "$admin_on_lan" && "$ADMIN_BIND" == 127.0.0.1 ]]; then
        chk normal WARN "Admin apps exposure" "${admin_on_lan% } will become local-only (ADMIN_BIND=127.0.0.1)"
    else chk normal PASS "Admin apps exposure" "ADMIN_BIND=$ADMIN_BIND"; fi
    local mode; mode=$(stat -c %a "$CREDS_FILE" 2>/dev/null)
    [[ "$mode" == 600 ]] && chk critical PASS "Secrets file permissions" "600, $(stat -c %U "$CREDS_FILE")" \
                         || chk critical FAIL "Secrets file permissions" "${mode:-missing} (expected 600)"

    # 3, 5, 7. Compose, images, volumes, dependencies — generated in a scratch copy, nothing on disk changes
    tmp=$(mktemp -d)
    cp "$CREDS_FILE" "$tmp/creds" 2>/dev/null; touch "$tmp/creds"
    arch=$(arch_name)
    local changed="" invalid="" noimg="" deps=""
    for a in "${apps[@]}"; do
        local d="$tmp/$a"
        preview_compose "$a" "$d" "$tmp/creds" || { invalid+="$a "; continue; }
        (cd "$d" && docker compose config -q 2>/dev/null) || invalid+="$a "
        cmp -s <(grep -v '^#' "$d/docker-compose.yml") <(grep -v '^#' "$DATA/$a/docker-compose.yml" 2>/dev/null) || changed+="$a "
        while read -r img; do
            out=$(timeout 30 docker manifest inspect -v "$img" 2>/dev/null) || { noimg+="$img "; continue; }
            grep -q "\"architecture\": \"$arch\"" <<< "$out" || noimg+="$img(no $arch) "
        done < <(awk '$1 == "image:" {print $2}' "$d/docker-compose.yml")
        local need; for need in ${APP_NEEDS[$a]:-}; do grep -q "^$need " "$APPS_FILE" || deps+="$a→$need "; done
    done
    [[ -z "$invalid" ]] && chk critical PASS "Compose files valid" "${#apps[@]} apps, docker compose config" \
                    || chk critical FAIL "Compose files valid" "invalid: ${invalid% }"
    [[ -z "$changed" ]] && chk normal PASS "Compose changes" "none" || chk normal WARN "Compose changes" "will change: ${changed% }"
    [[ -z "$noimg" ]] && chk critical PASS "Images available ($arch)" "all pullable" \
                      || chk critical FAIL "Images available ($arch)" "${noimg% }"
    [[ -z "$deps" ]] && chk critical PASS "App dependencies" "all present" || chk critical FAIL "App dependencies" "missing: ${deps% }"

    # 5. Database compatibility
    local pv
    if [[ -f "$DATA/postgres/data/PG_VERSION" ]]; then
        pv=$(cat "$DATA/postgres/data/PG_VERSION")
        [[ "$(app_image postgres)" == postgres:"$pv"* ]] && chk critical PASS "Postgres data version" "$pv matches image" \
            || chk critical FAIL "Postgres data version" "data is $pv, image is $(app_image postgres) — needs pg_upgrade"
    fi
    if [[ -f "$DATA/immich/postgres/PG_VERSION" ]]; then
        pv=$(cat "$DATA/immich/postgres/PG_VERSION")
        [[ "$IMMICH_DB_IMAGE" == *:"$pv"-* ]] && chk critical PASS "Immich database version" "$pv matches image" \
            || chk critical FAIL "Immich database version" "data is $pv, image is $IMMICH_DB_IMAGE"
    fi
    if [[ -f "$DATA/guacamole/postgres/PG_VERSION" ]]; then
        pv=$(cat "$DATA/guacamole/postgres/PG_VERSION")
        [[ "$GUACAMOLE_DB_IMAGE" == postgres:"$pv"-* ]] && chk critical PASS "Guacamole database version" "$pv matches image" \
            || chk critical FAIL "Guacamole database version" "data is $pv, image is $GUACAMOLE_DB_IMAGE"
    fi
    if grep -q '^mongodb ' "$APPS_FILE" && [[ -n "$(ls -A "$DATA/mongodb/data" 2>/dev/null)" ]]; then
        local cur new; cur=$(docker inspect -f '{{.Config.Image}}' patfixit_mongodb 2>/dev/null); new=$(mongo_image 2>/dev/null)
        if [[ -n "$cur" && "$cur" != "$new" ]]; then chk critical FAIL "MongoDB data compatibility" "image would change $cur → $new; data can't move between these"
        else chk critical PASS "MongoDB data compatibility" "image unchanged (${new})"; fi
    fi
    if [[ -d "$DATA/immich/upload" && -n "$(ls -A "$DATA/immich/upload" 2>/dev/null)" ]]; then
        chk normal WARN "Immich old upload folder" "data/immich/upload has files; 19.2.0+ uses data/immich/library"
    fi

    # 6. Backups
    local newest age
    newest=$(newest_backup)
    if [[ -z "$newest" ]]; then chk critical FAIL "Recent backup" "none — run: sudo ./patfixit.sh backup"
    else
        age=$(( ( $(date +%s) - $(stat -c %Y "$newest") ) / 3600 ))
        (( age <= 24 )) && chk normal PASS "Recent backup" "$(basename "$newest"), ${age}h old" \
                        || chk normal WARN "Recent backup" "$(basename "$newest") is ${age}h old (deploy makes a fresh one)"
        local sum; backup_checksum "$newest"; sum=$?
        if (( sum == 1 )); then chk critical FAIL "Backup integrity" "$(basename "$newest") doesn't match its .sha256"
        elif backup_is_valid "$newest" 2>/dev/null; then
            chk critical PASS "Backup integrity" "$(basename "$newest") readable and complete$( (( sum == 0 )) && echo ", checksum OK")"
        else chk critical FAIL "Backup integrity" "$(basename "$newest") is damaged"; fi
    fi
    [[ -x /usr/local/bin/patfixit-backup ]] && chk normal PASS "Nightly backups" "installed" || chk normal WARN "Nightly backups" "not set up"

    # 10-11. Current health and connectivity (before the change)
    local down="" broken="" r
    for a in "${apps[@]}"; do
        case "$(app_state "$a")" in running|starting) ;; *) down+="$a " ;; esac
        r=$(functional_check "$a") || broken+="$a($r) "
    done
    [[ -z "$down" ]] && chk normal PASS "Containers running now" "${#apps[@]}/${#apps[@]}" \
                     || chk normal WARN "Containers running now" "not running: ${down% } (deploy may fix these)"
    [[ -z "$broken" ]] && chk normal PASS "Apps functional now" "all answered" \
                       || chk normal WARN "Apps functional now" "${broken% }"
    https_checks
    rm -rf "$tmp"

    print_summary
    (( BLOCKED == 0 ))
}

# ========================= SNAPSHOT / ROLLBACK =========================
snapshot() {  # snapshot TS APPS... -> keeps compose files, settings and the exact images now running
    local ts=$1 snap="$RELEASES/$1" a c; shift
    mkdir -p "$snap/compose"; chmod 700 "$RELEASES" "$snap"
    {
        echo "FROM_VERSION=$( (bash "$SCRIPT" version 2>/dev/null || echo unknown) | awk '{print $2}')"
        echo "FROM_COMMIT=$(git -C "$REPO" rev-parse HEAD 2>/dev/null)"
        echo "APPS=$*"
    } > "$snap/meta"
    cp -p "$ENV_FILE" "$APPS_FILE" "$snap/"
    for a in "$@"; do
        mkdir -p "$snap/compose/$a"
        cp -p "$DATA/$a"/docker-compose*.yml "$snap/compose/$a/" 2>/dev/null
    done
    : > "$snap/images.tsv"
    for c in $(docker ps -a --format '{{.Names}}' | grep '^patfixit_'); do
        local ref id
        ref=$(docker inspect -f '{{.Config.Image}}' "$c"); id=$(docker inspect -f '{{.Image}}' "$c")
        docker tag "$id" "patfixit-rollback/${c#patfixit_}:$ts" 2>/dev/null   # keeps the old image from being pruned
        printf '%s\t%s\t%s\n' "$c" "$ref" "$id" >> "$snap/images.tsv"
    done
    log "📸 Snapshot $ts: $(wc -l < "$snap/images.tsv") containers, $# apps"
}

rollback() {  # rollback SNAPSHOT_DIR
    local snap=$1 a c ref id rc=0
    [[ -f "$snap/meta" ]] || die "Not a snapshot: $snap"
    local FROM_VERSION FROM_COMMIT APPS_SNAP
    FROM_VERSION=$(sed -n 's/^FROM_VERSION=//p' "$snap/meta"); FROM_COMMIT=$(sed -n 's/^FROM_COMMIT=//p' "$snap/meta")
    APPS_SNAP=$(sed -n 's/^APPS=//p' "$snap/meta")
    warn "⏪ Rolling back to the snapshot $(basename "$snap") (PatFixIt $FROM_VERSION)"
    local later; later=$(awk 'NR == FNR {seen[$1] = 1; next} NF && !($1 in seen)' "$snap/apps.map" "$APPS_FILE")   # deployed since the snapshot
    cp -p "$snap/patfixit.env" "$ENV_FILE"; cp -p "$snap/apps.map" "$APPS_FILE"
    [[ -z "$later" ]] || printf '%s\n' "$later" >> "$APPS_FILE"
    while IFS=$'\t' read -r c ref id; do
        docker tag "$id" "$ref" 2>/dev/null || { error "Image for $c is gone: $id"; rc=1; }
    done < "$snap/images.tsv"
    for a in $APPS_SNAP; do
        [[ -f "$snap/compose/$a/docker-compose.yml" ]] || { error "❌ $a: no compose file in the snapshot — left as it is"; rc=1; continue; }
        cp -p "$snap/compose/$a"/docker-compose*.yml "$DATA/$a/" 2>/dev/null
        if [[ -f "$DATA/$a/docker-compose.yml" ]]; then
            if (cd "$DATA/$a" && docker compose up -d --force-recreate --remove-orphans --pull never) >>"$LOG_FILE" 2>&1; then
                log "⏪ $a restored"
            else error "❌ $a didn't restore"; rc=1; fi
        fi
    done
    if [[ -n "$FROM_COMMIT" && "$FROM_COMMIT" != "$(git -C "$REPO" rev-parse HEAD 2>/dev/null)" ]] \
       && git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1; then
        if git -C "$REPO" checkout -q "$FROM_COMMIT" 2>/dev/null; then
            info "ℹ️ Script code is back at ${FROM_COMMIT:0:7}. Return to the latest with: git -C $REPO checkout main"
        else warn "⚠️ Couldn't put the script code back to ${FROM_COMMIT:0:7}"; fi
    fi
    warn "⚠️ App data was not rolled back. If an app changed its database during the deploy, restore the"
    warn "   pre-deploy backup: sudo $SCRIPT restore $(sed -n 's/^BACKUP=//p' "$snap/meta")"
    return $rc
}

list_snapshots() {  # newest first. A deploy that was cancelled or refused leaves only a log, which is no snapshot
    find "$RELEASES" -mindepth 2 -maxdepth 2 -name meta -printf '%h\n' 2>/dev/null | sed 's|.*/||' | sort -r
}

prune_snapshots() {  # prune_snapshots KEEP -> deletes older snapshots with the images they hold on to
    local keep=$1 ts tag
    [[ "$keep" =~ ^[1-9][0-9]*$ ]] || { error "Keep count '$keep' must be 1 or more"; return 1; }
    while IFS= read -r ts; do
        [[ "$ts" =~ ^[0-9]{8}-[0-9]{6}$ ]] || continue
        while IFS= read -r tag; do
            [[ "$tag" == patfixit-rollback/*:"$ts" ]] || continue
            docker rmi "$tag" >/dev/null 2>&1 || warn "⚠️ Could not remove $tag"
        done < <(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null)
        rm -rf "${RELEASES:?}/$ts"
        log "🗑️ Snapshot $ts deleted"
    done < <(list_snapshots | tail -n +$((keep + 1)))
}

# ========================= DEPLOY =========================
verify_all() {  # verify_all APPS... -> functional table; 1 if any app is broken
    local a out rc fail=0
    for a in "$@"; do
        out=$(wait_functional "$a"); rc=$?
        case $rc in
            0) chk critical PASS "Functional: $a" "$out" ;;
            2) chk normal WARN "Functional: $a" "$out" ;;
            *) chk critical FAIL "Functional: $a" "$out"; fail=1 ;;
        esac
    done
    https_checks
    return $fail
}

deploy_release() {
    local apps ts snap answer rc newest
    mapfile -t apps < <(selected_apps)
    (( ${#apps[@]} )) || die "No apps deployed — nothing to roll out."
    ts=$(date +%Y%m%d-%H%M%S); snap="$RELEASES/$ts"; mkdir -p "$snap"; chmod 700 "$RELEASES"
    exec > >(tee -a "$snap/release.log") 2>&1

    preflight || { error "❌ Pre-flight failed. Nothing was changed."; exit 1; }
    echo
    echo "${BOLD}About to redeploy ${#apps[@]} apps with PatFixIt $VERSION:${NC} ${apps[*]}"
    echo "This recreates their containers (a short outage each), after a fresh backup and snapshot."
    if [[ "${CONFIRM:-}" != "DEPLOY $VERSION" ]]; then
        [[ -t 0 ]] || { error "Not confirmed. Run interactively, or set CONFIRM=\"DEPLOY $VERSION\"."; exit 3; }
        read -r -p "Type DEPLOY $VERSION to continue: " answer
        [[ "$answer" == "DEPLOY $VERSION" ]] || { error "Not confirmed. Nothing was changed."; exit 3; }
    fi
    ROWS=(); BLOCKED=0

    snapshot "$ts" "${apps[@]}"
    backup_now || { error "❌ Backup failed. Nothing was deployed."; exit 1; }
    newest=$(newest_backup)
    [[ -n "$newest" ]] && verify_backup "$newest" || { error "❌ The new backup didn't verify. Nothing was deployed."; exit 1; }
    echo "BACKUP=$newest" >> "$snap/meta"
    log "💾 Pre-deploy backup verified: $newest"

    log "🚀 Deploying ${apps[*]}"
    bash "$SCRIPT" deploy "${apps[@]}"; rc=$?
    (( rc == 0 )) || warn "⚠️ Deploy reported a problem (exit $rc); checking each app anyway"

    echo; echo "${BOLD}Post-deploy verification${NC}"
    if verify_all "${apps[@]}" && (( rc == 0 )); then
        print_summary
        log "✅ PatFixIt $VERSION deployed and verified. Snapshot for rollback: $snap"
        bash "$SCRIPT" status
        echo "Log: $snap/release.log"
        return 0
    fi
    print_summary
    if [[ "${NO_ROLLBACK:-}" == 1 ]]; then
        warn "⚠️ Verification failed; NO_ROLLBACK=1 so the new version stays. Roll back with: sudo $0 rollback $ts"
        return 1
    fi
    rollback "$snap"
    echo; echo "${BOLD}Verification after rollback${NC}"; ROWS=(); BLOCKED=0
    verify_all "${apps[@]}"; print_summary
    error "❌ Deploy rolled back. Log: $snap/release.log"
    return 1
}

usage_release() { sed -n '3,17p' "$0" | sed 's/^# \{0,1\}//'; }

release_main() {
case "${1:-}" in
    preflight|deploy|verify|rollback|snapshots|prune) ;;
    -h|--help|help|"") usage_release; exit 0 ;;
    *) usage_release >&2; exit 2 ;;
esac
[[ $EUID -eq 0 ]] || { echo "Run as root: sudo $0 $*" >&2; exit 2; }
validate_base; ensure_layout; load_config
case "$1" in preflight|deploy|verify) check_selected_apps ;; esac
case "$1" in
    preflight) preflight ;;
    deploy)    deploy_release ;;
    verify)    mapfile -t _apps < <(selected_apps); (( ${#_apps[@]} )) || die "No apps deployed — nothing to verify."; verify_all "${_apps[@]}"; rc=$?; print_summary; exit $rc ;;
    snapshots) snap=$(list_snapshots); echo "${snap:-No snapshots yet.}" ;;
    prune)     ask_tty "Delete all but the newest ${2:-3} snapshots, with the old images they keep? You can't roll back to those any more." || die "Cancelled."
               prune_snapshots "${2:-3}" ;;
    rollback)  snap=${2:-$(list_snapshots | awk 'NR == 1')}
               [[ -n "$snap" ]] || die "No snapshots."
               [[ "$snap" == /* ]] || snap="$RELEASES/$snap"
               ask_tty "Roll back to $(basename "$snap")? Containers are recreated from the snapshot." || die "Cancelled."
               rollback "${snap%/}" ;;
esac
}

# Run only when executed, not when sourced (lets tests load the functions)
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then release_main "$@"; fi
