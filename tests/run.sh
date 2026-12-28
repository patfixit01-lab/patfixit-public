#!/usr/bin/env bash
# PatFixIt tests. Uses a fake `docker` and a temporary folder: no real containers,
# no changes outside that folder.   Run: bash tests/run.sh
# shellcheck disable=SC2016  # snippets are expanded by the child shell, not here
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/patfixit.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
# FAKE_STATE_<app> sets an app's state, FAKE_CRASH names an app that keeps restarting.
echo "docker $*" >> "$FAKE_LOG"
app="${*: -1}"; app="${app#patfixit_}"; var="FAKE_STATE_${app//-/_}"
case "$*" in
    "compose version"*) exit 0 ;;
    "compose --help") [[ -z "${FAKE_PULL:-}" ]] || echo "      --progress string  Set type of progress output (auto, tty, plain, json, quiet)" ;;
    "compose --progress json pull") cat "$FAKE_PULL"; sleep "${FAKE_PULL_SECONDS:-0}"; exit "${FAKE_PULL_RC:-0}" ;;
    "version --format"*) echo "${FAKE_MINAPI:-1.24}" ;;
    "manifest inspect"*) [[ -n "${FAKE_MANIFEST:-}" ]] && cat "$FAKE_MANIFEST" ;;
    "image inspect "[!-]*) [[ -z "${FAKE_NO_IMAGE:-}" ]] || exit 1 ;;
    *'project.working_dir"}} patfixit_'*) c="${*: -1}"; [[ -z "${FAKE_FOREIGN:-}" || "$c" != "$FAKE_FOREIGN" ]] || echo "/root/patfixit/data/${app%%_*}" ;;
    *RestartCount*) if [[ "${FAKE_CRASH:-}" == "$app" ]]; then date +%s%N; else echo 0; fi ;;
    inspect*) [[ "${!var:-}" == missing ]] && { echo; exit 1; }; echo "${!var:-running}" ;;
    logs*) echo "fatal: example crash" ;;
    *initdb.sh*) echo "${FAKE_GUAC_SQL-CREATE TABLE guacamole_user (); INSERT INTO guacamole_entity VALUES ('guacadmin', 'USER');}"; exit "${FAKE_GUAC_RC:-0}" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker"

pass=0; fail=0; n=0
t() {  # t DESCRIPTION SNIPPET  (the snippet's exit code decides)
    local out; n=$((n + 1))
    if out=$(env PATH="$TMP/bin:$PATH" FAKE_LOG="$TMP/docker.log" PATFIXIT_HOME="$TMP/home$n" PATFIXIT_IP=192.0.2.10 \
        PATFIXIT_STARTUP_WAIT=2 NON_INTERACTIVE=true PATFIXIT_LOCK="$TMP/change.lock" SCRIPT="$SCRIPT" TMP="$TMP" \
        bash -c 'source "$SCRIPT"; ensure_layout; load_config; detect_compose
                 '"$2" 2>&1 < /dev/null); then
        pass=$((pass + 1)); echo "ok   $1"
    else
        fail=$((fail + 1)); echo "FAIL $1"; printf '%s\n' "$out" | tail -n 8 | sed 's/^/       /'
    fi
}

# --- deleting
t "purge '' keeps every app's data"        'deploy_many ntfy; ! remove_app "" purge && [[ -d $DATA/ntfy ]]'
t "purge ../backups keeps backups"         'touch "$BACKUP/x"; ! remove_app ../backups purge && [[ -f $BACKUP/x ]]'
t "purge .. reports failure"               '! remove_app .. purge'
t "purge deletes only the named app"       'deploy_many ntfy dozzle; remove_app ntfy purge; [[ ! -e $DATA/ntfy && -d $DATA/dozzle ]]'
t "remove keeps data, purge works after"   'deploy_many ntfy; remove_app ntfy && [[ -d $DATA/ntfy ]] && remove_app ntfy purge && [[ ! -e $DATA/ntfy ]]'
t "remove with one bad name does nothing"  'deploy_many ntfy; ! remove_many purge ntfy nope && [[ -d $DATA/ntfy ]]'
for bad in / /etc /root /home/../etc relative/path "/tmp/a b"; do
    t "PATFIXIT_HOME='$bad' is refused"    '! (BASE="'"$bad"'"; validate_base)'
done
t "normal PATFIXIT_HOME is accepted"       '(BASE=/opt/patfixit; validate_base)'

# --- deploying
t "every app gets a valid compose file"    'for a in "${APP_ORDER[@]}"; do mkdir -p "$DATA/$a"; write_compose "$a" 0.0.0.0 1234 "$DATA/$a"; done
                                            python3 -c "import yaml,glob,sys; f=glob.glob(sys.argv[1]+\"/*/docker-compose.yml\"); [yaml.safe_load(open(x))[\"services\"] for x in f]; assert len(f)==int(sys.argv[2])" "$DATA" "${#APP_ORDER[@]}"'
t "paperless brings redis, redis first"    'deploy_many paperless; [[ "$(deployed_apps | xargs)" == "redis paperless" ]]'
t "running redis is left alone"            'deploy_many redis; [[ "$(with_needed_apps paperless | xargs)" == paperless ]]'
t "no duplicates when both are picked"     '[[ "$(with_needed_apps paperless redis ntfy | xargs)" == "redis paperless ntfy" ]]'
t "homarr deploy tells you the server address" 'out=$(deploy_many homarr 2>&1); grep -q "Usual server address.*http://192.0.2.10" <<< "$out"'
t "other apps get no setup hint"           'out=$(deploy_many ntfy 2>&1); ! grep -q "Usual server address" <<< "$out"'
t "immich waits for a healthy database and Redis" 'deploy_many immich; f=$DATA/immich/docker-compose.yml
    [[ $(grep -c "condition: service_healthy" "$f") == 2 ]] && grep -q "pg_isready --username=postgres --dbname=immich" "$f"'
t "typo deploys nothing"                  '! deploy_many ntfy jellyfim && [[ ! -s $APPS_FILE ]]'
t "crash loop is reported as a failure"    'export FAKE_CRASH=ntfy; ! out=$(deploy_many ntfy 2>&1) && [[ "$out" == *"keeps crashing"*"example crash"* ]]'
t "hand edits survive a redeploy"          'deploy_many scrutiny; echo "# c" >> $DATA/scrutiny/docker-compose.yml; sed -i "s/SYS_RAWIO/SYS_ADMIN/" $DATA/scrutiny/docker-compose.yml
                                            deploy_many scrutiny; grep -q SYS_ADMIN $DATA/scrutiny/docker-compose.yml.bak-*'
t "unchanged redeploy leaves no backup"    'deploy_many ntfy; deploy_many ntfy; [[ $(ls $DATA/ntfy | wc -l) -eq 1 ]]'
t "port stays the same on redeploy"        'deploy_many ntfy; a=$(app_port_of ntfy); deploy_many ntfy; [[ $a == "$(app_port_of ntfy)" ]]'

t "activepieces runs without Redis/Postgres" 'mkdir -p $DATA/activepieces; write_compose activepieces 0.0.0.0 8032 $DATA/activepieces
                                            grep -q "AP_DB_TYPE: \"PGLITE\"" $DATA/activepieces/docker-compose.yml && grep -q "AP_REDIS_TYPE: \"MEMORY\"" $DATA/activepieces/docker-compose.yml'
t "immich gets its database, redis and ML" 'mkdir -p $DATA/immich; write_compose immich 0.0.0.0 2283 $DATA/immich
                                            python3 -c "import yaml,sys; c=yaml.safe_load(open(sys.argv[1])); s=c[\"services\"]
assert sorted(s)==[\"immich\",\"immich-db\",\"immich-ml\",\"immich-redis\"]
e=s[\"immich\"][\"environment\"]; assert e[\"DB_HOSTNAME\"]==\"immich-db\" and e[\"DB_PASSWORD\"]==s[\"immich-db\"][\"environment\"][\"POSTGRES_PASSWORD\"]
assert s[\"immich\"][\"container_name\"]==\"patfixit_immich\" and \"immich_internal\" in c[\"networks\"]
assert s[\"immich-db\"][\"networks\"]==[\"immich_internal\"]" $DATA/immich/docker-compose.yml'
t "PUID 0 is replaced and saved"           'printf "PUID=0\nPGID=0\n" >> "$ENV_FILE"; load_config 2>/dev/null; [[ $PUID != 0 && $PGID != 0 ]] && grep -q "^PUID=$PUID$" "$ENV_FILE"'
t "new settings never use root"            '[[ $PUID != 0 && $PGID != 0 ]]'
t "filebrowser folders belong to PUID"     'd=$DATA/filebrowser; mkdir -p $d; app_prepare_dirs filebrowser $d; write_compose filebrowser 0.0.0.0 8031 $d
                                            [[ $(stat -c %u $d/config) == "$PUID" ]] && grep -q "user: \"$PUID:$PGID\"" $d/docker-compose.yml'
t "mongodb: x86 without AVX gets 4.4"      'host_arch() { echo x86_64; }; cpu_flags() { echo "fpu sse2 sse4_2"; }; [[ $(mongo_image 2>/dev/null) == mongo:4.4 ]]'
t "mongodb: x86 with AVX gets latest"      'host_arch() { echo x86_64; }; cpu_flags() { echo "fpu avx avx2"; }; [[ $(mongo_image) == mongo:latest ]]'
t "mongodb: Raspberry Pi 4 gets 4.4.18"    'host_arch() { echo aarch64; }; cpu_flags() { echo "fp asimd evtstrm crc32 cpuid"; }; [[ $(mongo_image 2>/dev/null) == mongo:4.4.18 ]]'
t "mongodb: Raspberry Pi 5 gets latest"    'host_arch() { echo aarch64; }; cpu_flags() { echo "fp asimd atomics fphp dcpop asimddp"; }; [[ $(mongo_image) == mongo:latest ]]'
t "homarr: new installs get 1.x"           'mkdir -p $DATA/homarr; write_compose homarr 0.0.0.0 8004 $DATA/homarr; f=$DATA/homarr/docker-compose.yml
                                            grep -q homarr-labs/homarr $f && grep -q SECRET_ENCRYPTION_KEY $f && grep -q ":/appdata" $f'
t "homarr: 0.x installs are kept as 0.x"   'mkdir -p $DATA/homarr; echo "    image: ghcr.io/ajnart/homarr:latest" > $DATA/homarr/docker-compose.yml
                                            write_compose homarr 0.0.0.0 8004 $DATA/homarr 2>/dev/null; f=$DATA/homarr/docker-compose.yml
                                            grep -q ajnart/homarr $f && grep -q /app/data/configs $f && ! grep -q SECRET_ENCRYPTION_KEY $f'

t "settings file is never run as code"     'printf "BIND_ADDR=0.0.0.0\n\$(touch /tmp/pwned_patfixit)\nMEM_LIMIT=1g # note\nTZ=\"Europe/Paris\"\n" > "$ENV_FILE"; rm -f /tmp/pwned_patfixit
                                            load_config 2>/dev/null; [[ ! -e /tmp/pwned_patfixit && $MEM_LIMIT == 1g && $TZ == Europe/Paris ]]'
t "bad bind address falls back to local"   'printf "BIND_ADDR=0.0.0.0;rm\n" > "$ENV_FILE"; load_config 2>/dev/null; [[ $BIND_ADDR == 127.0.0.1 ]]'
t "admin apps listen on ADMIN_BIND"        'ADMIN_BIND=127.0.0.1; BIND_ADDR=0.0.0.0; [[ $(app_bind dozzle) == 127.0.0.1 && $(app_bind portainer) == 127.0.0.1 && $(app_bind jellyfin) == 0.0.0.0 ]]'
t "ADMIN_BIND can open admin apps up"      'ADMIN_BIND=0.0.0.0; [[ $(app_bind glances) == 0.0.0.0 ]]'
t "watchtower only reports by default"     'AUTO_UPDATE=false; mkdir -p $DATA/watchtower; write_compose watchtower 0.0.0.0 - $DATA/watchtower; grep -q WATCHTOWER_MONITOR_ONLY $DATA/watchtower/docker-compose.yml'
t "watchtower updates when AUTO_UPDATE=true" 'AUTO_UPDATE=true; write_compose watchtower 0.0.0.0 - $DATA/watchtower; ! grep -q WATCHTOWER_MONITOR_ONLY $DATA/watchtower/docker-compose.yml'
t "compose files point to the override"    'mkdir -p $DATA/it-tools; write_compose it-tools 0.0.0.0 8085 $DATA/it-tools; grep -q docker-compose.override.yml $DATA/it-tools/docker-compose.yml'
t "nightly script is valid and dumps DBs"  'nightly_backup_script > $BASE/nb.sh; bash -n $BASE/nb.sh && grep -q "dump_databases \"\$BASE/data\"" $BASE/nb.sh'
t "database dumps are written"             'docker() { case "$1 $2" in "inspect -f") echo true ;; "exec patfixit_postgres") echo "-- dump" ;; *) return 1 ;; esac; }
                                            dump_databases $DATA 2>/dev/null; zcat $DATA/postgres/dumps/postgres.sql.gz | grep -q "^-- dump"'
t "a failed dump leaves no empty file"     'docker() { case "$1 $2" in "inspect -f") echo true ;; *) return 1 ;; esac; }
                                            ! dump_databases $DATA 2>/dev/null && [[ ! -e $DATA/mariadb/dumps/mariadb.sql.gz.partial ]]'

t "stable app without healthcheck passes"  'STARTUP_WAIT=4; sleep() { :; }
                                            docker() { case "$*" in *RestartCount*) echo 0 ;; *State.Health*) echo "" ;; *) return 1 ;; esac; }
                                            app_state() { echo running; }; stays_up demo'
t "crash-looping app fails"                'STARTUP_WAIT=4; sleep() { :; }; echo 0 > $BASE/rc
                                            docker() { case "$*" in *RestartCount*) n=$(( $(cat $BASE/rc) + 1 )); echo $n > $BASE/rc; echo $n ;; *) echo "" ;; esac; }
                                            app_state() { echo running; }; ! stays_up demo'
t "unhealthy app fails"                    'STARTUP_WAIT=4; sleep() { :; }
                                            docker() { case "$*" in *RestartCount*) echo 0 ;; *State.Health*) echo yes ;; esac; }
                                            app_state() { echo unhealthy; }; ! stays_up demo'
t "healthy app passes early"               'STARTUP_WAIT=4; sleep() { :; }
                                            docker() { case "$*" in *RestartCount*) echo 0 ;; *State.Health*) echo yes ;; esac; }
                                            app_state() { echo running; }; stays_up demo'

# --- release tool (tools/release.sh)
R='source "${SCRIPT%/*}/tools/release.sh"; REPO=$BASE; ensure_layout; load_config'
t "release: critical FAIL blocks deploy"   "$R"'; chk normal FAIL x y >/dev/null; (( BLOCKED == 0 )) && chk critical FAIL a b >/dev/null && (( BLOCKED == 1 ))'
t "release: immich must answer pong"       "$R"'; record_app immich 2283; app_state() { echo running; }
                                            curl() { echo pong; }; docker() { echo true; }; functional_check immich'
t "release: immich without DB fails"       "$R"'; record_app immich 2283; app_state() { echo running; }
                                            curl() { echo pong; }; docker() { echo false; }; ! functional_check immich'
t "release: activepieces flags must be 200" "$R"'; record_app activepieces 8032; app_state() { echo running; }
                                            curl() { echo 500; }; ! functional_check activepieces && curl() { echo 200; } && functional_check activepieces'
t "release: no answer is a failure"        "$R"'; record_app it-tools 8085; app_state() { echo running; }; curl() { echo 000; }; ! functional_check it-tools'
t "release: stopped container fails"       "$R"'; record_app it-tools 8085; app_state() { echo exited; }; ! functional_check it-tools'
t "release: admin apps checked locally"    "$R"'; ADMIN_BIND=127.0.0.1; BIND_ADDR=0.0.0.0; [[ $(app_host dozzle) == 127.0.0.1 && $(app_host jellyfin) == 127.0.0.1 ]]'
t "release: snapshot + rollback restore"   "$R"'; record_app ntfy 8090; mkdir -p $DATA/ntfy; echo old > $DATA/ntfy/docker-compose.yml
                                            docker() { case "$1" in ps) echo patfixit_ntfy ;; inspect) [[ "$3" == *Config.Image* ]] && echo binwiederhold/ntfy:latest || echo sha256:old ;; *) echo "docker $*" >> $BASE/calls ;; esac; }
                                            snapshot 20260101-000000 ntfy >/dev/null 2>&1; echo new > $DATA/ntfy/docker-compose.yml
                                            rollback $BASE/releases/20260101-000000 >/dev/null 2>&1
                                            [[ $(cat $DATA/ntfy/docker-compose.yml) == old ]] && grep -q "tag sha256:old binwiederhold/ntfy:latest" $BASE/calls \
                                              && grep -q "compose up -d --force-recreate" $BASE/calls'

t "release: newest backup is a full path"  "$R"'; touch -d "2 days ago" $BACKUP/patfixit_old.tar.gz; touch $BACKUP/patfixit_new.tar.gz
                                            [[ $(newest_backup) == "$BACKUP/patfixit_new.tar.gz" ]]'
t "release: no backups -> empty, no crash" "$R"'; [[ -z $(newest_backup) ]]'
t "release: unchanged app isn't 'changed'" "$R"'; record_app uptime-kuma 3001; mkdir -p $DATA/uptime-kuma
                                            write_compose uptime-kuma "$(app_bind uptime-kuma)" 3001 $DATA/uptime-kuma
                                            preview_compose uptime-kuma $BASE/scratch/uptime-kuma "$CREDS_FILE"
                                            cmp -s <(grep -v "^#" $BASE/scratch/uptime-kuma/docker-compose.yml) <(grep -v "^#" $DATA/uptime-kuma/docker-compose.yml)'
t "release: changed app is detected"       "$R"'; record_app uptime-kuma 3001; mkdir -p $DATA/uptime-kuma; echo "services: {}" > $DATA/uptime-kuma/docker-compose.yml
                                            preview_compose uptime-kuma $BASE/scratch/uptime-kuma "$CREDS_FILE"
                                            ! cmp -s <(grep -v "^#" $BASE/scratch/uptime-kuma/docker-compose.yml) <(grep -v "^#" $DATA/uptime-kuma/docker-compose.yml)'

# --- backups
t "backup is created and verifies"         'deploy_many ntfy; backup_now && verify_backup && [[ -z "$(find "$BACKUP" -name "*.partial")" ]]'
t "damaged backup is detected"             'backup_now; f=$(list_backups); truncate -s 60 "$BACKUP/$f"; ! verify_backup'
t "archive without our folders is refused" 'tar -czf "$BACKUP/other.tar.gz" -C / etc/hostname; ! verify_backup other.tar.gz'
t "failed backup keeps old ones"           'KEEP_BACKUPS=1; backup_now; old=$(list_backups); rm -rf "$SECRETS"; ! backup_now; [[ "$(list_backups)" == "$old" ]]'
t "restoring a damaged file changes nothing" 'deploy_many ntfy; echo junk > "$BACKUP/bad.tar.gz"; ! restore_backup bad.tar.gz && [[ -d $DATA/ntfy ]] && ! ls -d "$BASE"/pre-restore_*'
t "restore brings data back"               'deploy_many ntfy; echo one > $DATA/ntfy/f; backup_now; echo two > $DATA/ntfy/f
                                            restore_backup "$(list_backups)"; [[ $(cat $DATA/ntfy/f) == one && $(cat "$BASE"/pre-restore_*/data/ntfy/f) == two ]]'
t "backup writes checksum and manifest"   'deploy_many ntfy; backup_now; f="$BACKUP/$(list_backups)"; (cd "$BACKUP" && sha256sum -c --quiet "${f##*/}.sha256") \
                                              && grep -q "^app=ntfy " "$f.manifest" && grep -q "^patfixit_version=$VERSION$" "$f.manifest" \
                                              && [[ $(stat -c %a "$f.sha256") == 600 && $(stat -c %a "$f.manifest") == 600 ]]'
t "changed archive fails its checksum"     'backup_now; f="$BACKUP/$(list_backups)"; printf x >> "$f"; out=$(verify_backup 2>&1); [[ $? -ne 0 && "$out" == *MISMATCH* ]]'
t "old backup without checksum verifies"   'backup_now; f="$BACKUP/$(list_backups)"; rm "$f.sha256"; out=$(verify_backup 2>&1); [[ $? -eq 0 && "$out" == *"No checksum file"* ]]'
t "damaged database dump is detected"      'mkdir -p $DATA/postgres/dumps; echo "not gzip" > $DATA/postgres/dumps/postgres.sql.gz; backup_now
                                            out=$(verify_backup 2>&1); [[ $? -ne 0 && "$out" == *"Dump damaged"*postgres.sql.gz* ]]'
t "good database dump passes"              'mkdir -p $DATA/postgres/dumps; echo "-- dump" | gzip > $DATA/postgres/dumps/postgres.sql.gz; backup_now
                                            out=$(verify_backup 2>&1) && [[ "$out" == *"Dump readable: data/postgres/dumps/postgres.sql.gz"* ]] \
                                              && grep -q "^dump=data/postgres/dumps/postgres.sql.gz$" "$BACKUP/$(list_backups).manifest"'
t "full test restore unpacks and cleans up" 'deploy_many ntfy; backup_now; verify_backup --full && [[ -z "$(find "$BACKUP" -name ".verify.*")" ]]'
t "verify rejects unknown options"         '! verify_backup --fast 2>/dev/null'
t "prune removes checksum and manifest"    'for i in 1 2 3; do backup_now; sleep 1; done; prune_backups 1
                                            [[ $(list_backups | wc -l) -eq 1 && $(find "$BACKUP" -name "*.sha256" | wc -l) -eq 1 && $(find "$BACKUP" -name "*.manifest" | wc -l) -eq 1 ]]'
t "prune refuses a keep count of 0"        'backup_now; ! prune_backups 0 2>/dev/null && [[ $(list_backups | wc -l) -eq 1 ]]'
t "restore refuses a changed archive"      'deploy_many ntfy; backup_now; f=$(list_backups); printf x >> "$BACKUP/$f"; ! restore_backup "$f" 2>/dev/null && ! ls -d "$BASE"/pre-restore_* 2>/dev/null'
t "nightly script writes checksum+manifest" 'nightly_backup_script > "$TMP/nightly"; bash "$TMP/nightly" >/dev/null && f="$BACKUP/$(list_backups)" && [[ -f "$f.sha256" && -f "$f.manifest" ]] \
                                              && verify_backup >/dev/null 2>&1'
