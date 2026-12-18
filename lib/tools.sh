# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Extra tools, each shown in the menu it belongs to:
#   Disk Management      ncdu, iotop
#   Live Status          btop, nethogs, iotop (keys b, n, i)
#   Network & Ports      DNS, route, speed and certificate checks, nethogs
#   Docker               lazydocker, new image versions (also sent as alerts)
#   Security             Lynis, Grype (image scanner; used instead of Trivy, whose
#                        releases were compromised in March 2026)
#   PostgreSQL           Adminer (database in the browser, private only)
#   Nginx                GoAccess (visitor report)
# ---------------------------------------------------------------------------
readonly IMG_CACHE="$CONF_DIR/image-updates"        # "IMAGE<TAB>CONTAINERS<TAB>NEW-DIGEST", rewritten by each check
readonly IMG_SENT="$CONF_DIR/image-updates.sent"    # IMAGE@DIGEST already reported
IMG_UNCHECKED=""

# Packages from Ubuntu; installed on first use
need_pkg() { # command package [description]
  have "$1" && return 0
  ui_yesno "Install $2" "${3:-$2} is not installed yet. Install it now?" yes && run_screen "Install $2" apt_install "$2" && hash -r && have "$1"
}
run_tty() { clear; "$@" </dev/tty >/dev/tty 2>&1; }
# nethogs hangs on "q" when it also listens on idle interfaces (Docker creates
# many), because it waits for packets there. Watching only the main interface
# avoids that; Ctrl+C or q then work, and a stuck process is stopped afterwards.
run_nethogs() {
  local i; i=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n 1)
  clear; nethogs -d 1 ${i:+"$i"} </dev/tty >/dev/tty 2>&1
  pkill -x nethogs 2>/dev/null; return 0
}
arch_name() { case $(dpkg --print-architecture) in amd64) echo "$1" ;; arm64) echo "$2" ;; *) return 1 ;; esac; }   # amd64-name arm64-name
# Downloads the newest release of a GitHub project and checks it against the
# checksum file of the same release.
gh_fetch() { # repo asset-regex checksum-regex dir
  local rel url sum file
  rel=$(curl -fsSL -m 30 "https://api.github.com/repos/$1/releases/latest") || { err "GitHub cannot be reached"; return 1; }
  url=$(jq -r --arg r "$2" '.assets[] | select(.name | test($r)) | .browser_download_url' <<<"$rel" | head -n 1)
  sum=$(jq -r --arg r "$3" '.assets[] | select(.name | test($r)) | .browser_download_url' <<<"$rel" | head -n 1)
  [[ -n $url && -n $sum ]] || { err "No download for this processor in $(jq -r .tag_name <<<"$rel")"; return 1; }
  file="$4/${url##*/}"
  info "Downloading ${url##*/}" >&2      # stdout carries only the file name
  curl -fsSL -m 300 -o "$file" "$url" && curl -fsSL -m 60 -o "$4/sums" "$sum" || return 1
  ( cd "$4" && grep -F "  ${url##*/}" sums | sha256sum -c --quiet - ) || { err "The checksum does not match. Nothing was installed."; return 1; }
  echo "$file"
}
do_install_lazydocker() {
  local d f a; a=$(arch_name x86_64 arm64) || { err "Unsupported processor"; return 1; }
  d=$(mktemp -d) || return 1
  f=$(gh_fetch jesseduffield/lazydocker "_Linux_${a}\\.tar\\.gz\$" '^checksums\.txt$' "$d") && tar -xzf "$f" -C "$d" lazydocker && install -m 755 "$d/lazydocker" /usr/local/bin/lazydocker; local rc=$?
  rm -rf "${d:?}"; (( rc == 0 )) && info "Installed $(lazydocker --version 2>/dev/null | head -n 1)"; return $rc
}
do_install_grype() {
  local d f a; a=$(arch_name amd64 arm64) || { err "Unsupported processor"; return 1; }
  need_space 1500 "Grype and its vulnerability database" || return 1
  d=$(mktemp -d) || return 1; chmod 755 "$d"
  f=$(gh_fetch anchore/grype "_linux_${a}\\.deb\$" '_checksums\.txt$' "$d") && apt-get install -y "$f"; local rc=$?
  rm -rf "${d:?}"; return $rc
}

