#!/usr/bin/env bash
# Proves the consistent backups with real apps: writes data through each app, backs up, writes more,
# restores, and reads back. The data from before the backup must be there, the later data must not.
# CI only: it deploys apps, then stops, restores and kills backups under PATFIXIT_HOME.
#   sudo env PATFIXIT_HOME=/opt/patfixit-ci bash tests/backup_apps.sh APP...
set -uo pipefail

[[ "${CI:-}" == true && "${PATFIXIT_HOME:-}" == /opt/patfixit-ci ]] || { echo "This test is for CI only" >&2; exit 2; }
cd "$(dirname "$0")/.." || exit 1
APPS=("$@"); H=$PATFIXIT_HOME; PW="Ci-$(openssl rand -hex 12)-Aa1"; MAIL=ci@example.com
bad=0
ok()   { echo "ok   $*"; }
fail() { echo "FAIL $*"; bad=$((bad + 1)); }
url()  { echo "http://localhost:$(awk -v n="$1" '$1 == n {print $2}' "$H/config/apps.map")"; }
post() { curl -sS -m 30 -H 'Content-Type: application/json' -d "$2" "${@:3}" "$1"; }   # post URL JSON [CURL ARGS]
running() { [[ "$(docker inspect -f '{{.State.Running}}' "patfixit_$1" 2>/dev/null)" == true ]]; }

ready() {  # ready APP -> waits until the app answers
    local path=/ code
    case "$1" in
        vaultwarden) path=/alive ;; homeassistant) path=/api/onboarding ;; nginx-proxy-manager) path=/api/ ;;
        activepieces) path=/api/v1/flags ;; nextcloud) path=/status.php ;; paperless) path=/api/ ;;
    esac
    for _ in $(seq 90); do
        code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$(url "$1")$path")
        case "$code" in 2??|3??|401|403) return 0 ;; esac
        sleep 3
    done
    echo "$1 didn't answer on $path (last: $code)"; docker logs --tail 40 "patfixit_$1"; return 1
}

# --- one pair per app: put_APP TAG writes something named TAG, has_APP TAG reads it back
VW_HASH=$(openssl rand -base64 32)
put_vaultwarden() {  # registers TAG@example.com the way the web vault does: ask for a token, then finish
    local enc body token out u; u="$(url vaultwarden)/identity/accounts/register"
    enc="2.$(openssl rand -base64 16)|$(openssl rand -base64 32)|$(openssl rand -base64 32)"
    token=$(post "$u/send-verification-email" "{\"email\": \"$1@example.com\", \"name\": \"ci\", \"receiveMarketingEmails\": false}" -f -H 'Accept: application/json' | jq -r .)
    body=$(jq -n --arg e "$1@example.com" --arg h "$VW_HASH" --arg k "$enc" --arg t "$token" \
        '{email: $e, name: "ci", masterPasswordHash: $h, userSymmetricKey: $k, kdf: 0, kdfIterations: 600000,
          userAsymmetricKeys: {publicKey: "cHVi", encryptedPrivateKey: $k}, emailVerificationToken: $t}')
    out=$(post "$u/finish" "$body" -w '\n%{http_code}')
    [[ "${out##*$'\n'}" == 200 ]] || { echo "vaultwarden registration: $out"; return 1; }
}
has_vaultwarden() {
    curl -fsS -m 30 -o /dev/null "$(url vaultwarden)/identity/connect/token" --data-urlencode grant_type=password --data-urlencode "username=$1@example.com" \
        -H 'Bitwarden-Client-Version: 2026.10.0' --data-urlencode "password=$VW_HASH" --data-urlencode 'scope=api offline_access' --data-urlencode client_id=web \
        --data-urlencode deviceType=9 --data-urlencode deviceIdentifier=11111111-2222-4333-8444-555555555555 --data-urlencode deviceName=ci 2>/dev/null
}