t "nightly script backs up and rotates"    'KEEP_BACKUPS=2; nightly_backup_script > "$TMP/nightly"; for _ in 1 2 3; do bash "$TMP/nightly" || exit 1; sleep 1; done; [[ $(list_backups | wc -l) -eq 2 && $(find "$BACKUP" -name "*.sha256" | wc -l) -eq 2 ]]'
t "nightly script fails without data loss" 'nightly_backup_script > "$TMP/nightly"; bash "$TMP/nightly"; rm -rf "$SECRETS"; ! bash "$TMP/nightly" && [[ $(list_backups | wc -l) -eq 1 ]]'

# --- status, config, updates
t "health fails when an app is down"       'deploy_many ntfy; export FAKE_STATE_ntfy=restarting; out=$(health_report); [[ $? -eq 1 && "$out" == *"ntfy: restarting"* ]]'
t "unhealthy and missing are recognised"   'export FAKE_STATE_a="running unhealthy" FAKE_STATE_b=missing; [[ $(app_state a) == unhealthy && $(app_state b) == missing ]]'
t "bad settings fall back safely"          'printf "KEEP_BACKUPS=0\nMEM_LIMIT=lots\n" >> "$ENV_FILE"; load_config; [[ $KEEP_BACKUPS == 7 && $MEM_LIMIT == 2g ]]'
t "broken settings file stops the script"  'echo "TZ=\"oops" >> "$ENV_FILE"; ! (load_config)'
# --- updates: fake Docker where the image id after a pull comes from $BASE/new_id
U='deploy_many ntfy >/dev/null 2>&1; echo sha256:old > $BASE/new_id; : > $BASE/calls
   docker() { echo "docker $*" >> $BASE/calls
     case "$*" in
       "compose ps -aq") echo c1 ;;
       "inspect -f {{.Name}} c1") echo /patfixit_ntfy ;;
       "inspect -f {{.Config.Image}} c1") echo binwiederhier/ntfy:latest ;;
       "inspect -f {{.Image}} c1") echo sha256:old ;;
       "image inspect -f {{.Id}} binwiederhier/ntfy:latest") cat $BASE/new_id ;;
       "compose pull -q") [[ -z "${PULL_FAILS:-}" ]] ;;
     esac; }'
t "update: current image isn't recreated"  "$U"'; update_app ntfy && ! grep -q "compose up" $BASE/calls'
t "update: previous image is kept tagged"  "$U"'; update_app ntfy; grep -q "tag sha256:old patfixit-previous/ntfy:latest" $BASE/calls'
t "update: working new image is kept"      "$U"'; echo sha256:new > $BASE/new_id; stays_up() { return 0; }
                                            update_app ntfy && grep -q "compose up -d" $BASE/calls && ! grep -q force-recreate $BASE/calls'
t "update: failing new image rolls back"   "$U"'; echo sha256:new > $BASE/new_id; echo 0 > $BASE/n
                                            stays_up() { n=$(( $(cat $BASE/n) + 1 )); echo $n > $BASE/n; (( n > 1 )); }
                                            update_app ntfy 2>/dev/null; [[ $? -eq 1 ]] && grep -q "tag sha256:old binwiederhier/ntfy:latest" $BASE/calls \
                                              && grep -q "compose up -d --force-recreate --pull never" $BASE/calls'
t "update: rollback that fails is reported" "$U"'; echo sha256:new > $BASE/new_id; stays_up() { return 1; }; update_app ntfy 2>/dev/null; [[ $? -eq 2 ]]'
t "update: failed pull changes nothing"    "$U"'; export PULL_FAILS=1; update_app ntfy 2>/dev/null; [[ $? -eq 3 ]] && ! grep -q "compose up" $BASE/calls'
t "update: summary fails if one rolled back" "$U"'; echo sha256:new > $BASE/new_id; echo 0 > $BASE/n
                                            stays_up() { n=$(( $(cat $BASE/n) + 1 )); echo $n > $BASE/n; (( n > 1 )); }
                                            ! update_containers 2>/dev/null'
t "update: image prune only removes dangling" "$U"'; update_containers 2>/dev/null; grep -q "image prune -f$" $BASE/calls && ! grep -q "prune -a" $BASE/calls'
t "commands refuse a stopped Docker daemon" 'printf "#!/bin/sh\n[ \"\$1\" = info ] && exit 1\nexit 0\n" > $TMP/bin/docker.off; chmod +x $TMP/bin/docker.off
                                            mkdir -p $TMP/off; cp $TMP/bin/docker.off $TMP/off/docker; out=$(PATH="$TMP/off:$PATH" need_docker 2>&1); [[ $? -ne 0 && "$out" == *"daemon isn"* ]]'

# --- inventory and clean-up: fake Docker with one PatFixIt app, one other container and some images
D='docker() { echo "docker $*" >> $BASE/calls
     case "$*" in
       "ps -aq") printf "c1\nc2\n" ;;
       inspect\ -f\ \{\{.Image\}\}*) printf "sha256:inuse\nsha256:stopped\n" ;;
       inspect\ -f\ \{\{.Name\}\}\|*) echo "/patfixit_ntfy|running|healthy|ntfy|0|binwiederhier/ntfy:latest|$DATA/ntfy"
                                      echo "/mystack-web-1|exited|-|mystack|3|nginx:1.27|/srv/mystack" ;;
       "images --no-trunc --format"*) printf "%s\n" "sha256:inuse binwiederhier/ntfy:latest" "sha256:stopped nginx:1.27" \
                                        "sha256:old <none>:<none>" "sha256:prev patfixit-previous/ntfy:latest" \
                                        "sha256:snap patfixit-rollback/ntfy:20260101-000000" "sha256:unused redis:7" ;;
       "images -q") printf "a\nb\n" ;;
       "volume ls -q") echo v1 ;;
     esac; }; : > $BASE/calls'
t "inventory lists every container"        "$D"'; out=$(inventory_report); [[ "$out" == *patfixit_ntfy*healthy*ntfy*" y "* && "$out" == *mystack-web-1*exited*mystack*" n "* && "$out" == *"1 managed by PatFixIt"* ]]'
t "inventory --tsv is machine-readable"    "$D"'; inventory_report --tsv | awk -F"\t" "NR==1 && \$7==\"managed\" {h=1} \$1==\"patfixit_ntfy\" && \$7==\"yes\" {p=1} \$1==\"mystack-web-1\" && \$7==\"no\" {o=1} END {exit !(h&&p&&o)}"'
t "inventory changes nothing"              "$D"'; inventory_report >/dev/null; ! grep -qE "docker (rm|rmi|stop|kill|prune|volume rm|compose)" $BASE/calls'
t "cleanup keeps used and rollback images" "$D"'; c=$(cleanup_candidates); [[ "$c" == *"sha256:old <none>"* && "$c" == *"sha256:unused redis:7"* ]] \
                                              && [[ "$c" != *inuse* && "$c" != *stopped* && "$c" != *prev* && "$c" != *snap* ]]'
t "cleanup --dry-run removes nothing"      "$D"'; cleanup_docker --dry-run 2>/dev/null; ! grep -qE "rmi|prune" $BASE/calls'
t "cleanup never touches containers/volumes" "$D"'; cleanup_docker 2>/dev/null; grep -q "rmi sha256:old" $BASE/calls && grep -q "rmi redis:7" $BASE/calls \
                                              && ! grep -qE "docker (rm |container|volume (rm|prune)|network (rm|prune)|system prune)" $BASE/calls'

t "cleanup removes nothing if Docker errors" "$D"'; docker() { echo "docker $*" >> $BASE/calls; case "$1" in ps) return 1 ;; images) echo "sha256:x redis:7" ;; esac; }
                                            ! cleanup_docker 2>/dev/null && ! grep -q rmi $BASE/calls'
# --- inventory versions, logs, diagnose
t "inventory shows the image version"      "$D"'; docker() { echo "/patfixit_ntfy|running|healthy|ntfy|0|binwiederhier/ntfy:latest|$DATA/ntfy|2.11.0|sha256:0123456789abcdef0123"; }
                                            [[ "$(inventory_report)" == *" 2.11.0 "* ]] && inventory_report --tsv | awk -F"\t" "\$1==\"patfixit_ntfy\" && \$9==\"2.11.0\" && \$10==\"0123456789ab\" {f=1} END {exit !f}"'
t "inventory shows - when no version label" "$D"'; inventory_report --tsv | awk -F"\t" "\$1==\"patfixit_ntfy\" && \$9==\"-\" {f=1} END {exit !f}"'
t "logs prints an app's log lines"         'deploy_many ntfy >/dev/null 2>&1; out=$(app_logs ntfy 5); [[ "$out" == *"fatal: example crash"* ]] && grep -q "docker logs --tail 5 patfixit_ntfy" "$FAKE_LOG"'
t "logs defaults to 100 lines"             'deploy_many ntfy >/dev/null 2>&1; app_logs ntfy >/dev/null; grep -q "docker logs --tail 100 patfixit_ntfy" "$FAKE_LOG"'
t "logs rejects an app that isn't deployed" '! app_logs nope 2>&1 && ! app_logs "../etc" 2>&1'
t "logs rejects a bad line count"          'deploy_many ntfy >/dev/null 2>&1; ! app_logs ntfy 0 2>/dev/null && ! app_logs ntfy 99999 2>/dev/null && ! app_logs ntfy abc 2>/dev/null'
t "logs --all includes helper containers"  'deploy_many ntfy >/dev/null 2>&1; docker() { echo "docker $*" >> "$FAKE_LOG"; case "$*" in "ps -a --format"*) printf "patfixit_ntfy\npatfixit_ntfy_db\npatfixit_other\n" ;; logs*) echo "line" ;; esac; }
                                            out=$(app_logs ntfy --all); [[ "$out" == *"==> patfixit_ntfy_db <=="* && "$out" != *patfixit_other* ]]'
t "logs without an app is refused"         'out=$(bash "$SCRIPT" logs 2>&1); [[ $? -ne 0 && "$out" == *"needs a name"* ]]'
t "diagnose passes on a healthy app"       'deploy_many ntfy >/dev/null 2>&1; dns_ok() { return 0; }; out=$(diagnose_report); rc=$?; [[ $rc -eq 0 && "$out" == *"ntfy: running"* && "$out" == *"Summary:"* && "$out" != *"❌"* ]]'
t "diagnose fails when an app is down"     'deploy_many ntfy >/dev/null 2>&1; dns_ok() { return 0; }; export FAKE_STATE_ntfy=exited; out=$(diagnose_report); [[ $? -eq 1 && "$out" == *"❌ ntfy: exited"* ]]'
t "diagnose flags a restart loop"          'deploy_many ntfy >/dev/null 2>&1; dns_ok() { return 0; }
                                            docker() { echo "docker $*" >> "$FAKE_LOG"; case "$*" in *RestartCount*) echo 9 ;; inspect*) echo running ;; esac; }
                                            out=$(diagnose_report); [[ "$out" == *"possible restart loop"* ]]'
t "diagnose fails on a corrupt backup"     'dns_ok() { return 0; }; mkdir -p "$BACKUP"; echo data > "$BACKUP/patfixit_2026-01-01_000000.tar.gz"
                                            echo "0000000000000000000000000000000000000000000000000000000000000000  patfixit_2026-01-01_000000.tar.gz" > "$BACKUP/patfixit_2026-01-01_000000.tar.gz.sha256"
                                            out=$(diagnose_report); [[ $? -eq 1 && "$out" == *"does NOT match its checksum"* ]]'
t "diagnose warns when there is no backup" 'dns_ok() { return 0; }; out=$(diagnose_report); [[ "$out" == *"No backups yet"* ]]'
t "diagnose reports a missing Docker"      'dns_ok() { return 0; }; printf "#!/bin/sh\n[ \"\$1\" = info ] && exit 1\nexit 0\n" > $TMP/bin/docker.off
                                            mkdir -p $TMP/off2; cp $TMP/bin/docker.off $TMP/off2/docker; chmod +x $TMP/off2/docker
                                            out=$(PATH="$TMP/off2:$PATH" diagnose_report); [[ $? -eq 1 && "$out" == *"daemon isn"* ]]'
t "diagnose changes nothing"               'deploy_many ntfy >/dev/null 2>&1; dns_ok() { return 0; }; : > "$FAKE_LOG"; diagnose_report >/dev/null; ! grep -qE "docker (rm|stop|kill|restart|prune|volume|pull|run|compose (up|down|stop|pull))" "$FAKE_LOG"'
# --- 19.6.0: sysinfo, nettest, unused, backup copy
t "sysinfo prints host sections and exits 0" 'out=$(sysinfo_report); rc=$?; [[ $rc -eq 0 && "$out" == *"OS:"* && "$out" == *"Kernel:"* && "$out" == *"Uptime:"* && "$out" == *"Load:"* && "$out" == *"Memory:"* && "$out" == *"Disk"* ]]'
t "sysinfo survives missing optional tools" 'mkdir -p "$TMP/empty"; out=$(PATH="$TMP/empty" sysinfo_report 2>&1); [[ $? -eq 0 && "$out" == *"not available"* ]]'
t "sysinfo reads os-release even with its VERSION= line" 'printf "NAME=\"Test\"\nVERSION=\"12 (bookworm)\"\nPRETTY_NAME=\"Test Linux 12\"\n" > "$TMP/osr"; out=$(OS_RELEASE_FILE="$TMP/osr" sysinfo_report 2>&1); [[ "$out" == *"OS:"*"Test Linux 12"* && "$out" != *"readonly"* ]]'
t "backup manifest is still written when Docker is down" 'mkdir -p "$TMP/dkoff"; printf "#!/bin/sh\nexit 1\n" > "$TMP/dkoff/docker"; chmod +x "$TMP/dkoff/docker"
                                            a="$TMP/m.tar.gz"; echo x > "$a"; l="$TMP/m.list"; echo data/a > "$l"
                                            PATH="$TMP/dkoff:$PATH" write_backup_sidecars "$a" "$l" "$BASE" 19.6.0 && grep -q "^archive=m.tar.gz" "$a.manifest" && [[ -f "$a.sha256" ]]'
t "nettest rejects a bad host"             '! nettest_run dns "bad host;rm -rf /" >/dev/null 2>&1'
t "nettest rejects a bad port"             '! nettest_run tcp 127.0.0.1 99999 >/dev/null 2>&1 && ! nettest_run tcp 127.0.0.1 abc >/dev/null 2>&1'
t "nettest rejects an unknown check"       '! nettest_run frob example.com >/dev/null 2>&1'
t "nettest tcp succeeds on an open port"   'python3 -m http.server 18765 --bind 127.0.0.1 >/dev/null 2>&1 & p=$!; sleep 1; nettest_run tcp 127.0.0.1 18765 >/dev/null 2>&1; rc=$?; kill $p; [[ $rc -eq 0 ]]'
t "nettest tcp fails on a closed port"     '! nettest_run tcp 127.0.0.1 1 >/dev/null 2>&1'
t "nettest dns resolves localhost"         'nettest_run dns localhost >/dev/null 2>&1'
t "nettest tls reports expiry and issuer"  'openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TMP/k.pem" -out "$TMP/c.pem" -days 30 -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost" >/dev/null 2>&1 || exit 0
                                            openssl s_server -accept 18766 -cert "$TMP/c.pem" -key "$TMP/k.pem" -quiet >/dev/null 2>&1 & p=$!; sleep 1
                                            out=$(nettest_run tls localhost 18766 2>&1); rc=$?; kill $p
                                            [[ $rc -eq 0 && "$out" == *"Issuer:"* && "$out" == *"Expires:"* && "$out" == *"SAN:"* ]]'
t "unused report lists dangling resources" 'out=$(unused_report); [[ $? -eq 0 && "$out" == *"Dangling images"* && "$out" == *"Unused volumes"* && "$out" == *"Unused networks"* ]]'
t "unused report deletes nothing"          ': > "$FAKE_LOG"; unused_report >/dev/null; ! grep -qE "docker (rm|rmi|stop|kill|prune|volume rm|network rm|image rm)" "$FAKE_LOG"'
t "backup copy rejects a missing destination" 'BACKUP_COPY_DIR="$TMP/nomount"; ! copy_backup_offsite "$TMP/x.tar.gz" >/dev/null 2>&1'
t "backup copy writes and verifies"        'deploy_many ntfy >/dev/null 2>&1; BACKUP_COPY_DIR="$TMP/dest$$"; mkdir -p "$BACKUP_COPY_DIR"; backup_now >/dev/null 2>&1
                                            a=$(ls "$BACKUP"/patfixit_*.tar.gz | head -1); b=$(basename "$a")
                                            [[ -f "$BACKUP_COPY_DIR/$b" && -f "$BACKUP_COPY_DIR/$b.sha256" ]] && (cd "$BACKUP_COPY_DIR" && sha256sum -c "$b.sha256" >/dev/null)'
t "backup copy never overwrites"           'mkdir -p "$TMP/d2"; echo keep > "$TMP/d2/f.tar.gz"; echo data > "$TMP/f.tar.gz"; BACKUP_COPY_DIR="$TMP/d2"; ! copy_backup_offsite "$TMP/f.tar.gz" >/dev/null 2>&1 && [[ $(cat "$TMP/d2/f.tar.gz") == keep ]]'
t "backup refuses when disk space is short" 'backup_space_ok() { return 1; }; ! backup_now >/dev/null 2>&1'
t "invalid BACKUP_COPY_DIR is rejected"    'printf "BACKUP_COPY_DIR=relative/path\n" >> "$ENV_FILE"; out=$(load_config 2>&1); [[ "$out" == *"BACKUP_COPY_DIR"* && -z "$BACKUP_COPY_DIR" ]]'
t "sysinfo, nettest, unused are valid commands" 'out=$(bash "$SCRIPT" help); [[ "$out" == *sysinfo* && "$out" == *nettest* && "$out" == *unused* ]]'

t "unknown command exits non-zero"        '! bash "$SCRIPT" frobnicate'
t "deploy typo stops before host setup"    'out=$(bash "$SCRIPT" deploy jellyfim 2>&1); [[ $? -eq 1 && "$out" == *"Unknown app"* && "$out" != *Disk* ]]'

# --- 19.7.0: proxmox (read-only), SMART in sysinfo. Validated with stub commands only, not on a real Proxmox host.
t "proxmox refuses on a non-Proxmox host"  'mkdir -p "$TMP/p0"; ln -sf "$(command -v hostname)" "$TMP/p0/hostname"; out=$(PATH="$TMP/p0" proxmox_report 2>&1); [[ $? -eq 1 && "$out" == *"Not a Proxmox"* ]]'
t "proxmox rejects an unknown view"        '! proxmox_report frob >/dev/null 2>&1'
t "proxmox views only call read-only verbs" 'mkdir -p "$TMP/p1"; for c in pvesh qm pct pvesm pveversion lvs; do printf "#!/bin/sh\necho \"$c \$*\" >> \"$TMP/pve.log\"\n[ \"$c\" = qm ] && [ \"\$1\" = list ] && printf \"VMID NAME\\n100 web\\n\"\nexit 0\n" > "$TMP/p1/$c"; chmod +x "$TMP/p1/$c"; done
                                            : > "$TMP/pve.log"; for v in info guests storage snapshots backups; do PATH="$TMP/p1:$PATH" proxmox_report $v >/dev/null 2>&1 || exit 1; done
                                            grep -q "qm listsnapshot 100" "$TMP/pve.log" && grep -q "pvesh get /cluster/backup" "$TMP/pve.log" && ! grep -qE "^(qm|pct) (start|stop|shutdown|destroy|snapshot|rollback|delete|create|set)|^pvesh (create|set|delete)" "$TMP/pve.log"'
t "sysinfo reports SMART health from smartctl" 'mkdir -p "$TMP/s1"; printf "#!/bin/sh\necho \"sda disk\"\n" > "$TMP/s1/lsblk"; printf "#!/bin/sh\necho \"SMART overall-health self-assessment test result: PASSED\"\n" > "$TMP/s1/smartctl"; chmod +x "$TMP/s1/"*
                                            out=$(PATH="$TMP/s1:$PATH" sysinfo_report 2>&1); [[ "$out" == *"SMART sda:"*"PASSED"* ]]'

# --- 19.7.1: pinned Wazuh tag, crash logs in the log file, no deploys on a nearly full disk
t "wazuh uses a pinned version tag"        '[[ "${APP_IMAGE[wazuh]}" =~ ^wazuh/wazuh-manager:[0-9]+\.[0-9]+\.[0-9]+$ ]]'
t "termix comes from the project's own address" '[[ "${APP_IMAGE[termix]}" == ghcr.io/termix-ssh/termix:latest ]]'
t "crash log lines go to the log file too" 'export FAKE_CRASH=ntfy; deploy_many ntfy >/dev/null 2>&1; grep -q "fatal: example crash" "$LOG_FILE"'
t "deploy refuses on a nearly full disk"   'free_gb_at() { echo 999; }; free_gb() { echo 3; }; before=$(grep -vc "^docker info" "$FAKE_LOG"); ! out=$(deploy_many ntfy 2>&1) && [[ "$out" == *"Only 3GB free"* ]] && [[ $(grep -vc "^docker info" "$FAKE_LOG") == "$before" && ! -d $DATA/ntfy ]]'
t "deploy goes ahead with enough space"    'free_gb_at() { echo 999; }; free_gb() { echo 50; }; deploy_many ntfy >/dev/null 2>&1'

# --- 19.7.2: full-stack disk warning, Filebrowser marked deprecated
t "big deploy on a small disk warns"       'free_gb_at() { echo 999; }; free_gb() { echo 15; }; out=$(deploy_many ntfy dozzle it-tools homepage glances beszel scrutiny navidrome redis termix 2>&1); [[ "$out" == *"about 32GB"* ]]'
t "big deploy on a big disk doesnt warn"   'free_gb_at() { echo 999; }; free_gb() { echo 60; }; out=$(deploy_many ntfy dozzle it-tools homepage glances beszel scrutiny navidrome redis termix 2>&1); [[ "$out" != *"about 32GB"* ]]'
t "few apps on a small disk dont warn"     'free_gb_at() { echo 999; }; free_gb() { echo 15; }; out=$(deploy_many ntfy 2>&1); [[ "$out" != *"about 32GB"* ]]'
t "filebrowser deploy warns it is archived" 'out=$(deploy_many filebrowser 2>&1); [[ "$out" == *"archived"*"FileRise"* ]]'
t "essentials preset uses filerise"        '[[ " $(preset_apps essential | xargs) " == *" filerise "* && " $(preset_apps essential | xargs) " != *" filebrowser "* ]]'

# --- 19.7.3: disk optimizations
t "redeploy prunes replaced (untagged) images" ': > "$FAKE_LOG"; deploy_many ntfy >/dev/null 2>&1; grep -q "docker image prune -f" "$FAKE_LOG"'
t "deploy stops before an app when disk runs low" 'free_gb_at() { echo 999; }; free_gb() { local c; c=$(cat "$BASE/c" 2>/dev/null || echo 0); echo $((c + 1)) > "$BASE/c"; if (( c < 2 )); then echo 50; else echo 3; fi; }
                                            ! out=$(deploy_many ntfy dozzle it-tools 2>&1) && [[ "$out" == *"Stopped before dozzle"*"dozzle it-tools"* && -d $DATA/ntfy && ! -d $DATA/dozzle ]]'