# --- Disk Management -----------------------------------------------------------
disk_big_files() { find / -xdev -type f -size +200M -printf '%s\t%p\n' 2>/dev/null | sort -rn | head -n 20 | while IFS=$'\t' read -r s p; do printf '%8s  %s\n' "$(human "$s")" "$p"; done; }
disk_docker_report() {
  docker system df 2>/dev/null; echo
  echo "Largest volumes:"
  docker volume ls -q | while read -r v; do printf '%s\t%s\n' "$(du -sb "$(docker volume inspect -f '{{.Mountpoint}}' "$v")" 2>/dev/null | cut -f1)" "$v"; done | sort -rn | head -n 10 |
    while IFS=$'\t' read -r s v; do printf '%8s  %s\n' "$(human "${s:-0}")" "$v"; done
}
menu_disk() {
  local c v
  while c=$(ui_menu "Disk Management" "$(df -h --output=pcent,avail / | awk 'NR == 2 { print "System disk: " $1 " full, " $2 " free" }')" \
      usage "Disk usage overview" explore "Find what uses the space and delete it (ncdu)" big "Files larger than 200 MB" \
      docker "Docker: images, build cache and volumes" io "Programs reading and writing the disk now (iotop)" \
      cleanup "Free disk space (never deletes volumes)"); do
    case $c in
      usage) disk_report | ui_text "Disk usage" ;;
      explore)
        need_pkg ncdu ncdu "ncdu (disk usage explorer)" || continue
        v=$(ui_menu "Explore" "Which part?" / "The whole system disk" /var "Logs, Docker data, databases (/var)" /home "Home directories" /opt "Apps and tools (/opt)") || continue
        ui_msg "ncdu" "Arrows: move.  Enter: open a folder.  d: delete (asks first).  q: quit.\n\nDo not delete inside /var/lib/docker; use Docker cleanup instead."
        run_tty ncdu -x --exclude /proc "$v" ;;
      big) clear; echo "Searching ..."; disk_big_files | ui_text "Files larger than 200 MB" ;;
      docker) have docker || { ui_msg "Docker" "Docker is not installed."; continue; }; disk_docker_report | ui_text "Docker disk usage" ;;
      io) need_pkg iotop-c iotop-c "iotop" || continue
        ui_msg "iotop" "Shows only programs that use the disk now.\nq: quit."
        sysctl -qw kernel.task_delayacct=1 2>/dev/null; run_tty iotop-c -o; sysctl -qw kernel.task_delayacct=0 2>/dev/null ;;
      cleanup)
        ui_yesno "Free disk space" "This removes:\n- the APT cache and unused packages\n- old journal entries beyond $(log_limit journal)\n- Docker images not used by any container\n- the Docker build cache\n\nVolumes and containers are kept. Continue?" && run_screen "Free disk space" do_cleanup ;;
    esac
  done
}

