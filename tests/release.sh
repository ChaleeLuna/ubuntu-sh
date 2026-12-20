#!/bin/bash
# Tests of release.sh, on the Mac, in a throwaway clone with its own "origin":
#   bash tests/release.sh
src=$(cd "$(dirname "$0")/.." && pwd)
t=$(mktemp -d /tmp/rel-test.XXXXXX); trap 'chmod -R u+w "$t" 2>/dev/null; rm -rf "${t:?}"' EXIT
git clone -q "$src" "$t/repo" && cd "$t/repo" || exit 1
git switch -q -C main "$(git -C "$src" rev-parse HEAD)"
# The release.sh and .gitignore being tested, from the working tree
cp "$src/release.sh" "$src/.gitignore" . && git add release.sh .gitignore && { git diff --cached --quiet || git commit -qm "release.sh under test"; }
# A local stand-in for GitHub's repository, so "pushed" can be checked
git init -q --bare "$t/origin.git" && git remote set-url origin "$t/origin.git" && git push -q -u origin main 2>/dev/null
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
V=$(sed -n 's/^readonly SM_VERSION="\(.*\)"/\1/p' lib/core.sh)

echo change >>README.tmp; git add README.tmp
./release.sh --dry-run >"$t/o" 2>&1; rc=$?; git reset -q --hard
[[ $rc == 1 ]] && grep -q 'not committed' "$t/o" && ok "dirty refused" || bad "dirty refused" "exit $rc $(tail -1 "$t/o")"

./release.sh --dry-run >"$t/o" 2>&1; rc=$?
sig=$(sed -n "s/^UPDATE_SIGNERS='\(.*\)'$/\1/p" lib/selfupdate.sh)
printf '%s\n' "$sig" >"$t/signers"
if [[ $rc == 0 ]] && bash -n dist/server-manager && ssh-keygen -Y verify -f "$t/signers" -I release@server-manager -n server-manager -s dist/server-manager.sig <dist/server-manager >/dev/null 2>&1; then ok "dry run"
else bad "dry run" "exit $rc $(tail -2 "$t/o" | tr '\n' ' ')"; fi

git tag "v$V"; ./release.sh --dry-run >"$t/o" 2>&1; rc=$?; git tag -d "v$V" >/dev/null
[[ $rc == 1 ]] && grep -q 'already released' "$t/o" && ok "tag exists refused" || bad "tag exists refused" "exit $rc $(tail -1 "$t/o")"