t "journal cap is written and journald restarted" 'mkdir -p "$BASE/bin" "$BASE/jd"; printf "#!/bin/sh\necho \"systemctl \$*\" >> \"$BASE/sc.log\"\n" > "$BASE/bin/systemctl"; chmod +x "$BASE/bin/systemctl"
                                            PATH="$BASE/bin:$PATH"; JOURNALD_DROPIN="$BASE/jd/patfixit.conf"; JOURNAL_MAX=300M; apply_journal_cap >/dev/null 2>&1
                                            grep -qx "SystemMaxUse=300M" "$JOURNALD_DROPIN" && grep -q "restart systemd-journald" "$BASE/sc.log"'
t "journal cap unchanged -> no restart"    'mkdir -p "$BASE/bin" "$BASE/jd"; printf "#!/bin/sh\necho \"systemctl \$*\" >> \"$BASE/sc.log\"\n" > "$BASE/bin/systemctl"; chmod +x "$BASE/bin/systemctl"
                                            PATH="$BASE/bin:$PATH"; JOURNALD_DROPIN="$BASE/jd/patfixit.conf"; apply_journal_cap >/dev/null 2>&1; : > "$BASE/sc.log"; apply_journal_cap >/dev/null 2>&1; [[ ! -s "$BASE/sc.log" ]]'
t "empty JOURNAL_MAX leaves journald alone" 'JOURNALD_DROPIN="$BASE/jd/patfixit.conf"; JOURNAL_MAX=; apply_journal_cap >/dev/null 2>&1; [[ ! -e "$JOURNALD_DROPIN" ]]'
t "bad JOURNAL_MAX falls back to 500M"     'echo "JOURNAL_MAX=lots" >> "$ENV_FILE"; out=$(load_config 2>&1); load_config >/dev/null 2>&1; [[ "$JOURNAL_MAX" == 500M && "$out" == *JOURNAL_MAX* ]]'
t "bad DOCKER_STORE falls back to classic" 'echo "DOCKER_STORE=zfs" >> "$ENV_FILE"; load_config >/dev/null 2>&1; [[ "$DOCKER_STORE" == classic ]]'
S='DOCKER_DAEMON_JSON="$BASE/daemon.json"; restart_docker() { echo r >> "$BASE/restarts"; }; docker_has_content() { return 1; }; '
t "fresh containerd host is switched to classic" "$S"'docker_store_type() { [[ -s "$DOCKER_DAEMON_JSON" ]] && echo classic || echo containerd; }
                                            apply_docker_store >/dev/null 2>&1; grep -q "\"containerd-snapshotter\": false" "$DOCKER_DAEMON_JSON" && [[ -s "$BASE/restarts" ]]'
t "host with images is never switched"     "$S"'docker_store_type() { echo containerd; }; docker_has_content() { return 0; }
                                            out=$(apply_docker_store 2>&1); [[ ! -e "$DOCKER_DAEMON_JSON" && ! -e "$BASE/restarts" && "$out" == *diagnose* ]]'
t "existing daemon.json is not edited"     "$S"'docker_store_type() { echo containerd; }; echo "{\"log-driver\": \"local\"}" > "$DOCKER_DAEMON_JSON"
                                            out=$(apply_docker_store 2>&1); [[ "$(cat "$DOCKER_DAEMON_JSON")" == "{\"log-driver\": \"local\"}" && ! -e "$BASE/restarts" && "$out" == *containerd-snapshotter* ]]'
t "switch that does not take is undone"    "$S"'docker_store_type() { echo containerd; }
                                            out=$(apply_docker_store 2>&1); [[ ! -e "$DOCKER_DAEMON_JSON" && $(wc -l < "$BASE/restarts") == 2 && "$out" == *"left Docker as it was"* ]]'
t "DOCKER_STORE=default changes nothing"   "$S"'DOCKER_STORE=default; docker_store_type() { echo containerd; }; apply_docker_store >/dev/null 2>&1; [[ ! -e "$DOCKER_DAEMON_JSON" && ! -e "$BASE/restarts" ]]'
t "classic host changes nothing"           "$S"'docker_store_type() { echo classic; }; apply_docker_store >/dev/null 2>&1; [[ ! -e "$DOCKER_DAEMON_JSON" && ! -e "$BASE/restarts" ]]'
t "store type: containerd snapshotter"     'docker() { echo "overlayfs [[\"driver-type\",\"io.containerd.snapshotter.v1\"]]"; }; [[ $(docker_store_type) == containerd ]]'
t "store type: overlay2 is classic"        'docker() { echo "overlay2 [[\"Backing Filesystem\",\"extfs\"]]"; }; [[ $(docker_store_type) == classic ]]'

# --- 19.7.4: migrate-store (containerd -> classic image store on a host that already has apps)
# M: a fake host on the containerd store. Restarting Docker flips the store when daemon.json turns it off.
M='DOCKER_DAEMON_JSON="$BASE/daemon.json"; export STORE="$BASE/store"; echo containerd > "$STORE"
   docker_store_type() { cat "$STORE"; }
   restart_docker() { echo r >> "$BASE/restarts"; if grep -q "\"containerd-snapshotter\": *false" "$DOCKER_DAEMON_JSON" 2>/dev/null; then echo classic > "$STORE"; else echo containerd > "$STORE"; fi; }
   foreign_containers() { :; }; docker_has_content() { return 1; }; migrate_need_gb() { echo 12; }; free_gb_at() { echo 50; }
   backup_now() { echo b >> "$BASE/backups.log"; }; deploy_many() { echo "$*" >> "$BASE/deployed"; }; drop_classic_content() { echo d >> "$BASE/dropped"; }
   echo "ntfy 8087" > "$APPS_FILE"; echo "dozzle 8888" >> "$APPS_FILE"; export PATFIXIT_CONFIRM=MIGRATE; '
t "migrate: classic store has nothing to do" "$M"'echo classic > "$STORE"; out=$(migrate_store 2>&1) && [[ "$out" == *"already uses the classic"* && ! -e "$BASE/backups.log" ]]'
t "migrate: unknown store fails"           "$M"'echo unknown > "$STORE"; ! migrate_store >/dev/null 2>&1 && [[ ! -e "$BASE/backups.log" ]]'
t "migrate: refuses with foreign containers" "$M"'foreign_containers() { echo gitlab; }; ! out=$(migrate_store 2>&1) && [[ "$out" == *gitlab* && ! -e "$DOCKER_DAEMON_JSON" && ! -e "$BASE/backups.log" ]]'
t "migrate: refuses without the space"     "$M"'free_gb_at() { echo 8; }; ! out=$(migrate_store 2>&1) && [[ "$out" == *"12GB"* && ! -e "$DOCKER_DAEMON_JSON" && ! -e "$BASE/backups.log" ]]'
t "migrate: needs the typed confirmation"  "$M"'PATFIXIT_CONFIRM=yes; ! out=$(migrate_store 2>&1) && [[ "$out" == *"PATFIXIT_CONFIRM=MIGRATE"* && ! -e "$DOCKER_DAEMON_JSON" && ! -e "$BASE/backups.log" ]]'
t "migrate: failed backup changes nothing" "$M"'backup_now() { return 1; }; ! migrate_store >/dev/null 2>&1 && [[ ! -e "$DOCKER_DAEMON_JSON" && ! -e "$BASE/restarts" ]]'
t "migrate: switches and redeploys every app" "$M"'migrate_store >/dev/null 2>&1 && [[ $(cat "$STORE") == classic && "$(cat "$BASE/deployed")" == "ntfy dozzle" && -f "$CFG/store-migrated" && -s "$BASE/backups.log" ]]'
t "migrate: failed redeploy switches back" "$M"'deploy_many() { return 1; }; ! out=$(migrate_store 2>&1) && [[ $(cat "$STORE") == containerd && ! -e "$DOCKER_DAEMON_JSON" && -s "$BASE/dropped" && ! -e "$CFG/store-migrated" && "$out" == *"switched back"* ]]'
t "migrate: switch that does not take is undone" "$M"'restart_docker() { echo r >> "$BASE/restarts"; }; ! migrate_store >/dev/null 2>&1 && [[ ! -e "$DOCKER_DAEMON_JSON" && ! -e "$BASE/deployed" && $(cat "$STORE") == containerd ]]'
t "migrate: old classic images -> no mixing" "$M"'docker_has_content() { [[ $(cat "$STORE") == classic ]]; }; ! migrate_store >/dev/null 2>&1 && [[ ! -e "$DOCKER_DAEMON_JSON" && ! -e "$BASE/deployed" && $(cat "$STORE") == containerd ]]'
t "migrate: keeps other daemon.json settings" "$M"'command -v jq >/dev/null || exit 0; echo "{\"log-driver\": \"local\"}" > "$DOCKER_DAEMON_JSON"
                                            migrate_store >/dev/null 2>&1 && jq -e ".\"log-driver\" == \"local\" and .features.\"containerd-snapshotter\" == false" "$DOCKER_DAEMON_JSON" >/dev/null && [[ "$(cat "$DOCKER_DAEMON_JSON.before-migrate-store")" == "{\"log-driver\": \"local\"}" ]]'
t "migrate: rollback restores daemon.json" "$M"'command -v jq >/dev/null || exit 0; echo "{\"log-driver\": \"local\"}" > "$DOCKER_DAEMON_JSON"; deploy_many() { return 1; }
                                            ! migrate_store >/dev/null 2>&1 && [[ "$(cat "$DOCKER_DAEMON_JSON")" == "{\"log-driver\": \"local\"}" ]]'
t "migrate: settings without jq -> refuses" "$M"'have_jq() { return 1; }; echo "{\"log-driver\": \"local\"}" > "$DOCKER_DAEMON_JSON"; ! out=$(migrate_store 2>&1) && [[ "$out" == *jq* && ! -e "$BASE/backups.log" ]]'
# C: the old containerd copies after a migration. ctr is a stub that logs its calls.
C='mkdir -p "$BASE/bin"; printf "#!/bin/sh\necho \"ctr \$*\" >> \"$BASE/ctr.log\"\ncase \"\$*\" in *\"images ls -q\"*) [ -e \"$BASE/gone\" ] || echo docker.io/library/a:1 ;; *\"images rm\"*) touch \"$BASE/gone\" ;; esac\nexit 0\n" > "$BASE/bin/ctr"; chmod +x "$BASE/bin/ctr"
   PATH="$BASE/bin:$PATH"; docker_store_type() { echo classic; }; store_sizes_kb() { echo "1048576 524288"; }; touch "$CFG/store-migrated"; export PATFIXIT_CONFIRM=DELETE; '
t "cleanup: needs a finished migration"    "$C"'rm -f "$CFG/store-migrated"; ! migrate_cleanup >/dev/null 2>&1 && [[ ! -e "$BASE/ctr.log" ]]'
t "cleanup: refuses on the containerd store" "$C"'docker_store_type() { echo containerd; }; ! migrate_cleanup >/dev/null 2>&1 && [[ ! -e "$BASE/ctr.log" ]]'
t "cleanup: needs the typed confirmation"  "$C"'PATFIXIT_CONFIRM=MIGRATE; ! migrate_cleanup >/dev/null 2>&1 && ! grep -q " rm" "$BASE/ctr.log"'
t "cleanup: removes only the old copies"   "$C"'migrate_cleanup >/dev/null 2>&1 && grep -q "ctr -n moby images rm docker.io/library/a:1" "$BASE/ctr.log" && ! grep -v -- "-n moby" "$BASE/ctr.log" | grep -q . && [[ ! -e "$CFG/store-migrated" ]]'
t "typed confirmation: wrong word refuses" 'NON_INTERACTIVE=true; PATFIXIT_CONFIRM=migrate; ! ask_word MIGRATE "Go?" >/dev/null 2>&1'
t "migrate-store is a known command"       'out=$(bash "$SCRIPT" migrate-stor 2>&1); [[ "$out" == *"Unknown command"* ]] && bash "$SCRIPT" help | grep -q "migrate-store"'

# --- 19.8.0: catalog fixes (Watchtower fork, cAdvisor on ghcr, Wazuh), alerts and scheduled health checks
t "watchtower uses the maintained fork"     '[[ "${APP_IMAGE[watchtower]}" == nickfedor/watchtower:* ]]'
t "watchtower: no API pin (fork negotiates)" '! FAKE_MINAPI=1.44 app_env watchtower - | grep -q DOCKER_API_VERSION'
t "cadvisor comes from ghcr.io/google"      '[[ "${APP_IMAGE[cadvisor]}" == ghcr.io/google/cadvisor:* ]]'
t "wazuh is on 4.14.12 or a later 4.x"      '[[ "${APP_IMAGE[wazuh]}" =~ ^wazuh/wazuh-manager:4\.1[4-9]\.[0-9]+$ ]] && [[ "${APP_IMAGE[wazuh]}" != *:4.14.[0-9] && "${APP_IMAGE[wazuh]}" != *:4.14.1[01] ]]'
W='ADMIN_BIND=127.0.0.1; mkdir -p $DATA/wazuh; write_compose wazuh 0.0.0.0 1515 $DATA/wazuh; f=$DATA/wazuh/docker-compose.yml; '
t "wazuh publishes 1514 for agent events"   "$W"'grep -q "\"0.0.0.0:1514:1514\"" "$f" && grep -q "\"0.0.0.0:1515:1515\"" "$f"'
t "wazuh API only on ADMIN_BIND"            "$W"'grep -q "\"127.0.0.1:55000:55000\"" "$f" && ! grep -q "0.0.0.0:55000" "$f"'
t "wazuh keeps every data folder"           "$W"'for w in "${WAZUH_DIRS[@]}"; do grep -qF -- "- $DATA/wazuh/${w%%:*}:${w#*:}" "$f" || exit 1; done; [[ ${#WAZUH_DIRS[@]} -eq 11 ]]'
t "wazuh compose is valid YAML with ulimits" "$W"'python3 -c "import yaml,sys; s=yaml.safe_load(open(sys.argv[1]))[\"services\"][\"wazuh\"]; assert s[\"ulimits\"][\"nofile\"][\"soft\"]==655360; assert len(s[\"volumes\"])==11" "$f"'
t "wazuh API password meets Wazuh rules"    "$W"'p=$(grep -m1 "^WAZUH_API_PASSWORD=" "$CREDS_FILE" | cut -d= -f2-); [[ ${#p} -ge 8 && "$p" =~ [A-Z] && "$p" =~ [a-z] && "$p" =~ [0-9] && "$p" =~ [^A-Za-z0-9] ]] && grep -q "API_PASSWORD: \"$p\"" "$f"'
t "wazuh API password is stable"            "$W"'a=$(wazuh_api_password); write_compose wazuh 0.0.0.0 1515 $DATA/wazuh; [[ "$a" == "$(wazuh_api_password)" && $(grep -c "^WAZUH_API_PASSWORD=" "$CREDS_FILE") -eq 1 ]]'
t "wazuh deploy creates its folders"        'deploy_many wazuh >/dev/null 2>&1; [[ -d $DATA/wazuh/etc && -d $DATA/wazuh/api/configuration && -d $DATA/wazuh/filebeat-var ]]'
t "wazuh deploy explains the agent ports"   'out=$(deploy_many wazuh 2>&1); [[ "$out" == *"ports 1514 and 1515"* && "$out" == *"logs/alerts"* ]]'
t "yacht deploy warns it is abandoned"      'out=$(deploy_many yacht 2>&1); [[ "$out" == *"abandoned upstream"* ]]'
S='diag_warn() { echo "WARN $1"; }; '
t "diagnose: old watchtower image flagged"  "$S"'docker() { echo containrrr/watchtower:latest; }; [[ "$(stale_image_note watchtower)" == *"maintained fork"* ]]'
t "diagnose: new watchtower image is fine"  "$S"'docker() { echo nickfedor/watchtower:latest; }; [[ -z "$(stale_image_note watchtower)" ]]'
t "diagnose: cadvisor on gcr.io flagged"    "$S"'docker() { echo gcr.io/cadvisor/cadvisor:latest; }; [[ "$(stale_image_note cadvisor)" == *ghcr.io* ]]'
t "diagnose: wazuh without data folders"    "$S"'docker() { echo wazuh/wazuh-manager:4.14.6; }; [[ "$(stale_image_note wazuh)" == *re-enroll* ]] && mkdir -p $DATA/wazuh/etc && [[ -z "$(stale_image_note wazuh)" ]]'

# A fake curl: logs its arguments and its stdin (where the token goes); FAKE_CURL_RC makes it fail
cat > "$TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
{ echo "ARGS $*"; echo "STDIN $(cat)"; } >> "$TMP/curl.log"
exit "${FAKE_CURL_RC:-0}"
STUB
chmod +x "$TMP/bin/curl"
N='rm -f "$TMP/curl.log"; NOTIFY_URL=https://ntfy.example/topic; '
t "notify: off without NOTIFY_URL"          'rm -f "$TMP/curl.log"; NOTIFY_URL=""; notify a b && [[ ! -e "$TMP/curl.log" ]]'
t "notify: sends title, priority, message"  "$N"'notify "backup" "it broke" high && grep -q "Title: PatFixIt .*: backup" "$TMP/curl.log" && grep -q "Priority: high" "$TMP/curl.log" && grep -q "it broke https://ntfy.example/topic" "$TMP/curl.log"'
t "notify: token never on the command line" "$N"'NOTIFY_TOKEN=tk_secret123; notify a b && grep -q "^STDIN header = \"Authorization: Bearer tk_secret123\"" "$TMP/curl.log" && ! grep "^ARGS" "$TMP/curl.log" | grep -q tk_secret123'
t "notify: reports a failed send"           "$N"'export FAKE_CURL_RC=22; ! notify a b'
t "notify-test needs NOTIFY_URL"            'NOTIFY_URL=""; ! notify_test 2>/dev/null'
t "notify-test sends"                       "$N"'notify_test 2>/dev/null && grep -q ": test" "$TMP/curl.log"'
t "bad NOTIFY_URL turns alerts off"         'echo "NOTIFY_URL=ftp://x y" >> "$ENV_FILE"; load_config 2>/dev/null; [[ -z "$NOTIFY_URL" ]]'
t "good NOTIFY_URL is kept"                 'echo "NOTIFY_URL=http://192.0.2.5:8087/patfixit" >> "$ENV_FILE"; load_config 2>/dev/null; [[ "$NOTIFY_URL" == http://192.0.2.5:8087/patfixit ]]'
H="$N"'echo "ntfy 8087" > "$APPS_FILE"; df() { printf "x\nx 0 0 99999999 0 /\n"; }; '
t "health: first problem alerts once"       "$H"'export FAKE_STATE_ntfy=exited; ! health_notify >/dev/null; ! health_notify >/dev/null; [[ $(grep -c "^ARGS" "$TMP/curl.log") -eq 1 ]] && grep -q "ntfy is exited" "$TMP/curl.log"'
t "health: recovery sends all clear"        "$H"'export FAKE_STATE_ntfy=exited; health_notify >/dev/null; export FAKE_STATE_ntfy=running; health_notify >/dev/null && grep -q "all clear" "$TMP/curl.log" && [[ $(grep -c "^ARGS" "$TMP/curl.log") -eq 2 ]]'
t "health: quiet while all is well"         "$H"'health_notify >/dev/null && health_notify >/dev/null && [[ ! -e "$TMP/curl.log" ]]'
t "health: low disk is a problem"           "$H"'df() { printf "x\nx 0 0 1048576 0 /\n"; }; ! health_notify >/dev/null && grep -q "10GB or less" "$TMP/curl.log"'
t "health: failed send is logged, no crash" "$H"'export FAKE_STATE_ntfy=exited FAKE_CURL_RC=7; out=$(health_notify); [[ "$out" == *"could not be sent"* ]]'
C='export PATFIXIT_HEALTH_CRON="$BASE/cron" PATFIXIT_HEALTH_BIN="$BASE/hbin"; HEALTH_CRON=$PATFIXIT_HEALTH_CRON; HEALTH_BIN=$PATFIXIT_HEALTH_BIN; '
t "health --schedule rejects odd minutes"   "$C"'! health_schedule 7 2>/dev/null && [[ ! -e $HEALTH_CRON ]]'
t "health --schedule 15 writes cron + script" "$C"'health_schedule 15 2>/dev/null && grep -q "^\*/15 \* \* \* \* root $HEALTH_BIN" $HEALTH_CRON && [[ $(stat -c %a $HEALTH_BIN) == 700 ]] && bash -n $HEALTH_BIN'
t "health --schedule 60 runs hourly"        "$C"'health_schedule 60 2>/dev/null && grep -q "^0 \* \* \* \* root" $HEALTH_CRON'
t "health --schedule off removes it"        "$C"'health_schedule 15 2>/dev/null; health_schedule off 2>/dev/null && [[ ! -e $HEALTH_CRON && ! -e $HEALTH_BIN ]]'
t "scheduled health script runs on its own" "$C$N"'echo "ntfy 8087" > "$APPS_FILE"; health_schedule 15 2>/dev/null; export FAKE_STATE_ntfy=exited; ! env -i PATH="$PATH" TMP="$TMP" FAKE_LOG="$FAKE_LOG" FAKE_STATE_ntfy=exited bash $HEALTH_BIN >/dev/null && grep -q "ntfy is exited" "$TMP/curl.log"'
t "installed scripts follow setting changes" "$C"'health_schedule 15 2>/dev/null; a=$(md5sum < $HEALTH_BIN); refresh_health_script 2>/dev/null; [[ "$a" == "$(md5sum < $HEALTH_BIN)" ]] && NOTIFY_URL=https://ntfy.example/new; refresh_health_script 2>/dev/null; grep -q ntfy.example/new $HEALTH_BIN && [[ $(stat -c %a $HEALTH_BIN) == 700 ]]'
t "nightly backup failure sends an alert"   "$N"'nightly_backup_script > "$TMP/nightly"; rm -rf "$SECRETS"; ! bash "$TMP/nightly" >/dev/null && grep -q "nightly backup FAILED" "$TMP/curl.log"'
t "nightly backup success stays quiet"      "$N"'nightly_backup_script > "$TMP/nightly"; bash "$TMP/nightly" >/dev/null && [[ ! -e "$TMP/curl.log" ]]'
t "rolled-back update sends an alert"       "$N"'deployed_apps() { echo ntfy; }; update_app() { return 1; }; ! update_containers 2>/dev/null && grep -q "Rolled back: ntfy" "$TMP/curl.log"'
t "clean update stays quiet"                "$N"'deployed_apps() { echo ntfy; }; update_app() { return 0; }; update_containers 2>/dev/null && [[ ! -e "$TMP/curl.log" ]]'
t "notify-test and health options in help"  'bash "$SCRIPT" help | grep -q "notify-test" && bash "$SCRIPT" help | grep -q -- "--schedule MIN|off"'

