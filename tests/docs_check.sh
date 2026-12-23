#!/usr/bin/env bash
# Checks that the documentation matches the script: every CLI command is shown in
# README.md, every catalog app is in README's app table, and CHANGELOG.md has a
# section for the current version.   Run: bash tests/docs_check.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
README="$ROOT/README.md"; CHANGELOG="$ROOT/CHANGELOG.md"
bad=0
problem() { echo "FAIL $*"; bad=$((bad + 1)); }

# shellcheck source=patfixit.sh source-path=SCRIPTDIR/..
source "$ROOT/patfixit.sh"

# Commands accepted by main() (the "catch typos" case), plus those handled before it
mapfile -t cmds < <(sed -n '/# Catch typos before installing/,/esac/p' "$ROOT/patfixit.sh" \
    | grep -oE '^[[:space:]]+[a-z|-]+\)' | tr -d ' )' | tr '|' '\n' | grep -v '^menu$')
cmds+=(list version help)
[[ ${#cmds[@]} -gt 10 ]] || problem "could not read the command list from patfixit.sh"
for c in "${cmds[@]}"; do
    grep -qE "patfixit\.sh ${c}( |$)" "$README" || problem "README.md doesn't show the '$c' command"
done

for a in "${APP_ORDER[@]}"; do
    grep -qF "| \`$a\` |" "$README" || problem "README.md app table is missing '$a'"
done

for d in SECURITY.md docs/BACKUP-RESTORE.md docs/DEPLOYMENT.md docs/DOCKER-SOCKET.md docs/MIGRATIONS.md docs/TROUBLESHOOTING.md; do
    [[ -s "$ROOT/$d" ]] || problem "$d is missing or empty"
    grep -qF "($d)" "$README" || problem "README.md doesn't link $d"
done

# Relative links between the docs must point at files that exist
while IFS= read -r f; do
    while IFS= read -r link; do
        t=${link%%#*}; [[ -z "$t" || "$t" == http* ]] && continue
        [[ -e "$(dirname "$f")/$t" ]] || problem "${f#"$ROOT"/} links to $t, which doesn't exist"
    done < <(grep -oE '\]\([^)]+\)' "$f" | sed -E 's/^\]\(//; s/\)$//')
done < <(find "$ROOT" -maxdepth 2 -name '*.md' -not -path '*/.git/*')

grep -qx "## $VERSION" "$CHANGELOG" || problem "CHANGELOG.md has no '## $VERSION' section"

if (( bad == 0 )); then echo "docs ok: ${#cmds[@]} commands, ${#APP_ORDER[@]} apps, CHANGELOG $VERSION"; fi
(( bad == 0 ))
