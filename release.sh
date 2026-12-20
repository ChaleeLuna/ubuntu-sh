#!/bin/bash
# Publishes a signed release of server-manager on GitHub (run on the owner's Mac).
#   ./release.sh            tag v<SM_VERSION>, build, sign and publish
#   ./release.sh --dry-run  build and sign into dist/ only
# Servers install a release only when server-manager.sig verifies against the
# key in lib/selfupdate.sh (UPDATE_SIGNERS), so it is signed with that key here.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
KEY=~/.ssh/id_ed25519
dry=0; [[ ${1:-} == --dry-run ]] && dry=1

die(){ echo "release.sh: $*" >&2; exit 1; }

V=$(sed -n 's/^readonly SM_VERSION="\(.*\)"/\1/p' lib/core.sh)
[[ $V =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "SM_VERSION in lib/core.sh is not x.y.z"
tag="v$V"

[[ -z $(git status --porcelain) ]] || die "changes are not committed; commit or stash them first"
[[ $(git branch --show-current) == main ]] || die "switch to main first"
git fetch -q origin main 2>/dev/null || die "cannot reach origin"
[[ $(git rev-parse HEAD) == "$(git rev-parse origin/main)" ]] || die "main is not pushed (or is behind origin); git push first"
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null || [[ -n $(git ls-remote --tags origin "refs/tags/$tag") ]]; then
  die "$tag is already released; raise SM_VERSION in lib/core.sh"
fi
if (( ! dry )); then
  command -v gh >/dev/null || die "gh is not installed (brew install gh)"
  gh auth status >/dev/null 2>&1 || die "gh is not signed in (gh auth login)"
fi
[[ -r $KEY ]] || die "no signing key at $KEY"

bash web/build.sh >/dev/null || die "web/build.sh failed"
[[ -z $(git status --porcelain) ]] || die "the web assets were out of date and are rebuilt now; commit lib/webui_assets.sh"
mkdir -p dist
bash server-manager.sh bundle >dist/server-manager || die "the bundle failed"
bash -n dist/server-manager || die "the bundle has a syntax error"
[[ $(sed -n 's/^readonly SM_VERSION="\(.*\)"/\1/p' dist/server-manager) == "$V" ]] || die "the bundle does not carry version $V"
rm -f dist/server-manager.sig
ssh-keygen -Y sign -q -f "$KEY" -n server-manager dist/server-manager || die "signing failed"
[[ -s dist/server-manager.sig ]] || die "signing wrote no signature"

if (( dry )); then echo "Dry run: dist/server-manager and dist/server-manager.sig for $tag are ready."; exit 0; fi

prev=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null)
if [[ -n $prev ]]; then notes=$(git log --no-merges --format='- %s' "$prev..HEAD"); else notes="First release"; fi
[[ -n $notes ]] || notes="No changes listed"

git tag -a "$tag" -m "server-manager $V" || die "cannot create tag $tag"
git push -q origin "$tag" || { git tag -d "$tag" >/dev/null; die "cannot push tag $tag"; }
gh release create "$tag" --title "server-manager $V" --notes "$notes" dist/server-manager dist/server-manager.sig \
  || die "gh release create failed; the tag $tag is pushed: finish with gh release create $tag dist/server-manager dist/server-manager.sig"
echo "Released $tag."