# --- 19.8.1: free space checked where Docker stores images, image size checked before a download
# An image of 1.5GB compressed (any CPU); FAKE_NO_IMAGE = not downloaded yet
printf '%s' '{"Descriptor":{"platform":{"os":"linux"}},"OCIManifest":{"layers":[{"size":1073741824},{"size":536870912}]}}' > "$TMP/manifest.json"
D='export FAKE_NO_IMAGE=1 FAKE_MANIFEST="$TMP/manifest.json"; '
t "need: image already here = the minimum"  'deploy_need_gb ntfy | grep -qx "$MIN_FREE_GB"'
t "need: new image, classic store"          "$D"'[[ $(deploy_need_gb ntfy) -eq $((4 + MIN_FREE_GB + 1)) ]]'
t "need: new image, containerd store"       "$D"'docker_store_type() { echo containerd; }; [[ $(deploy_need_gb ntfy) -eq $((6 + MIN_FREE_GB + 1)) ]]'
t "need: size unknown = the minimum"        'export FAKE_NO_IMAGE=1; deploy_need_gb ntfy | grep -qx "$MIN_FREE_GB"'
t "need: no jq = the minimum"               "$D"'have_jq() { return 1; }; deploy_need_gb ntfy | grep -qx "$MIN_FREE_GB"'
t "need: bad registry answer = the minimum" 'export FAKE_NO_IMAGE=1; echo "not json" > "$TMP/bad.json"; export FAKE_MANIFEST="$TMP/bad.json"; deploy_need_gb ntfy | grep -qx "$MIN_FREE_GB"'
t "need: other CPU only = the minimum"      'export FAKE_NO_IMAGE=1; printf "%s" "[{\"Descriptor\":{\"platform\":{\"os\":\"linux\",\"architecture\":\"s390x\"}},\"OCIManifest\":{\"layers\":[{\"size\":99999999999}]}}]" > "$TMP/other.json"; export FAKE_MANIFEST="$TMP/other.json"; deploy_need_gb ntfy | grep -qx "$MIN_FREE_GB"'
t "free space: the fuller disk counts"      'free_gb() { echo 80; }; free_gb_at() { echo 12; }; [[ "$(deploy_free_gb)" == "12 /var/lib/docker" ]]'
t "free space: containerd store checked"    'docker_store_type() { echo containerd; }; free_gb() { echo 80; }; free_gb_at() { echo 12; }; [[ "$(deploy_free_gb)" == "12 /var/lib/containerd" ]]'
t "free space: base folder can be fuller"   'free_gb() { echo 11; }; free_gb_at() { echo 90; }; [[ "$(deploy_free_gb)" == "11 $BASE" ]]'
t "deploy stops when Docker's disk is full" 'free_gb() { echo 80; }; free_gb_at() { echo 2; }; ! out=$(deploy_many ntfy 2>&1) && [[ "$out" == *"Only 2GB free on /var/lib/docker"* && ! -d $DATA/ntfy ]]'
t "big image skipped, the next app deploys" 'free_gb() { echo 14; }; free_gb_at() { echo 999; }; deploy_need_gb() { if [[ $1 == ntfy ]]; then echo 30; else echo "$MIN_FREE_GB"; fi; }
                                             ! out=$(deploy_many ntfy dozzle 2>&1) && [[ "$out" == *"Skipped ntfy: its image needs about 30GB free"* ]] && [[ ! -d $DATA/ntfy && -f $DATA/dozzle/docker-compose.yml ]] && [[ "$out" == *"Failed: ntfy"* ]]'
t "fitting image deploys"                   "$D"'free_gb() { echo 16; }; free_gb_at() { echo 999; }; deploy_many ntfy >/dev/null 2>&1 && grep -q "manifest inspect -v binwiederhier/ntfy" "$FAKE_LOG"'
t "image just too big is skipped"           "$D"'free_gb() { echo 14; }; free_gb_at() { echo 999; }; ! deploy_many ntfy >/dev/null 2>&1 && [[ ! -d $DATA/ntfy ]]'
t "replaced images freed after each app"    'free_gb_at() { echo 999; }; free_gb() { echo 50; }; before=$(grep -c "image prune -f" "$FAKE_LOG"); deploy_many ntfy dozzle >/dev/null 2>&1; [[ $(( $(grep -c "image prune -f" "$FAKE_LOG") - before )) -eq 2 ]]'