# --- Network ---------------------------------------------------------------------
public_ip() { curl -fsS -m 8 "https://1.1.1.1/cdn-cgi/trace" 2>/dev/null | sed -n 's/^ip=//p'; }
dns_report() { # domain
  local d=$1 me a
  me=$(public_ip)
  echo "This server: ${me:-unknown} (public)   $(server_ip) (network card)"; echo
  for a in A AAAA CNAME NS; do printf '%-6s %s\n' "$a" "$(dig +short "$a" "$d" @1.1.1.1 | paste -sd' ' | grep . || echo -)"; done
  echo; echo "This server resolves it to: $(getent ahosts "$d" | awk '{ print $1 }' | sort -u | paste -sd' ' | grep . || echo nothing)"
  echo
  if dig +short A "$d" @1.1.1.1 | match -xF "${me:-x}"; then echo "OK: $d points to this server."
  elif dig +short A "$d" @1.1.1.1 | match -E '^(104\.(1[6-9]|2[0-9]|3[01])|172\.(6[4-9]|7[01])|188\.114\.9[6-9]|162\.15[89])\.'; then echo "$d goes through Cloudflare (proxied), so its address is a Cloudflare one."
  else echo "$d does NOT point to this server's public address."; fi
}
cert_report() { # domain
  local c
  c=$(timeout 15 openssl s_client -connect "$1:443" -servername "$1" </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -enddate -ext subjectAltName 2>/dev/null) || { echo "No certificate could be read from $1:443"; return; }
  echo "$c"; echo
  echo "Days left: $(( ($(date -d "$(sed -n 's/^notAfter=//p' <<<"$c")" +%s) - EPOCHSECONDS) / 86400 ))"
}
speed_test() { # through Cloudflare's speed test servers
  local d u
  echo "Download (50 MB) ..."
  d=$(curl -fsS -m 120 -o /dev/null -w '%{speed_download}' "https://speed.cloudflare.com/__down?bytes=50000000") || { echo "failed"; return; }
  echo "Upload (10 MB) ..."
  u=$(head -c 10000000 /dev/zero | curl -fsS -m 120 -o /dev/null -w '%{speed_upload}' --data-binary @- "https://speed.cloudflare.com/__up") || u=0
  echo; awk -v d="$d" -v u="$u" 'BEGIN { printf "Download: %.0f Mbit/s\nUpload:   %.0f Mbit/s\n", d * 8 / 1e6, u * 8 / 1e6 }'
  echo "Latency:  $(ping -c 4 -q 1.1.1.1 2>/dev/null | awk -F/ '/^rtt/ { print $5 " ms" }')"
}
menu_network() {
  local c v
  while c=$(ui_menu "Network Tests" "Public address: $(public_ip | grep . || echo unknown)" \
      dns "Where does a domain point? (DNS)" route "Path and packet loss to an address (mtr)" speed "Internet speed" \
      cert "Certificate of a website" usage "Programs using the network now (nethogs)"); do
    case $c in
      dns|cert)
        v=$(ui_input "Domain" "Domain name:" "$(list_sites | head -n 1)") || continue
        v=${v,,}; valid_domain "$v" || { ui_msg "Invalid" "Invalid domain name."; continue; }
        need_pkg dig dnsutils "dig (DNS tools)" || continue
        clear; echo "Checking ..."
        if [[ $c == dns ]]; then dns_report "$v" | ui_text "DNS of $v"; else cert_report "$v" | ui_text "Certificate of $v"; fi ;;
      route)
        v=$(ui_input "Address" "Host name or IP address:" "1.1.1.1") || continue
        [[ $v =~ ^[A-Za-z0-9.:-]+$ ]] || { ui_msg "Invalid" "Invalid address."; continue; }
        need_pkg mtr mtr-tiny "mtr" || continue
        clear; echo "Sending 10 rounds to $v ..."; mtr -r -w -c 10 "$v" 2>&1 | ui_text "Path to $v (Loss% above 0 at the last line is a problem)" ;;
      speed) clear; speed_test | ui_text "Internet speed" ;;
      usage) need_pkg nethogs nethogs "nethogs" || continue; ui_msg "nethogs" "Shows how much each program sends and receives on the main network card.\nq or Ctrl+C: quit."; run_nethogs ;;
    esac
  done
}

# --- Live Status keys --------------------------------------------------------------
live_tool() { # btop|nethogs|iotop ; leaves the live screen while the tool runs
  local cmd pkg
  case $1 in btop) cmd=btop pkg=btop ;; nethogs) cmd=nethogs pkg=nethogs ;; iotop) cmd=iotop-c pkg=iotop-c ;; *) return ;; esac
  printf '\e[?7h\e[?25h\e[?1049l'; clear
  if ! have "$cmd"; then echo "Installing $pkg ..."; apt_install "$pkg" >/dev/null 2>&1; hash -r; fi
  if have "$cmd"; then
    [[ $1 == iotop ]] && sysctl -qw kernel.task_delayacct=1 2>/dev/null
    case $1 in iotop) iotop-c -o </dev/tty >/dev/tty 2>&1 ;; nethogs) run_nethogs ;; *) "$cmd" </dev/tty >/dev/tty 2>&1 ;; esac
    [[ $1 == iotop ]] && sysctl -qw kernel.task_delayacct=0 2>/dev/null
  else echo "$pkg could not be installed."; sleep 2; fi
  printf '\e[?1049h\e[?25l\e[?7l\e[2J'
}

