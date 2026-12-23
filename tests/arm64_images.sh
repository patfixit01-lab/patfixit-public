#!/usr/bin/env bash
# Asks the registries whether every catalog image has an ARM64 build, helper containers included. Fails
# when one doesn't: then say so in README's app table. Pulls nothing. Needs access to the registries.
#   Run: bash tests/arm64_images.sh
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/patfixit.sh"
for c in jq docker; do command -v "$c" >/dev/null || { echo "$c is required" >&2; exit 2; }; done
docker buildx version >/dev/null 2>&1 || { echo "docker buildx is required" >&2; exit 2; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

platforms() {  # platforms IMAGE -> "linux/amd64 linux/arm64 ...", from the registry
    local raw i
    for i in 1 2 3; do
        raw=$(timeout 60 docker buildx imagetools inspect --raw "$1" 2>"$TMP/err") && break
        raw=""; sleep $((i * 5))
    done
    [[ -n "$raw" ]] || return 1
    if jq -e '.manifests' <<< "$raw" >/dev/null; then
        jq -r '.manifests[].platform | select(.os != "unknown") | .os + "/" + .architecture' <<< "$raw" | sort -u | xargs
    else   # one image without a list: its own settings name the CPU type
        timeout 60 docker buildx imagetools inspect --format '{{json .Image}}' "$1" 2>"$TMP/err" | jq -r '.os + "/" + .architecture'
    fi
}

# "APP IMAGE" for every container PatFixIt would create on an ARM server
PATFIXIT_HOME="$TMP/home" PATFIXIT_IP=192.0.2.10 SCRIPT="$SCRIPT" bash -c '
    source "$SCRIPT" >/dev/null 2>&1
    ensure_layout >/dev/null 2>&1; load_config >/dev/null 2>&1
    host_arch() { echo aarch64; }; cpu_flags() { echo "fp asimd atomics dcpop"; }   # Raspberry Pi 5
    for name in "${APP_ORDER[@]}"; do
        mkdir -p "$DATA/$name"; write_compose "$name" 0.0.0.0 1234 "$DATA/$name" 2>/dev/null
        awk -v a="$name" "\$1 == \"image:\" {print a, \$2}" "$DATA/$name/docker-compose.yml"
    done
    cpu_flags() { echo "fp asimd"; }; echo "mongodb $(mongo_image 2>/dev/null)"   # Raspberry Pi 4
' > "$TMP/images"

bad=0
printf '%-20s %-66s %s\n' APP IMAGE PLATFORMS
while read -r app image; do
    if ! p=$(platforms "$image") || [[ -z "$p" ]]; then echo "FAIL $app: the registry didn't answer for $image: $(tail -n 1 "$TMP/err")"; bad=$((bad + 1)); continue; fi
    printf '%-20s %-66s %s\n' "$app" "$image" "$p"
    [[ " $p " == *" linux/arm64 "* ]] || { echo "FAIL $app: $image has no ARM64 build"; bad=$((bad + 1)); }
done < "$TMP/images"
echo; echo "$(wc -l < "$TMP/images") images checked, $bad without ARM64 or unknown"
(( bad == 0 ))