# --- 19.8.2: restore safety, backup gaps, lost alerts, ignored arguments, Duplicati's default password
t "duplicati gets a generated password"     'mkdir -p $DATA/duplicati; write_compose duplicati 0.0.0.0 8200 $DATA/duplicati; p=$(grep -m1 "^DUPLICATI_PASSWORD=" "$CREDS_FILE" | cut -d= -f2-)
                                            [[ ${#p} -ge 32 ]] && grep -q "DUPLICATI__WEBSERVICE_PASSWORD: \"$p\"" $DATA/duplicati/docker-compose.yml'
t "duplicati deploy says where the password is" 'out=$(deploy_many duplicati 2>&1); [[ "$out" == *"DUPLICATI_PASSWORD"* ]]'
S='diag_warn() { echo "WARN $1"; }; '
t "diagnose: duplicati without our password" "$S"'docker() { echo PATH=/bin; }; [[ "$(stale_image_note duplicati)" == *changeme* ]]'
t "diagnose: duplicati with our password"   "$S"'docker() { echo DUPLICATI__WEBSERVICE_PASSWORD=x; }; [[ -z "$(stale_image_note duplicati)" ]]'

t "update APP only updates that app"        'record_app ntfy 1; record_app dozzle 2; update_app() { echo "$1" >> "$BASE/updated"; }; update_containers ntfy 2>/dev/null && [[ "$(cat "$BASE/updated")" == ntfy ]]'
t "update of an app that isn't deployed fails" 'record_app ntfy 1; update_app() { echo "$1" >> "$BASE/updated"; }; ! update_containers ntfy nope 2>/dev/null && [[ ! -e "$BASE/updated" ]]'
t "cleanup typo removes nothing"            ': > "$FAKE_LOG"; ! out=$(bash "$SCRIPT" cleanup --dryrun 2>&1) && [[ "$out" == *"--dryrun"* ]] && ! grep -qE "rmi|prune" "$FAKE_LOG"'
t "commands without options refuse extras"  '! bash "$SCRIPT" backup now 2>/dev/null && [[ -z "$(list_backups)" ]] && ! bash "$SCRIPT" inventory --tvs 2>/dev/null'

H='rm -f "$TMP/curl.log"; NOTIFY_URL=https://ntfy.example/topic; echo "immich 2283" > "$APPS_FILE"; df() { printf "x\nx 0 0 99999999 0 /\n"; }; '
t "health: an alert that failed is sent later" "$H"'export FAKE_STATE_immich=exited FAKE_CURL_RC=7; health_notify >/dev/null; export FAKE_CURL_RC=0; : > "$TMP/curl.log"; health_notify >/dev/null; grep -q "immich is exited" "$TMP/curl.log" || exit 1
                                            : > "$TMP/curl.log"; health_notify >/dev/null; [[ ! -s "$TMP/curl.log" ]]'
I='docker() { case "$*" in "ps -a --format"*) printf "patfixit_immich\npatfixit_immich_db\npatfixit_ntfy\n" ;; *RestartCount*) echo 0 ;; *patfixit_immich_db) echo exited ;; inspect*) echo running ;; esac; }; '
t "health sees a stopped helper container"  "$H$I"'! out=$(health_report) && [[ "$out" == *"immich_db: exited"* ]] && ! health_notify >/dev/null && grep -q "immich_db is exited" "$TMP/curl.log"'
t "diagnose sees a stopped helper container" "$H$I"'dns_ok() { return 0; }; ! out=$(diagnose_report) && [[ "$out" == *"immich_db: exited"* ]]'
t "scheduled health script sees helpers"    "$H"'HEALTH_CRON="$BASE/cron"; HEALTH_BIN="$BASE/hbin"; health_schedule 15 2>/dev/null; grep -q "^app_helpers ()" "$HEALTH_BIN" && grep -q "/usr/local/bin" "$HEALTH_BIN"'
t "alert topic is not written to the log"   "$H"'notify_test 2>/dev/null; HEALTH_CRON="$BASE/cron"; HEALTH_BIN="$BASE/hbin"; health_schedule 15 2>/dev/null; grep -q "ntfy.example" "$LOG_FILE" && ! grep -q "ntfy.example/topic" "$LOG_FILE"'

N='rm -f "$TMP/curl.log"; NOTIFY_URL=https://ntfy.example/topic; nightly_backup_script > "$BASE/nightly"; '
t "nightly: a failed database dump alerts"  "$N"'mkdir -p "$BASE/b"; printf "#!/bin/sh\ncase \$1 in inspect) echo true ;; exec) exit 1 ;; esac\n" > "$BASE/b/docker"; chmod +x "$BASE/b/docker"
                                            PATH="$BASE/b:$PATH" bash "$BASE/nightly" >/dev/null 2>&1; grep -q "database dump FAILED" "$TMP/curl.log" && [[ -n "$(list_backups)" ]]'
t "nightly: finds docker outside cron's PATH" "$N"'grep -q "^PATH=.*/usr/local/bin.*/snap/bin" "$BASE/nightly"'
t "nightly: stops early when space is short" "$N"'bash "$BASE/nightly" >/dev/null 2>&1; mkdir -p "$BASE/b"; printf "#!/bin/sh\nprintf \"x\\nx 0 0 50 0 /\\n\"\n" > "$BASE/b/df"; chmod +x "$BASE/b/df"; sleep 1
                                            ! out=$(PATH="$BASE/b:$PATH" bash "$BASE/nightly" 2>&1) && [[ "$out" == *"not enough free space"* && $(list_backups | wc -l) -eq 1 ]]'
t "two backups never run at once"           'command -v flock >/dev/null || exit 0; exec 8> "$BASE/.backup.lock"; flock 8; ! out=$(backup_now 2>&1) && [[ "$out" == *"Another backup or restore"* && -z "$(list_backups)" ]]'
t "the lock is released after a backup"     'backup_now && sleep 1 && backup_now && [[ $(list_backups | wc -l) -eq 2 ]]'
t "a symlinked data folder is no backup"    'mkdir "$BASE/real"; rmdir "$DATA"; ln -s "$BASE/real" "$DATA"; ! out=$(backup_now 2>&1) && [[ "$out" == *"symbolic link"* && -z "$(list_backups)" ]]'

R='deploy_many ntfy >/dev/null 2>&1; echo one > $DATA/ntfy/f; backup_now >/dev/null 2>&1; echo two > $DATA/ntfy/f; b=$(list_backups); '
t "restore stops if an app keeps running"   "$R"'docker() { case "$1" in ps) echo patfixit_ntfy ;; esac; }; ! out=$(restore_backup "$b" 2>&1) && [[ "$out" == *"still running"*patfixit_ntfy* && $(cat $DATA/ntfy/f) == two ]] && ! ls -d "$BASE"/pre-restore_* 2>/dev/null'
t "restore stops if data can't be moved"    "$R"'mv() { [[ "$1" == "$BASE/config" ]] && return 1; command mv "$@"; }; ! out=$(restore_backup "$b" 2>&1) && [[ $(cat $DATA/ntfy/f) == two && -f "$CREDS_FILE" && -f "$APPS_FILE" ]] && ! ls -d "$BASE"/pre-restore_* 2>/dev/null'
t "restore checks free space first"         "$R"'df() { printf "x\nx 0 0 50 0 /\n"; }; : > "$FAKE_LOG"; ! out=$(restore_backup "$b" 2>&1) && [[ "$out" == *"Not enough free space"* && $(cat $DATA/ntfy/f) == two ]] && ! grep -q "compose stop" "$FAKE_LOG"'
t "restore creates the Docker network"      "$R"'docker() { echo "docker $*" >> "$FAKE_LOG"; [[ "$1 $2" == "network inspect" ]] && return 1; return 0; }; : > "$FAKE_LOG"; restore_backup "$b" >/dev/null 2>&1 && grep -q "network create patfixit_net" "$FAKE_LOG"'
t "restore into another folder fixes paths" 'deploy_many ntfy duplicati it-tools >/dev/null 2>&1; echo one > $DATA/ntfy/f; backup_now >/dev/null 2>&1; b="$BACKUP/$(list_backups)"; new="$TMP/moved$$"
                                            PATFIXIT_HOME="$new" bash -c "source \"$SCRIPT\"; ensure_layout; load_config; detect_compose; restore_backup \"$b\"" >/dev/null 2>&1
                                            f="$new/data/ntfy/docker-compose.yml"; d="$new/data/duplicati/docker-compose.yml"
                                            [[ $(cat "$new/data/ntfy/f") == one && $(stat -c %a "$f") == 600 ]] && grep -qF -- "- $new/data/ntfy/cache:" "$f" && grep -qF -- "- $new/backups:/backups" "$d" && grep -qF -- "- $new/data:/source:ro" "$d" && ! grep -rqF -- "- $BASE/" "$new/data"'

# The archive passes verify-backup, but unpacking it over the live folders goes wrong (disk full, Ctrl-C, a lost SSH session)
X="$R"'unpack() { command tar "$@"; echo half > $DATA/ntfy/f; rm -rf "$SECRETS"; }; '
t "restore: a failed unpack puts everything back" "$X"'tar() { if [[ "$*" == *"-C $BASE" ]]; then unpack "$@"; return 2; fi; command tar "$@"; }; : > "$FAKE_LOG"
                                            ! restore_backup "$b" >/dev/null 2>&1 && [[ $(cat $DATA/ntfy/f) == two && -f "$CREDS_FILE" && -f "$APPS_FILE" ]] && ! ls -d "$BASE"/pre-restore_* 2>/dev/null && grep -q "compose up -d" "$FAKE_LOG"'
# during SIGNAL COMMAND...: runs a restore, waits until $BASE/now exists, then sends SIGNAL; the output is in $BASE/out
K='during() { local sig=$1; shift; "$@" > "$BASE/out" 2>&1 & p=$!; for _ in $(seq 100); do [[ -e "$BASE/now" ]] && break; sleep 0.1; done; [[ -e "$BASE/now" ]] || { echo "never got there"; exit 1; }
              : > "$FAKE_LOG"; kill -"$sig" $p; wait $p; [[ $? -eq 130 ]] || { echo "wrong exit code"; exit 1; }; }; '
for sig in TERM HUP; do
    t "restore: SIG$sig while unpacking puts everything back" "$X$K"'tar() { if [[ "$*" == *"-C $BASE" ]]; then unpack "$@"; touch "$BASE/now"; sleep 1; return 0; fi; command tar "$@"; }; during '"$sig"' restore_backup "$b"
                                            [[ $(cat $DATA/ntfy/f) == two && -f "$CREDS_FILE" ]] && grep -q "compose up -d" "$FAKE_LOG" && ! ls -d "$BASE"/pre-restore_* 2>/dev/null'
done
t "restore: a compose path that can't be updated puts everything back" "$R"'rebase_compose_paths() { return 1; }; : > "$FAKE_LOG"; ! restore_backup "$b" >/dev/null 2>&1 && grep -q "compose stop" "$FAKE_LOG" || exit 1
                                            grep -qE "compose (up|start)" "$FAKE_LOG" || { echo "apps were left stopped"; exit 1; }
                                            [[ $(cat $DATA/ntfy/f) == two ]] && ! ls -d "$BASE"/pre-restore_* 2>/dev/null'
t "restore: stopped while checking the backup changes nothing" "$R$K"'verify_backup() { touch "$BASE/now"; sleep 1; }; during TERM restore_backup "$b"
                                            [[ $(cat $DATA/ntfy/f) == two ]] && grep -q "Nothing was changed" "$BASE/out" && ! grep -q compose "$FAKE_LOG" && ! ls -d "$BASE"/pre-restore_* 2>/dev/null'
t "restore: stopped while stopping apps starts them again" "$R$K"'eval "real_$(declare -f compose_each)"; compose_each() { real_compose_each "$@"; [[ "$1" != stop ]] || { touch "$BASE/now"; sleep 1; }; }; during TERM restore_backup "$b"
                                            [[ $(cat $DATA/ntfy/f) == two ]] && grep -q "compose up -d" "$FAKE_LOG"'
t "restore: stopped while starting apps keeps the restored data" "$R$K"'ensure_network() { touch "$BASE/now"; sleep 1; }; during TERM restore_backup "$b"
                                            [[ $(cat $DATA/ntfy/f) == one && $(cat "$BASE"/pre-restore_*/data/ntfy/f) == two ]] && grep -q "The data was restored" "$BASE/out"'
t "restore: stopped with an encrypted copy leaves nothing decrypted" "$R$K"'age() { cp "$6" "$5"; }; cp "$BACKUP/$b" "$BASE/$b.age"; echo key > "$BASE/key"
                                            compose_each() { [[ "$1" != stop ]] || { touch "$BASE/now"; sleep 1; }; }; during TERM restore_backup "$BASE/$b.age" --identity "$BASE/key"
                                            [[ $(cat $DATA/ntfy/f) == two ]] && ! ls -d "$BACKUP"/.decrypt.* 2>/dev/null'
t "restore: names apps that aren't in the backup" "$R"'deploy_many dozzle >/dev/null 2>&1; out=$(restore_backup "$b" 2>&1) && [[ "$out" == *"no longer listed: dozzle"* && -d "$(echo "$BASE"/pre-restore_*)/data/dozzle" ]]'
t "restore: no such warning when every app is in it" "$R"'out=$(restore_backup "$b" 2>&1) && [[ "$out" != *"no longer listed"* ]]'

# A certificate for "localhost" served on port 18767; the clock is moved past its end instead of making an expired one
L='openssl req -x509 -newkey rsa:2048 -nodes -keyout "$BASE/k.pem" -out "$BASE/c.pem" -days 30 -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost" >/dev/null 2>&1
   openssl s_server -accept 18767 -cert "$BASE/c.pem" -key "$BASE/k.pem" -quiet >/dev/null 2>&1 & p=$!; sleep 1; '
t "nettest tls: expired an hour ago fails"  "$L"'date() { if [[ "$*" == +%s ]]; then echo $(( $(command date +%s) + 30 * 86400 + 3600 )); else command date "$@"; fi; }
                                            out=$(nettest_run tls localhost 18767 2>&1); rc=$?; kill $p; [[ $rc -eq 1 && "$out" == *EXPIRED* ]]'
t "nettest tls: self-signed isn't trusted"  "$L"'out=$(nettest_run tls localhost 18767 2>&1); rc=$?; kill $p; [[ $rc -eq 0 && "$out" == *"Not trusted"*self*signed* ]]'
t "nettest tls: trusted and right name"     "$L"'export SSL_CERT_FILE="$BASE/c.pem"; out=$(nettest_run tls localhost 18767 2>&1); kill $p; [[ "$out" == *"Trusted"* && "$out" != *"Not trusted"* ]]'
t "nettest tls: wrong host name is reported" "$L"'export SSL_CERT_FILE="$BASE/c.pem"; out=$(nettest_run tls 127.0.0.1 18767 2>&1); kill $p; [[ "$out" == *"Not trusted"*mismatch* ]]'

t "proxmox storage flags full and offline"  'mkdir -p "$TMP/p2"; printf "#!/bin/sh\nhostname\n" > "$TMP/p2/pvesh"
                                            printf "#!/bin/sh\nprintf \"Name Type Status Total Used Available %%%%\\nlocal dir active 100 91 9 91.20%%%%\\nnas nfs inactive 0 0 0 0.00%%%%\\nok dir active 100 20 80 20.00%%%%\\noff dir disabled 0 0 0 N/A\\n\"\n" > "$TMP/p2/pvesm"
                                            printf "#!/bin/sh\necho \"  pve data 100.00g 88.10 12.00\"\n" > "$TMP/p2/lvs"; chmod +x "$TMP/p2/"*
                                            out=$(PATH="$TMP/p2:$PATH" proxmox_report storage 2>&1); [[ "$out" == *"local is 91.20% full"* && "$out" == *"nas is inactive"* && "$out" == *"pve/data"*88.10* && "$out" != *"ok is"* && "$out" != *"off is"* ]]'

R='source "${SCRIPT%/*}/tools/release.sh"; REPO=$BASE; ensure_layout; load_config'
T='bash "${SCRIPT%/*}/tools/release.sh"'
t "release: unknown name in APPS stops"     'record_app ntfy 1; export APPS="ntfy typo"; '"$T"' verify >/dev/null 2>&1; [[ $? -eq 2 ]]'
t "release: verify with no apps isn't READY" '! out=$('"$T"' verify 2>&1) && [[ "$out" != *READY* ]]'
t "release: a cancelled deploy is no snapshot" "$R"'; mkdir -p "$RELEASES/20260101-000000"; echo FROM_VERSION=1 > "$RELEASES/20260101-000000/meta"; mkdir "$RELEASES/20260102-000000"
                                            [[ "$(list_snapshots)" == 20260101-000000 ]]'
t "release: rollback keeps newer apps listed" "$R"'; record_app ntfy 1; mkdir -p $DATA/ntfy; echo old > $DATA/ntfy/docker-compose.yml; snapshot 20260101-000000 ntfy >/dev/null 2>&1
                                            record_app dozzle 2; rollback "$RELEASES/20260101-000000" >/dev/null 2>&1; [[ "$(deployed_apps | sort | xargs)" == "dozzle ntfy" ]]'
t "release: rollback never deletes a compose file it can't replace" "$R"'; record_app ntfy 1; mkdir -p $DATA/ntfy; echo old > $DATA/ntfy/docker-compose.yml; snapshot 20260101-000000 ntfy >/dev/null 2>&1
                                            rm "$RELEASES"/20260101-000000/compose/ntfy/*; ! rollback "$RELEASES/20260101-000000" >/dev/null 2>&1 && [[ -f $DATA/ntfy/docker-compose.yml ]]'
t "release: prune keeps the newest snapshots" "$R"'; for i in 1 2 3; do mkdir -p "$RELEASES/2026010$i-000000"; echo FROM_VERSION=1 > "$RELEASES/2026010$i-000000/meta"; done
                                            docker() { case "$1" in images) printf "patfixit-rollback/ntfy:20260101-000000\npatfixit-rollback/ntfy:20260103-000000\nredis:20260101-000000\n" ;; rmi) echo "$2" >> "$BASE/rmi" ;; esac; }
                                            prune_snapshots 2 2>/dev/null; [[ "$(list_snapshots | xargs)" == "20260103-000000 20260102-000000" && "$(cat "$BASE/rmi")" == patfixit-rollback/ntfy:20260101-000000 ]] && ! prune_snapshots 0 2>/dev/null'
t "release: preflight wants the space a deploy needs" "$R"'; record_app ntfy 1; df() { printf "Avail\n7G\n"; }; out=$(preflight 2>&1); [[ "$out" == *"FAIL"*"Free disk"*"7GB (< ${MIN_FREE_GB}GB)"* ]]'
t "release: HTTPS check accepts a port"     "$L$R"'; export SSL_CERT_FILE="$BASE/c.pem" HTTPS_URLS="https://localhost:18767"; curl() { return 0; }; out=$(https_checks); kill $p; [[ "$out" == *PASS*"29 days left"* || "$out" == *PASS*"30 days left"* ]]'

# --- 19.9.0: port conflicts. L sets the fake listeners ("proto address:port"), OWN the container publishing them.
P='L="tcp 0.0.0.0:1"; OWN=""; ss() { while read -r a b; do echo "$a LISTEN 0 128 $b 0.0.0.0:*"; done <<< "$L"; }
   docker() { case "$*" in "ps --filter publish="*) echo "$OWN" ;; *) command docker "$@" ;; esac; }; '
t "port: taken default moves to the next free" "$P"'L="tcp 0.0.0.0:8087"; deploy_many ntfy >/dev/null 2>&1; [[ $(app_port_of ntfy) == 8088 ]] && [[ $(saved_port ntfy) == "$(app_port_of ntfy)" ]]'
t "port: own running container keeps its port" "$P"'deploy_many ntfy >/dev/null 2>&1; L="tcp 0.0.0.0:8087"; OWN=patfixit_ntfy; deploy_many ntfy >/dev/null 2>&1; [[ $(app_port_of ntfy) == 8087 ]]'
t "port: saved port taken later moves and warns" "$P"'deploy_many ntfy >/dev/null 2>&1; L="tcp 0.0.0.0:8087"; OWN=other; out=$(deploy_many ntfy 2>&1)
                                            [[ $(app_port_of ntfy) == 8088 && $(grep -c "^ntfy:" "$PORTS_FILE") == 1 && "$out" == *"8087 is now used by container other"*"moved to 8088"* ]]'
t "port: similar container name isn't the owner" "$P"'L="tcp 0.0.0.0:8087"; OWN=patfixit_ntfy2; ! app_holds_port ntfy 8087 tcp'
t "port: Docker error never moves a saved port" "$P"'echo ntfy:8087 >> "$PORTS_FILE"; L="tcp 0.0.0.0:8087"; docker() { return 1; }; [[ $(get_port ntfy 8087) == 8087 ]]'
t "port: other address isn't a conflict for a saved port" "$P"'echo dozzle:8888 >> "$PORTS_FILE"; ADMIN_BIND=127.0.0.1; L="tcp 192.0.2.10:8888"; [[ $(get_port dozzle 8888) == 8888 ]]'
t "port: two apps never get the same one"  "$P"'a=$(get_port one 9100); b=$(get_port two 9100); [[ $a == 9100 && $b == 9101 ]]'
t "port: listener forms are understood"    "$P"'L="tcp [::]:81"; port_in_use 81 tcp 127.0.0.1 && ! port_in_use 81 udp && ! port_in_use 8 && L="udp 127.0.0.53%lo:53" && port_in_use 53 udp && ! port_in_use 53 tcp'
t "port: no free port left is an error"    "$P"'port_in_use() { return 0; }; ! get_port demo 65530 2>/dev/null && [[ ! -s "$PORTS_FILE" ]]'
t "port: fixed ports are never handed out" "$P"'[[ $(get_port demo 1514) == 1516 && $(get_port demo2 17690) == 17691 ]]'
t "port: taken fixed port stops the deploy" "$P"'L="tcp 0.0.0.0:1514"; OWN=siem; ! out=$(deploy_many wazuh 2>&1) && [[ "$out" == *"needs port 1514/tcp"*"container siem"* && ! -d $DATA/wazuh && ! -s "$PORTS_FILE" ]]'
t "port: kuku-relay checks UDP separately" "$P"'L="udp 0.0.0.0:17690"; ! check_fixed_ports kuku-relay 2>/dev/null && L="udp 0.0.0.0:17691" && check_fixed_ports kuku-relay'
t "port: redeploy with fixed ports works"  "$P"'deploy_many wazuh >/dev/null 2>&1; L="tcp 0.0.0.0:1514
tcp 0.0.0.0:1515
tcp 127.0.0.1:55000"; OWN=patfixit_wazuh; deploy_many wazuh >/dev/null 2>&1 && [[ $(app_port_of wazuh) == 1515 ]]'

# --- 19.9.0: Nginx Proxy Manager
N='f=$DATA/nginx-proxy-manager/docker-compose.yml; '
t "npm: 80/443 on PROXY_BIND, admin page on ADMIN_BIND" "$P$N"'BIND_ADDR=127.0.0.1; deploy_many nginx-proxy-manager >/dev/null 2>&1
                                            grep -qF "\"0.0.0.0:80:80\"" $f && grep -qF "\"0.0.0.0:443:443\"" $f && grep -qF "\"127.0.0.1:81:81\"" $f'
t "npm: keeps its data and certificates"   "$P$N"'deploy_many nginx-proxy-manager >/dev/null 2>&1; grep -qF "$DATA/nginx-proxy-manager/data:/data" $f && grep -qF "/letsencrypt:/etc/letsencrypt" $f && ! grep -qi "INITIAL_ADMIN" $f'
t "npm: port 80 taken stops before any change" "$P"'L="tcp 0.0.0.0:80"; OWN=old-npm; ! out=$(deploy_many nginx-proxy-manager 2>&1) && [[ "$out" == *"needs port 80/tcp"*"container old-npm"* ]] \
                                              && [[ ! -d $DATA/nginx-proxy-manager && ! -s "$PORTS_FILE" && ! -s "$APPS_FILE" ]]'
t "npm: port 443 taken stops too"          "$P"'L="tcp [::]:443"; ! deploy_many nginx-proxy-manager >/dev/null 2>&1 && [[ ! -d $DATA/nginx-proxy-manager ]]'
t "npm: one failing app doesn't stop the rest" "$P"'L="tcp 0.0.0.0:80"; ! deploy_many nginx-proxy-manager ntfy >/dev/null 2>&1 && [[ "$(deployed_apps)" == ntfy ]]'
t "npm: redeploy keeps 80 and 443"         "$P$N"'deploy_many nginx-proxy-manager >/dev/null 2>&1; L="tcp 0.0.0.0:80
tcp 0.0.0.0:443
tcp 127.0.0.1:81"; OWN=patfixit_nginx-proxy-manager; deploy_many nginx-proxy-manager >/dev/null 2>&1 && grep -qF ":80:80" $f && [[ $(app_port_of nginx-proxy-manager) == 81 ]]'
t "npm: 80 on another address is fine with PROXY_BIND set" "$P"'PROXY_BIND=192.0.2.10; L="tcp 198.51.100.7:80"; check_fixed_ports nginx-proxy-manager'
t "npm: no other app gets 80 or 443"       "$P"'[[ $(get_port a 80) == 81 && $(get_port b 443) == 444 ]]'
t "npm: bad PROXY_BIND falls back to local" 'echo "PROXY_BIND=everywhere" >> "$ENV_FILE"; out=$(load_config 2>&1); load_config 2>/dev/null; [[ $PROXY_BIND == 127.0.0.1 && "$out" == *PROXY_BIND* ]]'
t "npm: settings from before 19.9.0 still work" 'sed -i "/PROXY_BIND/d" "$ENV_FILE"; PROXY_BIND=0.0.0.0; out=$(load_config 2>&1); [[ $PROXY_BIND == 0.0.0.0 && -z "$out" ]]'
t "npm: IPv6 is turned off only without host IPv6" "$N"'mkdir -p ${f%/*}; IF_INET6=/nonexistent; write_compose nginx-proxy-manager 127.0.0.1 81 ${f%/*}; grep -q DISABLE_IPV6 $f
                                            [[ $? -eq 0 ]] && IF_INET6=/dev/null && write_compose nginx-proxy-manager 127.0.0.1 81 ${f%/*} && ! grep -q DISABLE_IPV6 $f'
t "npm: not in the complete stack"         '[[ " $(apps_in "${CORE_CATEGORIES[@]}" | xargs) " != *" nginx-proxy-manager "* && "$(apps_in access)" == *nginx-proxy-manager* ]]'
t "npm: deploy says the first visitor is admin" "$P"'out=$(deploy_many nginx-proxy-manager 2>&1); [[ "$out" == *"first visitor creates the admin"*"ssh -L 8181:127.0.0.1:81"*"only ports 80 and 443"* ]]'

# --- 19.9.0: Guacamole
G='d=$DATA/guacamole; f=$d/docker-compose.yml; q=$d/initdb/001-guacamole.sql; '
t "guacamole: web app, guacd and database"  "$P$G"'deploy_many guacamole >/dev/null 2>&1; python3 -c "import yaml,sys; c=yaml.safe_load(open(sys.argv[1])); s=c[\"services\"]
assert sorted(s)==[\"guacamole\",\"guacamole-db\",\"guacamole-guacd\"]
e=s[\"guacamole\"][\"environment\"]; assert e[\"POSTGRESQL_PASSWORD\"]==s[\"guacamole-db\"][\"environment\"][\"POSTGRES_PASSWORD\"] and e[\"WEBAPP_CONTEXT\"]==\"ROOT\"
assert e[\"GUACD_HOSTNAME\"] in s and e[\"POSTGRESQL_HOSTNAME\"] in s
assert s[\"guacamole\"][\"ports\"]==[\"127.0.0.1:8089:8080\"]
for x in (\"guacamole-db\",\"guacamole-guacd\"): assert s[x][\"networks\"]==[\"guacamole_internal\"] and \"ports\" not in s[x]
assert s[\"guacamole\"][\"depends_on\"][\"guacamole-db\"][\"condition\"]==\"service_healthy\"" $f'
t "guacamole: images are pinned (latest has no ARM64)" 'for i in "${APP_IMAGE[guacamole]}" "$GUACD_IMAGE"; do [[ "$i" =~ :[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1; done; [[ "${APP_IMAGE[guacamole]##*:}" == "${GUACD_IMAGE##*:}" ]]'
t "guacamole: default password is replaced" "$P$G"'deploy_many guacamole >/dev/null 2>&1; pw=$(grep -m1 ^GUACAMOLE_ADMIN_PASSWORD= "$CREDS_FILE" | cut -d= -f2); salt=$(grep -oP "password_salt = decode\(.\K[0-9A-F]{64}" $q)
                                            h=$(printf "%s%s" "$pw" "$salt" | sha256sum | cut -d" " -f1); [[ ${#pw} -eq 32 ]] && grep -q "$h" $q && ! grep -q "$pw" $q && [[ "$(tail -1 $q)" == "COMMIT;" ]]'
t "guacamole: existing database is left alone" "$P$G"'mkdir -p $d/postgres; echo 16 > $d/postgres/PG_VERSION; : > "$FAKE_LOG"; deploy_many guacamole >/dev/null 2>&1 && [[ ! -e $q ]] && ! grep -q initdb.sh "$FAKE_LOG"'
t "guacamole: failed schema download stops the deploy" "$P$G"'export FAKE_GUAC_RC=1; ! out=$(deploy_many guacamole 2>&1) && [[ "$out" == *"database schema"* && ! -e $f && -z "$(ls $d/initdb)" && -z "$(deployed_apps)" ]]'
t "guacamole: unexpected schema stops the deploy" "$P$G"'export FAKE_GUAC_SQL="Bad database type"; ! deploy_many guacamole >/dev/null 2>&1 && [[ ! -e $f && ! -e $q ]]'
t "guacamole: passwords stay the same on redeploy" "$P$G"'deploy_many guacamole >/dev/null 2>&1; a=$(cat "$CREDS_FILE"); deploy_many guacamole >/dev/null 2>&1; [[ "$a" == "$(cat "$CREDS_FILE")" ]] && ! ls $d/*.bak-* 2>/dev/null'
t "guacamole: password is not printed"      "$P"'out=$(deploy_many guacamole 2>&1); pw=$(get_secret GUACAMOLE_ADMIN_PASSWORD); [[ "$out" == *guacadmin* && "$out" != *"$pw"* ]] && ! grep -q "$pw" "$LOG_FILE"'
t "guacamole: database is dumped in backups" 'docker() { case "$1 $2" in "inspect -f") [[ "$4" == patfixit_guacamole_db ]] && echo true ;; "exec patfixit_guacamole_db") echo "-- dump" ;; *) return 1 ;; esac; }
                                            dump_databases $DATA && zcat $DATA/guacamole/dumps/guacamole_db.sql.gz | grep -q "^-- dump"'
t "guacamole: local only, not in the complete stack" '[[ $(app_bind guacamole) == 127.0.0.1 && " $(apps_in "${CORE_CATEGORIES[@]}" | xargs) " != *" guacamole "* ]]'

# --- 19.9.0: release checks for the new apps
t "release: npm needs its API and port 80"  "$R"'; record_app nginx-proxy-manager 81; app_state() { echo running; }
                                            curl() { case "$*" in *http_code*) echo "$C" ;; *) echo "$B" ;; esac; }
                                            B="{\"status\":\"OK\"}"; C=200; functional_check nginx-proxy-manager && C=000 && ! functional_check nginx-proxy-manager && C=200 && B=bad && ! functional_check nginx-proxy-manager'
t "release: guacamole needs guacd and its database" "$R"'; record_app guacamole 8089; DB=running; RUN=true; C=200; app_state() { if [[ "$1" == guacamole_db ]]; then echo "$DB"; else echo running; fi; }
                                            curl() { echo "$C"; }; docker() { echo "$RUN"; }; functional_check guacamole && DB=unhealthy && ! functional_check guacamole \
                                              && DB=running && RUN=false && ! functional_check guacamole && RUN=true && C=404 && ! functional_check guacamole'

# --- consistent backups: apps with their own database are copied while nothing writes to them.
# Fake Docker with a state file per app in $CT. An app writes "flushed" to its data when it stops and
# "after" when it starts again, so a copy made at the wrong moment shows.
mkdir -p "$TMP/cbin"
cat > "$TMP/cbin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$CT/calls"
c="${*: -1}"; app="${c#patfixit_}"
case "$*" in
    "compose version"*) exit 0 ;;
    "inspect -f {{.State.Running}} "*) if [[ -f "$CT/$app" ]]; then cat "$CT/$app"; else exit 1; fi ;;
    "stop "*)  [[ ! -e "$CT/nostop" ]] || exit 1; echo false > "$CT/$app"; echo flushed > "$CDATA/$app/f" ;;
    "start "*) [[ ! -e "$CT/nostart" ]] || exit 1; echo true > "$CT/$app"; echo after > "$CDATA/$app/f" ;;
    "exec patfixit_vaultwarden /vaultwarden backup")
        [[ ! -e "$CT/oldvw" ]] || exit 1
        printf 'SQLite format 3 snapshot' > "$CDATA/vaultwarden/data/db_20260101_020000.sqlite3" ;;
    *"occ maintenance:mode --on")  echo true > "$CT/maint"; sed -i "s/=> false/=> true/" "$CDATA/nextcloud/html/config/config.php"; echo flushed > "$CDATA/nextcloud/f" ;;
    *"occ maintenance:mode --off") echo false > "$CT/maint"; sed -i "s/=> true/=> false/" "$CDATA/nextcloud/html/config/config.php"; echo after > "$CDATA/nextcloud/f" ;;
    *"occ maintenance:mode") if [[ "$(cat "$CT/maint")" == true ]]; then echo "Maintenance mode is currently enabled"; else echo "Maintenance mode is currently disabled"; fi ;;
esac
STUB
chmod +x "$TMP/cbin/docker"
Q='export CT="$BASE/ct" CDATA="$DATA" PATH="$TMP/cbin:$PATH"; mkdir -p "$CT"; : > "$CT/calls"; hash -r; APP_SETTLE=0
   up() { local a; for a in "$@"; do mkdir -p "$DATA/$a"; echo live > "$DATA/$a/f"; echo true > "$CT/$a"; echo "services: {}" > "$DATA/$a/docker-compose.yml"; record_app "$a" 1; done; }
   newest() { echo "$BACKUP/$(list_backups | head -n 1)"; }
   inside() { tar -xzOf "$(newest)" "$1"; }
   stages() { find "$BACKUP" -name ".stage.*"; }
   '
for a in uptime-kuma homeassistant activepieces nginx-proxy-manager paperless homarr; do
    t "consistent: $a is copied while stopped" "$Q"'up '"$a"'; backup_now && [[ $(inside data/'"$a"'/f) == flushed && $(cat "$CT/'"$a"'") == true && -z "$(stages)" ]]'
done
t "consistent: app folders with a similar name stay in the backup" "$Q"'up homarr; mkdir -p "$DATA/homarr-0.x"; echo old > "$DATA/homarr-0.x/f"; backup_now && [[ $(inside data/homarr-0.x/f) == old && $(inside data/homarr/f) == flushed ]]'
t "consistent: each file is in the archive once" "$Q"'up uptime-kuma homarr; backup_now && [[ $(tar -tzf "$(newest)" | grep -v "/$" | sort | uniq -d | wc -l) -eq 0 && $(tar -tzf "$(newest)" | grep -c stage) -eq 0 ]]'
t "consistent: one app is offline at a time"   "$Q"'up uptime-kuma homarr; backup_now; [[ $(grep -E "docker (stop|start)" "$CT/calls" | awk "{print \$2}" | xargs) == "stop start stop start" ]]'
t "consistent: an app you stopped stays stopped" "$Q"'up uptime-kuma; echo false > "$CT/uptime-kuma"; backup_now && [[ $(cat "$CT/uptime-kuma") == false && $(inside data/uptime-kuma/f) == live ]]'
t "consistent: other apps are never stopped"   "$Q"'up ntfy jellyfin; backup_now && ! grep -qE "docker (stop|start)" "$CT/calls"'
V='up vaultwarden; mkdir -p "$DATA/vaultwarden/data"; for x in db.sqlite3 db.sqlite3-wal db.sqlite3-shm; do echo live > "$DATA/vaultwarden/data/$x"; done; echo mine > "$DATA/vaultwarden/data/db_20250101_000000.sqlite3"; '
t "consistent: vaultwarden uses its own backup command, without a stop" "$Q$V"'backup_now && [[ $(inside data/vaultwarden/data/db.sqlite3) == "SQLite format 3 snapshot" ]] && ! grep -q "docker stop" "$CT/calls" \
                                            && ! tar -tzf "$(newest)" | grep -qE "db.sqlite3-(wal|shm)"'
t "consistent: vaultwarden's own files are left alone" "$Q$V"'backup_now; [[ $(ls "$DATA/vaultwarden/data" | xargs) == "db.sqlite3 db.sqlite3-shm db.sqlite3-wal db_20250101_000000.sqlite3" && $(inside data/vaultwarden/data/db_20250101_000000.sqlite3) == mine ]]'
t "consistent: vaultwarden without that command is stopped" "$Q$V"'touch "$CT/oldvw"; backup_now && [[ $(inside data/vaultwarden/f) == flushed && $(inside data/vaultwarden/data/db.sqlite3) == live && $(cat "$CT/vaultwarden") == true ]]'
NC='up nextcloud; echo false > "$CT/maint"; mkdir -p "$DATA/nextcloud/html/config"; printf "  \x27maintenance\x27 => false,\n" > "$DATA/nextcloud/html/config/config.php"; '
t "consistent: nextcloud is copied in maintenance mode" "$Q$NC"'backup_now && [[ $(inside data/nextcloud/f) == flushed && $(cat "$CT/maint") == false ]] && ! grep -q "docker stop" "$CT/calls"'
t "consistent: a restored nextcloud isn't stuck in maintenance mode" "$Q$NC"'backup_now && inside data/nextcloud/html/config/config.php | grep -q "=> false"'
t "consistent: nextcloud already in maintenance mode is left so" "$Q$NC"'echo true > "$CT/maint"; backup_now && [[ $(cat "$CT/maint") == true ]] && ! grep -qE "mode --o|docker stop" "$CT/calls"'
t "consistent: downtime is reported and in the manifest" "$Q"'up uptime-kuma; out=$(backup_now 2>&1) && [[ "$out" == *"uptime-kuma"*"offline "*s* ]] && grep -qE "^consistent=uptime-kuma method=stop downtime_s=[0-9]+$" "$(newest).manifest"'
t "consistent: a failed copy still starts the app" "$Q"'up uptime-kuma; cp() { [[ "$*" != *uptime-kuma* ]] && command cp "$@"; }; out=$(backup_now 2>&1); [[ $(cat "$CT/uptime-kuma") == true && "$out" == *"uptime-kuma"*"while it runs"* && -z "$(stages)" ]] \
                                            && grep -q "^live=uptime-kuma" "$(newest).manifest" && [[ -n $(inside data/uptime-kuma/f) ]]'
t "consistent: a failed archive still starts the app" "$Q"'up uptime-kuma; tar() { return 2; }; ! backup_now && [[ $(cat "$CT/uptime-kuma") == true && -z "$(stages)" && -z "$(list_backups)" ]] && grep -q "docker stop" "$CT/calls"'
t "consistent: an app that won't stop is copied live and flagged" "$Q"'up uptime-kuma; touch "$CT/nostop"; backup_now; [[ $(cat "$CT/uptime-kuma") == true ]] && grep -q "^live=uptime-kuma" "$(newest).manifest"'
t "consistent: an app that won't start again fails the backup run" "$Q"'up uptime-kuma; touch "$CT/nostart"; ! out=$(backup_now 2>&1) && [[ "$out" == *"uptime-kuma did not start again"* && -n "$(list_backups)" ]] && grep -q "^uptime-kuma " "$BASE/.backup.paused"'
t "consistent: a terminated backup starts the app" "$Q"'up uptime-kuma; cp() { if [[ "$*" == *uptime-kuma* ]]; then touch "$CT/copying"; sleep 2; fi; command cp "$@"; }
                                            backup_now & p=$!; for _ in $(seq 50); do [[ -e "$CT/copying" ]] && break; sleep 0.1; done; kill -TERM $p; wait $p; [[ $? -eq 130 ]] || exit 1
                                            [[ $(cat "$CT/uptime-kuma") == true && -z "$(stages)" && ! -s "$BASE/.backup.paused" ]] && grep -q "docker stop" "$CT/calls"'
K='up uptime-kuma nextcloud; mkdir -p "$DATA/nextcloud/html/config"; echo x > "$DATA/nextcloud/html/config/config.php"; echo false > "$CT/uptime-kuma"; echo true > "$CT/maint"; printf "uptime-kuma stop\nnextcloud maintenance\n" > "$BASE/.backup.paused"; '
t "consistent: apps left down by a crash are started by the next backup" "$Q$K"'backup_now && [[ $(cat "$CT/uptime-kuma") == true && $(cat "$CT/maint") == false && ! -s "$BASE/.backup.paused" ]]'
t "consistent: apps left down by a crash are started by the health check" "$Q$K"'health_notify; [[ $(cat "$CT/uptime-kuma") == true && $(cat "$CT/maint") == false && ! -s "$BASE/.backup.paused" ]]'
t "consistent: recovery waits for a stop that is still under way" "$Q$K"'echo true > "$CT/uptime-kuma"; health_notify; [[ $(grep -E "docker (stop|start)" "$CT/calls" | awk "{print \$2}" | xargs) == "stop start" && $(cat "$CT/uptime-kuma") == true ]]'
t "consistent: the installed health script does that too" "$Q$K"'HEALTH_CRON="$BASE/cron"; HEALTH_BIN="$BASE/hbin"; health_schedule 15; sed -i "/^PATH=/d" "$HEALTH_BIN"; bash "$HEALTH_BIN"; [[ $(cat "$CT/uptime-kuma") == true && ! -s "$BASE/.backup.paused" ]]'
t "consistent: no health alert for an app the backup stopped" "$Q"'command -v flock >/dev/null || exit 0; up uptime-kuma ntfy; echo "uptime-kuma stop" > "$BASE/.backup.paused"; app_state() { echo exited; }
                                            exec 8> "$BASE/.backup.lock"; flock 8; out=$(down_containers); [[ "$out" == "ntfy exited" ]]'
t "consistent: that app is reported once no backup runs" "$Q"'up uptime-kuma; echo "uptime-kuma stop" > "$BASE/.backup.paused"; app_state() { echo exited; }; [[ "$(down_containers)" == "uptime-kuma exited" ]]'
t "consistent: diagnose points out an interrupted backup" "$Q$K"'dns_ok() { return 0; }; out=$(diagnose_report); [[ "$out" == *"interrupted backup"*uptime-kuma* ]]'
t "consistent: the space check counts the extra copy" "$Q"'up uptime-kuma; head -c 3000000 /dev/urandom > "$DATA/uptime-kuma/big"; df() { printf "x\nx 0 0 108000 0 /\n"; }; ! out=$(backup_now 2>&1) && [[ "$out" == *"Not enough free space"* ]] && ! grep -q "docker stop" "$CT/calls"'
t "consistent: restore brings back the consistent copy" "$Q"'up uptime-kuma; backup_now; docker() { return 0; }; restore_backup "$(list_backups)" && [[ $(cat "$DATA/uptime-kuma/f") == flushed ]]'
t "consistent: the nightly script does the same" "$Q$V$NC"'up uptime-kuma; nightly_backup_script > "$BASE/nightly"; sed -i "/^PATH=/d" "$BASE/nightly"; out=$(bash "$BASE/nightly" 2>&1) || { echo "$out"; exit 1; }
                                            [[ $(inside data/uptime-kuma/f) == flushed && $(inside data/nextcloud/f) == flushed && $(inside data/vaultwarden/data/db.sqlite3) == "SQLite format 3 snapshot" && $(cat "$CT/uptime-kuma") == true && $(cat "$CT/maint") == false && -z "$(stages)" ]] \
                                              && grep -q "^consistent=uptime-kuma " "$(newest).manifest" && [[ "$out" == *"offline "* ]]'
t "consistent: a terminated nightly backup starts the app" "$Q"'up uptime-kuma; nightly_backup_script > "$BASE/nightly"; sed -i "/^PATH=/d" "$BASE/nightly"
                                            mkdir -p "$BASE/b"; printf "#!/bin/sh\ntouch \"$CT/copying\"; sleep 2; exec /bin/cp \"\$@\"\n" > "$BASE/b/cp"; chmod +x "$BASE/b/cp"
                                            PATH="$BASE/b:$PATH" bash "$BASE/nightly" & p=$!; for _ in $(seq 50); do [[ -e "$CT/copying" ]] && break; sleep 0.1; done; kill -TERM $p; wait $p
                                            [[ $(cat "$CT/uptime-kuma") == true && -z "$(stages)" && ! -s "$BASE/.backup.paused" ]] && grep -q "docker stop" "$CT/calls"'
t "a failed database dump is in the manifest, and verify says so" 'mkdir -p $DATA/postgres/dumps; echo old | gzip > $DATA/postgres/dumps/postgres.sql.gz
                                            docker() { case "$1 $2" in "inspect -f") [[ "$4" == patfixit_postgres ]] && echo true ;; *) return 1 ;; esac; }
                                            backup_now; out=$(verify_backup 2>&1); grep -q "^dump_failed=patfixit_postgres$" "$BACKUP/$(list_backups).manifest" && [[ "$out" == *"dump of patfixit_postgres failed"* && "$out" != *"readable and complete"* ]]'

# --- encrypted second copy. The keys are made for this run only
E='command -v age-keygen >/dev/null && command -v age >/dev/null || { [[ -z "${CI:-}" ]] || exit 1; echo "age not installed: skipped"; exit 0; }
   ED="$BASE/copy"; KEY="$BASE/age.key"; mkdir -p "$ED"; age-keygen -o "$KEY" 2>/dev/null
   BACKUP_COPY_DIR=$ED; BACKUP_COPY_ENCRYPT=age; BACKUP_COPY_RECIPIENT=$(age-keygen -y "$KEY"); mkdir -p "$DATA/ntfy"; echo one > "$DATA/ntfy/f"; record_app ntfy 1
   copy() { local f; f=$(find "$ED" -name "patfixit_*.tar.gz.$BACKUP_COPY_ENCRYPT" | sort | tail -n 1); echo "${f:-$ED/no-encrypted-copy.tar.gz.age}"; }   # never empty: verify would take the newest local backup
   none() { [[ -z "$(ls -A "$ED")" ]]; }
   '
t "encrypted copy: only encrypted files leave the server" "$E"'backup_now && f=$(copy) && [[ $(ls "$ED" | wc -l) -eq 3 && -s "$f" && -s "$f.sha256" && -s "${f%.age}.manifest.age" ]] && ! grep -rqa "app=ntfy" "$ED"'
t "encrypted copy: the local backup stays as it is" "$E"'backup_now && f="$BACKUP/$(list_backups)" && [[ -f "$f" && -f "$f.manifest" && -f "$f.sha256" ]] && verify_backup'
t "encrypted copy: files are private"       "$E"'backup_now; [[ $(stat -c %a "$ED"/* | sort -u) == 600 ]]'
t "encrypted copy: decrypts to the same archive" "$E"'backup_now; age -d -i "$KEY" "$(copy)" | cmp - "$BACKUP/$(list_backups)" && grep -q "$(copy | xargs basename)" "$(copy).sha256" && (cd "$ED" && sha256sum --quiet -c ./*.age.sha256)'
t "encrypted copy: verify with the key"     "$E"'backup_now; out=$(verify_backup "$(copy)" --identity "$KEY" 2>&1) && [[ "$out" == *"Decrypted"*"readable and complete"* && -z "$(find "$BACKUP" -name ".decrypt.*")" ]]'
t "encrypted copy: verify --full with the key" "$E"'backup_now; out=$(verify_backup "$(copy)" --full --identity "$KEY" 2>&1) && [[ "$out" == *"unpacked cleanly"* ]]'
t "encrypted copy: verify shows the warnings in the manifest" "$E"'BACKUP_NOTES=(); stage_apps() { BACKUP_NOTES=("live=ntfy"); }; backup_now; out=$(verify_backup "$(copy)" --identity "$KEY" 2>&1); [[ "$out" == *"ntfy was copied while it was running"* ]]'
t "encrypted copy: verify without the key says what wasn't tested" "$E"'backup_now; out=$(verify_backup "$(copy)" 2>&1) && [[ "$out" == *"Checksum matches"*"not tested"* && "$out" != *"readable and complete"* ]]'
t "encrypted copy: the wrong key fails"     "$E"'backup_now; age-keygen -o "$BASE/other.key" 2>/dev/null; ! verify_backup "$(copy)" --identity "$BASE/other.key" && [[ -z "$(find "$BACKUP" -name ".decrypt.*")" ]]'
t "encrypted copy: a missing key file fails" "$E"'backup_now; ! out=$(verify_backup "$(copy)" --identity "$BASE/nope" 2>&1) && [[ "$out" == *"key file"* ]]'
t "encrypted copy: --identity without a file is refused" "$E"'backup_now; ! verify_backup "$(copy)" --identity 2>/dev/null && ! verify_backup --identity "" 2>/dev/null'
t "encrypted copy: a damaged copy fails"    "$E"'backup_now; printf x >> "$(copy)"; ! out=$(verify_backup "$(copy)" --identity "$KEY" 2>&1) && [[ "$out" == *MISMATCH* ]]'
t "encrypted copy: a damaged copy without its checksum fails too" "$E"'backup_now; f=$(copy); rm "$f.sha256"; truncate -s -20 "$f"; ! verify_backup "$f" --identity "$KEY"'
t "encrypted copy: restore brings the data back" "$E"'backup_now; echo two > "$DATA/ntfy/f"; f=$(copy); rm -f "$BACKUP"/patfixit_*; restore_backup "$f" --identity "$KEY" && [[ $(cat "$DATA/ntfy/f") == one && $(cat "$BASE"/pre-restore_*/data/ntfy/f) == two && -z "$(find "$BACKUP" -name ".decrypt.*")" ]]'
t "encrypted copy: restore without the key changes nothing" "$E"'backup_now; echo two > "$DATA/ntfy/f"; ! out=$(restore_backup "$(copy)" 2>&1) && [[ "$out" == *"--identity"* && $(cat "$DATA/ntfy/f") == two ]] && ! ls -d "$BASE"/pre-restore_* 2>/dev/null'
t "encrypted copy: restore with the wrong key changes nothing" "$E"'backup_now; age-keygen -o "$BASE/other.key" 2>/dev/null; echo two > "$DATA/ntfy/f"; ! restore_backup "$(copy)" --identity "$BASE/other.key" && [[ $(cat "$DATA/ntfy/f") == two ]] && ! ls -d "$BASE"/pre-restore_* 2>/dev/null'
t "encrypted copy: a restore from the command line takes the key" "$E"'backup_now; echo two > "$DATA/ntfy/f"; [[ $EUID -eq 0 ]] || exit 0; bash "$SCRIPT" restore "$(copy)" --identity "$KEY"; [[ $(cat "$DATA/ntfy/f") == one ]]'
t "restore refuses an unknown option"       'backup_now; [[ $EUID -eq 0 ]] || exit 0; ! out=$(bash "$SCRIPT" restore "$(list_backups)" --force 2>&1) && [[ "$out" == *"Unknown option"* ]] && ! ls -d "$BASE"/pre-restore_* 2>/dev/null'
t "encrypted copy: no recipient, no copy"   "$E"'BACKUP_COPY_RECIPIENT=""; ! backup_now && none && [[ -n "$(list_backups)" ]]'
t "encrypted copy: a bad recipient leaves nothing behind" "$E"'BACKUP_COPY_RECIPIENT="age1$(printf "q%.0s" $(seq 58))"; ! backup_now && none'
t "encrypted copy: a private key as recipient is refused and not shown" "$E"'k=$(grep -m1 "^AGE-SECRET" "$KEY"); BACKUP_COPY_RECIPIENT=$k; ! out=$(backup_now 2>&1) && none && [[ "$out" == *"PRIVATE key"* && "$out" != *"$k"* ]]'
t "encrypted copy: long recipients are accepted" "$E"'age-keygen -pq -o "$BASE/pq.key" 2>/dev/null || exit 0; BACKUP_COPY_RECIPIENT=$(age-keygen -y "$BASE/pq.key"); backup_now && verify_backup "$(copy)" --identity "$BASE/pq.key"'
t "encrypted copy: an unknown mode never falls back to a plain copy" "$E"'BACKUP_COPY_ENCRYPT=rot13; ! backup_now && none'
t "encrypted copy: a mistyped mode in the settings doesn't either" "$E"'printf "BACKUP_COPY_DIR=%s\nBACKUP_COPY_ENCRYPT=AES\n" "$ED" >> "$ENV_FILE"; out=$(load_config 2>&1); load_config 2>/dev/null; [[ "$out" == *BACKUP_COPY_ENCRYPT* ]] && ! backup_now && none'
t "encrypted copy: a missing tool, no copy" "$E"'command() { [[ "$*" == "-v age" ]] && return 1; builtin command "$@"; }; ! out=$(backup_now 2>&1) && none && [[ "$out" == *"installed"* ]]'
t "encrypted copy: never overwrites"        "$E"'backup_now; f="$BACKUP/$(list_backups)"; a=$(sha256sum "$(copy)"); ! copy_backup_offsite "$f" && [[ "$a" == "$(sha256sum "$(copy)")" ]]'
t "encrypted copy: a copy that arrives damaged is removed" "$E"'tee() { command tee "$@"; [[ "$*" != *.partial ]] || printf x >> "${*: -1}"; }; ! backup_now && none'
t "encrypted copy: the nightly script encrypts too" "$E"'BACKUP_COPY_KEEP=1; nightly_backup_script > "$BASE/nightly"; bash "$BASE/nightly" && sleep 1 && bash "$BASE/nightly" && [[ $(ls "$ED" | wc -l) -eq 3 ]] && verify_backup "$(copy)" --identity "$KEY"'
t "encrypted copy: gpg, verify and restore" 'command -v gpg >/dev/null || { [[ -z "${CI:-}" ]] || exit 1; echo "gpg not installed: skipped"; exit 0; }
    export GNUPGHOME; GNUPGHOME=$(mktemp -d /tmp/pfgpg.XXXXXX); trap "gpgconf --kill all; rm -rf \"$GNUPGHOME\"" EXIT
    gpg --batch --pinentry-mode loopback --passphrase "" --quick-gen-key test@example.invalid default default never 2>/dev/null || exit 1
    ED="$BASE/copy"; mkdir -p "$ED" "$DATA/ntfy"; echo one > "$DATA/ntfy/f"; BACKUP_COPY_DIR=$ED; BACKUP_COPY_ENCRYPT=gpg; BACKUP_COPY_RECIPIENT=test@example.invalid
    backup_now && f=$(ls "$ED"/patfixit_*.tar.gz.gpg) && [[ $(ls "$ED" | wc -l) -eq 3 ]] && verify_backup "$f" || exit 1
    echo two > "$DATA/ntfy/f"; restore_backup "$f" && [[ $(cat "$DATA/ntfy/f") == one ]]'