kuma() {  # kuma put|has TAG -> Uptime Kuma has no REST API, so this talks to its socket from inside the container
    docker exec -i -e CI_PW="$PW" -e CI_DO="$1" -e CI_TAG="$2" patfixit_uptime-kuma node - <<'JS'
const s = require("socket.io-client")("http://localhost:3001", { transports: ["websocket"] });
const call = (...a) => new Promise((r) => s.emit(...a, r));
setTimeout(() => { console.error("kuma: timeout"); process.exit(2); }, 30000);
s.on("connect", async () => {
    const { CI_PW: pw, CI_DO: what, CI_TAG: tag } = process.env;
    if (what === "put" && await call("needSetup")) { const r = await call("setup", "ci", pw); if (!r.ok) { console.error(r); process.exit(2); } }
    const l = await call("login", { username: "ci", password: pw, token: "" });
    if (!l.ok) { console.error(l); process.exit(2); }
    if (what === "put") { const r = await call("addTag", { name: tag, color: "#112233" }); process.exit(r.ok ? 0 : 2); }
    const r = await call("getTags"); process.exit(r.ok && r.tags.some((t) => t.name === tag) ? 0 : 1);
});
JS
}
put_uptime_kuma() { kuma put "$1"; }
has_uptime_kuma() { kuma has "$1"; }

HA_TOKEN=""
put_homeassistant() {  # "before" creates the owner account, "after" finishes the next onboarding step
    local u code; u=$(url homeassistant)
    if [[ "$1" == before ]]; then
        code=$(post "$u/api/onboarding/users" "$(jq -n --arg p "$PW" --arg c "$u/" '{client_id: $c, name: "ci", username: "ci", password: $p, language: "en"}')" -f | jq -r .auth_code)
        HA_TOKEN=$(curl -fsS "$u/auth/token" -d grant_type=authorization_code --data-urlencode "code=$code" --data-urlencode "client_id=$u/" | jq -r .access_token)
        [[ -n "$HA_TOKEN" && "$HA_TOKEN" != null ]]
    else post "$u/api/onboarding/core_config" '{}' -f -H "Authorization: Bearer $HA_TOKEN" > /dev/null; fi
}
has_homeassistant() {
    local u flow; u=$(url homeassistant)
    if [[ "$1" == after ]]; then curl -fsS "$u/api/onboarding" | jq -e '.[] | select(.step == "core_config") | .done' > /dev/null; return; fi
    flow=$(post "$u/auth/login_flow" "$(jq -n --arg c "$u/" '{client_id: $c, handler: ["homeassistant", null], redirect_uri: $c}')" -f | jq -r .flow_id)
    post "$u/auth/login_flow/$flow" "$(jq -n --arg p "$PW" --arg c "$u/" '{client_id: $c, username: "ci", password: $p}')" -f | jq -e '.type == "create_entry"' > /dev/null
}

npm_token() { post "$(url nginx-proxy-manager)/api/tokens" "$(jq -n --arg s "$PW" --arg m "$MAIL" '{identity: $m, secret: $s}')" -f | jq -r .token; }
put_nginx_proxy_manager() {
    local u; u=$(url nginx-proxy-manager)
    [[ "$1" != before ]] || post "$u/api/users" "$(jq -n --arg s "$PW" --arg m "$MAIL" '{name: "CI", nickname: "CI", email: $m, roles: ["admin"], auth: {type: "password", secret: $s}}')" -f > /dev/null
    post "$u/api/nginx/proxy-hosts" "$(jq -n --arg d "$1.example.com" '{domain_names: [$d], forward_scheme: "http", forward_host: "127.0.0.1", forward_port: 81}')" -f -H "Authorization: Bearer $(npm_token)" > /dev/null
}
has_nginx_proxy_manager() { curl -fsS "$(url nginx-proxy-manager)/api/nginx/proxy-hosts" -H "Authorization: Bearer $(npm_token)" | jq -e --arg d "$1.example.com" 'any(.[]; .domain_names | index($d))' > /dev/null; }

