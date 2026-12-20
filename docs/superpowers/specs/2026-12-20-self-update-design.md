# server-manager: check for updates and update from GitHub releases

## Intent
Today a new version reaches a server by copying the files with `scp` and running
`bash server-manager.sh`. The owner wants each server to find out by itself that a
newer version exists on GitHub and to update from the menu, as simply as possible.
The repository `ChaleeLuna/ubuntu-sh` is public, so servers need no token.

## Goals
- On the server, System Settings & Maintenance gets "Updates of server-manager":
  - **Check for updates**: installed version, latest release, its notes.
  - **Update now**: download, verify, keep the current file, install; the web
    dashboard follows (it already updates itself when the version changes).
  - **Roll back**: put the previous version back.
  - **Check every day**: when a newer release appears, Alerts sends one message.
    Nothing is installed without the owner choosing to.
- CLI: `server-manager update check | install | rollback`.
- On the Mac, one command makes a release: `./release.sh`.

## Non-goals
- Installing updates automatically.
- Private repositories and tokens.
- Updating many servers from the Mac at once.

## Anti-goals
- Installing a file that was not signed by the owner, or was changed after signing.
- A half-written program after a failed download or a full disk.
- Deploy users able to update.

## Constraints
- Server side uses what Ubuntu already has: `curl`, `jq`, `ssh-keygen`, `sort -V`.
- The installed program stays one root-owned file, `/usr/local/sbin/server-manager`.
- GitHub API without a token: 60 requests an hour per address; a daily check and
  manual checks stay far below.

## Approaches
1. **Bundled file + SSH signature** (picked). The release carries `server-manager`
   (the single bundled file) and `server-manager.sig`, made with the owner's
   existing key `~/.ssh/id_ed25519`. Servers verify with `ssh-keygen -Y verify`
   against the public key built into the program. Someone who takes over the
   GitHub account still cannot ship a file servers accept.
2. Bundled file + checksum only: simpler, but whoever can change a release can
   change its checksum too; it only catches broken downloads.
3. Servers clone the tag with git and build: needs git everywhere and still needs
   a signature check; more work for the same result.
The owner asked for the simplest way; picking 1 keeps the owner's work at one
command while keeping signatures.

## Decided
- Signing key: the owner's existing `~/.ssh/id_ed25519` (fingerprint
  `SHA256:A/jzciIbKC2f4hMWjOqWQbbuwAFfhEacuWq6+s2xtWI`). Its public key is built into
  the program as the only allowed signer. If the private key is lost, servers can
  only be moved to a new key by copying a new version by hand.
- Tags: `v` + `SM_VERSION` (for example `v2.5.0`). The older `prod-v.1.x` tags are
  ignored by the check.

## Design (builder's calls, stated so they can be corrected)
- Latest release: `GET https://api.github.com/repos/ChaleeLuna/ubuntu-sh/releases/latest`;
  use its `tag_name`, `body` (notes), and the download URLs of the two assets.
  Newer means `sort -V` puts the tag's version after `SM_VERSION`.
- Install: download both files to a temporary file on the same disk; check the
  signature (namespace `server-manager`); check `bash -n`; check that the file
  says the version the tag says; copy the current program to
  `/usr/local/sbin/server-manager.previous`; then move the new file into place in
  one step (`mv`), owned by root, mode 755. Any failed check: nothing changes,
  and the reason is shown.
- Roll back: swap `server-manager.previous` back in the same way.
- Daily check: added to the existing Alerts timer (like the image check): at most
  once a day, one message per new version.
- `release.sh` on the Mac: refuses unless the tree is clean, on `main`, pushed,
  and `v$SM_VERSION` does not exist yet; builds the bundle (with `web/build.sh`
  first), signs it, tags, pushes the tag, and creates the release with `gh`, with
  notes from the commit subjects since the previous `v` tag. Needs `gh`
  (`brew install gh`, `gh auth login`) once.

## Left to the builder
Exact menu wording, the message format of the alert, and how the notes are
trimmed for the screen.