# Retention of the second copies: old ones are dated in their name, whatever their file date says
KP='ED="$BASE/copy"; mkdir -p "$ED"; BACKUP_COPY_DIR=$ED; for d in 01 02 03; do for x in "" .sha256 .manifest; do echo x > "$ED/patfixit_2026-01-${d}_020000.tar.gz$x"; done; done
    for x in tar.gz.age tar.gz.age.sha256 tar.gz.manifest.age; do echo x > "$ED/patfixit_2026-01-04_020000.$x"; done
    touch -d "10 years ago" "$ED/patfixit_2026-01-04_020000.tar.gz.age"; echo mine > "$ED/patfixit_notes.tar.gz"; echo mine > "$ED/photos.tar.gz"; mkdir "$ED/patfixit_2025-01-01_020000.tar.gz"
    '
t "copy retention is off by default"        "$KP"'backup_now && [[ $(find "$ED" -name "patfixit_2026-01-*" | wc -l) -eq 12 ]]'
t "copy retention keeps the newest and their files" "$KP"'BACKUP_COPY_KEEP=3; backup_now && [[ ! -e "$ED/patfixit_2026-01-01_020000.tar.gz" && ! -e "$ED/patfixit_2026-01-02_020000.tar.gz.sha256" && $(find "$ED" -name "patfixit_2026-01-0[34]*" | wc -l) -eq 6 ]]'
t "copy retention removes encrypted copies with all their files" "$KP"'BACKUP_COPY_KEEP=1; backup_now && [[ $(find "$ED" -name "patfixit_2026-01-*" | wc -l) -eq 0 && $(find "$ED" -maxdepth 1 -type f -name "patfixit_2*" | wc -l) -eq 3 ]]'
t "copy retention touches nothing else"     "$KP"'BACKUP_COPY_KEEP=1; backup_now; [[ -e "$ED/patfixit_notes.tar.gz" && -e "$ED/photos.tar.gz" && -d "$ED/patfixit_2025-01-01_020000.tar.gz" ]]'
t "copy retention never runs after a failed copy" "$KP"'BACKUP_COPY_KEEP=1; BACKUP_COPY_ENCRYPT=age; BACKUP_COPY_RECIPIENT=bad; ! backup_now && [[ $(find "$ED" -name "patfixit_2026-01-*" | wc -l) -eq 12 ]]'
t "copy retention: a bad number turns it off" 'for v in 0 -1 all; do echo "BACKUP_COPY_KEEP=$v" >> "$ENV_FILE"; out=$(load_config 2>&1); load_config 2>/dev/null; [[ -z "$BACKUP_COPY_KEEP" && "$out" == *BACKUP_COPY_KEEP* ]] || exit 1; done'
t "diagnose checks the second copy's folder" 'dns_ok() { return 0; }; BACKUP_COPY_DIR=/nonexistent/share; ! out=$(diagnose_report) && [[ "$out" == *"❌"*"/nonexistent/share"* ]]'
t "diagnose says the second copy isn't encrypted" 'dns_ok() { return 0; }; BACKUP_COPY_DIR=$BASE; out=$(diagnose_report); [[ "$out" == *"not encrypted"* ]]'

# --- safer updates. Fake Docker with a registry ($CT/reg.IMAGE), local tags ($CT/tag.IMAGE) and containers ($CT/run.NAME = "IMAGE ID")
mkdir -p "$TMP/ubin"
cat > "$TMP/ubin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$CT/calls"
key() { echo "${1//\//_}"; }
reg() { cat "$CT/reg.$(key "$1")" 2>/dev/null; }
run() { cat "$CT/run.$1" 2>/dev/null; }
services() { awk '$1 == "image:" {i = $2} $1 == "container_name:" {print $2, i}' docker-compose.yml; }
last="${*: -1}"
case "$*" in
    "compose version"*|"buildx version") [[ ! -e "$CT/nobuildx" || "$1" != buildx ]] ;;
    "compose ps -aq") while read -r c _; do if [[ -e "$CT/run.$c" ]]; then echo "$c"; fi; done < <(services) ;;
    "compose pull -q") while read -r _ i; do reg "$i" > "$CT/pulling" || exit 1; cp "$CT/pulling" "$CT/tag.$(key "$i")"; done < <(services) ;;
    "compose up -d"*) while read -r c i; do [[ -e "$CT/tag.$(key "$i")" ]] || exit 1; echo "$i $(cat "$CT/tag.$(key "$i")")" > "$CT/run.$c"; done < <(services) ;;
    "compose down") while read -r c _; do rm -f "$CT/run.$c"; done < <(services) ;;
    "tag "*) echo "$2" > "$CT/tag.$(key "$3")" ;;
    "inspect -f {{.Name}} "*) echo "/$last" ;;
    "inspect -f {{.Config.Image}} "*) run "$last" | cut -d' ' -f1 ;;
    "inspect -f {{.Image}} "*) run "$last" | cut -d' ' -f2 ;;
    "stop "*)  touch "$CT/off.$last" ;;
    "start "*) rm -f "$CT/off.$last" ;;
    "inspect -f {{.State.Running}} "*) [[ -e "$CT/run.$last" ]] || exit 1; if [[ -e "$CT/off.$last" ]]; then echo false; else echo true; fi ;;
    *RestartCount*) if [[ -e "$CT/crash" && "$(run "$last")" == *"$(cat "$CT/crash")"* ]]; then date +%s%N; else echo 0; fi ;;
    "inspect -f {{index .Config.Labels"*) echo "<no value>" ;;
    "image inspect -f {{.Id}} "*) cat "$CT/tag.$(key "$last")" 2>/dev/null ;;
    "image inspect -f {{range .RepoDigests}}"*) echo "repo@$last" ;;
    "image inspect -f {{index .Config.Labels"*) echo 1.0.0 ;;
    "buildx imagetools inspect --format {{.Manifest.Digest}} "*) reg "$last" ;;
    "buildx imagetools inspect --format {{json .Image}} "*) echo '{"linux/amd64": {"config": {"Labels": {"org.opencontainers.image.version": "2.0.0"}}}, "linux/arm64": {"config": {"Labels": {"org.opencontainers.image.version": "2.0.0"}}}}' ;;
    "inspect -f "*) if [[ -e "$CT/run.$last" ]]; then echo running; else exit 1; fi ;;
esac
STUB
chmod +x "$TMP/ubin/docker"
G='export CT="$BASE/ct" PATH="$TMP/ubin:$PATH"; mkdir -p "$CT"; : > "$CT/calls"; hash -r; APP_SETTLE=0; STARTUP_WAIT=0; free_gb() { echo 99; }; free_gb_at() { echo 99; }
   id() { echo "sha256:$(printf %s "$1" | sha256sum | cut -c1-64)"; }
   publish() { local i=$1; id "$1 $2" > "$CT/reg.${i//\//_}"; }                      # publish IMAGE VERSION
   runs() { [[ "$(cat "$CT/run.patfixit_$1")" == "$2 $(id "$2 $3")" ]]; }            # runs CONTAINER IMAGE VERSION
   backups() { list_backups | wc -l; }
   ups() { grep -c "compose up" "$CT/calls"; }
   K=louislam/uptime-kuma; publish $K:1 a; publish $K:1.23.0 old; I=corentinth/it-tools:latest; publish $I a
   kuma() { deploy_many uptime-kuma 2>/dev/null; mkdir -p "$DATA/uptime-kuma/data"; echo x > "$DATA/uptime-kuma/data/kuma.db"; : > "$CT/calls"; }
   '
