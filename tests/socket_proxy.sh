#!/usr/bin/env bash
# Proves the filtered Docker sockets with real apps: what Homarr, Homepage, Dozzle and Glances need still
# works, and everything else is refused. Also after restarts of the proxies and of Docker itself.
# CI only: it deploys apps and restarts Docker.
#   sudo env CI=true PATFIXIT_HOME=/opt/patfixit-ci bash tests/socket_proxy.sh
set -uo pipefail

[[ "${CI:-}" == true && "${PATFIXIT_HOME:-}" == /opt/patfixit-ci ]] || { echo "This test is for CI only" >&2; exit 2; }
cd "$(dirname "$0")/.." || exit 1
APPS=(homarr homepage dozzle glances); H=$PATFIXIT_HOME; CURL_IMAGE=curlimages/curl:latest
PW="Ci-$(openssl rand -hex 12)-Aa1"; SECRET="canary-$(openssl rand -hex 12)"; JAR=$(mktemp)
trap 'rm -f "$JAR"' EXIT
bad=0; DOZZLE_LOG=""
ok()   { echo "ok   $*"; }
fail() { echo "FAIL $*"; bad=$((bad + 1)); }
check() { local what=$1; shift; if "$@"; then ok "$what"; else fail "$what"; fi; }
soon() {  # soon SECONDS COMMAND... -> retries until it works
    local end=$((SECONDS + $1)); shift
    until "$@"; do (( SECONDS < end )) || return 1; sleep 3; done
}
url()  { echo "http://127.0.0.1:$(awk -v n="$1" '$1 == n {print $2}' "$H/config/apps.map")"; }

# --- the socket exactly as the app sees it, with curl as root next to it
socket_of() { if docker inspect -f '{{range .Mounts}}{{.Destination}} {{end}}' "patfixit_$1" | grep /run/patfixit > /dev/null; then echo /run/patfixit/docker.sock; else echo /var/run/docker.sock; fi; }
through() {  # through APP CURL_ARGS... PATH
    local app=$1; shift
    docker run --rm --user 0 --network none --volumes-from "patfixit_$app" "$CURL_IMAGE" -s -m 10 --path-as-is --unix-socket "$(socket_of "$app")" "${@:1:$#-1}" "http://docker${*: -1}"
}
code()    { through "$1" -o /dev/null -w '%{http_code}' -X "$2" "$3"; }   # code APP METHOD PATH
allowed() { [[ "$(code "$@")" == 200 ]]; }
refused() { local c; c=$(code "$@"); [[ "$c" == 403 || "$c" == 405 ]] || { echo "     $1 $2 $3 -> $c"; return 1; }; }

# --- what each app shows its user
homepage_works() {
    local u; u="$(url homepage)/api"
    curl -fsS -m 15 "$u/docker/statuses?server=my-docker" 2>/dev/null | jq -e '.statuses["ci-canary"].status == "running"' > /dev/null || return 1
    curl -fsS -m 15 "$u/docker/stats?server=my-docker" 2>/dev/null | jq -e '.stats["ci-canary"].mem > 0' > /dev/null || return 1
    curl -fsS -m 15 "$u/services" 2>/dev/null | grep "CI canary service" > /dev/null   # found by its labels
}
dozzle_works() {
    local u host id events; DOZZLE_LOG=""; u=$(url dozzle); id=$(docker inspect -f '{{.Id}}' ci-canary | cut -c1-12)
    events=$(curl -sN -m 8 "$u/api/events/stream")
    grep -q ci-canary <<< "$events" || return 1
    host=$(grep -oE '"host":"[^"]+"' <<< "$events" | head -n 1 | cut -d'"' -f4)
    DOZZLE_LOG=$(curl -sN -m 8 "$u/api/containers/logs/stream?container=$host/$id&stdout=1&stderr=1&levels=info&levels=debug&levels=trace&levels=warn&levels=error&levels=fatal&levels=unknown")   # a stream: curl always ends by its time limit
    grep -q "canary says hello" <<< "$DOZZLE_LOG"
}
glances_works() { curl -fsS -m 15 "$(url glances)/api/5/containers" 2>/dev/null | jq -e 'any(.. | objects; .name? == "ci-canary" and (.image | tostring | test("busybox")) and (.memory_usage // 0) > 0)' > /dev/null; }