ap_login() { post "$(url activepieces)/api/v1/authentication/sign-in" "$(jq -n --arg p "$PW" --arg m "$MAIL" '{email: $m, password: $p}')" -f; }
put_activepieces() {
    local u s; u=$(url activepieces)
    [[ "$1" != before ]] || post "$u/api/v1/authentication/sign-up" "$(jq -n --arg p "$PW" --arg m "$MAIL" '{email: $m, password: $p, firstName: "C", lastName: "I", trackEvents: false, newsLetter: false}')" -f > /dev/null
    s=$(ap_login)
    post "$u/api/v1/flows" "$(jq --arg n "$1" '{displayName: $n, projectId: .projectId}' <<< "$s")" -f -H "Authorization: Bearer $(jq -r .token <<< "$s")" > /dev/null
}
has_activepieces() {
    local s; s=$(ap_login)
    curl -fsS "$(url activepieces)/api/v1/flows?projectId=$(jq -r .projectId <<< "$s")" -H "Authorization: Bearer $(jq -r .token <<< "$s")" | jq -e --arg n "$1" 'any(.data[]; .version.displayName == $n)' > /dev/null
}

put_nextcloud() {
    [[ "$1" != before ]] || docker exec -u www-data patfixit_nextcloud php occ maintenance:install --database sqlite --admin-user ci --admin-pass "$PW" > /dev/null || return 1
    curl -fsS -m 60 -o /dev/null -u "ci:$PW" -T - "$(url nextcloud)/remote.php/dav/files/ci/$1.txt" <<< "$1"
}
has_nextcloud() { [[ "$(curl -fsS -m 60 -u "ci:$PW" "$(url nextcloud)/remote.php/dav/files/ci/$1.txt" 2>/dev/null)" == "$1" ]]; }

put_paperless() {
    [[ "$1" != before ]] || docker exec -u paperless -w /usr/src/paperless/src -e DJANGO_SUPERUSER_PASSWORD="$PW" patfixit_paperless \
        python3 manage.py createsuperuser --noinput --username ci --email "$MAIL" > /dev/null || return 1
    post "$(url paperless)/api/tags/" "{\"name\": \"$1\"}" -f -u "ci:$PW" > /dev/null
}
has_paperless() { curl -fsS -u "ci:$PW" "$(url paperless)/api/tags/" | jq -e --arg n "$1" 'any(.results[]; .name == $n)' > /dev/null; }

# Homarr's API isn't documented for scripts, so this one is tested at database level
homarr_db() { python3 - "$H/data/homarr/appdata/db/db.sqlite" "$@" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1], timeout=30)
if sys.argv[2] == "put":
    db.execute("CREATE TABLE IF NOT EXISTS ci_test (v TEXT)"); db.execute("INSERT INTO ci_test VALUES (?)", (sys.argv[3],)); db.commit()
else:
    sys.exit(0 if db.execute("SELECT count(*) FROM ci_test WHERE v = ?", (sys.argv[3],)).fetchone()[0] == 1 else 1)
PY
}
put_homarr() { homarr_db put "$1"; }
has_homarr() { homarr_db has "$1"; }

sqlite_ok() {  # sqlite_ok ARCHIVE -> every SQLite database in the archive passes its integrity check
    local d; d=$(mktemp -d)
    tar -xzf "$1" -C "$d" data || return 1
    python3 - "$d" <<'PY'
import os, sqlite3, sys
n = bad = 0
for root, _, files in os.walk(sys.argv[1]):
    for f in files:
        p = os.path.join(root, f)
        if os.path.islink(p) or not os.path.isfile(p): continue
        with open(p, "rb") as h:
            if h.read(15) != b"SQLite format 3": continue
        n += 1; name = p[len(sys.argv[1]) + 1:]
        try: r = sqlite3.connect(p).execute("PRAGMA integrity_check").fetchone()[0]
        except sqlite3.Error as e: r = str(e)
        print("     ", name, r); bad += r != "ok"
print(f"      {n} SQLite databases, {bad} damaged"); sys.exit(1 if bad else 0)
PY
}