# update --check
t "update --check: 0 when everything is current" "$G"'kuma; out=$(update_check) && [[ "$out" == *"1 up to date"* ]]'
t "update --check: 10 and the versions when there is a newer image" "$G"'kuma; publish $K:1 b; out=$(update_check); [[ $? -eq 10 && "$out" == *"uptime-kuma"*"1.0.0 → 2.0.0"* ]]'
t "update --check changes nothing"          "$G"'kuma; publish $K:1 b; before=$(find "$BASE" -type f ! -path "*/ct/*" ! -path "*/logs/*" -exec md5sum {} + | sort); update_check >/dev/null; [[ "$before" == "$(find "$BASE" -type f ! -path "*/ct/*" ! -path "*/logs/*" -exec md5sum {} + | sort)" ]] && ! grep -qE "docker (pull|rm|stop|start|restart|run|tag|image prune|compose (pull|up|down))" "$CT/calls"'
t "update --check: a silent registry is not \"up to date\"" "$G"'kuma; rm "$CT/reg.${K//\//_}:1"; out=$(update_check); [[ $? -eq 1 && "$out" == *"registry didn"* ]]'
t "update --check: needs buildx"            "$G"'kuma; touch "$CT/nobuildx"; ! out=$(update_check 2>&1) && [[ "$out" == *buildx* ]]'
t "update --check: only the apps you name"  "$G"'kuma; deploy_many it-tools; publish $K:1 b; out=$(update_check it-tools) && [[ "$out" != *uptime-kuma* ]]'
t "update --check: an app that isn't deployed fails" "$G"'kuma; ! update_check ntfy 2>/dev/null'
t "update --check: shows a pin that would change the version" "$G"'kuma; APP_PINS[uptime-kuma]=1.23.0; out=$(update_check); [[ $? -eq 10 && "$out" == *":1 → "*"1.23.0"* ]]'
t "update --check: says that a backup would be made" "$G"'kuma; publish $K:1 b; out=$(update_check); [[ "$out" == *"new backup"* ]] && [[ $(backups) -eq 0 ]]'
t "update --check: names the backup that would be used" "$G"'kuma; backup_now; publish $K:1 b; out=$(update_check); [[ "$out" == *"$(list_backups)"* ]]'
t "update --check works from the command line" '[[ $EUID -eq 0 ]] || exit 0; '"$G"'kuma; publish $K:1 b; out=$(bash "$SCRIPT" update --check uptime-kuma 2>&1); [[ $? -eq 10 ]] && runs uptime-kuma $K:1 a'
t "update: a mistyped --check updates nothing" '[[ $EUID -eq 0 ]] || exit 0; '"$G"'kuma; publish $K:1 b; ! bash "$SCRIPT" update --chekc && runs uptime-kuma $K:1 a'
# a verified backup before an app with a database changes version
t "gate: update makes a backup first"       "$G"'kuma; publish $K:1 b; update_containers && runs uptime-kuma $K:1 b && [[ $(backups) -eq 1 ]] && [[ "$(grep -E "docker (stop|start)|compose up" "$CT/calls" | awk "{print \$2}" | xargs)" == "stop start compose" ]]'
t "gate: no new image, no backup"           "$G"'kuma; update_containers && [[ $(backups) -eq 0 ]]'
t "gate: a backup from today is used"       "$G"'kuma; backup_now; publish $K:1 b; out=$(update_containers 2>&1) && runs uptime-kuma $K:1 b && [[ $(backups) -eq 1 && "$out" == *"Using the backup"*"$(list_backups)"* ]]'
t "gate: a backup older than 24 hours isn't enough" "$G"'kuma; backup_now; touch -d "25 hours ago" "$BACKUP/$(list_backups)"; publish $K:1 b; sleep 1; update_containers && [[ $(backups) -eq 2 ]]'
t "gate: a damaged backup isn't enough"     "$G"'kuma; backup_now; printf x >> "$BACKUP/$(list_backups)"; publish $K:1 b; sleep 1; update_containers && [[ $(backups) -eq 2 ]]'
t "gate: a backup with a live copy of the app isn't enough" "$G"'kuma; backup_now; sed -i "s/^consistent=uptime-kuma.*/live=uptime-kuma/" "$BACKUP/$(list_backups).manifest"; publish $K:1 b; sleep 1; update_containers && [[ $(backups) -eq 2 ]]'
t "gate: a backup from before consistent copies isn't enough" "$G"'kuma; backup_now; sed -i "/^consistent=/d" "$BACKUP/$(list_backups).manifest"; publish $K:1 b; sleep 1; update_containers && [[ $(backups) -eq 2 ]]'
t "gate: a backup of the app while it was stopped is enough" "$G"'kuma; touch "$CT/off.patfixit_uptime-kuma"; backup_now; publish $K:1 b; update_containers && [[ $(backups) -eq 1 ]]'
t "gate: a backup without the app isn't enough" "$G"'backup_now; kuma; publish $K:1 b; sleep 1; update_containers && [[ $(backups) -eq 2 ]]'
t "gate: a backup with a failed dump of the app isn't enough" "$G"'mkdir -p "$DATA/immich/postgres"; echo x > "$DATA/immich/postgres/f"; backup_now; f=$(list_backups); backup_covers "$BACKUP/$f" immich && echo dump_failed=patfixit_immich_db >> "$BACKUP/$f.manifest" && ! backup_covers "$BACKUP/$f" immich'
t "gate: no backup, no update"              "$G"'kuma; publish $K:1 b; backup_run() { return 1; }; out=$(update_containers 2>&1); [[ $? -eq 1 && "$out" == *"without a verified backup"*uptime-kuma* ]] && runs uptime-kuma $K:1 a && [[ $(ups) -eq 0 && "$(cat "$CT/tag.${K//\//_}:1")" == "$(id "$K:1 a")" ]]'
t "gate: a refused update sends an alert"   "$G"'kuma; publish $K:1 b; backup_run() { return 1; }; notify() { echo "$*" > "$BASE/alert"; }; update_containers; grep -q uptime-kuma "$BASE/alert"'
t "gate: a failed second copy doesn't block the update" "$G"'kuma; publish $K:1 b; BACKUP_COPY_DIR=/nonexistent; update_containers && runs uptime-kuma $K:1 b'
t "gate: one backup for all apps"           "$G"'publish vaultwarden/server:latest a; deploy_many vaultwarden; mkdir -p "$DATA/vaultwarden/data"; echo x > "$DATA/vaultwarden/data/f"; kuma; publish $K:1 b; publish vaultwarden/server:latest b; update_containers && runs uptime-kuma $K:1 b && runs vaultwarden vaultwarden/server:latest b && [[ $(backups) -eq 1 ]]'
t "gate: a backup that keeps failing is tried once" "$G"'publish vaultwarden/server:latest a; deploy_many vaultwarden; mkdir -p "$DATA/vaultwarden/data"; echo x > "$DATA/vaultwarden/data/f"; kuma; publish $K:1 b; publish vaultwarden/server:latest b; backup_run() { echo x >> "$BASE/tries"; return 1; }; ! update_containers && [[ $(wc -l < "$BASE/tries") -eq 1 ]]'
t "gate: apps without a database need none" "$G"'deploy_many it-tools; publish $I b; update_containers && runs it-tools $I b && [[ $(backups) -eq 0 ]]'
t "gate: deploy of a newer image makes a backup" "$G"'kuma; publish $K:1 b; deploy_many uptime-kuma && runs uptime-kuma $K:1 b && [[ $(backups) -eq 1 ]]'
t "gate: a first deploy needs none"         "$G"'deploy_many uptime-kuma && [[ $(backups) -eq 0 ]]'
t "gate: a redeploy of the same image needs none" "$G"'kuma; deploy_many uptime-kuma && [[ $(backups) -eq 0 ]]'
t "gate: a removed app with data needs one before it returns" "$G"'kuma; remove_app uptime-kuma; publish $K:1 b; deploy_many uptime-kuma && [[ $(backups) -eq 1 ]]'
t "gate: deploy without a backup leaves the app alone" "$G"'kuma; publish $K:1 b; backup_run() { return 1; }; MEM_LIMIT=1g; ! deploy_many uptime-kuma && runs uptime-kuma $K:1 a && grep -q "memory: 2g" "$DATA/uptime-kuma/docker-compose.yml" && [[ $(ls "$DATA/uptime-kuma" | xargs) == "data docker-compose.yml" && $(ups) -eq 0 ]]'
t "gate: a rolled back update names the backup" "$G"'kuma; publish $K:1 b; id "$K:1 b" > "$CT/crash"; STARTUP_WAIT=2; out=$(update_containers 2>&1); [[ $? -eq 1 && "$out" == *"restore $(list_backups)"* ]] && runs uptime-kuma $K:1 a'
t "gate: new catalog apps are covered unless listed" 'needs_backup vaultwarden && needs_backup postgres && needs_backup jellyfin && needs_backup some-new-app && ! needs_backup it-tools && ! needs_backup dozzle'
# pins
t "pin: read from the settings"             'printf "PIN_UPTIME_KUMA=1.23.0\nPIN_NTFY=\n" >> "$ENV_FILE"; out=$(load_config 2>&1); load_config; [[ "${APP_PINS[uptime-kuma]}" == 1.23.0 && -z "${APP_PINS[ntfy]:-}" && "$out" != *unknown* ]]'
t "pin: gone from the settings, gone from memory" 'echo "PIN_NTFY=v2" >> "$ENV_FILE"; load_config; sed -i /PIN_NTFY/d "$ENV_FILE"; load_config; [[ -z "${APP_PINS[ntfy]:-}" ]]'
t "pin: an unknown app is pointed out"      'echo "PIN_UPTIMEKUMA=1" >> "$ENV_FILE"; out=$(load_config 2>&1); [[ "$out" == *"PIN_UPTIMEKUMA"* ]]'
t "pin: deploy uses it"                     "$G"'APP_PINS[uptime-kuma]=1.23.0; deploy_many uptime-kuma && runs uptime-kuma $K:1.23.0 old'
t "pin: every app takes one, and only its version changes" 'for a in "${APP_ORDER[@]}"; do i=$(app_image "$a" 2>/dev/null); APP_PINS[$a]=9.9.9; [[ "$(app_image "$a" 2>/dev/null)" == "${i%:*}:9.9.9" ]] || { echo "$a"; exit 1; }; done'
t "pin: Immich moves its server and ML together, not its database" 'APP_PINS[immich]=v2.0.0; mkdir -p "$DATA/immich"; write_compose immich 0.0.0.0 2283 "$DATA/immich"; f=$DATA/immich/docker-compose.yml; [[ $(grep -c "immich-app/immich-.*:v2.0.0$" "$f") -eq 2 ]] && grep -qF "image: $IMMICH_DB_IMAGE" "$f" && grep -qF "image: $IMMICH_REDIS_IMAGE" "$f"'
t "pin: Guacamole moves the web app and guacd together" 'APP_PINS[guacamole]=1.5.5; mkdir -p "$DATA/guacamole"; write_compose guacamole 127.0.0.1 8089 "$DATA/guacamole"; [[ $(grep -c "image: guacamole/.*:1.5.5$" "$DATA/guacamole/docker-compose.yml") -eq 2 ]]'
t "pin: update applies it"                  "$G"'kuma; APP_PINS[uptime-kuma]=1.23.0; update_containers && runs uptime-kuma $K:1.23.0 old && grep -q "image: $K:1.23.0$" "$DATA/uptime-kuma/docker-compose.yml"'
t "pin: a pinned app stays on its version"  "$G"'APP_PINS[uptime-kuma]=1.23.0; kuma; publish $K:1 b; update_containers && runs uptime-kuma $K:1.23.0 old && [[ $(ups) -eq 0 ]]'
t "pin: without it, update goes back to the usual version" "$G"'APP_PINS[uptime-kuma]=1.23.0; kuma; unset "APP_PINS[uptime-kuma]"; update_containers && runs uptime-kuma $K:1 a && ! grep -qi pinned "$DATA/uptime-kuma/docker-compose.yml"'
t "termix: update keeps the old address, deploy moves it with its data" "$G"'old=ghcr.io/lukegus/termix:latest; new=${APP_IMAGE[termix]}; publish $old a; publish $new a
   APP_IMAGE[termix]=$old; deploy_many termix; mkdir -p "$DATA/termix/data"; echo x > "$DATA/termix/data/db.sqlite"; APP_IMAGE[termix]=$new
   publish $old b; publish $new b; update_containers termix && runs termix $old b && [[ $(backups) -eq 1 ]] && deploy_many termix && runs termix $new b && [[ $(cat "$DATA/termix/data/db.sqlite") == x ]]'
t "pin: your edits in the compose file survive an update" "$G"'kuma; f=$DATA/uptime-kuma/docker-compose.yml; sed -i "s/memory: 2g/memory: 3g/" "$f"; APP_PINS[uptime-kuma]=1.23.0; update_containers && grep -q "memory: 3g" "$f"'
t "pin: an image in your override file goes first, for helpers too" 'mkdir -p "$DATA/immich"; f="$DATA/immich/docker-compose.yml"; write_compose immich 0.0.0.0 1 "$DATA/immich"; [[ "$(next_ref patfixit_immich_db old/db:1 "$f")" == "$IMMICH_DB_IMAGE" ]] || exit 1; printf "services:\n  immich-db:\n    image: mine/db:1\n" > "${f%.yml}.override.yml"; [[ "$(next_ref patfixit_immich_db mine/db:1 "$f")" == mine/db:1 ]]'
t "pin: a version that doesn't exist changes nothing" "$G"'kuma; cp "$DATA/uptime-kuma/docker-compose.yml" "$BASE/before"; APP_PINS[uptime-kuma]=0.0.1; ! update_containers && runs uptime-kuma $K:1 a && cmp "$BASE/before" "$DATA/uptime-kuma/docker-compose.yml" && [[ $(ups) -eq 0 ]]'
t "pin: a version that crashes is rolled back with its compose file" "$G"'kuma; id "$K:1.23.0 old" > "$CT/crash"; STARTUP_WAIT=2; APP_PINS[uptime-kuma]=1.23.0; ! update_containers && runs uptime-kuma $K:1 a && grep -q "image: $K:1$" "$DATA/uptime-kuma/docker-compose.yml"'
for v in "1.0;id" "latest latest" "-x" 'a/b' '$(id)'; do
    t "pin: '$v' is refused and the app left alone" "$G"'kuma; publish $K:1 b; printf "PIN_UPTIME_KUMA=%s\n" '"'$v'"' >> "$ENV_FILE"; out=$(load_config 2>&1); load_config; [[ "$out" == *PIN_UPTIME_KUMA* ]] && ! update_containers && ! deploy_many uptime-kuma && runs uptime-kuma $K:1 a'
done
t "pin: release checks follow it"           "$R"'; record_app postgres 5432; mkdir -p "$DATA/postgres/data"; echo 15 > "$DATA/postgres/data/PG_VERSION"; APP_PINS[postgres]=15-alpine; docker() { [[ "$1" != info ]] || echo /; return 0; }; out=$(preflight 2>&1); grep -q "PASS.*Postgres data version" <<< "$out"'
# Watchtower must not go around the backup
W='AUTO_UPDATE=true; ONLY="com.centurylinklabs.watchtower.monitor-only"; mk() { mkdir -p "$DATA/$1"; write_compose "$1" 0.0.0.0 1234 "$DATA/$1"; f=$DATA/$1/docker-compose.yml; }; '
t "watchtower: only reports apps with a database" "$W"'mk uptime-kuma; grep -q "$ONLY: \"true\"" "$f" && python3 -c "import yaml,sys; assert yaml.safe_load(open(sys.argv[1]))[\"services\"][\"uptime-kuma\"][\"labels\"][sys.argv[2]] == \"true\"" "$f" "$ONLY"'
t "watchtower: that covers helper containers" "$W"'mk immich; [[ $(grep -c "$ONLY" "$f") -eq 4 ]]'
t "watchtower: still updates the others"    "$W"'mk it-tools; ! grep -q "$ONLY" "$f"'
t "watchtower: nothing changes with AUTO_UPDATE=false" "$W"'AUTO_UPDATE=false; mk uptime-kuma; ! grep -q labels: "$f"'
t "watchtower: diagnose finds apps deployed before that" "$G"'kuma; record_app watchtower -; AUTO_UPDATE=true; dns_ok() { return 0; }; out=$(diagnose_report); [[ "$out" == *"uptime-kuma"*"Watchtower"*"without a backup"* ]]'
# second copies stay private on a share that gives new files wider rights
t "second copy: files are private whatever the folder's defaults" 'mkdir -p "$BASE/copy"; BACKUP_COPY_DIR="$BASE/copy"; cp() { command cp "$@"; [[ "${*: -1}" != "$BASE/copy"/* ]] || chmod 666 "${*: -1}"; }; backup_now && [[ $(ls "$BASE/copy" | wc -l) -eq 3 && $(stat -c %a "$BASE/copy"/* | sort -u) == 600 ]]'

# --- the ARM64 check itself, with a fake registry: tests/arm64_images.sh asks the real ones in CI
A='mkdir -p "$BASE/b"; printf "#!/bin/sh\nexit 0\n" > "$BASE/b/sleep"; cat > "$BASE/b/docker" <<'"'STUB'"'
#!/usr/bin/env bash
[[ "$*" == *imagetools* ]] || exit 0
arm=arm64; [[ "${*: -1}" != "$NO_ARM"* ]] || arm=arm
[[ "${*: -1}" != "$SILENT"* ]] || exit 1
echo "{\"manifests\": [{\"platform\": {\"os\": \"linux\", \"architecture\": \"amd64\"}}, {\"platform\": {\"os\": \"linux\", \"architecture\": \"$arm\"}}]}"
STUB
   chmod +x "$BASE/b/"*; check() { NO_ARM="${1:-none}" SILENT="${2:-none}" PATH="$BASE/b:$PATH" bash "$(dirname "$SCRIPT")/tests/arm64_images.sh"; }; '
t "arm64 check: passes when every image has it, and covers every app" "$A"'out=$(check) && for a in "${APP_ORDER[@]}"; do grep -q "^$a " <<< "$out" || exit 1; done'
t "arm64 check: includes helpers and both MongoDB versions" "$A"'out=$(check); for i in "$GUACD_IMAGE" "$IMMICH_DB_IMAGE" "$IMMICH_ML_IMAGE" mongo:latest mongo:4.4.18; do grep -qF " $i " <<< "$out" || exit 1; done'
t "arm64 check: an image without it fails"  "$A"'! out=$(check guacamole/guacd) && [[ "$out" == *"FAIL guacamole: guacamole/guacd"*"no ARM64"* ]]'
t "arm64 check: a silent registry fails"    "$A"'! out=$(check none jc21/) && [[ "$out" == *"FAIL nginx-proxy-manager"*"answer"* ]]'