trpc() { curl -sS -m 30 -b "$JAR" -c "$JAR" -H 'Content-Type: application/json' "${@:2}" "$(url homarr)/api/trpc/$1"; }
homarr_setup() {  # creates the first admin the way the setup screen does, then logs in
    local u csrf; u=$(url homarr)
    curl -fsS -m 30 -o /dev/null -b "$JAR" -c "$JAR" -X POST "$u/api/onboarding/claim" || return 1
    trpc onboard.nextStep -f -o /dev/null -d '{"json": null, "meta": {"values": ["undefined"]}}' || return 1
    trpc user.initUser -f -o /dev/null -d "$(jq -n --arg p "$PW" '{json: {username: "ciadmin", password: $p, confirmPassword: $p, email: ""}}')" || return 1
    csrf=$(curl -fsS -b "$JAR" -c "$JAR" "$u/api/auth/csrf" | jq -r .csrfToken)
    curl -fsS -o /dev/null -b "$JAR" -c "$JAR" "$u/api/auth/callback/credentials" --data-urlencode "csrfToken=$csrf" --data-urlencode name=ciadmin --data-urlencode "password=$PW"
}
homarr_list() { trpc docker.getContainers -G --data-urlencode 'input={"json":{}}'; }
homarr_works() { homarr_list | jq -e 'any(.result.data.json.containers[]; .name == "ci-canary" and .state == "running" and .memoryUsage > 0)' > /dev/null; }
homarr_cant_restart() {
    local target before out
    before=$(docker inspect -f '{{.State.StartedAt}}' ci-canary)
    target=$(homarr_list | jq -c '{json: {targets: [.result.data.json.containers[] | select(.name == "ci-canary") | {endpointId, id}]}}')
    [[ "$(jq '.json.targets | length' <<< "$target")" == 1 ]] || return 1
    out=$(trpc docker.restartAll -d "$target"); echo "     Homarr's answer: ${out:0:300}"
    [[ "$(docker inspect -f '{{.State.StartedAt}}' ci-canary)" == "$before" ]]
}

show() {  # show APP -> the raw answers, when a check fails
    local u; u=$(url "$1"); echo "     --- $1 answers:"
    case "$1" in
        homarr)   homarr_list ;;
        homepage) for p in "docker/statuses?server=my-docker" "docker/stats?server=my-docker" services; do echo; echo "$p:"; curl -s -m 15 "$u/api/$p" | head -c 500; done ;;
        dozzle)   curl -sN -m 5 "$u/api/events/stream" | head -c 800; printf "\nlast log answer: %s\n" "$DOZZLE_LOG" ;;
        glances)  curl -s -m 15 "$u/api/5/containers" ;;
    esac | head -c 3000 | sed 's/^/     /'; echo
}
all_work() { local a; for a in "${APPS[@]}"; do if soon 60 "${a}_works"; then ok "$a works $1"; else fail "$a works $1"; show "$a"; fi; done; }

# --- a container to look at, with a password in its environment and a line in its log
docker run -d --name ci-canary --restart unless-stopped -e "CANARY_PASSWORD=$SECRET" --label homepage.group=CI --label "homepage.name=CI canary service" \
    busybox:latest sh -c 'while :; do echo "canary says hello"; sleep 1; done' > /dev/null || exit 1
docker pull -q "$CURL_IMAGE" > /dev/null || exit 1
mkdir -p "$H/data/homepage/config"
./patfixit.sh deploy "${APPS[@]}" || fail "deploy"
printf 'my-docker:\n  socket: %s\n' "$(socket_of homepage)" > "$H/data/homepage/config/docker.yaml"
docker restart patfixit_homepage > /dev/null
check "homarr: first admin and login" soon 180 homarr_setup

echo "== What the apps need"
all_work "through its socket"
check "homarr can't restart a container" homarr_cant_restart