# --- Docker: lazydocker and new image versions -----------------------------------
open_lazydocker() {
  if ! have lazydocker; then ui_yesno "lazydocker" "lazydocker (a full-screen Docker viewer) is not installed. Download it from its GitHub releases now?" yes && run_screen "Install lazydocker" do_install_lazydocker || return; fi
  ui_msg "lazydocker" "Arrows or the mouse: move.  Enter: details.  x: actions menu.  q: quit.\n\nChanges made here bypass this tool's app settings; prefer the Apps menu for apps."
  run_tty lazydocker
}
# Compares the image each container runs with the newest one in its registry.
# Pinned (@sha256) and locally built images are skipped.
images_check() {
  local ref names local_d remote tmp
  have docker && docker info >/dev/null 2>&1 || return 0
  docker buildx version >/dev/null 2>&1 || apt_install docker-buildx >/dev/null 2>&1 || { err "docker buildx is needed for the check"; return 1; }
  install -d -m 700 "$CONF_DIR"; tmp=$(mktemp "$IMG_CACHE.XXXXXX") || return 1; IMG_UNCHECKED=""
  while IFS=$'\t' read -r ref names; do
    [[ $ref == *@sha256:* ]] && continue
    local_d=$(docker image inspect -f '{{join .RepoDigests " "}}' "$ref" 2>/dev/null)
    [[ -n $local_d ]] || continue
    remote=$(timeout 60 docker buildx imagetools inspect "$ref" --format '{{json .Manifest}}' 2>/dev/null | jq -r '.digest // empty')
    [[ -n $remote ]] || IMG_UNCHECKED+="$ref "      # registry down, private, or its rate limit (Docker Hub: 429)
    [[ -n $remote && " $local_d " != *"@$remote "* ]] && printf '%s\t%s\t%s\n' "$ref" "$names" "$remote" >>"$tmp"
  done < <(docker ps --format '{{.Image}}\t{{.Names}}' | awk -F'\t' '{ c[$1] = c[$1] (c[$1] ? " " : "") $2 } END { for (i in c) print i "\t" c[i] }' | sort)
  chmod 600 "$tmp"; mv -f "$tmp" "$IMG_CACHE"
  [[ -z $IMG_UNCHECKED ]] || warn "Could not be checked (registry unreachable, private without login, or too many requests): $IMG_UNCHECKED"
}
image_owner() { # container -> how to update it: "app NAME", "tool NAME", "postgres" or "other PROJECT"
  local p; p=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$1" 2>/dev/null)
  if [[ $p == "$PG_BOX" ]]; then echo postgres
  elif [[ $p == sm-* && -f $TOOLS_DIR/${p#sm-}/compose.yml ]]; then echo "tool ${p#sm-}"
  elif [[ -n $p ]] && app_exists "$p"; then echo "app $p"
  else echo "other ${p:-$1}"; fi
}
do_update_image() { # container
  local k n; read -r k n <<<"$(image_owner "$1")"
  case $k in
    app) app_action redeploy "$n" ;; tool) do_install_tool "$n" ;; postgres) do_pg_update ;;
    *) err "$1 was not set up with this tool. Update it from its own folder (docker compose pull && docker compose up -d), or with App Management > Find compose files > Apply."; return 1 ;;
  esac
}
menu_image_updates() {
  local c rows
  clear; echo "Asking the registries for new versions ..."
  images_check || { ui_msg "Check failed" "The check could not run. See the messages above."; return; }
  rows=$(awk -F'\t' '{ n = split($2, c, " "); for (i = 1; i <= n; i++) print c[i] "\t" $1 }' "$IMG_CACHE")
  [[ -n $rows ]] || { ui_msg "Up to date" "All running containers use the newest version of their image tag.$([[ -n $IMG_UNCHECKED ]] && echo "\n\nNot checked (registry unreachable or too many requests; try later): $IMG_UNCHECKED")"; return; }
  while c=$(ui_pick "New versions" "A newer image exists for these. Choose one to update it (it restarts):" <<<"$rows"); do
    ui_yesno "Update $c" "Download the new image and recreate $c?\n\nMake a backup first if the update may change its data." yes && run_screen "Update $c" do_update_image "$c"
  done
}
images_new_for_alert() { # once per new image version
  local ref names d
  [[ -f $IMG_CACHE ]] || return 0
  while IFS=$'\t' read -r ref names d; do
    if ! grep -qsxF "$ref@$d" "$IMG_SENT"; then echo "- $ref (used by $names)"; echo "$ref@$d" >>"$IMG_SENT"; fi
  done <"$IMG_CACHE"
}