# --- Docker access: four dashboards get a filtered socket. Real apps: tests/socket_proxy.sh, in CI
SP='mk() { mkdir -p "$DATA/$1"; write_compose "$1" 0.0.0.0 1234 "$DATA/$1"; f=$DATA/$1/docker-compose.yml; }
    ask() { python3 -c "
import re, sys, yaml
c = yaml.safe_load(open(sys.argv[1]))
app = c[\"services\"][sys.argv[2]]; proxy = c[\"services\"].get(sys.argv[2] + \"-socket\", {})
def allowed(method, path):   # the way the proxy reads its rules: whole path, one method per rule
    return any(k.startswith(\"SP_ALLOW_\" + method) and re.fullmatch(v, path) for k, v in proxy[\"environment\"].items())
sys.exit(0 if eval(sys.argv[3]) else 1)" "$f" "$1" "$2"; }; '
for a in homarr homepage dozzle glances; do
    t "socket: $a gets a filtered socket, only its proxy sees the real one" "$SP"'mk '$a'; ask '$a' "not any(\"docker.sock\" in v for v in app[\"volumes\"]) and \"/var/run/docker.sock:/var/run/docker.sock:ro\" in proxy[\"volumes\"] and \"socket:/run/patfixit:ro\" in app[\"volumes\"] and \"socket\" in c[\"volumes\"]"'
    t "socket: $a's proxy has no network, ports or rights" "$SP"'mk '$a'; ask '$a' "proxy[\"network_mode\"] == \"none\" and \"ports\" not in proxy and \"networks\" not in proxy and proxy[\"read_only\"] is True and proxy[\"cap_drop\"] == [\"ALL\"] and proxy[\"security_opt\"] == [\"no-new-privileges:true\"] and proxy[\"container_name\"] == \"patfixit_'$a'_socket\""'
    t "socket: $a waits for its proxy"      "$SP"'mk '$a'; ask '$a' "app[\"depends_on\"] == {\"'$a'-socket\": {\"condition\": \"service_healthy\"}} and proxy[\"healthcheck\"][\"test\"] == [\"CMD\", \"/healthcheck\"]"'
    t "socket: $a can list containers and read their usage" "$SP"'mk '$a'; ask '$a' "all(allowed(\"GET\", p) for p in (\"/containers/json\", \"/v1.51/containers/json\", \"/containers/0a1b2c/stats\", \"/v1.51/containers/patfixit_homarr/stats\"))"'
    t "socket: $a can't change anything"    "$SP"'mk '$a'; ask '$a' "not any(k.startswith(\"SP_ALLOW_\") and not k.startswith((\"SP_ALLOW_GET\", \"SP_ALLOW_HEAD\")) for k in proxy[\"environment\"])"'
    t "socket: $a can't take files, images or secrets" "$SP"'mk '$a'; ask '$a' "not any(allowed(m, v + p) for m in (\"GET\", \"HEAD\") for v in (\"\", \"/v1.51\") for p in (\"/containers/x/archive\", \"/containers/x/export\", \"/containers/x/top\", \"/containers/x/attach/ws\", \"/images/x/get\", \"/images/get\", \"/secrets\", \"/configs\", \"/volumes\", \"/system/df\", \"/containers/../secrets/json\", \"/containers/x/../y/archive\", \"/\", \"\"))"'
    t "socket: SOCKET_PROXY=false gives $a the direct socket back" "$SP"'SOCKET_PROXY=false; mk '$a'; ask '$a' "\"/var/run/docker.sock:/var/run/docker.sock:ro\" in app[\"volumes\"] and not proxy and \"volumes\" not in c and \"depends_on\" not in app and not {\"DOCKER_HOST\", \"DOCKER_ENDPOINTS\"} & set(app[\"environment\"])"'
done
for a in homarr homepage; do
    t "socket: $a can't read passwords or logs" "$SP"'mk '$a'; ask '$a' "not any(allowed(\"GET\", v + p) for v in (\"\", \"/v1.51\") for p in (\"/containers/x/json\", \"/containers/x/logs\", \"/images/x/json\", \"/info\", \"/events\"))"'
done
t "socket: Dozzle gets details, logs and events" "$SP"'mk dozzle; ask dozzle "all(allowed(\"GET\", \"/v1.51\" + p) for p in (\"/containers/x/json\", \"/containers/x/logs\", \"/events\", \"/info\", \"/version\")) and allowed(\"HEAD\", \"/_ping\") and app[\"environment\"][\"DOCKER_HOST\"] == \"unix:///run/patfixit/docker.sock\""'
t "socket: Glances gets details, but no logs" "$SP"'mk glances; ask glances "all(allowed(\"GET\", \"/v1.51\" + p) for p in (\"/containers/x/json\", \"/images/sha256:0a1b/json\", \"/images/0a1b/json\")) and allowed(\"GET\", \"/version\") and not allowed(\"GET\", \"/containers/x/logs\") and app[\"environment\"][\"DOCKER_HOST\"] == \"unix:///run/patfixit/docker.sock\""'
t "socket: Homarr is told it can only look" "$SP"'mk homarr; ask homarr "[(e[\"capabilities\"], e[\"transport\"]) for e in __import__(\"json\").loads(app[\"environment\"][\"DOCKER_ENDPOINTS\"])] == [([\"inventory\"], {\"type\": \"socket\", \"path\": \"/run/patfixit/docker.sock\"})]"'
t "socket: apps that manage Docker keep the direct socket" "$SP"'for a in portainer yacht dockhand watchtower; do mk $a; ask $a "not proxy and any(v.startswith(\"/var/run/docker.sock:\") for v in app[\"volumes\"])" || exit 1; done'
t "socket: Homarr 0.x can't use it and says so" "$SP"'mkdir -p "$DATA/homarr"; echo "    image: ghcr.io/ajnart/homarr:latest" > "$DATA/homarr/docker-compose.yml"; out=$(mk homarr 2>&1); mk homarr 2>/dev/null; ask homarr "not proxy and any(\"docker.sock\" in v for v in app[\"volumes\"])" && [[ "$out" == *"direct Docker socket"* ]]'
t "socket: a wrong SOCKET_PROXY stays on the safe side" 'echo SOCKET_PROXY=nope >> "$ENV_FILE"; out=$(load_config 2>&1); load_config 2>/dev/null; [[ $SOCKET_PROXY == true && "$out" == *SOCKET_PROXY* ]]'
t "socket: SOCKET_PROXY=false is read from the settings" 'echo SOCKET_PROXY=false >> "$ENV_FILE"; load_config 2>/dev/null; [[ $SOCKET_PROXY == false ]]'
t "socket: new settings files have it on"   'grep -qx "SOCKET_PROXY=true" "$ENV_FILE"'
t "socket: switching off removes that app's proxy, nothing else" ': > "$FAKE_LOG"; SOCKET_PROXY=false; deploy_many dozzle && [[ "$(grep -E "docker (rm|stop|kill|volume)" "$FAKE_LOG")" == "docker rm -f patfixit_dozzle_socket" ]]'
t "socket: a normal deploy removes nothing" ': > "$FAKE_LOG"; deploy_many dozzle it-tools && ! grep -qE "docker (rm|stop|kill|volume)" "$FAKE_LOG"'
t "socket: Homepage says when its docker.yaml needs the new path" 'mkdir -p "$DATA/homepage/config"; y=$DATA/homepage/config/docker.yaml; printf "my-docker:\n  socket: /var/run/docker.sock\n" > "$y"; before=$(md5sum "$y"); out=$(deploy_many homepage 2>&1); [[ "$out" == *"/run/patfixit/docker.sock"* && "$(md5sum "$y")" == "$before" ]]'
t "socket: Homepage is quiet about an unused docker.yaml" 'mkdir -p "$DATA/homepage/config"; printf "# my-docker:\n#   socket: /var/run/docker.sock\n" > "$DATA/homepage/config/docker.yaml"; out=$(deploy_many homepage 2>&1); [[ "$out" != *"docker.yaml"* ]]'
t "socket: the proxies count as the app's helpers" 'out=$(app_helpers dozzle "$(printf "patfixit_dozzle\npatfixit_dozzle_socket\n")"); [[ "$out" == dozzle_socket ]]'

t "socket: restoring a backup from before the proxies removes only the proxy it no longer has" 'SOCKET_PROXY=false; deploy_many dozzle >/dev/null 2>&1; SOCKET_PROXY=true; deploy_many homepage >/dev/null 2>&1; backup_now >/dev/null 2>&1; b=$(list_backups | head -n 1)
    deploy_many dozzle >/dev/null 2>&1; : > "$FAKE_LOG"; restore_backup "$b" >/dev/null 2>&1 && [[ "$(grep -E "docker (rm|volume)" "$FAKE_LOG")" == "docker rm -f patfixit_dozzle_socket" ]] || { echo "removed: $(grep "docker rm" "$FAKE_LOG")"; exit 1; }'

# --- KuKu relay. Real relay: tests/kuku_relay.sh, in CI
KR='mkdir -p "$DATA/kuku-relay"; write_compose kuku-relay 0.0.0.0 17690 "$DATA/kuku-relay"; f=$DATA/kuku-relay/docker-compose.yml
    ask() { python3 -c "import re, sys, yaml; a = yaml.safe_load(open(sys.argv[1]))[\"services\"][\"kuku-relay\"]; e = a[\"environment\"]; sys.exit(0 if eval(sys.argv[2]) else 1)" "$f" "$1"; }; '
t "kuku: private mode, no self-updates"     "$KR"'ask "e[\"RELAY_MODE\"] == \"self-hosted\" and str(e[\"RELAY_AUTO_UPDATE\"]).lower() == \"false\" and not any(\"ENROLL\" in k or \"CLOUD\" in k for k in e)"'
t "kuku: gets a generated key that stays the same" "$KR"'k=$(grep -m1 "^KUKU_RELAY_KEY=" "$CREDS_FILE" | cut -d= -f2-); [[ ${#k} -ge 32 ]] && ask "e[\"KUKU_RELAY_KEY\"] == \"$k\"" && write_compose kuku-relay 0.0.0.0 17690 "$DATA/kuku-relay" && ask "e[\"KUKU_RELAY_KEY\"] == \"$k\""'
t "kuku: a fixed version, TCP and UDP on 17690" "$KR"'ask "re.fullmatch(r\"ghcr.io/kukuvm/kuku-relay:v[0-9.]+\", a[\"image\"]) and sorted(a[\"ports\"]) == [\"0.0.0.0:17690:17690\", \"0.0.0.0:17690:17690/udp\"]"'
t "kuku: no rights, no host folders, no Docker" "$KR"'ask "a[\"cap_drop\"] == [\"ALL\"] and a[\"read_only\"] is True and a[\"security_opt\"] == [\"no-new-privileges:true\"] and \"volumes\" not in a"'
t "kuku: tells clients this server's address" "$KR"'ask "e[\"RELAY_PUBLIC_IP\"] == \"192.0.2.10\""'
t "kuku: the deploy says where the key is, but not the key" 'out=$(deploy_many kuku-relay 2>&1); k=$(grep -m1 "^KUKU_RELAY_KEY=" "$CREDS_FILE" | cut -d= -f2-); [[ "$out" == *"KUKU_RELAY_KEY"*"$CREDS_FILE"* && "$out" != *"$k"* && "$out" == *"router"* ]]'
t "kuku: keeps no data, so no backup is needed first" '! needs_backup kuku-relay'

# --- RustDesk left the catalog: a new one can't be deployed, an existing one keeps working
RD='mkdir -p "$DATA/rustdesk/data"; echo mykey > "$DATA/rustdesk/data/id_ed25519"; echo "rustdesk 21116" >> "$APPS_FILE"; echo "rustdesk:21116" >> "$PORTS_FILE"; f=$DATA/rustdesk/docker-compose.yml
    printf "services:\n  rustdesk:\n    image: rustdesk/rustdesk-server:latest\n    container_name: patfixit_rustdesk\n" > "$f"; sum=$(cat "$f" "$DATA/rustdesk/data/id_ed25519" | md5sum)
    same() { [[ "$(cat "$f" "$DATA/rustdesk/data/id_ed25519" | md5sum)" == "$sum" ]]; }; '
t "retired: rustdesk isn't in the catalog"  '! is_known_app rustdesk && [[ " ${APP_ORDER[*]} " != *" rustdesk "* ]]'
t "retired: a new one is refused, and the message names what to use" '! out=$(deploy_many rustdesk 2>&1) && [[ "$out" == *"rustdesk"*"kuku-relay"* && ! -d $DATA/rustdesk ]]'
t "retired: an existing one is redeployed from its own file" "$RD"': > "$FAKE_LOG"; out=$(deploy_many rustdesk 2>&1) && [[ "$out" != *"unbound"* ]] && grep -q "compose pull" "$FAKE_LOG" && grep -q "compose up -d" "$FAKE_LOG" && same && [[ $(app_port_of rustdesk) == 21116 ]]'
t "retired: it doesn't stop the other apps"  "$RD"'deploy_many rustdesk ntfy >/dev/null 2>&1 && [[ "$(deployed_apps | sort | xargs)" == "ntfy rustdesk" ]] && same'
t "retired: update, urls, health and backup still know it" "$RD"'cmd_ok() { "$@" >/dev/null 2>&1 || { echo "failed: $*"; exit 1; }; }
    cmd_ok update_app rustdesk; [[ "$(app_url rustdesk 21116)" == "http://192.0.2.10:21116" ]] || exit 1; export FAKE_STATE_rustdesk=exited; [[ "$(down_containers)" == "rustdesk exited" ]] || exit 1; unset FAKE_STATE_rustdesk
    cmd_ok backup_now; tar -tzf "$BACKUP/$(list_backups | head -n 1)" | grep "rustdesk/data/id_ed25519" > /dev/null && same'
t "retired: remove keeps its data, and it can come back" "$RD"'remove_app rustdesk >/dev/null 2>&1 && same && [[ -z "$(app_port_of rustdesk)" ]] && deploy_many rustdesk >/dev/null 2>&1 && same && [[ "$(app_port_of rustdesk)" == 21116 ]]'
t "retired: migrate-store brings it back too" "$M"'eval "$(sed -n "/^deploy_many() {/,/^}/p" "$SCRIPT")"; mkdir -p "$DATA/rustdesk"; printf "services:\n  rustdesk:\n    image: rustdesk/rustdesk-server:latest\n    container_name: patfixit_rustdesk\n" > "$DATA/rustdesk/docker-compose.yml"
    echo "rustdesk 21116" >> "$APPS_FILE"; migrate_store >/dev/null 2>&1 && [[ $(cat "$STORE") == classic && "$(deployed_apps | sort | xargs)" == "dozzle ntfy rustdesk" ]]'
t "retired: a failed start is a failure"     "$RD"'export FAKE_CRASH=rustdesk; ! deploy_many rustdesk >/dev/null 2>&1 && same'

# --- log rotation
RL='L=$LOG_DIR; LOG_MAX_KB=1; big() { head -c 2000 /dev/zero | tr "\0" "${2:-x}" > "$L/$1"; }; first() { head -c 1 "$L/$1"; }; '
t "logs: every log over the limit is moved aside, small ones stay" "$RL"'big backup.log b; big health.log h; echo small > "$L/patfixit.log"; rotate_logs; [[ $(first backup.log.1)$(first health.log.1) == bh && -f $L/backup.log && ! -s $L/backup.log && $(cat "$L/patfixit.log") == small && ! -e $L/patfixit.log.1 ]]'
t "logs: three older ones are kept"         "$RL"'for c in 1 2 3 4 5; do big backup.log $c; rotate_logs; done; [[ $(first backup.log.1)$(first backup.log.2)$(first backup.log.3) == 543 && $(ls "$L" | grep -c "^backup.log") -eq 4 ]]'
t "logs: a job that is still writing loses nothing" "$RL"'big health.log h; exec 7>> "$L/health.log"; rotate_logs; echo "last line" >&7; exec 7>&-; grep -q "last line" "$L/health.log.1"'
t "logs: the new file has the same rights"  "$RL"'big backup.log; chmod 640 "$L/backup.log"; rotate_logs; [[ $(stat -c %a "$L/backup.log") == 640 && $(stat -c %a "$L/backup.log.1") == 640 ]]'
t "logs: links and other files are left alone" "$RL"'big real; ln -s "$L/real" "$L/link.log"; big notes.txt; mkdir "$L/dir.log"; rotate_logs; [[ -L $L/link.log && -d $L/dir.log && $(stat -c %s "$L/real" "$L/notes.txt" | sort -u) == 2000 && -z $(ls "$L" | grep "\.1$") ]]'
t "logs: two at once don't rotate twice"    "$RL"'command -v flock >/dev/null || exit 0; big backup.log; exec 7> "$L/.rotate.lock"; flock 7; rotate_logs; [[ ! -e $L/backup.log.1 ]] || exit 1; exec 7>&-; rotate_logs; [[ -e $L/backup.log.1 ]]'
t "logs: nothing outside logs/ is touched"  "$RL"'big backup.log; echo b > "$BACKUP/keep.log"; echo d > "$DATA/keep.log"; before=$(find "$BACKUP" "$DATA" -type f -exec md5sum {} + | sort); rotate_logs; [[ "$before" == "$(find "$BACKUP" "$DATA" -type f -exec md5sum {} + | sort)" ]]'
t "logs: any command rotates them first"    'head -c 6000000 /dev/zero > "$LOG_FILE"; ensure_layout; log "after"; [[ $(stat -c %s "$LOG_FILE.1") -eq 6000000 ]] && grep -q after "$LOG_FILE"'
t "logs: 4 MB is not yet too big"           'head -c 4000000 /dev/zero > "$LOG_FILE"; ensure_layout; [[ ! -e $LOG_FILE.1 ]]'
t "logs: the nightly script rotates them too" 'nightly_backup_script > "$BASE/nightly"; head -c 6000000 /dev/zero > "$LOG_DIR/backup.log"; bash "$BASE/nightly" >> "$LOG_DIR/backup.log" 2>&1 && [[ -e $LOG_DIR/backup.log.1 && $(list_backups | wc -l) -eq 1 ]] && grep -aq "backup OK" "$LOG_DIR/backup.log.1"'
t "logs: so does the scheduled health check" 'health_check_script > "$BASE/health"; head -c 6000000 /dev/zero > "$LOG_DIR/health.log"; bash "$BASE/health" >/dev/null 2>&1; [[ -e $LOG_DIR/health.log.1 && ! -s $LOG_DIR/health.log ]]'
t "logs: a folder that can't be written doesn't stop anything" 'mv() { return 1; }; LOG_MAX_KB=1; head -c 2000 /dev/zero | tr "\0" x > "$LOG_FILE"; ensure_layout && [[ $(stat -c %s "$LOG_FILE") -eq 2000 ]]'

# Two PatFixIt folders on one machine: containers have the same names in both
t "another folder's app: deploy leaves it alone" \
  'export FAKE_FOREIGN=patfixit_it-tools; : > "$FAKE_LOG"
   if out=$(deploy_app it-tools 2>&1); then exit 1; fi
   grep -q "patfixit_it-tools.*/root/patfixit" <<< "$out" && ! grep -qE "compose (pull|up)" "$FAKE_LOG" && [[ ! -e "$DATA/it-tools" ]]'
t "another folder's app: a helper container counts too" \
  'export FAKE_FOREIGN=patfixit_immich_redis; container_names() { printf "patfixit_immich\npatfixit_immich_redis\n"; }; : > "$FAKE_LOG"
   ! deploy_app immich && ! grep -qE "compose (pull|up)" "$FAKE_LOG"'
t "another folder's app: update leaves it alone" \
  'deploy_app it-tools; export FAKE_FOREIGN=patfixit_it-tools; : > "$FAKE_LOG"
   ! update_containers it-tools && ! grep -qE "compose (pull|up)" "$FAKE_LOG"'
t "another folder's app: remove only drops it from this list" \
  'deploy_app it-tools; export FAKE_FOREIGN=patfixit_it-tools; : > "$FAKE_LOG"
   remove_app it-tools && [[ -z "$(app_port_of it-tools)" && -d "$DATA/it-tools" ]] && ! grep -qE "compose down|docker rm" "$FAKE_LOG"'
t "another folder's app: purge is refused and nothing changes" \
  'deploy_app it-tools; export FAKE_FOREIGN=patfixit_it-tools; : > "$FAKE_LOG"
   ! remove_app it-tools purge && [[ -n "$(app_port_of it-tools)" && -d "$DATA/it-tools" ]] && ! grep -qE "compose down|docker rm" "$FAKE_LOG"'
t "this folder's own app deploys, updates and is removed as before" \
  'deploy_app it-tools && deploy_app it-tools && update_containers it-tools && : > "$FAKE_LOG" && remove_app it-tools && grep -q "compose down" "$FAKE_LOG"'

t "another folder's app: start, stop and restart all leave it alone" \
  'deploy_app it-tools; deploy_app ntfy; export FAKE_FOREIGN=patfixit_it-tools; ran=""
   docker() { if [[ "$1" == compose && "$2" != version ]]; then ran+=" $(basename "$PWD")"; echo "$(basename "$PWD") $*" >> "$TMP/each"; else command docker "$@"; fi; }
   for w in "up -d" stop restart; do : > "$TMP/each"; if compose_each $w; then exit 1; fi; grep -q "^ntfy" "$TMP/each" || exit 1; ! grep -q "^it-tools" "$TMP/each" || exit 1; done'
t "another folder's app: restore stops before it changes anything" \
  'deploy_app it-tools; echo x > "$DATA/it-tools/mine"; backup_now || exit 1; export FAKE_FOREIGN=patfixit_it-tools; : > "$FAKE_LOG"
   f=$(ls "$BACKUP"/patfixit_*.tar.gz | head -n 1)
   if out=$(restore_backup "$f" 2>&1); then exit 1; fi
   grep -q "Nothing was changed" <<< "$out" && ! grep -qE "compose (stop|up)" "$FAKE_LOG" && [[ -f "$DATA/it-tools/mine" ]] && ! ls -d "$BASE"/pre-restore_* 2>/dev/null'
t "uninstall removes only the containers of this folder" \
  'docker() { case "$*" in "ps -a --filter name=^patfixit_ --format {{.Names}}") printf "patfixit_it-tools\npatfixit_ntfy\n" ;; *) command docker "$@" ;; esac; }
   export FAKE_FOREIGN=patfixit_it-tools; : > "$FAKE_LOG"; remove_own_containers
   grep -q "docker rm -f patfixit_ntfy" "$FAKE_LOG" && ! grep -q "rm -f.*it-tools" "$FAKE_LOG"'

# One change at a time on this machine, whichever PATFIXIT_HOME it works in
t "a second run is refused while one changes apps, and says who holds the lock" \
  'exec 8>> "$LOCK_FILE"; flock 8; echo "PID 4711 in /root/patfixit" > "$LOCK_FILE"
   if out=$(with_change_lock touch "$TMP/ran$$" 2>&1); then exit 1; fi
   grep -q "4711 in /root/patfixit" <<< "$out" && [[ ! -e "$TMP/ran$$" ]]'
t "the lock is free again after a run, also after one that failed" \
  '! with_change_lock false && with_change_lock true && flock -n "$LOCK_FILE" true'
t "a run that holds the lock can go on to its next step" 'inner() { with_change_lock true; }; with_change_lock inner && flock -n "$LOCK_FILE" true'
t "the exit code of the run is kept" 'with_change_lock bash -c "exit 7"; [[ $? == 7 ]]'
t "a lock that can not be opened stops the run" 'LOCK_FILE=/proc/nope/x; ! with_change_lock touch "$TMP/ran$$" && [[ ! -e "$TMP/ran$$" ]]'
t "commands that change apps take the lock" \
  'require_root() { :; }; setup_host() { :; }; need_docker() { :; }; ask_tty() { :; }; deploy_app ntfy; exec 8>> "$LOCK_FILE"; flock 8; : > "$FAKE_LOG"
   for c in "deploy ntfy" deploy-all "remove ntfy" "purge ntfy" update "update ntfy" "restore x" migrate-store "migrate-store --cleanup"; do
       if out=$(main $c 2>&1); then echo "$c went on"; exit 1; fi; grep -q "Another PatFixIt run" <<< "$out" || { echo "$c: $out"; exit 1; }; done
   ! grep -qE "compose (pull|up|down)" "$FAKE_LOG" && [[ -n "$(app_port_of ntfy)" ]]'
t "looking works while another run changes apps" \
  'require_root() { :; }; need_docker() { :; }; exec 8>> "$LOCK_FILE"; flock 8; main status && main inventory && main list'
t "no menu entry changes apps without the lock" \
  '! grep -nE "(clear;|run_and_pause|&& \{|^ +)( *)(deploy_many|restore_backup|update_containers|compose_each (restart|stop|up)|remove_app|cleanup_docker *(;;|$)) *" <(sed -n "/^# =* MENUS/,/^# =* HOST & NETWORK/p" "$SCRIPT") | grep -v with_change_lock | grep -v -- --dry-run | grep .'

# How far a download is. The lines are what Docker Compose 5.8.1 really says
cat > "$TMP/pull.json" <<'JSON'
{"id":"Image a/b:1","status":"Working","text":"Pulling"}
{"id":"l1","parent_id":"Image a/b:1","status":"Working","text":"Pulling fs layer","details":"0B"}
{"id":"l2","parent_id":"Image a/b:1","status":"Working","text":"Pulling fs layer","details":"0B"}
{"id":"l1","parent_id":"Image a/b:1","status":"Working","text":"Downloading","details":"1MB","current":1048576,"total":6000000,"percent":17}
{"id":"l1","parent_id":"Image a/b:1","status":"Done","text":"Download complete","details":"0B","percent":100}
{"id":"l2","parent_id":"Image a/b:1","status":"Working","text":"Downloading","details":"4MB","current":4000000,"total":14000000,"percent":29}
JSON
t "a download says how far it is" \
  'export FAKE_PULL="$TMP/pull.json"; PULL_EVERY=0; out=$(deploy_app it-tools 2>&1) || exit 1
   grep -q "it-tools: 10 MB downloaded, 1 of 2 parts done" <<< "$out" && ! grep -q "{" <<< "$out"'
t "a quick download says nothing extra" \
  'export FAKE_PULL="$TMP/pull.json"; out=$(deploy_app it-tools 2>&1) && ! grep -q "MB downloaded" <<< "$out"'
t "a download that hangs says so" \
  'export FAKE_PULL="$TMP/pull.json" FAKE_PULL_SECONDS=4; PULL_EVERY=1; out=$(deploy_app it-tools 2>&1) || exit 1
   grep -q "nothing new for" <<< "$out"'
t "a download that fails is still noticed, and the log says why" \
  'export FAKE_PULL="$TMP/pull$$" FAKE_PULL_RC=1; echo "{\"error\":true,\"message\":\"no such manifest\"}" > "$FAKE_PULL"
   out=$(deploy_app it-tools 2>&1); grep -q "Could not pull the image" <<< "$out" && grep -q "no such manifest" "$LOG_FILE"'
t "an update shows its download, and one that fails changes nothing" \
  'deploy_app it-tools; export FAKE_PULL="$TMP/pull.json"; PULL_EVERY=0
   out=$(update_containers it-tools 2>&1) || exit 1; grep -q "10 MB downloaded" <<< "$out" || exit 1
   export FAKE_PULL_RC=1; : > "$FAKE_LOG"; ! update_containers it-tools && ! grep -q "compose up" "$FAKE_LOG"'
t "an older Compose downloads as before" 'deploy_app it-tools && grep -q "docker compose pull -q" "$FAKE_LOG"'

echo; echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
