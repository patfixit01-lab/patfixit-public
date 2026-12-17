#!/usr/bin/env bash
# Generates the compose file of every app in the catalog and validates it with
# `docker compose config` (no daemon or containers needed). Exit 1 if any is invalid.
#   Run: bash tests/compose_validate.sh
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/patfixit.sh"
if ! docker compose version >/dev/null 2>&1; then echo "docker compose is required" >&2; exit 2; fi
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

PATFIXIT_HOME="$TMP/home" PATFIXIT_IP=192.0.2.10 SCRIPT="$SCRIPT" bash -c '
    source "$SCRIPT" >/dev/null 2>&1
    ensure_layout; load_config 2>/dev/null
    host_arch() { echo x86_64; }; cpu_flags() { echo avx; }   # same output on any CI host
    ok=0; bad=0
    for name in $(printf "%s\n" "${!APP_IMAGE[@]}" | sort); do
        d="$DATA/$name"; mkdir -p "$d"
        port=${APP_PORT[$name]}; [[ "${APP_INTERNAL[$name]}" == "-" ]] && port="-"
        if ! write_compose "$name" "$(app_bind "$name")" "$port" "$d" 2>/dev/null; then
            echo "FAIL $name: could not generate"; bad=$((bad + 1)); continue
        fi
        if out=$(cd "$d" && docker compose config -q 2>&1); then ok=$((ok + 1)); echo "ok   $name"
        else bad=$((bad + 1)); echo "FAIL $name: $out"; fi
    done
    echo; echo "$ok valid, $bad invalid"
    (( bad == 0 ))
'