# --- Security: Lynis and Grype ---------------------------------------------------
lynis_report() {
  local f=/var/log/lynis-report.dat
  [[ -f $f ]] || { echo "No report yet."; return; }
  echo "Hardening index: $(sed -n 's/^hardening_index=//p' "$f") of 100   ($(sed -n 's/^report_datetime_end=//p' "$f"))"
  echo; echo "WARNINGS (fix these):"
  sed -n 's/^warning\[\]=//p' "$f" | awk -F'|' '{ printf "  %-10s %s\n", $1, $2 }' | grep . || echo "  none"
  echo; echo "Suggestions:"
  sed -n 's/^suggestion\[\]=//p' "$f" | awk -F'|' '{ printf "  %-10s %s\n", $1, $2 }'
  echo; echo "Look up a test ID with: lynis show details ID"
}
do_lynis() { # Lynis exits non-zero when it finds warnings; only a missing report is a failure
  lynis audit system --quick --no-colors --quiet; [[ -s /var/log/lynis-report.dat ]] || return 1
  echo; lynis_report | sed -n 1,3p
}
grype_summary() { # image -> "CRITICAL HIGH MEDIUM FIXABLE"
  grype "$1" -q -o json 2>/dev/null | jq -r '[.matches[]] | [(map(select(.vulnerability.severity == "Critical")) | length), (map(select(.vulnerability.severity == "High")) | length), (map(select(.vulnerability.severity == "Medium")) | length), (map(select(.vulnerability.fix.state == "fixed")) | length)] | @tsv'
}
do_scan_images() {
  local ref s
  info "Updating the vulnerability database"; grype db update -q || return 1
  printf '%-48s %8s %6s %7s %8s\n' IMAGE CRITICAL HIGH MEDIUM FIXABLE
  for ref in $(docker ps --format '{{.Image}}' | sort -u); do
    s=$(grype_summary "$ref") || s=""
    if [[ -n $s ]]; then printf '%-48s %8s %6s %7s %8s\n' "${ref:0:48}" $s; else printf '%-48s %s\n' "${ref:0:48}" "could not be scanned"; fi
  done
  echo; echo "FIXABLE: a newer package fixes it, usually by updating the image (App Management > New versions)."
}
menu_scan() {
  local c r
  need_docker || return
  if ! have grype; then ui_yesno "Grype" "Grype (vulnerability scanner for images) is not installed. Download it from its GitHub releases now?\n\nIts database needs about 1 GB of disk." yes && run_screen "Install Grype" do_install_grype || return; fi
  while c=$(ui_menu "Scan images" "Finds known security holes in the images of your containers" all "Scan all running images" one "Details of one image"); do
    case $c in
      all) clear; do_scan_images 2>&1 | tee /tmp/srvmgr-scan.$$ >/dev/tty; ui_text "Scan results" </tmp/srvmgr-scan.$$; rm -f "/tmp/srvmgr-scan.$$" ;;
      one) r=$(docker ps --format '{{.Image}}' | sort -u | sed 's/$/\timage/' | ui_pick "Image" "Which image?") || continue
        clear; echo "Scanning $r ..."; grype "$r" -q --only-fixed -o table 2>&1 | ui_text "$r: holes with a fix (newest image may contain it)" ;;
    esac
  done
}

# --- Nginx: GoAccess -----------------------------------------------------------------
# The logs of this tool are tab separated; GoAccess gets them in the usual format.
logs_as_combined() { # files...
  zcat -f -- "$@" 2>/dev/null | awk -F'\t' 'BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", m, " ") }
    NF >= 8 { t = $2; z = substr(t, 20); gsub(":", "", z); if (z == "Z" || z == "") z = "+0000"
      printf "%s - - [%s/%s/%s:%s %s] \"%s %s HTTP/1.1\" %s 0 \"-\" \"%s\"\n", $3, substr(t, 9, 2), m[substr(t, 6, 2) + 0], substr(t, 1, 4), substr(t, 12, 8), z, $6, $7, $4, $8 }'
}
open_goaccess() {
  local d f files=() tmp
  need_pkg goaccess goaccess "GoAccess (visitor report)" || return
  d=$({ echo "all	All websites"; list_sites | sed 's/$/\twebsite/'; } | ui_pick "Visitor report" "Which website?") || return
  if [[ $d == all ]]; then for f in /var/log/nginx/*.access.log*; do [[ -f $f ]] && files+=("$f"); done
  else for f in /var/log/nginx/"$d".access.log*; do [[ -f $f ]] && files+=("$f"); done; fi
  (( ${#files[@]} )) || { ui_msg "No data" "There are no visits in the logs yet."; return; }
  tmp=$(mktemp) || return; logs_as_combined "${files[@]}" >"$tmp"
  ui_msg "GoAccess" "Arrows: move.  Enter or o: open a panel.  q: quit.\n\nOnly the logs still on this server are counted ($(wc -l <"$tmp") requests).\nSizes are not logged, so bandwidth shows 0."
  run_tty goaccess "$tmp" --log-format=COMBINED --no-global-config --ignore-crawlers=false
  rm -f "${tmp:?}"
}