newest() { find "$H/backups" -maxdepth 1 -name 'patfixit_*.tar.gz' -printf '%T@ %p\n' | sort -rn | head -n 1 | cut -d' ' -f2-; }
fn() { echo "$1_${2//-/_}"; }

df -h / | tail -1
./patfixit.sh deploy "${APPS[@]}" || { echo "deploy failed"; df -h / | tail -1; exit 1; }
for a in "${APPS[@]}"; do
    ready "$a" || exit 1
    if "$(fn put "$a")" before && "$(fn has "$a")" before; then ok "$a: data written"; else fail "$a: could not write the test data"; docker logs --tail 30 "patfixit_$a"; fi
done
(( bad == 0 )) || exit 1

echo "--- backup"
if ./patfixit.sh backup; then ok "backup"; else fail "backup exited with an error"; fi
archive=$(newest); cat "$archive.manifest"
for a in "${APPS[@]}"; do
    if running "$a"; then ok "$a: running again after the backup"; else fail "$a: not running after the backup"; fi
    if grep -q "^consistent=$a " "$archive.manifest"; then ok "$a: $(grep "^consistent=$a " "$archive.manifest")"; else fail "$a: no consistent copy in the manifest"; fi
done
if sqlite_ok "$archive"; then ok "databases in the archive are intact"; else fail "damaged database in the archive"; fi

echo "--- write more, then restore"
for a in "${APPS[@]}"; do
    ready "$a" || exit 1
    if "$(fn put "$a")" after && "$(fn has "$a")" after; then ok "$a: later data written"; else fail "$a: could not write the later data"; fi
done
if ./patfixit.sh restore "$archive"; then ok "restore"; else fail "restore exited with an error"; fi
for a in "${APPS[@]}"; do
    ready "$a" || { fail "$a: doesn't answer after the restore"; continue; }
    if "$(fn has "$a")" before; then ok "$a: data from before the backup is back"; else fail "$a: data from before the backup is MISSING"; fi
    if "$(fn has "$a")" after; then fail "$a: still has data from after the backup"; else ok "$a: later data is gone"; fi
done

if [[ " ${APPS[*]} " == *" uptime-kuma "* ]]; then
    paused() { grep -q "^$1 " "$H/.backup.paused" 2>/dev/null; }
    wait_paused() { for _ in $(seq 600); do if paused uptime-kuma && ! running uptime-kuma; then return 0; fi; sleep 0.1; done; return 1; }
    # A big file keeps the copy going long enough to interrupt it
    head -c 3G /dev/zero > "$H/data/uptime-kuma/ci-big"
    for sig in TERM KILL; do
        echo "--- backup interrupted with SIG$sig"
        setsid ./patfixit.sh backup & pid=$!
        if wait_paused; then ok "uptime-kuma is stopped for its copy"; else fail "uptime-kuma was never stopped"; fi
        kill -"$sig" -- "-$pid"; wait "$pid"
        if [[ "$sig" == KILL ]]; then
            if running uptime-kuma; then fail "the kill came too late to test anything"; fi
            ./patfixit.sh health --notify
        fi
        if running uptime-kuma && ! paused uptime-kuma; then ok "SIG$sig: uptime-kuma was started again"; else fail "SIG$sig: uptime-kuma was left stopped"; fi
    done
    rm -f "$H/data/uptime-kuma/ci-big"

    echo "--- nightly script"
    bash -c 'source ./patfixit.sh; ensure_layout; load_config; nightly_backup_script' > /tmp/patfixit-nightly
    if bash /tmp/patfixit-nightly; then ok "nightly backup"; else fail "nightly backup exited with an error"; fi
    for a in "${APPS[@]}"; do
        if running "$a" && grep -q "^consistent=$a " "$(newest).manifest"; then ok "nightly: $a"; else fail "nightly: $a has no consistent copy or isn't running"; fi
    done
fi

echo; if (( bad == 0 )); then echo "All checks passed"; else echo "$bad check(s) FAILED"; fi
(( bad == 0 ))