echo "== What the sockets refuse"
images_before=$(docker images -q --no-trunc | sort); containers_before=$(docker ps -aq --no-trunc | sort)
for a in "${APPS[@]}"; do
    check "$a: container list" allowed "$a" GET /containers/json
    for p in "/containers/ci-canary/archive?path=/etc/passwd" /containers/ci-canary/export /containers/ci-canary/top /images/busybox/get /volumes /system/df /secrets \
             /containers/ci-canary/stats/../archive /v1.51/containers/ci-canary/export //containers/ci-canary/export /containers/ci-canary%2Fexport; do
        check "$a: GET $p" refused "$a" GET "$p"
    done
    for p in /containers/create /containers/ci-canary/restart /containers/ci-canary/stop /containers/ci-canary/exec /images/create?fromImage=alpine /build /volumes/prune; do
        check "$a: POST $p" refused "$a" POST "$p"
    done
    check "$a: DELETE" refused "$a" DELETE "/containers/ci-canary?force=1"
    check "$a: PUT a file" refused "$a" PUT "/containers/ci-canary/archive?path=/tmp"
done
for a in homarr homepage; do
    for p in /containers/ci-canary/json /v1.51/containers/ci-canary/json /containers/ci-canary/logs?stdout=1 /events?until=1 /images/busybox/json; do check "$a: GET $p" refused "$a" GET "$p"; done
    if grep -q "$SECRET" <<< "$(through "$a" "/containers/json?all=1"; through "$a" /containers/ci-canary/json)"; then fail "$a sees the password"; else ok "$a never sees the password"; fi
done
check "glances: no logs" refused glances GET "/containers/ci-canary/logs?stdout=1"
# The documented remainder: these two need the details, and the details hold the environment
for a in dozzle glances; do check "$a can read the environment, as documented" grep -q "$SECRET" <<< "$(through "$a" /containers/ci-canary/json)"; done
check "nothing was created, changed or removed" test "$images_before$containers_before" == "$(docker images -q --no-trunc | sort)$(docker ps -aq --no-trunc | sort)"
check "the watched container still runs" test "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' ci-canary)" == "true 0"

echo "== Restarts"
for a in "${APPS[@]}"; do docker restart "patfixit_${a}_socket" > /dev/null || fail "$a has no proxy to restart"; done
all_work "after a restart of its proxy"
for i in 1 2 3; do
    systemctl reset-failed docker.service docker.socket 2>/dev/null
    systemctl restart docker || fail "Docker restart"
    soon 60 docker info > /dev/null 2>&1
    all_work "after restart $i of Docker"
done

echo "== The rest of PatFixIt"
check "health is happy" ./patfixit.sh health
check "update runs" ./patfixit.sh update
check "release verify" env VERIFY_TIMEOUT=240 tools/release.sh verify

echo "== Off and on again"
sed -i 's/^SOCKET_PROXY=.*/SOCKET_PROXY=false/' "$H/config/patfixit.env"; grep -qx SOCKET_PROXY=false "$H/config/patfixit.env" || fail "the setting is missing"
volumes=$(docker volume ls -q | sort)
check "dozzle deploys with SOCKET_PROXY=false" ./patfixit.sh deploy dozzle
check "its proxy is gone" bash -c '! docker inspect patfixit_dozzle_socket > /dev/null 2>&1'
check "the other proxies are not" docker inspect patfixit_homarr_socket patfixit_homepage_socket patfixit_glances_socket -f ' '
check "no volume was deleted" test "$volumes" == "$(docker volume ls -q | sort)"
check "dozzle works on the direct socket" soon 60 dozzle_works
check "backup" ./patfixit.sh backup
old=$(find "$H/backups" -name 'patfixit_*.tar.gz' -printf '%T@ %p\n' | sort -rn | head -n 1 | cut -d' ' -f2-)
sed -i 's/^SOCKET_PROXY=.*/SOCKET_PROXY=true/' "$H/config/patfixit.env"
check "dozzle deploys with SOCKET_PROXY=true" ./patfixit.sh deploy dozzle
check "dozzle works through its proxy again" soon 60 dozzle_works
check "and can't restart anything" refused dozzle POST /containers/ci-canary/restart

echo "== Restoring a backup from before dozzle had its proxy"
check "restore" ./patfixit.sh restore "$old"
check "dozzle's proxy is gone" bash -c '! docker inspect patfixit_dozzle_socket > /dev/null 2>&1'
all_work "after the restore"
check "health is happy after the restore" soon 120 ./patfixit.sh health

echo; echo "$bad failed"; (( bad == 0 ))
