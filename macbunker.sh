#!/bin/bash
# macbunker — snapshot and restore a Mac: dotfiles, ~/.claude, app lists, macOS defaults, git repos.
# https://github.com/bytebunkerlabs/macbunker
#
# Runs on stock macOS only (bash 3.2, bsdtar, LibreSSL, launchd). Restore needs nothing installed.
# Snapshots are built locally in ~/.macbunker/snapshots and then published to
# <root>/snapshots/<timestamp>/ (root defaults to iCloud Drive/mac-backups). They are encrypted
# (AES-256-CBC, PBKDF2) with a passphrase kept in the login keychain. Each one is also copied to every
# MACBUNKER_EXTRA_DESTS folder that is mounted, and MACBUNKER_MIRROR_DEST gets one current copy of the
# whole home folder inside an encrypted disk image.
#
#   macbunker init [--root DIR] [--generate]   install the toolkit (default: iCloud Drive/mac-backups), set up passphrase + schedule
#   macbunker backup [--no-mirror]        take a snapshot now, publish it, copy it to extra destinations, refresh the mirror
#   macbunker publish                     push snapshots that are still only local into the root and the extra destinations
#   macbunker mirror [open|close]         refresh the full home mirror now / mount it to browse / unmount it
#   macbunker restore [options]           restore onto this Mac (see --help)
#   macbunker verify [SNAPSHOT]           decrypt + checksum a snapshot without touching anything
#   macbunker list | status               what exists, how old, is the schedule running
#   macbunker schedule | unschedule       daily launchd job (runs via ~/Applications/macbunker.app)
#   macbunker set-passphrase [--generate] store the passphrase in the login keychain
#   macbunker show-passphrase             print it so you can save it in a password manager
#
set -eu
set -o pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:/Applications/Visual Studio Code.app/Contents/Resources/app/bin:/usr/bin:/bin:/usr/sbin:/sbin"

VERSION="1.5.0"
SCRIPT_PATH="$0"
case "$SCRIPT_PATH" in /*) ;; *) SCRIPT_PATH="$PWD/$SCRIPT_PATH" ;; esac
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
ICLOUD="$HOME/Library/Mobile Documents/com~apple~CloudDocs"

# Always-readable local mirror of the toolkit + staging area for snapshots (launchd jobs cannot
# read iCloud Drive until macOS has been told to allow it, so nothing critical may depend on it).
LOCAL="$HOME/.macbunker"
LOCAL_SNAPS="$LOCAL/snapshots"
LOGDIR="$LOCAL/logs"
LAUNCHER="$HOME/.local/bin/macbunker"
APP="$HOME/Applications/macbunker.app"
KEYCHAIN_SERVICE="macbunker"
LABEL="ai.bytebunkerlabs.macbunker"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

# Scheduled runs: the launchd job ticks every 30 minutes with MACBUNKER_SCHEDULED=1 and this decides
# whether today's backup is due (at/after the configured time, once per day). Deciding here, from a
# local marker file, keeps the tick free of protected file access and makes the schedule immune to
# launchd's calendar quirks (it only rereads the time zone at boot) and to the Mac being asleep at
# the scheduled minute: the first tick after wake runs it.
SCHED_MARKER="$LOCAL/last-backup-date"
if [ "${1:-}" = backup ] && [ "${MACBUNKER_SCHEDULED:-0}" = 1 ]; then
  _now=$((10#$(date '+%H%M')))
  _sched_log="$LOGDIR/scheduler.log"
  mkdir -p "$LOGDIR" 2>/dev/null
  [ -f "$_sched_log" ] && [ "$(stat -f %z "$_sched_log" 2>/dev/null || echo 0)" -gt 200000 ] && : > "$_sched_log"
  if [ -f "$SCHED_MARKER" ] && [ "$(cat "$SCHED_MARKER" 2>/dev/null)" = "$(date '+%Y-%m-%d')" ]; then
    printf '%s tick: already backed up today\n' "$(date '+%Y-%m-%d %H:%M:%S')" >> "$_sched_log"; exit 0
  fi
  # the scheduled time is read from the config below; peek at it here without sourcing the whole file
  _h="$(sed -n 's/^MACBUNKER_SCHEDULE_HOUR=\([0-9]*\).*/\1/p' "$LOCAL/macbunker.conf" 2>/dev/null | tail -n 1)"
  _m="$(sed -n 's/^MACBUNKER_SCHEDULE_MINUTE=\([0-9]*\).*/\1/p' "$LOCAL/macbunker.conf" 2>/dev/null | tail -n 1)"
  _due=$(( 10#${_h:-13} * 100 + 10#${_m:-30} ))
  if [ "$_now" -lt "$_due" ]; then
    printf '%s tick: not due yet (runs at %02d:%02d)\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$((_due / 100))" "$((_due % 100))" >> "$_sched_log"; exit 0
  fi
  printf '%s tick: due, starting backup\n' "$(date '+%Y-%m-%d %H:%M:%S')" >> "$_sched_log"
fi
# Unattended runs: record the moment the script starts, before any protected file is touched,
# so a run that stalls on a permission dialog can be told apart from one that started late.
if [ "${1:-}" = backup ] && [ ! -t 1 ]; then
  printf '%s [macbunker] launcher start (pid %s, scheduled=%s)\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$$" "${MACBUNKER_SCHEDULED:-0}"
fi

# Root = where the installed toolkit and the snapshots live.
#   MACBUNKER_ROOT env > a snapshot's toolkit/ copy > the folder this script is installed in > iCloud default
if [ -n "${MACBUNKER_ROOT:-}" ]; then
  ROOT="$MACBUNKER_ROOT"
elif [ "$(basename "$SCRIPT_DIR")" = "toolkit" ] && [ -d "$SCRIPT_DIR/../../../snapshots" ]; then
  ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
elif [ -d "$SCRIPT_DIR/snapshots" ] && [ -f "$SCRIPT_DIR/include.txt" ]; then
  ROOT="$SCRIPT_DIR"
else
  ROOT="$ICLOUD/mac-backups"
fi
SNAPDIR="$ROOT/snapshots"

readable() { cat "$1" >/dev/null 2>&1; }   # TCC denies open(), not stat(); so really try to read

# Config files: installed copy > local mirror > the defaults shipped next to this script (a git checkout).
pick_file() {
  local d
  for d in "$ROOT" "$LOCAL" "$SCRIPT_DIR"; do
    if readable "$d/$1"; then printf '%s' "$d/$1"; return 0; fi
  done
  printf '%s' "$ROOT/$1"
}
CONF="$(pick_file macbunker.conf)"
INCLUDE_FILE="$(pick_file include.txt)"
EXCLUDE_FILE="$(pick_file exclude.txt)"
DEFAULTS_FILE="$(pick_file defaults-restore.txt)"
MIRROR_EXCLUDE_FILE="$(pick_file mirror-exclude.txt)"

# Defaults; override in macbunker.conf
MACBUNKER_RETENTION=14
MACBUNKER_EXTRA_DESTS=""
MACBUNKER_EXTRA_RETENTION=""    # snapshots kept on each extra destination; empty = same as MACBUNKER_RETENTION
MACBUNKER_EVICT_OLDER=0         # 1 = snapshots older than the newest stay in iCloud only (frees this disk)
MACBUNKER_MIRROR_DEST=""        # folder on an external disk for the full home mirror; empty = no mirror
MACBUNKER_MIRROR_SIZE=""        # ceiling for the mirror image, e.g. 1500g; empty = 80% of that disk
MACBUNKER_MIRROR_HYDRATE=1      # also fetch files iCloud has evicted from this Mac (download, copy, evict again)
MACBUNKER_MIRROR_JOBS=6         # parallel iCloud downloads while doing so
MACBUNKER_MIRROR_EXTRA_PATHS="/private/tmp/claude-$(id -u)"   # folders outside ~ to mirror as well (colon-separated); default: Claude Code's temp folder
MACBUNKER_REPO_ROOTS="$HOME/Documents:$HOME/Projects:$HOME/dev:$HOME/Desktop"
MACBUNKER_REPO_DEPTH=4
MACBUNKER_SCAN_HOME=1   # also search every top-level folder of ~ (not Library/media/hidden) for repos and Claude files
MACBUNKER_REPO_SKIP=""
MACBUNKER_MAX_BUNDLE_MB=1024
MACBUNKER_MAX_PATCH_MB=200
MACBUNKER_REPO_OWNERS=""
MACBUNKER_SCHEDULE_HOUR=13
MACBUNKER_SCHEDULE_MINUTE=30
MACBUNKER_PBKDF2_ITER=200000
# shellcheck disable=SC1090
readable "$CONF" && . "$CONF"

LOGFILE=""
DRY=0
PASS=""
CLEANUP_DIR=""

# ── helpers ──────────────────────────────────────────────────────────────────
log()  { printf '%s [macbunker] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "${LOGFILE:-/dev/null}"; }
warn() { printf '%s [macbunker] WARN: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "${LOGFILE:-/dev/null}" >&2; }
die()  { warn "$*"; notify "$*"; exit 1; }
run()  { if [ "$DRY" = 1 ]; then log "[dry-run] $*"; else "$@"; fi; }
# Nobody reads the log of an unattended run, so a failure there also goes to Notification Center.
notify() {
  [ -t 2 ] && return 0
  osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "macbunker failed"' -e 'end run' "$1" >/dev/null 2>&1 || true
}
# Replace a file only with a complete copy. cp truncates the destination before it reads the source, and
# reading a file iCloud has evicted fails for a launchd job ("Resource deadlock avoided"): a plain cp then
# leaves a 0-byte file behind. When that file is the script the schedule runs, every later run does nothing
# and exits 0.
safe_cp() { # src dst
  local tmp="$2.new.$$"
  if cp "$1" "$tmp" 2>/dev/null && [ -s "$tmp" ] && [ "$(stat -f %z "$tmp" 2>/dev/null)" = "$(stat -f %z "$1" 2>/dev/null)" ]; then
    mv -f "$tmp" "$2"
  else
    rm -f "$tmp"
    return 1
  fi
}
is_mountpoint() { [ -d "$1" ] && [ "$(stat -f %d "$1" 2>/dev/null)" != "$(stat -f %d "$1/.." 2>/dev/null)" ]; }
free_kb() { df -k "$1" 2>/dev/null | awk 'NR == 2 { print $4 }'; }
hsize() { du -sh "$1" 2>/dev/null | cut -f1; }
# Apparent size in bytes of every regular file under a dir. Used instead of du for copy checks: APFS keeps
# speculative preallocation on a freshly streamed file for a while, so du of a just-built snapshot is a few
# percent larger than du of its copy, which made every new snapshot fail its publish check until next day.
tree_bytes() { find "$1" -type f -exec stat -f %z {} + 2>/dev/null | awk '{s+=$1} END {printf "%.0f\n", s}'; }
uid()  { id -u; }

root_readable() { readable "$ROOT/include.txt"; }
root_writable() {
  local probe="$SNAPDIR/.probe.$$"
  mkdir -p "$SNAPDIR" 2>/dev/null || return 1
  ( : > "$probe" ) 2>/dev/null || return 1
  rm -f "$probe" 2>/dev/null
  return 0
}

get_passphrase() {
  if [ -n "${MACBUNKER_PASSPHRASE:-}" ]; then printf '%s' "$MACBUNKER_PASSPHRASE"; return 0; fi
  local p
  if p="$(security find-generic-password -a "$USER" -s "$KEYCHAIN_SERVICE" -w 2>/dev/null)" && [ -n "$p" ]; then
    printf '%s' "$p"; return 0
  fi
  if [ -t 0 ]; then
    read -r -s -p "macbunker passphrase: " p </dev/tty; echo >&2
    [ -n "$p" ] || die "empty passphrase"
    printf '%s' "$p"; return 0
  fi
  die "no passphrase available: run 'macbunker set-passphrase' (or set MACBUNKER_PASSPHRASE)"
}

encrypt_file() { # plain enc
  openssl enc -aes-256-cbc -md sha256 -pbkdf2 -iter "$MACBUNKER_PBKDF2_ITER" -salt \
    -pass fd:3 -in "$1" -out "$2" 3<<<"$PASS"
}
decrypt_file() { # enc plain
  openssl enc -d -aes-256-cbc -md sha256 -pbkdf2 -iter "$MACBUNKER_PBKDF2_ITER" \
    -pass fd:3 -in "$1" -out "$2" 3<<<"$PASS"
}
seal() { # plain enc shafile  (writes checksum of plaintext, encrypts, deletes plaintext)
  (cd "$(dirname "$1")" && shasum -a 256 "$(basename "$1")") > "$3"
  encrypt_file "$1" "$2"
  rm -f "$1"
}
unseal() { # enc shafile plain
  decrypt_file "$1" "$3" 2>/dev/null || die "decrypt failed for $(basename "$1") — wrong passphrase?"
  local expect actual
  expect="$(cut -d' ' -f1 "$2")"
  actual="$(shasum -a 256 "$3" | cut -d' ' -f1)"
  [ "$expect" = "$actual" ] || die "checksum mismatch for $(basename "$1") — snapshot is damaged or not fully synced"
  log "decrypted and verified $(basename "$1") ($(hsize "$3"))"
}

# Make sure iCloud has actually downloaded everything under a directory (evicted files show as .name.icloud).
ensure_downloaded() {
  local dir="$1" tries=0 n ph logical
  case "$dir" in "$ICLOUD"*) ;; *) return 0 ;; esac
  command -v brctl >/dev/null 2>&1 || return 0
  while :; do
    n="$(find "$dir" -name '.*.icloud' 2>/dev/null | wc -l | tr -d ' ')"
    [ "$n" -eq 0 ] && return 0
    find "$dir" -name '.*.icloud' 2>/dev/null | while IFS= read -r ph; do
      logical="$(dirname "$ph")/$(basename "$ph" .icloud | sed 's/^\.//')"
      brctl download "$logical" >/dev/null 2>&1 || true
    done
    tries=$((tries + 1))
    [ "$tries" -gt 120 ] && die "iCloud still has $n undownloaded file(s) under $dir after 10 minutes"
    [ $((tries % 6)) -eq 1 ] && log "waiting for iCloud to download $n file(s) under $(basename "$dir") ..."
    sleep 5
  done
}

latest_snapshot() { ls -1 "$SNAPDIR" 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}$' | sort | tail -n 1; }

# Copy the toolkit into the always-readable local mirror and ~/.local/bin (only when the installed copy is readable).
mirror_toolkit() {
  root_readable || return 0
  mkdir -p "$LOCAL" "$(dirname "$LAUNCHER")"
  local f next="$LOCAL/macbunker.sh.next"
  for f in macbunker.conf include.txt exclude.txt mirror-exclude.txt defaults-restore.txt README.md GUIDE.md; do
    [ -f "$ROOT/$f" ] || continue
    safe_cp "$ROOT/$f" "$LOCAL/$f" || warn "could not read $ROOT/$f (evicted by iCloud?); keeping the local copy"
  done
  # The script the schedule runs is only ever replaced by a complete copy that parses.
  if [ -f "$ROOT/macbunker.sh" ] && safe_cp "$ROOT/macbunker.sh" "$next" && bash -n "$next" 2>/dev/null; then
    chmod +x "$next" && mv -f "$next" "$LOCAL/macbunker.sh"
  else
    rm -f "$next"
    warn "could not read $ROOT/macbunker.sh (evicted by iCloud?); keeping the local copy"
  fi
  if [ -s "$LOCAL/macbunker.sh" ]; then
    safe_cp "$LOCAL/macbunker.sh" "$LAUNCHER" && chmod +x "$LAUNCHER" || true
  fi
}

# Double-click in Finder on a new Mac: opens Terminal and runs the full restore from that folder.
write_restore_command() { # dir
  cat > "$1/RESTORE-ON-NEW-MAC.command" <<'EOF'
#!/bin/bash
# macbunker: restore this Mac from the newest snapshot in this folder. Safe to run again.
# Shows the plan and asks before changing anything; replaced files go to ~/macbunker-restore-<time>/replaced/.
cd "$(dirname "$0")" || exit 1
echo "Restoring from: $(pwd)"
echo "Close Claude Code / Codex sessions first; this replaces their state folders."
echo
/bin/bash ./macbunker.sh restore --repos mine "$@"
echo
read -r -p "Done. Press Return to close." _
EOF
  chmod +x "$1/RESTORE-ON-NEW-MAC.command"
}

# Move finished local snapshots into the root (atomic per snapshot: copy to a temp name, then rename).
publish_pending() {
  local s tmp
  [ -d "$LOCAL_SNAPS" ] || return 0
  ls -1 "$LOCAL_SNAPS" 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}$' | sort | while IFS= read -r s; do
    [ -f "$LOCAL_SNAPS/$s/.complete" ] || continue
    if [ -d "$SNAPDIR/$s" ]; then rm -rf "$LOCAL_SNAPS/$s"; continue; fi
    if ! root_writable; then
      warn "$ROOT is not writable from this process; snapshot $s stays in $LOCAL_SNAPS until 'macbunker publish' runs from Terminal"
      return 0
    fi
    # Same volume (the usual case, iCloud Drive lives in ~/Library): a rename is atomic and needs no second
    # copy of a multi-GB snapshot on a disk that may be nearly full.
    if [ "$(stat -f %d "$LOCAL_SNAPS/$s" 2>/dev/null)" = "$(stat -f %d "$SNAPDIR" 2>/dev/null)" ] \
       && mv "$LOCAL_SNAPS/$s" "$SNAPDIR/$s" 2>>"${LOGFILE:-/dev/null}"; then
      log "published snapshot $s to $(printf '%s' "$SNAPDIR" | sed "s|$HOME|~|") ($(hsize "$SNAPDIR/$s"))"
      continue
    fi
    tmp="$SNAPDIR/.incoming-$s"
    rm -rf "$tmp"
    if cp -R "$LOCAL_SNAPS/$s" "$tmp" 2>>"${LOGFILE:-/dev/null}" \
       && [ "$(tree_bytes "$tmp")" = "$(tree_bytes "$LOCAL_SNAPS/$s")" ] \
       && mv "$tmp" "$SNAPDIR/$s"; then
      rm -rf "$LOCAL_SNAPS/$s"
      log "published snapshot $s to $(printf '%s' "$SNAPDIR" | sed "s|$HOME|~|") ($(hsize "$SNAPDIR/$s"))"
    else
      rm -rf "$tmp"
      warn "could not publish $s; kept locally in $LOCAL_SNAPS"
    fi
  done || true
}

pending_count() { ls -1 "$LOCAL_SNAPS" 2>/dev/null | grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}$' || true; }

# ── backup pieces ────────────────────────────────────────────────────────────
write_manifest() { # file snapname
  {
    echo "macbunker $VERSION snapshot $2"
    echo "created:   $(date)"
    echo "host:      $(scutil --get ComputerName 2>/dev/null || hostname)"
    echo "user:      $USER   home: $HOME"
    echo "macos:     $(sw_vers -productVersion) build $(sw_vers -buildVersion)   arch: $(uname -m)"
    echo "hardware:  $(system_profiler SPHardwareDataType 2>/dev/null | grep -E 'Model Name|Model Identifier|Chip|Memory|Serial' | sed 's/^ *//' | tr '\n' ';')"
    echo "claude:    $(claude --version 2>/dev/null | head -n 1 || echo none)"
    echo "homebrew:  $(brew --version 2>/dev/null | head -n 1 || echo none)"
    echo "shell:     $SHELL"
    echo
    echo "contents:"
    echo "  home.tar.gz.enc   encrypted tar of every path in include.txt (minus exclude.txt), plus _macbunker/defaults/*.plist and metadata"
    echo "  repos.tar.gz.enc  encrypted git bundles / patches / .env files for repos listed in repos.tsv"
    echo "  Brewfile, apps.txt, repos.tsv, manifest.txt   plaintext inventories"
    echo "  toolkit/          copy of macbunker.sh and its config as of this snapshot"
    echo
    echo "restore on a fresh Mac:  bash \"$ROOT/macbunker.sh\" restore --snapshot $2 --repos mine"
  } > "$1"
}

dump_brew() { # Brewfile
  if command -v brew >/dev/null 2>&1; then
    local args="--force --taps --formulae --casks --vscode --uv --npm"
    command -v mas >/dev/null 2>&1 && args="$args --mas"
    # shellcheck disable=SC2086
    brew bundle dump $args --file="$1" >>"${LOGFILE:-/dev/null}" 2>&1 || warn "brew bundle dump failed (see log)"
  else
    warn "Homebrew not installed; no Brewfile written"
  fi
}

# Export preference domains WITHOUT touching sandboxed apps: their preferences live in
# ~/Library/Containers, and reading those is what macOS calls "accessing data from other apps",
# a permission it re-asks for on every unattended run. Only domains backed by a plain plist in
# ~/Library/Preferences are exported; media/mail/browser domains are skipped as well (they trigger
# media-library prompts and are useless on another Mac anyway).
export_defaults() { # dir
  mkdir -p "$1"
  local d
  # Enumerate plain plists directly: 'defaults domains' scans app containers too, which is itself a
  # protected read.
  ls "$HOME/Library/Preferences" 2>/dev/null | sed -n 's/\.plist$//p' | while IFS= read -r d; do
    [ -n "$d" ] || continue
    case "$d" in .GlobalPreferences* | ByHost) continue ;; esac
    [ -d "$HOME/Library/Containers/$d" ] && continue
    [ -d "$HOME/Library/Group Containers/$d" ] && continue
    case "$d" in
      group.* | com.apple.Music* | com.apple.iTunes* | com.apple.itunes* | com.apple.amp.* | com.apple.Photos* | com.apple.photos* | \
      com.apple.mail* | com.apple.icloudmailagent | com.apple.MobileSMS* | com.apple.Safari* | com.apple.TV | com.apple.podcasts* | com.apple.news*)
        continue ;;
    esac
    defaults export "$d" "$1/$d.plist" 2>/dev/null || true
  done
  defaults export NSGlobalDomain "$1/NSGlobalDomain.plist" 2>/dev/null || true
  log "exported $(ls "$1" | wc -l | tr -d ' ') preference domains (sandboxed apps' domains skipped: macOS protects their data)"
}

expand_includes() { # outfile   (paths relative to $HOME; globs allowed on lines without spaces)
  local out="$1" line p
  : > "$out"
  readable "$INCLUDE_FILE" || die "cannot read include list ($INCLUDE_FILE)"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '' | '#'*) continue ;; esac
    case "$line" in
      *[\*\?\[]*)
        # shellcheck disable=SC2086
        (cd "$HOME" && for p in $line; do [ -e "$p" ] || [ -L "$p" ] && printf '%s\n' "$p"; done) >> "$out" ;;
      *)
        if [ -e "$HOME/$line" ] || [ -L "$HOME/$line" ]; then printf '%s\n' "$line" >> "$out"; fi ;;
    esac
  done < "$INCLUDE_FILE"
}

# What existed in ~ but is not in the archive (model weights, VMs, toolchains, iCloud-synced folders), so a new
# Mac can be checked against it: names only, two levels deep, no sizes (du over hundreds of GB is too slow).
write_home_inventory() { # out
  local d
  {
    echo "# ~ on $(scutil --get ComputerName 2>/dev/null || hostname) at $(date '+%Y-%m-%d %H:%M')"
    ls -la "$HOME"
    for d in "$HOME"/* "$HOME"/.[!.]*; do
      [ -d "$d" ] && [ ! -L "$d" ] || continue
      case "${d#$HOME/}" in Library | .Trash | .cache | .npm) continue ;; esac
      echo; echo "## ~/${d#$HOME/}"
      ls -A "$d" 2>/dev/null | head -n 200 | while IFS= read -r e; do
        printf '%s\n' "$e"
        [ -d "$d/$e" ] && [ ! -L "$d/$e" ] && ls -A "$d/$e" 2>/dev/null | head -n 50 | sed 's/^/    /'
      done
    done
  } > "$1" 2>/dev/null || true
}

# tar | gzip | encrypt in one stream, straight into the snapshot: nothing uncompressed or unencrypted is
# ever written, so a snapshot needs only its own size in free space (it used to need about three times that).
build_home_archive() { # stage listfile out.enc shafile
  local stage="$1" list="$2" out="$3" sha="$4" line shapid
  local -a EX rc
  EX=(--exclude .DS_Store)
  if readable "$EXCLUDE_FILE"; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in '' | '#'*) continue ;; esac
      EX+=(--exclude "$line")
    done < "$EXCLUDE_FILE"
  fi
  # bsdtar reads "-C" and a directory on the next line of a -T list as a change of directory, which puts
  # _macbunker/ (metadata staged outside ~) into the same archive without a second pass.
  { cat "$list"; printf '%s\n' "-C" "$stage" "_macbunker"; } > "$stage/tar-list.txt"
  log "archiving $(wc -l < "$list" | tr -d ' ') home paths"
  mkfifo "$stage/sha.fifo"
  ( shasum -a 256 < "$stage/sha.fifo" | cut -d' ' -f1 > "$stage/sha.out" ) &
  shapid=$!
  # ACLs/flags are deliberately not archived: macOS puts "deny delete" ACLs on ~/Library folders, which
  # would make the restored/staged copies undeletable.
  set +e
  tar -cf - --no-acls --no-fflags --no-mac-metadata "${EX[@]}" -C "$HOME" -T "$stage/tar-list.txt" 2>>"${LOGFILE:-/dev/null}" \
    | gzip \
    | tee "$stage/sha.fifo" \
    | openssl enc -aes-256-cbc -md sha256 -pbkdf2 -iter "$MACBUNKER_PBKDF2_ITER" -salt -pass fd:3 -out "$out" 3<<<"$PASS"
  rc=("${PIPESTATUS[@]}")
  wait "$shapid"
  set -e
  rm -f "$stage/sha.fifo"
  [ "${rc[1]}" = 0 ] && [ "${rc[2]}" = 0 ] && [ "${rc[3]}" = 0 ] && [ -s "$out" ] && [ -s "$stage/sha.out" ] \
    || die "building the home archive failed (gzip ${rc[1]}, tee ${rc[2]}, openssl ${rc[3]}); is the disk full?"
  [ "${rc[0]}" = 0 ] || warn "tar reported warnings (see log)"
  printf '%s  %s\n' "$(cat "$stage/sha.out")" "home.tar.gz" > "$sha"
}

repo_is_mine() { # remote bundle
  local o
  # No remote means local-only work (including a 'git init' with no commits yet, which cannot be bundled)
  [ "$1" = "-" ] && return 0
  for o in $MACBUNKER_REPO_OWNERS; do
    case "$1" in *"/$o/"* | *":$o/"*) return 0 ;; esac
  done
  return 1
}

scan_one_repo() { # repo tsv outdir
  local repo="$1" tsv="$2" out="$3"
  local rel slug remote branch dirty unpushed stashes gitkb bundle=no patch=no secrets=no note=""
  rel="${repo#$HOME/}"
  slug="$(printf '%s' "$rel" | tr '/ ' '__')"

  local skip=0 s oldifs="$IFS"
  IFS=':'
  for s in $MACBUNKER_REPO_SKIP; do [ "$s" = "$rel" ] && skip=1; done
  IFS="$oldifs"
  if [ "$skip" = 1 ]; then
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$rel" "-" "?" "?" "?" "?" no no no "skipped: listed in MACBUNKER_REPO_SKIP" >> "$tsv"
    return 0
  fi

  if [ -n "$(find "$repo" -maxdepth 3 -name '.*.icloud' 2>/dev/null | head -n 1)" ]; then
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$rel" "-" "?" "?" "?" "?" no no no "skipped: files evicted from iCloud" >> "$tsv"
    return 0
  fi

  remote="$(git -C "$repo" remote get-url origin 2>/dev/null || true)"
  if [ -z "$remote" ]; then
    local first
    first="$(git -C "$repo" remote 2>/dev/null | head -n 1 || true)"
    [ -n "$first" ] && remote="$(git -C "$repo" remote get-url "$first" 2>/dev/null || true)"
  fi
  branch="$(git -C "$repo" symbolic-ref --short -q HEAD 2>/dev/null || git -C "$repo" rev-parse --short HEAD 2>/dev/null || echo '?')"
  # trustctime=false: fetching an iCloud-evicted file and evicting it again (the mirror does this) moves the
  # file's change time. Git would then re-read every such file to be sure, downloading them one at a time.
  dirty="$(git -c core.trustctime=false -C "$repo" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
  unpushed="$(git -C "$repo" log --branches --not --remotes --oneline 2>/dev/null | wc -l | tr -d ' ')"
  stashes="$(git -C "$repo" stash list 2>/dev/null | wc -l | tr -d ' ')"
  gitkb="$(du -sk "$repo/.git" 2>/dev/null | cut -f1)"; [ -n "$gitkb" ] || gitkb=0

  # Full history bundle when the remote can't reproduce it (no remote, unpushed commits, or stashes)
  if [ -z "$remote" ] || [ "$unpushed" -gt 0 ] || [ "$stashes" -gt 0 ]; then
    if [ "$gitkb" -le $((MACBUNKER_MAX_BUNDLE_MB * 1024)) ]; then
      if git -C "$repo" bundle create "$out/$slug.bundle" --all >/dev/null 2>&1; then bundle=yes
      else note="${note}bundle failed; "; rm -f "$out/$slug.bundle"; fi
    else
      note="${note}bundle skipped (.git is $((gitkb / 1024)) MB, cap ${MACBUNKER_MAX_BUNDLE_MB}); "
    fi
  fi

  # Uncommitted work: tracked diff + untracked (non-ignored) files
  if [ "$dirty" -gt 0 ]; then
    if git -c core.trustctime=false -C "$repo" diff --binary HEAD > "$out/$slug.patch" 2>/dev/null && [ -s "$out/$slug.patch" ]; then
      if [ "$(du -sk "$out/$slug.patch" | cut -f1)" -le $((MACBUNKER_MAX_PATCH_MB * 1024)) ]; then patch=yes
      else rm -f "$out/$slug.patch"; note="${note}patch too large; "; fi
    else
      rm -f "$out/$slug.patch"
    fi
    # Untracked files are only captured for your own repos; in third-party clones they are almost always
    # build output or downloaded tooling. Size is measured recursively from inside the repo, because an
    # untracked entry can be a whole nested checkout.
    local ucount ukb
    ucount="$(git -C "$repo" ls-files --others --exclude-standard 2>/dev/null | wc -l | tr -d ' ')"
    if [ "$ucount" -gt 0 ]; then
      if repo_is_mine "${remote:--}" "$bundle"; then
        ukb="$(cd "$repo" && git ls-files --others --exclude-standard -z 2>/dev/null | xargs -0 du -sk 2>/dev/null | awk '{s+=$1} END {print s+0}')"
        [ -n "$ukb" ] || ukb=0
        if [ "$ukb" -le $((MACBUNKER_MAX_PATCH_MB * 1024)) ]; then
          git -C "$repo" ls-files --others --exclude-standard -z 2>/dev/null \
            | tar -czf "$out/$slug.untracked.tgz" -C "$repo" --null -T - 2>/dev/null && patch=yes
        else
          note="${note}untracked files skipped ($ucount files, $((ukb / 1024)) MB > cap ${MACBUNKER_MAX_PATCH_MB}); "
        fi
      else
        note="${note}$ucount untracked file(s) not captured (third-party repo); "
      fi
    fi
  fi

  # gitignored secrets (.env and friends) that no remote will ever have
  local sfiles
  sfiles="$(cd "$repo" && find . -maxdepth 3 -type f \( -name .env -o -name '.env.*' -o -name '*.env' -o -name 'secrets.*' -o -name '*.secret' \) \
            -not -path '*/node_modules/*' -not -path '*/.venv/*' 2>/dev/null || true)"
  if [ -n "$sfiles" ]; then
    printf '%s\n' "$sfiles" | tar -czf "$out/$slug.secrets.tgz" -C "$repo" -T - 2>/dev/null && secrets=yes
  fi

  [ -n "$remote" ] || remote="-"
  [ -n "$note" ] || note="-"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$rel" "$remote" "$branch" "$dirty" "$unpushed" "$stashes" "$bundle" "$patch" "$secrets" "$note" >> "$tsv"
}

# Folders to search for repos and project Claude files: MACBUNKER_REPO_ROOTS, plus (MACBUNKER_SCAN_HOME=1)
# every other top-level folder in ~, so a checkout dropped at ~/foo or ~/work/foo is never silently missed.
search_roots() {
  local d
  printf '%s\n' "$MACBUNKER_REPO_ROOTS" | tr ':' '\n'
  [ "${MACBUNKER_SCAN_HOME:-1}" = 1 ] || return 0
  for d in "$HOME"/*; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    case "${d#$HOME/}" in Library | Applications | Movies | Music | Pictures | Public | Downloads | node_modules) continue ;; esac
    case ":$MACBUNKER_REPO_ROOTS:" in *":$d:"*) continue ;; esac
    printf '%s\n' "$d"
  done
}

scan_repos() { # tsv outdir
  local tsv="$1" out="$2" root gitdir n
  mkdir -p "$out"
  printf 'path\tremote\tbranch\tdirty_files\tunpushed_commits\tstashes\tbundle\tpatch\tsecrets\tnote\n' > "$tsv"
  search_roots | while IFS= read -r root; do
    [ -d "$root" ] || continue
    find "$root" -maxdepth "$MACBUNKER_REPO_DEPTH" -type d -name .git \
      -not -path '*/node_modules/*' -not -path '*/.venv/*' -not -path '*/Library/*' 2>/dev/null
  done | sort -u > "$out/.gitdirs"
  n="$(wc -l < "$out/.gitdirs" | tr -d ' ')"
  log "scanning $n git repos under $(search_roots | sed "s|^$HOME|~|" | tr '\n' ' ')"
  while IFS= read -r gitdir; do
    [ -n "$gitdir" ] || continue
    scan_one_repo "${gitdir%/.git}" "$tsv" "$out" || warn "repo scan failed: $gitdir"
  done < "$out/.gitdirs"
  rm -f "$out/.gitdirs"
  log "repos needing bundles/patches: $(ls "$out" 2>/dev/null | wc -l | tr -d ' ') artifact(s), $(hsize "$out")"
}

# Project-level AI tool files under the repo roots: <project>/.claude/* (settings.local.json, skills,
# agents, commands, hooks), CLAUDE.md, CLAUDE.local.md, .mcp.json, and the same for Gemini / Antigravity
# (.gemini/, .antigravity/, GEMINI.md), Codex (.codex/, AGENTS.md), .agents/ and Cursor. Many are gitignored
# or live in folders that are not git repos, so the repo scan alone never captures them. Taken whole
# (tracked or not): tiny. The archive keeps its original name so older snapshots still restore.
archive_claude_project_files() { # out.tgz
  local out="$1" root list n got
  list="$(mktemp "${TMPDIR:-/tmp}/macbunker-cp.XXXXXX")"
  search_roots | while IFS= read -r root; do
    [ -d "$root" ] || continue
    case "$root" in "$HOME"/*) ;; *) continue ;; esac   # restored relative to $HOME
    find "$root" -maxdepth $((MACBUNKER_REPO_DEPTH + 3)) \
      \( -name node_modules -o -name .venv -o -name .git -o -name Library -o -path '*/.claude/worktrees' \) -prune -o \
      -type f \( -path '*/.claude/*' -o -name CLAUDE.md -o -name CLAUDE.local.md -o -name .mcp.json \
        -o -path '*/.gemini/*' -o -name GEMINI.md -o -name .geminiignore -o -path '*/.antigravity/*' \
        -o -name AGENTS.md -o -path '*/.agents/*' -o -path '*/.agent/*' -o -path '*/.codex/*' \
        -o -path '*/.cursor/*' -o -name .cursorrules \) \
      ! -name '*.lock' ! -name '.DS_Store' -print 2>/dev/null
  done | sed "s|^$HOME/||" | sort -u > "$list"
  n="$(wc -l < "$list" | tr -d ' ')"
  if [ "$n" -gt 0 ]; then
    # tar exits non-zero when it cannot read some files (iCloud-evicted ones under ~/Documents in a launchd
    # job, for example) but still writes everything else: keep that instead of discarding the whole archive.
    tar -czf "$out" -C "$HOME" -T "$list" 2>>"${LOGFILE:-/dev/null}" || true
    got="$(tar -tzf "$out" 2>/dev/null | grep -vc '/$' || true)"
    if [ "${got:-0}" -gt 0 ]; then
      log "project AI files (.claude/ .gemini/ .antigravity/ .codex/, CLAUDE.md GEMINI.md AGENTS.md, .mcp.json): $got file(s), $(hsize "$out")"
      [ "$got" -ge "$n" ] || warn "$((n - got)) of $n project AI files could not be read (see log)"
    else
      rm -f "$out"
      warn "could not archive project AI files"
    fi
  fi
  rm -f "$list"
}

prune_snapshots() {
  local old
  ls -1 "$SNAPDIR" 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}$' | sort -r | tail -n +$((MACBUNKER_RETENTION + 1)) | while IFS= read -r old; do
    log "pruning old snapshot $old"
    rm -rf "$SNAPDIR/$old"
  done || true
  # local pending snapshots are capped too, so a long outage cannot fill the disk
  ls -1 "$LOCAL_SNAPS" 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}$' | sort -r | tail -n +$((MACBUNKER_RETENTION + 1)) | while IFS= read -r old; do
    rm -rf "$LOCAL_SNAPS/$old"
  done || true
  find "$LOGDIR" -name '*.log' -mtime +60 -delete 2>/dev/null || true
}

# Older snapshots in iCloud Drive give their space on this disk back: they stay in iCloud and come down again
# when something reads them; the newest stays local. brctl only evicts what has finished uploading, so this
# is tried on every run. Left to itself, a nearly full disk makes macOS evict files of its own choosing,
# which is how this toolkit's own script once went missing.
evict_older_snapshots() {
  local newest s f
  [ "${MACBUNKER_EVICT_OLDER:-0}" = 1 ] || return 0
  case "$SNAPDIR" in "$ICLOUD"/*) ;; *) return 0 ;; esac
  command -v brctl >/dev/null 2>&1 || return 0
  newest="$(latest_snapshot)"
  ls -1 "$SNAPDIR" 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}$' | while IFS= read -r s; do
    [ "$s" = "$newest" ] && continue
    find "$SNAPDIR/$s" -type f -name '*.enc' ! -flags +dataless -print 2>/dev/null | while IFS= read -r f; do
      brctl evict "$f" >/dev/null 2>&1 && log "freed $s/$(basename "$f") on this disk (it stays in iCloud)" || true
    done
  done || true
}

# Where the newest complete snapshot can be read without a download: still local, or in the root and not
# evicted by iCloud.
newest_readable_snapshot() {
  local s
  s="$(ls -1 "$LOCAL_SNAPS" 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}$' | sort | tail -n 1)"
  if [ -n "$s" ] && [ -f "$LOCAL_SNAPS/$s/.complete" ]; then printf '%s' "$LOCAL_SNAPS/$s"; return 0; fi
  s="$(latest_snapshot)"
  [ -n "$s" ] && [ -f "$SNAPDIR/$s/.complete" ] || return 0
  [ -z "$(find "$SNAPDIR/$s" -type f -flags +dataless 2>/dev/null | head -n 1)" ] || return 0
  printf '%s' "$SNAPDIR/$s"
}

# Each extra destination (an external SSD, another cloud folder) is a second, self-contained root: the newest
# snapshot is copied there, compared byte for byte, and joined by the toolkit, so that folder alone restores
# a new Mac. A destination whose folder is missing is a disk that is not plugged in: it gets the then-newest
# snapshot on the first backup or 'macbunker publish' after it is back.
# Runs before publish_pending, while the new snapshot is still on the local disk.
sync_extra_dests() {
  local d src s tmp f old keep="${MACBUNKER_EXTRA_RETENTION:-$MACBUNKER_RETENTION}"
  [ -n "$MACBUNKER_EXTRA_DESTS" ] || return 0
  src="$(newest_readable_snapshot)"
  printf '%s\n' "$MACBUNKER_EXTRA_DESTS" | tr ':' '\n' | while IFS= read -r d; do
    [ -n "$d" ] || continue
    if [ ! -d "$d" ]; then warn "extra destination not mounted, skipped: $d"; continue; fi
    if ! mkdir -p "$d/snapshots" 2>/dev/null || ! ( : > "$d/snapshots/.probe.$$" ) 2>/dev/null; then
      warn "extra destination is not writable from this process (grant $APP Full Disk Access, or run 'macbunker publish' from Terminal): $d"
      continue
    fi
    rm -f "$d/snapshots/.probe.$$"
    for f in macbunker.sh macbunker.conf include.txt exclude.txt mirror-exclude.txt defaults-restore.txt README.md GUIDE.md; do
      [ -s "$LOCAL/$f" ] && safe_cp "$LOCAL/$f" "$d/$f" || true
    done
    chmod +x "$d/macbunker.sh" 2>/dev/null || true
    write_restore_command "$d" 2>/dev/null || true
    if [ -z "$src" ]; then
      warn "no snapshot on this disk to copy to $d (the newest one is evicted by iCloud; the next backup will be copied)"
    else
      s="$(basename "$src")"
      if [ ! -d "$d/snapshots/$s" ]; then
        tmp="$d/snapshots/.incoming-$s"
        rm -rf "$tmp"
        if cp -R "$src" "$tmp" 2>>"${LOGFILE:-/dev/null}" \
           && [ "$(tree_bytes "$tmp")" = "$(tree_bytes "$src")" ] \
           && (cd "$src" && find . -type f -print) | while IFS= read -r f; do cmp -s "$src/$f" "$tmp/$f" || exit 1; done \
           && mv "$tmp" "$d/snapshots/$s"; then
          log "copied snapshot $s to $d and verified it byte for byte ($(hsize "$d/snapshots/$s"))"
        else
          rm -rf "$tmp"
          warn "could not copy snapshot $s to $d"
        fi
      fi
    fi
    ls -1 "$d/snapshots" 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}$' | sort -r | tail -n +$((keep + 1)) | while IFS= read -r old; do
      log "pruning old snapshot $old from $d"
      rm -rf "$d/snapshots/$old"
    done || true
  done || true
}

cmd_backup() {
  local ts snap stage f src mirror=1
  while [ $# -gt 0 ]; do
    case "$1" in
      --no-mirror) mirror=0; shift ;;
      *) die "unknown backup option: $1" ;;
    esac
  done
  mkdir -p "$LOCAL_SNAPS" "$LOGDIR"
  mirror_toolkit
  readable "$INCLUDE_FILE" || die "no include.txt readable at $ROOT, $LOCAL or $SCRIPT_DIR — run 'macbunker init' first"
  ts="$(date +%Y-%m-%d_%H%M%S)"
  LOGFILE="$LOGDIR/backup-$ts.log"
  snap="$LOCAL_SNAPS/$ts"
  stage="$(mktemp -d "${TMPDIR:-/tmp}/macbunker.XXXXXX")"
  CLEANUP_DIR="$stage"
  trap 'rm -rf "$CLEANUP_DIR"' EXIT
  PASS="$(get_passphrase)"
  log "macbunker $VERSION backup -> $snap (config from $(dirname "$INCLUDE_FILE" | sed "s|$HOME|~|"))"
  mkdir -p "$snap" "$stage/_macbunker/defaults" "$stage/repos"

  write_manifest "$snap/manifest.txt" "$ts"
  dump_brew "$snap/Brewfile"
  { echo "# /Applications"; ls /Applications 2>/dev/null; echo; echo "# ~/Applications"; ls "$HOME/Applications" 2>/dev/null || true; } > "$snap/apps.txt"

  export_defaults "$stage/_macbunker/defaults"
  expand_includes "$stage/_macbunker/include-expanded.txt"
  cp "$INCLUDE_FILE" "$stage/_macbunker/include.txt" 2>/dev/null || true
  cp "$EXCLUDE_FILE" "$stage/_macbunker/exclude.txt" 2>/dev/null || true
  cp "$DEFAULTS_FILE" "$stage/_macbunker/defaults-restore.txt" 2>/dev/null || true
  crontab -l > "$stage/_macbunker/crontab.txt" 2>/dev/null || true
  launchctl list > "$stage/_macbunker/launchctl-list.txt" 2>/dev/null || true
  (command -v claude >/dev/null 2>&1 && claude mcp list) > "$stage/_macbunker/claude-mcp-list.txt" 2>/dev/null || true
  write_home_inventory "$stage/_macbunker/home-inventory.txt"

  build_home_archive "$stage" "$stage/_macbunker/include-expanded.txt" "$snap/home.tar.gz.enc" "$snap/home.sha256"
  log "home archive sealed: $(hsize "$snap/home.tar.gz.enc")"

  scan_repos "$snap/repos.tsv" "$stage/repos"
  archive_claude_project_files "$stage/repos/_claude-project-files.tgz"
  if [ -n "$(ls -A "$stage/repos" 2>/dev/null)" ]; then
    tar -czf "$stage/repos.tar.gz" -C "$stage" repos
    seal "$stage/repos.tar.gz" "$snap/repos.tar.gz.enc" "$snap/repos.sha256"
    log "repos archive sealed: $(hsize "$snap/repos.tar.gz.enc")"
  fi

  mkdir -p "$snap/toolkit"
  for f in macbunker.sh macbunker.conf include.txt exclude.txt mirror-exclude.txt defaults-restore.txt README.md GUIDE.md; do
    src="$(pick_file "$f")"
    readable "$src" && cp "$src" "$snap/toolkit/" || true
  done
  date > "$snap/.complete"
  log "snapshot $ts built locally ($(hsize "$snap"))"

  sync_extra_dests
  publish_pending
  prune_snapshots
  evict_older_snapshots
  date '+%Y-%m-%d' > "$SCHED_MARKER"
  local pend; pend="$(pending_count)"
  if [ "$pend" -gt 0 ]; then
    warn "$pend snapshot(s) are still only on this disk ($LOCAL_SNAPS). Run 'macbunker publish' from Terminal, or grant $APP Full Disk Access so the scheduled job can write to $ROOT."
  else
    log "done: $(ls -1 "$SNAPDIR" 2>/dev/null | grep -cE '^[0-9]{4}-' || echo 0) snapshot(s) in $(printf '%s' "$SNAPDIR" | sed "s|$HOME|~|"), newest $ts"
  fi

  # The mirror comes last and in its own subshell: it can run for hours the first time, and nothing that
  # goes wrong in it may cost the snapshot that is already safe.
  if [ "$mirror" = 1 ] && [ -n "$MACBUNKER_MIRROR_DEST" ]; then
    if [ -d "$MACBUNKER_MIRROR_DEST" ]; then
      ( run_mirror ) || warn "the home mirror did not finish (see $LOGFILE)"
    else
      warn "mirror destination not mounted, mirror skipped: $MACBUNKER_MIRROR_DEST"
    fi
  fi
}

cmd_publish() {
  mkdir -p "$LOGDIR"; LOGFILE="$LOGDIR/publish.log"
  mirror_toolkit
  sync_extra_dests
  root_writable || die "$ROOT is not writable from this process (run from Terminal, or grant $APP Full Disk Access)"
  publish_pending
  prune_snapshots
  evict_older_snapshots
  log "pending local snapshots: $(pending_count)"
}

# ── full home mirror ─────────────────────────────────────────────────────────
# Snapshots hold what is painful to rebuild. The mirror holds everything: one current copy of the whole home
# folder (minus mirror-exclude.txt) in an encrypted disk image on an external disk, opened with the same
# passphrase as the snapshots.
#
# It works from lists (what is here, what is there) instead of a recursive copy because of the files iCloud
# has evicted from this Mac. Reading one downloads it and leaves it on the internal disk, so a recursive copy
# of a home with more evicted data than free space fills the drive. Local files are copied by tar, which
# cannot open an evicted file it was never given the name of; evicted files are fetched a few at a time,
# copied, and evicted again.
MIRROR_IMAGE="home-mirror.sparsebundle"
MIRROR_MNT=""
MIRROR_OURS=0
MIRROR_WORK=""   # global, not local: the EXIT trap that removes it runs after run_mirror has returned
NL='
'

mirror_find_mount() { # image  -> where it is mounted, if it is
  local real
  real="$(cd "$1" 2>/dev/null && pwd -P)" || return 0
  hdiutil info 2>/dev/null | awk -F'\t' -v img="$real" '
    /^image-path/ { on = (substr($0, index($0, ": ") + 2) == img) }
    on && /^\/dev\// && NF >= 3 && $3 ~ /^\// { print $3; exit }'
}

mirror_open() { # [browse]  -> MIRROR_MNT
  local img="$MACBUNKER_MIRROR_DEST/$MIRROR_IMAGE" size
  [ -n "$MACBUNKER_MIRROR_DEST" ] || die "no mirror destination: set MACBUNKER_MIRROR_DEST in macbunker.conf"
  [ -d "$MACBUNKER_MIRROR_DEST" ] || die "mirror destination not found (is the disk plugged in?): $MACBUNKER_MIRROR_DEST"
  MIRROR_MNT="$(mirror_find_mount "$img")"
  if [ -n "$MIRROR_MNT" ]; then MIRROR_OURS=0; return 0; fi
  [ -n "$PASS" ] || PASS="$(get_passphrase)" || exit 1
  if [ ! -d "$img" ]; then
    size="$MACBUNKER_MIRROR_SIZE"
    [ -n "$size" ] || size="$(df -k "$MACBUNKER_MIRROR_DEST" | awk 'NR == 2 { printf "%dg", $2 * 0.8 / 1048576 }')"
    log "creating the encrypted mirror image (up to $size, grows as it fills): $img"
    printf '%s' "$PASS" | hdiutil create -quiet -type SPARSEBUNDLE -fs APFS -volname macbunker-mirror \
      -encryption AES-256 -stdinpass -size "$size" -imagekey sparse-band-size=131072 "$img" \
      || die "could not create $img"
  fi
  if [ "${1:-}" = browse ]; then
    printf '%s' "$PASS" | hdiutil attach -quiet -stdinpass -owners on "$img" \
      || die "could not open $img (was it created with a different passphrase?)"
    MIRROR_MNT="$(mirror_find_mount "$img")"
    MIRROR_OURS=0
    return 0
  fi
  MIRROR_MNT="$(mktemp -d "${TMPDIR:-/tmp}/macbunker-mirror.XXXXXX")" || die "mktemp failed"
  if ! printf '%s' "$PASS" | hdiutil attach -quiet -stdinpass -nobrowse -owners on -mountpoint "$MIRROR_MNT" "$img"; then
    rmdir "$MIRROR_MNT" 2>/dev/null
    MIRROR_MNT=""
    die "could not open $img (was it created with a different passphrase?)"
  fi
  MIRROR_OURS=1
  is_mountpoint "$MIRROR_MNT" || die "the mirror image did not mount at $MIRROR_MNT"
}

mirror_close() {
  [ -n "$MIRROR_MNT" ] && [ "$MIRROR_OURS" = 1 ] || return 0
  hdiutil detach -quiet "$MIRROR_MNT" 2>/dev/null \
    || { sleep 5; hdiutil detach -quiet -force "$MIRROR_MNT" 2>/dev/null; } \
    || warn "could not unmount the mirror image at $MIRROR_MNT"
  rmdir "$MIRROR_MNT" 2>/dev/null || true
  MIRROR_MNT=""
}

# "T<TAB>size<TAB>mtime<TAB>./path" for every file, directory and symlink under a directory, sorted in the
# C locale. T is R(egular), D(irectory) or S(ymlink). Directories carry no size or mtime: only their
# existence is compared. Extra arguments are a find expression for what to prune.
mirror_stat_list() { # dir out errfile [prune-expression...]
  local dir="$1" out="$2" err="$3"
  shift 3
  if [ $# -gt 0 ]; then
    (cd "$dir" && find . -xdev \( "$@" \) -prune -o \( -type f -o -type d -o -type l \) -print0 2>"$err" \
      | xargs -0 stat -f '%HT%t%z%t%m%t%N' 2>/dev/null)
  else
    (cd "$dir" && find . -xdev \( -type f -o -type d -o -type l \) -print0 2>"$err" \
      | xargs -0 stat -f '%HT%t%z%t%m%t%N' 2>/dev/null)
  fi | LC_ALL=C awk -F'\t' 'NF >= 4 {
      p = $0; sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/, "", p)
      if (p == ".") next
      t = substr($1, 1, 1)
      if (t == "D") print "D\t0\t0\t" p; else print t "\t" $2 "\t" $3 "\t" p
    }' | LC_ALL=C sort > "$out"
  return 0
}

# cp with a time limit (the alarm outlives the exec and ends cp when it fires).
hydrate_cp() { # seconds src dst
  if [ -x /usr/bin/perl ]; then /usr/bin/perl -e 'alarm shift; exec @ARGV or exit 127' "$1" /bin/cp -p "$2" "$3" 2>/dev/null
  else cp -p "$2" "$3" 2>/dev/null; fi
}

# Internal worker (xargs runs several at once): fetch an iCloud-evicted file by reading it, copy it into the
# mirror, then evict it again so this Mac's free space ends where it started. Prints the paths that failed.
cmd_hydrate() { # src-root dst-root ./path...
  local sroot="$1" droot="$2" f src dst was size lim
  shift 2
  set +e   # one file that vanished or will not download must not stop the rest of the batch
  for f in "$@"; do
    src="$sroot/${f#./}"; dst="$droot/${f#./}"
    was="$(stat -f '%Sf %z' "$src" 2>/dev/null)"
    size="${was##* }"
    case "$size" in '' | *[!0-9]*) size=0 ;; esac
    # A download iCloud never delivers would hold this worker forever: allow 5 minutes plus 2 s per MB.
    lim=$((${MACBUNKER_HYDRATE_TIMEOUT:-300} + size / 524288))
    mkdir -p "$(dirname "$dst")" 2>/dev/null
    if hydrate_cp "$lim" "$src" "$dst.mb-part" && mv -f "$dst.mb-part" "$dst"; then
      case "$was" in *dataless*) brctl evict "$src" >/dev/null 2>&1 || true ;; esac
    else
      rm -f "$dst.mb-part" 2>/dev/null
      printf '%s\n' "$f"
    fi
  done
  return 0
}

mirror_hydrate() { # work src-root dst-root  -> work/hydrate.failed lists what could not be fetched
  local w="$1" sroot="$2" droot="$3" n gb first pid t size f big=268435456
  : > "$w/hydrate.failed"
  n="$(wc -l < "$w/hydrate.paths" | tr -d ' ')"
  [ "$n" -gt 0 ] || return 0
  LC_ALL=C awk -F'\t' 'NR == FNR { want[$0] = 1; next }
    { p = $0; sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/, "", p); if (p in want) print $2 "\t" p }' \
    "$w/hydrate.paths" "$w/need.lines" | LC_ALL=C sort -n > "$w/hydrate.sized"
  gb="$(awk -F'\t' '{ s += $1 } END { printf "%.1f", s / 1073741824 }' "$w/hydrate.sized")"
  if [ "$MACBUNKER_MIRROR_HYDRATE" != 1 ]; then
    cp "$w/hydrate.paths" "$w/hydrate.failed"
    warn "mirror: $n file(s) ($gb GB) exist only in iCloud and were not fetched (MACBUNKER_MIRROR_HYDRATE=0)"
    return 0
  fi
  log "mirror: $n file(s) ($gb GB) exist only in iCloud: fetching each, copying it, evicting it again"
  # One small file first, with a time limit: offline, every download would otherwise hang in turn.
  first="$(head -n 1 "$w/hydrate.sized" | LC_ALL=C cut -f2-)"
  /bin/bash "$SCRIPT_PATH" _hydrate "$sroot" "$droot" "$first" > "$w/probe.out" 2>/dev/null &
  pid=$!
  t=0
  while kill -0 "$pid" 2>/dev/null && [ "$t" -lt 180 ]; do sleep 2; t=$((t + 2)); done
  if kill -0 "$pid" 2>/dev/null; then kill "$pid" 2>/dev/null; echo timeout > "$w/probe.out"; fi
  wait "$pid" 2>/dev/null
  if [ -s "$w/probe.out" ]; then
    cp "$w/hydrate.paths" "$w/hydrate.failed"
    warn "mirror: iCloud is not delivering files right now (offline?); $n iCloud-only file(s) were not refreshed"
    return 0
  fi
  LC_ALL=C awk -F'\t' -v big="$big" '$1 < big { sub(/^[^\t]*\t/, ""); print }' "$w/hydrate.sized" | tr '\n' '\0' \
    | xargs -0 -n 20 -P "$MACBUNKER_MIRROR_JOBS" /bin/bash "$SCRIPT_PATH" _hydrate "$sroot" "$droot" >> "$w/hydrate.failed" 2>>"$LOGFILE"
  # Large files one at a time, and only while the download fits with room to spare.
  LC_ALL=C awk -F'\t' -v big="$big" '$1 >= big' "$w/hydrate.sized" > "$w/hydrate.big"
  while IFS=$'\t' read -r size f; do
    [ -n "$f" ] || continue
    if [ "$(free_kb "$HOME")" -lt $((size / 1024 + 5242880)) ]; then
      warn "mirror: not enough free space on this Mac to fetch $f ($((size / 1073741824)) GB) from iCloud"
      printf '%s\n' "$f" >> "$w/hydrate.failed"
      continue
    fi
    /bin/bash "$SCRIPT_PATH" _hydrate "$sroot" "$droot" "$f" >> "$w/hydrate.failed" 2>>"$LOGFILE"
  done < "$w/hydrate.big"
  f="$(wc -l < "$w/hydrate.failed" | tr -d ' ')"
  log "mirror: fetched and copied $((n - f)) of $n iCloud-only file(s)"
  if [ "$f" -gt 0 ]; then
    warn "mirror: $f iCloud-only file(s) could not be fetched this time; they are listed in the log and tried again on the next run"
    sed 's|^|not fetched from iCloud: |' "$w/hydrate.failed" >> "$LOGFILE"
  fi
  return 0
}

# One fast pass: the listed items (files, folders, symlinks; nothing below a folder unless it is listed too)
# through a tar pipe. True only when both ends finished cleanly.
mirror_tar_pass() { # src dst list
  local -a rc
  # ACLs and flags stay behind for the same reason as in the snapshots; extended attributes are kept.
  # hdrcharset=BINARY: bsdtar otherwise rewrites every name to decomposed Unicode on extraction, and a name
  #   whose bytes differ from the original would look like "missing here, extra there" on every later run.
  # --null: a name with a carriage return in it (Finder's "Icon\r") does not survive a line-based list.
  # !mac-ext: a file that really is named ._something must arrive as that file. The extracting tar would
  #   otherwise take it for the extended attributes of its neighbour and it would never be written.
  (cd "$1" && tr '\n' '\0' < "$3" \
      | tar -cnf - --no-acls --no-fflags --no-mac-metadata --options hdrcharset=BINARY --null -T - 2>>"$LOGFILE") \
    | (cd "$2" && tar -xpf - --xattrs --no-acls --no-fflags --options '!mac-ext' 2>>"$LOGFILE")
  rc=("${PIPESTATUS[@]}")
  [ "${rc[0]}" = 0 ] && [ "${rc[1]}" = 0 ]
}

# Single items the slow, sure way: cp carries extended attributes of any size. Prints what it could not copy.
mirror_copy_each() { # src dst list
  local p s d pd pm
  while IFS= read -r p; do
    s="$1/${p#./}"; d="$2/${p#./}"
    if [ -L "$s" ]; then
      mkdir -p "$(dirname "$d")" 2>/dev/null
      [ -L "$d" ] || ln -s "$(readlink "$s")" "$d" 2>>"$LOGFILE" || printf '%s\n' "$p"
    elif [ -d "$s" ]; then
      mkdir -p "$d" 2>>"$LOGFILE" || printf '%s\n' "$p"
    elif [ -f "$s" ]; then
      pd="$(dirname "$d")"
      mkdir -p "$pd" 2>/dev/null
      if cp -p "$s" "$d.mb-part" 2>/dev/null && mv -f "$d.mb-part" "$d" 2>/dev/null; then continue; fi
      # a folder that was copied read-only (Go's module cache): open it for the moment
      pm="$(stat -f %Lp "$pd" 2>/dev/null)"
      chmod u+w "$pd" 2>/dev/null
      if cp -p "$s" "$d.mb-part" 2>>"$LOGFILE" && mv -f "$d.mb-part" "$d" 2>>"$LOGFILE"; then :
      else rm -f "$d.mb-part" 2>/dev/null; printf '%s\n' "$p"; fi
      [ -n "$pm" ] && chmod "$pm" "$pd" 2>/dev/null
    fi   # gone since the scan: nothing to copy
  done < "$3"
  return 0
}

# The copy, with recovery. A file whose extended attributes are larger than a tar header may be (a resource
# fork over about 1 MB: custom icons, old Mac documents) makes the extracting tar give up on the spot, and
# everything listed after it would stay uncopied. So after a pass that did not end cleanly: see how far it
# got (the items whose inode in the image changed since the pass began), copy the item it stopped at with
# cp, and start another pass behind it. Items a pass skipped (unreadable at that moment) get one try with cp
# at the end. Leaves the paths that could not be copied in work/copy.failed.
mirror_copy() { # work src dst   (the list: work/copy.paths)
  local w="$1" src="$2" dst="$3" t0 last pos n rounds=0 stuck=0
  cp "$w/copy.paths" "$w/rest.paths"
  : > "$w/stragglers.paths"
  : > "$w/copy.failed"
  while [ -s "$w/rest.paths" ]; do
    rounds=$((rounds + 1))
    t0=$(($(date +%s) - 2))
    if mirror_tar_pass "$src" "$dst" "$w/rest.paths"; then break; fi
    tr '\n' '\0' < "$w/rest.paths" | (cd "$dst" && xargs -0 stat -f '%c%t%N' 2>/dev/null) \
      | LC_ALL=C awk -F'\t' -v t="$t0" '$1 >= t { sub(/^[^\t]*\t/, ""); print }' > "$w/pass.done"
    last="$(tail -n 1 "$w/pass.done")"
    pos=0
    [ -n "$last" ] && pos="$(P="$last" LC_ALL=C awk '$0 == ENVIRON["P"] { n = NR } END { print n + 0 }' "$w/rest.paths")"
    if [ "$pos" -gt 0 ]; then
      stuck=0
      head -n "$pos" "$w/rest.paths" | LC_ALL=C sort > "$w/head.sorted"
      LC_ALL=C sort "$w/pass.done" | LC_ALL=C comm -23 "$w/head.sorted" - >> "$w/stragglers.paths"
    else
      stuck=$((stuck + 1))
    fi
    tail -n +$((pos + 1)) "$w/rest.paths" > "$w/rest.new"
    n="$(wc -l < "$w/rest.new" | tr -d ' ')"
    if [ "$n" -le 500 ] || [ "$rounds" -ge 300 ] || [ "$stuck" -ge 5 ]; then
      cat "$w/rest.new" >> "$w/stragglers.paths"
      break
    fi
    log "mirror: the fast copy stopped at $(head -n 1 "$w/rest.new") (see log); copying that item on its own, then going on with the other $((n - 1))"
    { [ -n "$last" ] && printf '%s\n' "$last"; head -n 1 "$w/rest.new"; } > "$w/suspect.paths"
    mirror_copy_each "$src" "$dst" "$w/suspect.paths" >> "$w/copy.failed"
    tail -n +2 "$w/rest.new" > "$w/rest.paths"
  done
  n="$(wc -l < "$w/stragglers.paths" | tr -d ' ')"
  if [ "$n" -gt 50000 ]; then
    warn "mirror: $n item(s) under $src were not delivered by the fast copy, too many to retry one by one in this run"
  elif [ "$n" -gt 0 ]; then
    mirror_copy_each "$src" "$dst" "$w/stragglers.paths" >> "$w/copy.failed"
  fi
  n="$(wc -l < "$w/copy.failed" | tr -d ' ')"
  if [ "$n" -gt 0 ]; then
    warn "mirror: $n item(s) under $src could not be copied (macOS would not let them be read, or they changed while being read); they are listed in the log"
    sed 's|^|could not copy: |' "$w/copy.failed" >> "$LOGFILE"
  fi
  return 0
}

# Names with a line break in them cannot travel through the line-based lists. They are rare (test fixtures,
# mostly), so they go one at a time: each such file or folder is copied whole, and is removed from the
# mirror once it is gone from the source, provided this tool put it there.
mirror_odd_names() { # name key src dst [more-prune-terms...]
  local name="$1" key="$2" src="$3" dst="$4" state="$MIRROR_MNT/.macbunker" w="$MIRROR_WORK" p q s d n=0 bad=0 gone=0 seen
  shift 4
  : > "$w/odd.now"
  while IFS= read -r -d '' p; do
    n=$((n + 1))
    s="$src/${p#./}"; d="$dst/${p#./}"
    printf '%s\0' "$p" >> "$w/odd.now"
    if [ -L "$s" ]; then
      mkdir -p "$(dirname "$d")" 2>/dev/null
      [ -L "$d" ] || ln -s "$(readlink "$s")" "$d" 2>>"$LOGFILE" || bad=$((bad + 1))
    elif [ -d "$s" ]; then
      mkdir -p "$(dirname "$d")" 2>/dev/null
      rm -rf "$d" 2>/dev/null
      cp -Rp "$s" "$d" 2>>"$LOGFILE" || bad=$((bad + 1))
    elif [ -f "$s" ]; then
      [ -f "$d" ] && [ "$(stat -f '%z %m' "$s")" = "$(stat -f '%z %m' "$d")" ] && continue
      [ -z "$(cmd_hydrate "$src" "$dst" "$p")" ] || bad=$((bad + 1))
    fi
    if [ ! -e "$d" ] && [ ! -L "$d" ]; then printf '%s\n' "$name/$(printf '%s' "${p#./}" | tr '\n' '?')" >> "$w/missing.all"; fi
  done < <(cd "$src" && if [ $# -gt 0 ]; then find . -xdev \( "$@" \) -prune -o -name "*${NL}*" -print0 -prune 2>/dev/null
                        else find . -xdev -name "*${NL}*" -print0 -prune 2>/dev/null; fi)
  if [ -f "$state/$key.oddnames" ]; then
    while IFS= read -r -d '' p; do
      seen=0
      while IFS= read -r -d '' q; do [ "$p" = "$q" ] && { seen=1; break; }; done < "$w/odd.now"
      [ "$seen" = 1 ] && continue
      # Gone for certain only if its folder can be listed and it is not in there: a folder macOS would not
      # let this process read must not cost the mirror what it already holds.
      s="$src/${p#./}"
      if [ -e "$s" ] || [ -L "$s" ] || ! ls "$(dirname "$s")" >/dev/null 2>&1; then
        printf '%s\0' "$p" >> "$w/odd.now"
        continue
      fi
      case "$dst/${p#./}" in "$MIRROR_MNT"/?*) rm -rf "$dst/${p#./}" 2>>"$LOGFILE"; gone=$((gone + 1)) ;; esac
    done < "$state/$key.oddnames"
  fi
  cp "$w/odd.now" "$state/$key.oddnames" 2>/dev/null
  [ "$n" -gt 0 ] && log "mirror: $n item(s) under $src have a line break in their name; copied one at a time ($bad failed, $gone old one(s) removed)"
  T_SRC=$((T_SRC + n)); T_DEL=$((T_DEL + gone))
  return 0
}

# One source tree -> one folder in the image. Adds to the T_* totals and the *.all lists in $MIRROR_WORK.
mirror_tree() { # name src dst prune-expression...
  local name="$1" src="$2" dst="$3" key w state="$MIRROR_MNT/.macbunker"
  local dst_esc line n_src n_dst n_copy n_hyd n_del n_fail n_unread n_ssd
  shift 3
  key="$(printf '%s' "$name" | tr '/' '_')"   # "extra/private/tmp/x" -> one file name for the lists kept about it
  w="$MIRROR_WORK/$key"
  case "$dst" in "$MIRROR_MNT"/?*) ;; *) die "mirror: unexpected mirror path '$dst'" ;; esac
  mkdir -p "$w" "$dst" "$state" || die "cannot write to the mirror image at $MIRROR_MNT"

  mirror_stat_list "$src" "$w/src.stat" "$w/scan.err" "$@"
  if [ ! -s "$w/src.stat" ]; then warn "mirror: nothing readable in $src; left as it is in the mirror"; return 0; fi
  (cd "$src" && find . -xdev \( "$@" \) -prune -o -type f -flags +dataless -print 2>/dev/null) \
    | LC_ALL=C sort > "$w/evicted.paths"
  mirror_stat_list "$dst" "$w/dst.stat" /dev/null -name "*${NL}*"
  LC_ALL=C cut -f4- "$w/src.stat" | LC_ALL=C sort > "$w/src.paths"
  LC_ALL=C comm -23 "$w/src.stat" "$w/dst.stat" > "$w/need.lines"    # in the source, not identical in the image
  LC_ALL=C comm -13 "$w/src.stat" "$w/dst.stat" > "$w/gone.lines"    # in the image, not identical in the source

  # Work done on the disk itself (from another Mac) is never overwritten or removed. An item is the disk's own
  # when it is in the image, differs from the source, and is neither what the last run left there (the
  # manifest) nor something an interrupted run was still writing (the pending list). Its parent folders are
  # kept with it.
  if [ -f "$state/$key.manifest" ]; then
    LC_ALL=C comm -23 "$w/gone.lines" "$state/$key.manifest" | LC_ALL=C cut -f4- | LC_ALL=C sort -u > "$w/ssd.paths"
  else
    LC_ALL=C cut -f4- "$w/gone.lines" | LC_ALL=C sort -u > "$w/ssd.paths"
  fi
  if [ -s "$w/ssd.paths" ] && [ -f "$state/$key.pending" ]; then
    LC_ALL=C comm -23 "$w/ssd.paths" "$state/$key.pending" > "$w/ssd.tmp" && mv "$w/ssd.tmp" "$w/ssd.paths"
  fi
  LC_ALL=C awk '{ p = $0; print p
      while (match(p, /\/[^\/]*$/) && RSTART > 1) { p = substr(p, 1, RSTART - 1); if (p == ".") break; print p } }' \
    "$w/ssd.paths" | LC_ALL=C sort -u > "$w/keep.paths"
  n_ssd="$(wc -l < "$w/ssd.paths" | tr -d ' ')"

  LC_ALL=C cut -f4- "$w/need.lines" | LC_ALL=C sort | LC_ALL=C comm -23 - "$w/ssd.paths" > "$w/need.paths"
  LC_ALL=C comm -23 "$w/need.paths" "$w/evicted.paths" > "$w/copy.paths"
  LC_ALL=C comm -12 "$w/need.paths" "$w/evicted.paths" > "$w/hydrate.paths"
  LC_ALL=C cut -f4- "$w/gone.lines" | LC_ALL=C sort | LC_ALL=C comm -23 - "$w/src.paths" > "$w/delete.raw"
  # Same path, different kind (a folder that became a file): the old one has to go before the copy.
  if [ -s "$w/gone.lines" ]; then
    LC_ALL=C awk -F'\t' '
      { p = $0; sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/, "", p) }
      NR == FNR { was[p] = $1; next }
      (p in was) && was[p] != $1 { print p }' "$w/gone.lines" "$w/need.lines" >> "$w/delete.raw"
  fi
  LC_ALL=C sort -u "$w/delete.raw" | LC_ALL=C comm -23 - "$w/keep.paths" > "$w/delete.paths"

  # A folder macOS would not let this process read looks exactly like a folder that was emptied. Its copy in
  # the mirror is left alone; if the errors cannot be attributed to folders, nothing is removed at all.
  n_unread=0
  if [ -s "$w/scan.err" ]; then
    LC_ALL=C sed -n 's/^find: \(\..*\): [^:]*$/\1/p' "$w/scan.err" | LC_ALL=C sort -u > "$w/unreadable.paths"
    n_unread="$(wc -l < "$w/unreadable.paths" | tr -d ' ')"
    if [ "$n_unread" -gt 0 ]; then
      LC_ALL=C awk 'NR == FNR { bad[n++] = $0; next }
        { for (i = 0; i < n; i++) if ($0 == bad[i] || index($0, bad[i] "/") == 1) next; print }' \
        "$w/unreadable.paths" "$w/delete.paths" > "$w/delete.kept" && mv "$w/delete.kept" "$w/delete.paths"
      warn "mirror: $n_unread folder(s) under $src could not be read (macOS privacy protection, see log); their copies in the mirror were left as they are. Run from a terminal with Full Disk Access, or grant it to $APP"
      sed "s|^|unreadable: $src/|" "$w/unreadable.paths" >> "$LOGFILE"
    else
      : > "$w/delete.paths"
      warn "mirror: the scan of $src reported errors (see log); nothing was removed from the mirror this run"
      cat "$w/scan.err" >> "$LOGFILE"
    fi
  fi

  n_src="$(wc -l < "$w/src.stat" | tr -d ' ')"
  n_dst="$(wc -l < "$w/dst.stat" | tr -d ' ')"
  n_copy="$(wc -l < "$w/copy.paths" | tr -d ' ')"
  n_hyd="$(wc -l < "$w/hydrate.paths" | tr -d ' ')"
  n_del="$(wc -l < "$w/delete.paths" | tr -d ' ')"
  log "mirror: $src: $n_src item(s), $n_dst in the mirror: $n_copy to copy, $n_hyd to fetch from iCloud, $n_del to remove"
  if [ "$n_ssd" -gt 0 ]; then
    warn "mirror: $n_ssd item(s) under $name/ were added or changed on the disk itself; they were left exactly as they are"
    sed "s|^\./|$name/|" "$w/ssd.paths" >> "$MIRROR_WORK/ssd.all"
  fi
  cp "$w/need.paths" "$state/$key.pending" 2>/dev/null

  if [ "$n_del" -gt 0 ]; then
    if [ "$n_dst" -gt 2000 ] && [ "$n_del" -gt $((n_dst / 2)) ] && [ "${MACBUNKER_MIRROR_FORCE_DELETE:-0}" != 1 ]; then
      warn "mirror: $n_del of $n_dst item(s) would be removed from $name/ in the mirror, which looks wrong, so nothing was removed (run once with MACBUNKER_MIRROR_FORCE_DELETE=1 if it is right)"
      n_del=0
    else
      is_mountpoint "$MIRROR_MNT" || die "mirror: the image is no longer mounted"
      dst_esc="$(printf '%s' "$dst" | sed 's/[&|\\]/\\&/g')"
      LC_ALL=C sed "s|^\./|$dst_esc/|" "$w/delete.paths" | tr '\n' '\0' \
        | xargs -0 -n 200 /bin/sh -c 'rm -rf "$@" 2>/dev/null || { chflags -R nouchg "$@" 2>/dev/null; chmod -R -P u+w "$@" 2>/dev/null; rm -rf "$@"; }' _ 2>>"$LOGFILE"
    fi
  fi

  [ "$n_copy" -gt 0 ] && mirror_copy "$w" "$src" "$dst"

  mirror_hydrate "$w" "$src" "$dst"
  n_fail="$(wc -l < "$w/hydrate.failed" | tr -d ' ')"

  # The result that counts: what is in the source and still has no copy in the mirror. Things that were
  # listed and have since been deleted (temp files, caches) are not a failure. What the image holds now,
  # minus the disk's own items, becomes the manifest the next run compares against.
  if [ $# -gt 3 ]; then mirror_odd_names "$name" "$key" "$src" "$dst" "${@:4}"; else mirror_odd_names "$name" "$key" "$src" "$dst"; fi
  mirror_stat_list "$dst" "$w/dst2.stat" /dev/null -name "*${NL}*"
  LC_ALL=C cut -f4- "$w/dst2.stat" | LC_ALL=C sort | LC_ALL=C comm -23 "$w/src.paths" - \
    | while IFS= read -r line; do
        if [ -e "$src/${line#./}" ] || [ -L "$src/${line#./}" ]; then printf '%s\n' "$name/${line#./}"; fi
      done >> "$MIRROR_WORK/missing.all"
  if [ -s "$w/ssd.paths" ]; then
    LC_ALL=C awk -F'\t' 'NR == FNR { own[$0] = 1; next }
      { p = $0; sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/, "", p); if (!(p in own)) print }' "$w/ssd.paths" "$w/dst2.stat" > "$state/$key.manifest.new"
  else
    cp "$w/dst2.stat" "$state/$key.manifest.new"
  fi
  mv -f "$state/$key.manifest.new" "$state/$key.manifest" && rm -f "$state/$key.pending"

  T_SRC=$((T_SRC + n_src)); T_COPY=$((T_COPY + n_copy)); T_HYD=$((T_HYD + n_hyd)); T_FAIL=$((T_FAIL + n_fail))
  T_DEL=$((T_DEL + n_del)); T_SSD=$((T_SSD + n_ssd))
  rm -rf "$w"
  return 0
}

# Runs in a subshell (see cmd_backup and cmd_mirror); errors are handled explicitly, not by 'set -e'.
run_mirror() {
  local line d oldifs n_missing n=0
  local -a prune
  set +e
  [ -n "${LOGFILE:-}" ] || { mkdir -p "$LOGDIR"; LOGFILE="$LOGDIR/mirror-$(date +%Y-%m-%d_%H%M%S).log"; }
  # One run at a time: the first one can still be fetching from iCloud when the next daily backup starts.
  if ! mkdir "$LOCAL/mirror.lock" 2>/dev/null; then
    if kill -0 "$(cat "$LOCAL/mirror.lock/pid" 2>/dev/null)" 2>/dev/null; then
      log "mirror: another run (pid $(cat "$LOCAL/mirror.lock/pid")) is still working; not starting a second one"
      return 0
    fi
    rm -rf "$LOCAL/mirror.lock"
    mkdir "$LOCAL/mirror.lock" || die "cannot create $LOCAL/mirror.lock"
  fi
  sh -c 'echo $PPID' > "$LOCAL/mirror.lock/pid"
  MIRROR_WORK="$(mktemp -d "${TMPDIR:-/tmp}/macbunker-mw.XXXXXX")" || die "mktemp failed"
  trap 'mirror_close; rm -rf "$MIRROR_WORK" "$LOCAL/mirror.lock"' EXIT
  trap 'exit 130' INT TERM
  mirror_open
  : > "$MIRROR_WORK/missing.all"
  : > "$MIRROR_WORK/ssd.all"
  T_SRC=0 T_COPY=0 T_HYD=0 T_FAIL=0 T_DEL=0 T_SSD=0
  log "mirror: comparing this Mac with $MACBUNKER_MIRROR_DEST/$MIRROR_IMAGE"

  # What stays out of the copy of ~: the backups themselves and mirror-exclude.txt (a line with a slash is a
  # path under ~, anything else a name or glob at any depth; "glob >SIZE" only matches files larger than
  # SIZE, so "*.pth >100M" drops checkpoints and keeps the tiny .pth files every Python environment needs).
  # The first term, names with a line break, only keeps such names out of the line-based lists:
  # mirror_odd_names copies them separately and relies on that term coming first.
  prune=( -name "*${NL}*" )
  line="$LOCAL_SNAPS:$SNAPDIR:$MACBUNKER_MIRROR_DEST:$MACBUNKER_EXTRA_DESTS"
  oldifs="$IFS"
  IFS=':'
  for d in $line; do
    case "$d" in "$HOME"/*) prune+=( -o -path "./${d#$HOME/}" ) ;; esac
  done
  IFS="$oldifs"
  if readable "$MIRROR_EXCLUDE_FILE"; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        '' | '#'*) continue ;;
        *' >'[0-9]*) prune+=( -o '(' -name "${line%% >*}" -size "+${line##* >}" ')' ) ;;
        */*) prune+=( -o -path "./${line%/}" ) ;;
        *) prune+=( -o -name "$line" ) ;;
      esac
    done < "$MIRROR_EXCLUDE_FILE"
  fi
  mirror_tree home "$HOME" "$MIRROR_MNT/home" "${prune[@]}"

  # Folders outside ~ (Claude Code's temp folder, for one) land under extra/ with their full path.
  oldifs="$IFS"
  IFS=':'
  for d in $MACBUNKER_MIRROR_EXTRA_PATHS; do
    IFS="$oldifs"
    case "$d" in /?*) ;; *) continue ;; esac
    n=$((n + 1))
    if [ -d "$d" ]; then mirror_tree "extra${d%/}" "${d%/}" "$MIRROR_MNT/extra${d%/}" -name "*${NL}*"
    else log "mirror: $d does not exist right now; its last copy stays in the mirror"; fi
  done
  IFS="$oldifs"

  n_missing="$(wc -l < "$MIRROR_WORK/missing.all" | tr -d ' ')"
  cp "$MIRROR_WORK/missing.all" "$LOCAL/mirror-missing.txt" 2>/dev/null
  cp "$MIRROR_WORK/ssd.all" "$LOCAL/mirror-changed-on-disk.txt" 2>/dev/null
  {
    echo "macbunker $VERSION mirror of $(scutil --get ComputerName 2>/dev/null || hostname) ($USER)"
    echo "refreshed: $(date)"
    echo "home/      a copy of $HOME"
    [ "$n" -gt 0 ] && echo "extra/     folders outside the home folder, under their full path: $MACBUNKER_MIRROR_EXTRA_PATHS"
    echo "items:     $T_SRC on the Mac, $n_missing of them without a copy here (listed at the end)"
    echo "this run:  $T_COPY copied, $((T_HYD - T_FAIL)) of $T_HYD fetched from iCloud, $T_DEL removed"
    echo
    echo "Anything you add or change here from another Mac is kept: later runs never overwrite or remove it."
    echo "Currently $T_SSD such item(s):"
    sed 's/^/  /' "$MIRROR_WORK/ssd.all"
    echo
    echo "left out on purpose (mirror-exclude.txt, plus the backup folders themselves):"
    readable "$MIRROR_EXCLUDE_FILE" && grep -vE '^[[:space:]]*(#|$)' "$MIRROR_EXCLUDE_FILE" | sed 's/^/  /'
    echo
    echo "on the Mac but without a copy here:"
    sed 's/^/  /' "$MIRROR_WORK/missing.all"
  } > "$MIRROR_MNT/MIRROR-INFO.txt" 2>/dev/null
  date '+%Y-%m-%d %H:%M' > "$LOCAL/last-mirror"
  log "mirror: done. $((T_SRC - n_missing)) of $T_SRC item(s) have a copy ($(df -h "$MIRROR_MNT" | awk 'NR == 2 { print $3 }') used in the image)"
  [ "$T_SSD" -gt 0 ] && log "mirror: $T_SSD item(s) added or changed on the disk itself were kept; list: $LOCAL/mirror-changed-on-disk.txt"
  if [ "$n_missing" -gt 0 ]; then
    warn "mirror: $n_missing item(s) have no copy yet; the list is in $LOCAL/mirror-missing.txt"
    return 1
  fi
  return 0
}

cmd_mirror() {
  local m
  case "${1:-}" in
    open)
      mirror_open browse
      [ -n "$MIRROR_MNT" ] || die "the mirror image did not mount"
      echo "$MIRROR_MNT"
      echo "Your files are under $MIRROR_MNT/home. Run 'macbunker mirror close' when you are done." >&2
      ;;
    close)
      m="$(mirror_find_mount "$MACBUNKER_MIRROR_DEST/$MIRROR_IMAGE")"
      [ -n "$m" ] || { echo "the mirror image is not mounted"; return 0; }
      hdiutil detach "$m"
      ;;
    "" | --no-hydrate)
      [ "${1:-}" = --no-hydrate ] && MACBUNKER_MIRROR_HYDRATE=0
      [ -n "$MACBUNKER_MIRROR_DEST" ] || die "no mirror destination: set MACBUNKER_MIRROR_DEST in macbunker.conf"
      ( run_mirror )
      ;;
    *) die "unknown mirror option: $1 (try 'macbunker help')" ;;
  esac
}

# ── restore pieces ───────────────────────────────────────────────────────────
step_xcode() {
  xcode-select -p >/dev/null 2>&1 && return 0
  log "installing Xcode Command Line Tools (a system dialog will appear; click Install)"
  [ "$DRY" = 1 ] && return 0
  xcode-select --install 2>/dev/null || true
  until xcode-select -p >/dev/null 2>&1; do sleep 15; done
}

step_brew() { # Brewfile
  [ -f "$1" ] || { warn "no Brewfile in snapshot; skipping apps"; return 0; }
  if ! command -v brew >/dev/null 2>&1; then
    log "installing Homebrew (you may be asked for your password)"
    if [ "$DRY" != 1 ]; then
      /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
      eval "$(/opt/homebrew/bin/brew shellenv)" 2>/dev/null || eval "$(/usr/local/bin/brew shellenv)" 2>/dev/null || true
    fi
  fi
  log "brew bundle install from $(basename "$(dirname "$1")")/Brewfile ($(grep -c -vE '^\s*(#|$)' "$1") entries)"
  run brew bundle install --file="$1" || warn "brew bundle had failures; rerun later with: brew bundle --file=\"$1\""
}

step_tools_pre() { # work
  # This runs before the home paths go back, because the installer refuses a ~/.oh-my-zsh that already
  # exists. On a new Mac there is no ~/.zshrc yet at this point, so the one to look at is the saved one.
  if [ ! -d "$HOME/.oh-my-zsh" ] \
     && { grep -q 'oh-my-zsh' "$HOME/.zshrc" 2>/dev/null || grep -q 'oh-my-zsh' "${1:-}/stage/home/.zshrc" 2>/dev/null; }; then
    log "installing oh-my-zsh"
    if [ "$DRY" != 1 ]; then
      sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended --keep-zshrc || warn "oh-my-zsh install failed"
    fi
  fi
}

step_home() { # work
  local work="$1" list="$work/stage/home/_macbunker/include-expanded.txt" p src dst n=0
  [ -f "$list" ] || die "snapshot is missing _macbunker/include-expanded.txt"
  while IFS= read -r p || [ -n "$p" ]; do
    [ -n "$p" ] || continue
    src="$work/stage/home/$p"; dst="$HOME/$p"
    [ -e "$src" ] || [ -L "$src" ] || continue
    if [ -e "$dst" ] || [ -L "$dst" ]; then
      if [ "$DRY" = 1 ]; then
        log "[dry-run] replace ~/$p (current copy would go to replaced/)"
        n=$((n + 1)); continue
      fi
      mkdir -p "$work/replaced/$(dirname "$p")"
      if ! mv "$dst" "$work/replaced/$p" 2>/dev/null; then
        # macOS protects some ~/Library folders with a "deny delete" ACL: keep a copy, then merge into it
        cp -RP "$dst" "$work/replaced/$p" 2>/dev/null || true
        if [ -d "$dst" ] && [ ! -L "$dst" ] && [ -d "$src" ]; then
          cp -RPp "$src/." "$dst/" || warn "merge into ~/$p had errors"
          n=$((n + 1)); continue
        fi
        rm -rf "$dst" 2>/dev/null || { warn "cannot replace protected ~/$p; left as is"; continue; }
      fi
    fi
    run mkdir -p "$(dirname "$dst")"
    run cp -RPp "$src" "$dst"
    n=$((n + 1))
  done < "$list"
  if [ "$DRY" != 1 ]; then
    if [ -d "$HOME/.ssh" ]; then
      chmod 700 "$HOME/.ssh"
      find "$HOME/.ssh" -type f -name '*.pub' -exec chmod 644 {} \;
      find "$HOME/.ssh" -type f ! -name '*.pub' -exec chmod 600 {} \;
    fi
    [ -f "$HOME/.claude.json" ] && chmod 600 "$HOME/.claude.json"
    [ -f "$HOME/.claude/settings.json" ] && log "restored ~/.claude ($(hsize "$HOME/.claude")) and ~/.claude.json"
  fi
  log "restored $n home path(s); anything replaced was moved to $work/replaced/"
}

step_defaults() { # work all
  local work="$1" all="$2" ddir="$work/stage/home/_macbunker/defaults" d f
  [ -d "$ddir" ] || { warn "no exported preferences in snapshot"; return 0; }
  if [ "$all" = 1 ]; then ls "$ddir" | sed 's/\.plist$//'
  else grep -vE '^[[:space:]]*(#|$)' "$work/stage/home/_macbunker/defaults-restore.txt" 2>/dev/null || grep -vE '^[[:space:]]*(#|$)' "$DEFAULTS_FILE"
  fi | while IFS= read -r d; do
    f="$ddir/$d.plist"
    [ -f "$f" ] || { warn "no saved preferences for $d"; continue; }
    run defaults import "$d" "$f" || warn "defaults import failed for $d"
  done || true
  log "preferences applied; restarting Dock/Finder"
  run killall Dock Finder SystemUIServer 2>/dev/null || true
}

step_repos() { # tsv rdir mode
  local tsv="$1" rdir="$2" mode="$3"
  local rel remote branch dirty unpushed stashes bundle patch secrets note dst slug
  [ "$mode" = none ] && { log "repos: not restored (use --repos mine or --repos all)"; return 0; }
  [ -f "$tsv" ] || { warn "no repos.tsv in snapshot"; return 0; }
  tail -n +2 "$tsv" | while IFS=$'\t' read -r rel remote branch dirty unpushed stashes bundle patch secrets note; do
    [ -n "$rel" ] || continue
    if [ "$mode" = mine ] && ! repo_is_mine "$remote" "$bundle"; then continue; fi
    dst="$HOME/$rel"; slug="$(printf '%s' "$rel" | tr '/ ' '__')"
    if [ -e "$dst" ]; then
      # Never touch a repo that is already there; its saved artifacts stay in the work dir for manual use.
      if ls "$rdir/$slug".* >/dev/null 2>&1; then
        log "repo exists, left untouched: ~/$rel (saved patch/untracked/.env artifacts: $rdir/$slug.*)"
      else
        log "repo exists, left untouched: ~/$rel"
      fi
      continue
    elif [ "$bundle" = yes ] && [ -f "$rdir/$slug.bundle" ]; then
      log "restoring ~/$rel from bundle"
      run mkdir -p "$(dirname "$dst")"
      run git clone -q "$rdir/$slug.bundle" "$dst" || { warn "bundle clone failed: $rel"; continue; }
      if [ "$remote" != "-" ]; then run git -C "$dst" remote set-url origin "$remote"; run git -C "$dst" fetch -q origin || true; fi
    elif [ "$remote" != "-" ]; then
      log "cloning ~/$rel from $remote"
      run mkdir -p "$(dirname "$dst")"
      run git clone -q "$remote" "$dst" || { warn "clone failed: $rel"; continue; }
    elif [ -f "$rdir/$slug.untracked.tgz" ]; then
      # Never-committed repo: recreate it empty and put its files back below
      log "recreating ~/$rel (no commits yet) from its saved files"
      run mkdir -p "$dst"
      run git -C "$dst" init -q
    else
      warn "no remote and no bundle for ~/$rel; skipped"
      continue
    fi
    [ "$branch" != "?" ] && [ "$DRY" != 1 ] && git -C "$dst" checkout -q "$branch" 2>/dev/null || true
    [ -f "$rdir/$slug.patch" ] && { run git -C "$dst" apply --3way "$rdir/$slug.patch" || warn "patch did not apply cleanly: $rel (saved at $rdir/$slug.patch)"; }
    # 'if', not '[ -f x ] && ...': the loop runs in a pipeline, so a false test as its last command would
    # become the pipeline's status and, under 'set -e', end the whole restore right here.
    if [ -f "$rdir/$slug.untracked.tgz" ]; then
      run tar -xzf "$rdir/$slug.untracked.tgz" -C "$dst" || warn "could not unpack untracked files: $rel (saved at $rdir/$slug.untracked.tgz)"
    fi
    if [ -f "$rdir/$slug.secrets.tgz" ]; then
      run tar -xzf "$rdir/$slug.secrets.tgz" -C "$dst" || warn "could not unpack .env files: $rel (saved at $rdir/$slug.secrets.tgz)"
    fi
  done || warn "the repo step stopped early; the rest of the restore continues (see $LOGFILE)"
  return 0
}

# Runs after step_repos so clones land in empty dirs first. Never overwrites (tar -k), and skips files inside
# a repo from repos.tsv that is not on disk, so a later manual 'git clone' does not hit a non-empty dir.
step_claude_project_files() { # tsv rdir
  local tsv="$1" arc="$2/_claude-project-files.tgz" missing keep n rel
  [ -f "$arc" ] || return 0
  missing="$(mktemp "${TMPDIR:-/tmp}/macbunker-m.XXXXXX")"; keep="$(mktemp "${TMPDIR:-/tmp}/macbunker-k.XXXXXX")"
  if [ -f "$tsv" ]; then
    tail -n +2 "$tsv" | cut -f1 | while IFS= read -r rel; do
      if [ -n "$rel" ] && [ ! -e "$HOME/$rel" ]; then printf '%s\n' "$rel"; fi
    done > "$missing"
  fi
  tar -tzf "$arc" | grep -v '/$' \
    | awk 'FILENAME == ARGV[1] { m[$0] = 1; next } { for (r in m) if (index($0, r "/") == 1) next; print }' "$missing" - > "$keep"
  n="$(wc -l < "$keep" | tr -d ' ')"
  if [ "$n" -gt 0 ]; then
    run tar -xzkf "$arc" -C "$HOME" -T "$keep" 2>>"$LOGFILE" || true
    log "project Claude files: restored up to $n file(s) (existing files kept)"
  fi
  [ -s "$missing" ] && log "project Claude files for repos not restored are in $arc (extract with: tar -xzkf '$arc' -C ~ <path>)"
  rm -f "$missing" "$keep"
  return 0
}

step_tools_post() {
  if [ -d "$HOME/.claude" ] && ! claude --version >/dev/null 2>&1; then
    log "installing Claude Code"
    [ "$DRY" = 1 ] || curl -fsSL https://claude.ai/install.sh | bash || warn "Claude Code install failed"
  fi
  if [ -L "$HOME/.local/bin/uv" ] || [ -d "$HOME/.local/share/uv" ] && ! uv --version >/dev/null 2>&1; then
    log "installing uv"
    [ "$DRY" = 1 ] || curl -LsSf https://astral.sh/uv/install.sh | sh || warn "uv install failed"
  fi
}

step_launchagents() {
  local p
  for p in "$HOME"/Library/LaunchAgents/*.plist; do
    [ -f "$p" ] || continue
    [ "$(basename "$p")" = "$LABEL.plist" ] && continue
    run launchctl bootstrap "gui/$(uid)" "$p" 2>/dev/null || true
  done
  if [ "$DRY" = 1 ]; then log "[dry-run] would install the daily macbunker schedule"; else cmd_schedule; fi
}

cmd_restore() {
  local snapname="" repos="none" alldef=0 nobrew=0 nodef=0 nohome=0 norepos=0 notools=0 yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --snapshot) snapname="$2"; shift 2 ;;
      --dry-run) DRY=1; shift ;;
      --repos) repos="$2"; shift 2 ;;
      --all-defaults) alldef=1; shift ;;
      --no-brew) nobrew=1; shift ;;
      --no-defaults) nodef=1; shift ;;
      --no-home) nohome=1; shift ;;
      --no-repos) norepos=1; shift ;;
      --no-tools) notools=1; shift ;;
      --yes | -y) yes=1; shift ;;
      *) die "unknown restore option: $1 (see 'macbunker help')" ;;
    esac
  done
  case "$repos" in none | mine | all) ;; *) die "--repos must be none, mine or all" ;; esac
  local snap
  case "$snapname" in
    /*) snap="$snapname" ;;
    "") [ -d "$SNAPDIR" ] || die "no snapshots at $SNAPDIR — is iCloud Drive signed in and finished syncing? (or set MACBUNKER_ROOT)"
        snapname="$(latest_snapshot)"; [ -n "$snapname" ] || die "no snapshots found in $SNAPDIR"
        snap="$SNAPDIR/$snapname" ;;
    *)  snap="$SNAPDIR/$snapname"; [ -d "$snap" ] || snap="$LOCAL_SNAPS/$snapname" ;;
  esac
  [ -d "$snap" ] || die "snapshot not found: $snapname"
  snapname="$(basename "$snap")"
  ensure_downloaded "$snap"
  [ -f "$snap/.complete" ] || warn "snapshot $snapname has no .complete marker; the backup may have been interrupted"

  local ts work
  ts="$(date +%Y-%m-%d_%H%M%S)"
  work="$HOME/macbunker-restore-$ts"
  echo
  echo "macbunker $VERSION restore"
  echo "  snapshot:  $snapname  ($(hsize "$snap"))"
  echo "  taken on:  $(sed -n 's/^created: *//p' "$snap/manifest.txt" 2>/dev/null) from $(sed -n 's/^host: *//p' "$snap/manifest.txt" 2>/dev/null)"
  echo "  target:    $HOME on $(scutil --get ComputerName 2>/dev/null || hostname)"
  echo "  steps:     $([ $notools = 0 ] && printf 'xcode-clt ')$([ $nobrew = 0 ] && printf 'homebrew+apps ')$([ $nohome = 0 ] && printf 'dotfiles+~/.claude ')$([ $nodef = 0 ] && printf 'defaults ')$([ $norepos = 0 ] && printf 'repos=%s ' "$repos")$([ $notools = 0 ] && printf 'tools ')schedule"
  echo "  replaced files go to: $work/replaced/"
  [ "$DRY" = 1 ] && echo "  DRY RUN: nothing will be changed"
  echo
  if [ "$yes" != 1 ] && [ "$DRY" != 1 ]; then
    [ -t 0 ] || die "restore needs a terminal (or pass --yes)"
    read -r -p "Proceed? [y/N] " a </dev/tty
    case "$a" in y | Y | yes) ;; *) die "aborted" ;; esac
  fi

  mkdir -p "$work/stage/home" "$work/replaced"
  LOGFILE="$work/restore.log"
  PASS="$(get_passphrase)"
  unseal "$snap/home.tar.gz.enc" "$snap/home.sha256" "$work/stage/home.tar.gz"
  tar -xzf "$work/stage/home.tar.gz" --no-acls --no-fflags -C "$work/stage/home" 2>>"$LOGFILE" || warn "tar extract reported warnings"
  rm -f "$work/stage/home.tar.gz"
  if [ -f "$snap/repos.tar.gz.enc" ]; then
    unseal "$snap/repos.tar.gz.enc" "$snap/repos.sha256" "$work/stage/repos.tar.gz"
    tar -xzf "$work/stage/repos.tar.gz" -C "$work/stage" && rm -f "$work/stage/repos.tar.gz"
  fi

  [ $notools = 0 ] && step_xcode
  [ $nobrew = 0 ] && step_brew "$snap/Brewfile"
  [ $notools = 0 ] && step_tools_pre "$work"
  [ $nohome = 0 ] && step_home "$work"
  [ $nodef = 0 ] && step_defaults "$work" "$alldef"
  [ $norepos = 0 ] && step_repos "$snap/repos.tsv" "$work/stage/repos" "$repos"
  [ $nohome = 0 ] && step_claude_project_files "$snap/repos.tsv" "$work/stage/repos"
  [ $notools = 0 ] && step_tools_post
  step_launchagents

  echo
  log "restore finished. Log: $LOGFILE"
  cat <<EOF

Still manual (macOS does not let a script do these):
  - System Settings > Privacy & Security > Full Disk Access: add $APP (so the daily
    backup can write to iCloud Drive) and your terminal app
  - Sign in again to the App Store, your password manager, Claude ('claude'), gh ('gh auth status'), VPN, etc.
  - Time Machine: pick a disk (macbunker is not a substitute)
  - Reboot once so login items, launch agents and preference changes all settle
  - Review what was replaced: $work/replaced/
  - Then delete $work
    (besides the replaced files it holds a decrypted copy of the snapshot, keys included, in stage/)
EOF
  if [ "$DRY" = 1 ]; then
    echo
    echo "Dry run: nothing above was changed. The snapshot was still decrypted into $work/stage/ to build"
    echo "the plan, so delete that folder now:  rm -rf \"$work\""
  fi
}

# ── other commands ───────────────────────────────────────────────────────────
cmd_verify() {
  local snapname="${1:-}" tmp n p snap
  case "$snapname" in
    /*) snap="$snapname" ;;
    "") snapname="$(latest_snapshot)"; [ -n "$snapname" ] || die "no snapshots in $SNAPDIR"; snap="$SNAPDIR/$snapname" ;;
    *)  snap="$SNAPDIR/$snapname"; [ -d "$snap" ] || snap="$LOCAL_SNAPS/$snapname" ;;
  esac
  [ -d "$snap" ] || die "snapshot not found: $snapname"
  ensure_downloaded "$snap"
  PASS="$(get_passphrase)"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/macbunker-verify.XXXXXX")"
  CLEANUP_DIR="$tmp"
  trap 'rm -rf "$CLEANUP_DIR"' EXIT
  unseal "$snap/home.tar.gz.enc" "$snap/home.sha256" "$tmp/home.tar.gz"
  n="$(tar -tzf "$tmp/home.tar.gz" | wc -l | tr -d ' ')"
  log "home archive: $n entries"
  for p in .claude/ .claude.json .ssh/ .zshrc _macbunker/defaults/; do
    if tar -tzf "$tmp/home.tar.gz" | grep -q "^$p"; then log "  ok  $p"; else warn "  MISSING $p"; fi
  done
  log "  memory dirs: $(tar -tzf "$tmp/home.tar.gz" | grep -c '/memory/MEMORY.md$' || true)   transcripts: $(tar -tzf "$tmp/home.tar.gz" | grep -c '^\.claude/projects/.*\.jsonl$' || true)"
  if [ -f "$snap/repos.tar.gz.enc" ]; then
    unseal "$snap/repos.tar.gz.enc" "$snap/repos.sha256" "$tmp/repos.tar.gz"
    log "repos archive: $(tar -tzf "$tmp/repos.tar.gz" | grep -vc '/$') file(s)"
    if tar -xzf "$tmp/repos.tar.gz" -C "$tmp" repos/_claude-project-files.tgz 2>/dev/null; then
      log "  project Claude files: $(tar -tzf "$tmp/repos/_claude-project-files.tgz" | grep -vc '/$')"
    else
      warn "  MISSING project Claude files (.claude/, CLAUDE.md, .mcp.json under repo roots)"
    fi
  fi
  log "verify OK for $(basename "$snap")"
}

cmd_list() {
  local s
  printf '%-22s %8s  %-9s %s\n' SNAPSHOT SIZE STATUS LOCATION
  ls -1 "$SNAPDIR" 2>/dev/null | grep -E '^[0-9]{4}-' | sort | while IFS= read -r s; do
    printf '%-22s %8s  %-9s %s\n' "$s" "$(hsize "$SNAPDIR/$s")" \
      "$([ -f "$SNAPDIR/$s/.complete" ] && echo complete || echo PARTIAL)" \
      "$([ -n "$(find "$SNAPDIR/$s" \( -name '.*.icloud' -o -flags +dataless \) 2>/dev/null | head -n 1)" ] && echo 'root (in iCloud only, not on this disk)' || echo root)"
  done || true
  ls -1 "$LOCAL_SNAPS" 2>/dev/null | grep -E '^[0-9]{4}-' | sort | while IFS= read -r s; do
    printf '%-22s %8s  %-9s %s\n' "$s" "$(hsize "$LOCAL_SNAPS/$s")" \
      "$([ -f "$LOCAL_SNAPS/$s/.complete" ] && echo complete || echo PARTIAL)" "LOCAL ONLY (~/.macbunker/snapshots) — run 'macbunker publish'"
  done || true
  return 0
}

cmd_status() {
  local latest age pend
  echo "macbunker $VERSION"
  echo "root:        $ROOT"
  if root_readable; then echo "root access: readable$(root_writable && echo ', writable' || echo ', NOT writable')"; else echo "root access: NOT readable from this process — run 'macbunker init' or check permissions"; fi
  latest="$(latest_snapshot)"
  if [ -n "$latest" ]; then
    age=$(( ( $(date +%s) - $(stat -f %m "$SNAPDIR/$latest") ) / 3600 ))
    echo "latest:      $latest  (${age}h ago, $(hsize "$SNAPDIR/$latest"), $([ -f "$SNAPDIR/$latest/.complete" ] && echo complete || echo PARTIAL))"
    echo "snapshots:   $(ls -1 "$SNAPDIR" | grep -c -E '^[0-9]{4}-') kept (retention $MACBUNKER_RETENTION), $(hsize "$SNAPDIR") total"
    [ "$age" -gt 48 ] && echo "             ** latest snapshot is older than 2 days **"
  else
    echo "latest:      none yet — run 'macbunker backup'"
  fi
  pend="$(pending_count)"
  [ "$pend" -gt 0 ] && echo "pending:     $pend snapshot(s) only on this disk — run 'macbunker publish'"
  if launchctl print "gui/$(uid)/$LABEL" >/dev/null 2>&1; then
    printf 'schedule:    daily at %02d:%02d, checked every 30 min (%s)' "$MACBUNKER_SCHEDULE_HOUR" "$MACBUNKER_SCHEDULE_MINUTE" "$LABEL"
    [ -f "$SCHED_MARKER" ] && printf ', last scheduled backup %s' "$(cat "$SCHED_MARKER")"
    launchctl print "gui/$(uid)/$LABEL" 2>/dev/null | grep -q 'last exit code = 0' && echo ", last tick OK" || echo ""
  else
    echo "schedule:    NOT installed — run 'macbunker schedule'"
  fi
  echo "app:         $([ -d "$APP" ] && echo "$APP (grant it Full Disk Access once)" || echo 'not built — run macbunker schedule')"
  if security find-generic-password -a "$USER" -s "$KEYCHAIN_SERVICE" >/dev/null 2>&1; then
    echo "passphrase:  in login keychain (save it in your password manager too: 'macbunker show-passphrase')"
  else
    echo "passphrase:  MISSING — run 'macbunker set-passphrase --generate'"
  fi
  if [ -z "$MACBUNKER_EXTRA_DESTS" ]; then
    echo "extra dests: none"
  else
    printf '%s\n' "$MACBUNKER_EXTRA_DESTS" | tr ':' '\n' | while IFS= read -r latest; do
      [ -n "$latest" ] || continue
      if [ -d "$latest/snapshots" ]; then
        echo "extra dest:  $latest  (newest $(ls -1 "$latest/snapshots" | grep -E '^[0-9]{4}-' | sort | tail -n 1), $(ls -1 "$latest/snapshots" | grep -cE '^[0-9]{4}-' || true) kept)"
      else
        echo "extra dest:  $latest  (NOT mounted)"
      fi
    done
  fi
  if [ -n "$MACBUNKER_MIRROR_DEST" ]; then
    if [ -d "$MACBUNKER_MIRROR_DEST/$MIRROR_IMAGE" ]; then
      echo "mirror:      $MACBUNKER_MIRROR_DEST/$MIRROR_IMAGE  ($(hsize "$MACBUNKER_MIRROR_DEST/$MIRROR_IMAGE"), last refreshed $(cat "$LOCAL/last-mirror" 2>/dev/null || echo never))"
      [ -s "$LOCAL/mirror-missing.txt" ] && echo "             ** $(wc -l < "$LOCAL/mirror-missing.txt" | tr -d ' ') item(s) had no copy after the last run: $LOCAL/mirror-missing.txt **"
      [ -s "$LOCAL/mirror-changed-on-disk.txt" ] && echo "             $(wc -l < "$LOCAL/mirror-changed-on-disk.txt" | tr -d ' ') item(s) were added or changed on the disk itself and are kept as they are: $LOCAL/mirror-changed-on-disk.txt"
    else
      echo "mirror:      $MACBUNKER_MIRROR_DEST  (NOT mounted, or never run; last refreshed $(cat "$LOCAL/last-mirror" 2>/dev/null || echo never))"
    fi
  else
    echo "mirror:      off (set MACBUNKER_MIRROR_DEST to keep a full copy of ~ on an external disk)"
  fi
  echo "repo owners: ${MACBUNKER_REPO_OWNERS:-none set (edit macbunker.conf)}"
  echo "logs:        $LOGDIR"
  return 0
}

cmd_set_passphrase() {
  local p p2 esc
  if [ "${1:-}" = "--generate" ]; then
    p="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | cut -c1-40)"
  else
    [ -t 0 ] || die "set-passphrase needs a terminal (or use --generate)"
    read -r -s -p "New passphrase (12+ chars): " p </dev/tty; echo
    read -r -s -p "Again: " p2 </dev/tty; echo
    [ "$p" = "$p2" ] || die "passphrases do not match"
    [ ${#p} -ge 12 ] || die "use at least 12 characters"
  fi
  esc="$(printf '%s' "$p" | sed 's/[\\"]/\\&/g')"
  security delete-generic-password -a "$USER" -s "$KEYCHAIN_SERVICE" >/dev/null 2>&1 || true
  printf 'add-generic-password -a "%s" -s "%s" -l "macbunker backup passphrase" -T /usr/bin/security -w "%s"\n' "$USER" "$KEYCHAIN_SERVICE" "$esc" \
    | security -i >/dev/null
  log "passphrase stored in the login keychain (service '$KEYCHAIN_SERVICE')."
  log "NOW save it in your password manager — without it every snapshot is unreadable:  macbunker show-passphrase"
  log "existing snapshots keep the OLD passphrase until they age out; take a new backup now."
}

cmd_show_passphrase() {
  local p
  p="$(security find-generic-password -a "$USER" -s "$KEYCHAIN_SERVICE" -w 2>/dev/null)" || die "no passphrase in keychain"
  printf '%s\n' "$p"
}

# A real app bundle is needed because macOS privacy controls (TCC) attribute a launchd job to its
# executable: a bare /bin/bash is a platform binary that gets denied iCloud Drive access with no prompt.
# An AppleScript applet has its own identity, so macOS can prompt once (or you grant it Full Disk Access).
build_app() {
  [ -d "$APP" ] && [ -x "$APP/Contents/MacOS/applet" ] && return 0
  local src
  src="$(mktemp "${TMPDIR:-/tmp}/macbunker.XXXXXX.applescript")"
  cat > "$src" <<'EOF'
set homeDir to POSIX path of (path to home folder)
set launcher to homeDir & ".macbunker/macbunker.sh"
set logFile to homeDir & ".macbunker/logs/launchd.log"
do shell script "/bin/bash " & quoted form of launcher & " backup >> " & quoted form of logFile & " 2>&1"
EOF
  mkdir -p "$(dirname "$APP")"
  rm -rf "$APP"
  osacompile -o "$APP" "$src" || die "osacompile failed to build $APP"
  rm -f "$src"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $LABEL" "$APP/Contents/Info.plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $LABEL" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Add :LSUIElement bool true" "$APP/Contents/Info.plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Set :CFBundleName macbunker" "$APP/Contents/Info.plist" 2>/dev/null || true
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || warn "ad-hoc codesign failed (the app still works, but macOS may re-ask for permission)"
  log "built $APP"
}

cmd_schedule() {
  mkdir -p "$LOCAL" "$LOGDIR" "$HOME/Library/LaunchAgents"
  mirror_toolkit
  [ -s "$LOCAL/macbunker.sh" ] || { safe_cp "$SCRIPT_PATH" "$LOCAL/macbunker.sh" && chmod +x "$LOCAL/macbunker.sh"; } \
    || die "could not install $LOCAL/macbunker.sh"
  build_app
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$APP/Contents/MacOS/applet</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>MACBUNKER_ROOT</key><string>$ROOT</string>
    <key>MACBUNKER_SCHEDULED</key><string>1</string>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>StartInterval</key><integer>1800</integer>
  <key>MaterializeDatalessFiles</key><true/>
  <key>StandardOutPath</key><string>$LOGDIR/launchd.log</string>
  <key>StandardErrorPath</key><string>$LOGDIR/launchd.log</string>
</dict>
</plist>
EOF
  launchctl bootout "gui/$(uid)" "$PLIST" >/dev/null 2>&1 || true
  launchctl bootstrap "gui/$(uid)" "$PLIST"
  launchctl enable "gui/$(uid)/$LABEL"
  log "scheduled daily backup at $(printf '%02d:%02d' "$MACBUNKER_SCHEDULE_HOUR" "$MACBUNKER_SCHEDULE_MINUTE") via $LABEL (checked every 30 min; a Mac asleep at that time runs it on the next check)"
  log "first run: macOS may ask whether macbunker may access iCloud Drive / Documents — click Allow, or add $APP under System Settings > Privacy & Security > Full Disk Access"
}

cmd_unschedule() {
  launchctl bootout "gui/$(uid)" "$PLIST" >/dev/null 2>&1 || true
  rm -f "$PLIST"
  log "schedule removed ($APP left in place)"
}

# Install (or upgrade) the toolkit from a git checkout into the root. Existing config files are kept.
cmd_init() {
  local gen=0 f login
  while [ $# -gt 0 ]; do
    case "$1" in
      --root) ROOT="$2"; SNAPDIR="$ROOT/snapshots"; shift 2 ;;
      --generate) gen=1; shift ;;
      *) die "unknown init option: $1" ;;
    esac
  done
  [ -f "$SCRIPT_DIR/include.txt" ] && [ -f "$SCRIPT_DIR/macbunker.conf.example" ] \
    || die "run init from a git checkout of macbunker (git clone https://github.com/bytebunkerlabs/macbunker && cd macbunker && ./macbunker.sh init)"
  case "$ROOT" in "$ICLOUD"*) [ -d "$ICLOUD" ] || die "iCloud Drive is not available; sign in to iCloud, or install elsewhere with --root DIR" ;; esac
  mkdir -p "$ROOT/snapshots" "$LOCAL" "$LOGDIR"
  safe_cp "$SCRIPT_DIR/macbunker.sh" "$ROOT/macbunker.sh" && chmod +x "$ROOT/macbunker.sh" || die "could not install $ROOT/macbunker.sh"
  cp "$SCRIPT_DIR/README.md" "$ROOT/README.md" 2>/dev/null || true
  cp "$SCRIPT_DIR/GUIDE.md" "$ROOT/GUIDE.md" 2>/dev/null || true    # the step-by-step guide travels with the backups
  write_restore_command "$ROOT"
  for f in include.txt exclude.txt mirror-exclude.txt defaults-restore.txt; do
    [ -f "$ROOT/$f" ] || cp "$SCRIPT_DIR/$f" "$ROOT/$f"
  done
  if [ ! -f "$ROOT/macbunker.conf" ]; then
    cp "$SCRIPT_DIR/macbunker.conf.example" "$ROOT/macbunker.conf"
    login="$(gh api user -q .login 2>/dev/null || git config --get github.user 2>/dev/null || true)"
    if [ -n "$login" ]; then
      sed -i '' "s|^MACBUNKER_REPO_OWNERS=.*|MACBUNKER_REPO_OWNERS=\"$login\"|" "$ROOT/macbunker.conf"
      log "macbunker.conf created; MACBUNKER_REPO_OWNERS set to \"$login\" (add your orgs there)"
    else
      log "macbunker.conf created; edit MACBUNKER_REPO_OWNERS in it so your repos count as yours"
    fi
  fi
  log "toolkit installed in $ROOT"
  MACBUNKER_ROOT="$ROOT" exec /bin/bash "$ROOT/macbunker.sh" _finish-init "$gen"
}

cmd_finish_init() { # gen
  mirror_toolkit
  if ! security find-generic-password -a "$USER" -s "$KEYCHAIN_SERVICE" >/dev/null 2>&1; then
    if [ "$1" = 1 ]; then cmd_set_passphrase --generate
    elif [ -t 0 ]; then cmd_set_passphrase
    else warn "no passphrase yet: run 'macbunker set-passphrase' (or --generate)"; fi
  fi
  cmd_schedule
  cat <<EOF

macbunker is installed.
  root:       $ROOT
  command:    macbunker   (in ~/.local/bin; add it to PATH if 'macbunker' is not found)
  next:       macbunker backup            take the first snapshot now
              macbunker show-passphrase   save the passphrase in your password manager
              macbunker status            check on it any time
  edit:       $ROOT/macbunker.conf, include.txt, exclude.txt, mirror-exclude.txt, defaults-restore.txt
EOF
}

cmd_help() {
  cat <<EOF
macbunker $VERSION — back up and restore a Mac (dotfiles, ~/.claude, apps, defaults, repos)
root: $ROOT     local mirror + staging: $LOCAL

  macbunker init [--root DIR] [--generate]   install/upgrade the toolkit from this checkout, set passphrase + schedule
  macbunker backup [--no-mirror]       snapshot now: built in ~/.macbunker/snapshots, published to <root>/snapshots/,
                                       copied to each mounted MACBUNKER_EXTRA_DESTS, then the mirror is refreshed
  macbunker publish                    push snapshots that are still only local into the root and the extra destinations
  macbunker mirror [--no-hydrate]      refresh the full copy of ~ in the encrypted image at MACBUNKER_MIRROR_DEST
                                       (--no-hydrate: skip files iCloud has evicted instead of downloading them)
  macbunker mirror open | close        mount that image to browse or copy files back / unmount it
  macbunker restore [options]          restore onto this Mac from a snapshot
      --snapshot NAME|/path          which snapshot (default: newest in root)
      --repos none|mine|all          re-clone git repos (default none; 'mine' = owners in macbunker.conf)
      --all-defaults                 apply every saved preference domain, not just defaults-restore.txt
      --no-brew --no-home --no-defaults --no-repos --no-tools   skip a step
      --dry-run                      decrypt and show what would happen, change nothing
      --yes                          do not ask for confirmation
  macbunker verify [SNAPSHOT]          decrypt + checksum a snapshot, list what is inside
  macbunker list                       snapshots with size / completeness / location
  macbunker status                     latest snapshot age, schedule, passphrase, root access
  macbunker schedule | unschedule      install / remove the daily launchd job (runs via ~/Applications/macbunker.app)
  macbunker set-passphrase [--generate]   store the encryption passphrase in the login keychain
  macbunker show-passphrase            print it (save it in your password manager!)

Edit include.txt / exclude.txt / mirror-exclude.txt / defaults-restore.txt / macbunker.conf in the root to change
what is captured.
EOF
}

case "${1:-help}" in
  init)            shift; cmd_init "$@" ;;
  _finish-init)    cmd_finish_init "${2:-0}" ;;
  backup)          shift; cmd_backup "$@" ;;
  publish)         cmd_publish ;;
  mirror)          shift; cmd_mirror "$@" ;;
  _hydrate)        shift; cmd_hydrate "$@" ;;
  restore)         shift; cmd_restore "$@" ;;
  verify)          shift; cmd_verify "$@" ;;
  list)            cmd_list ;;
  status)          cmd_status ;;
  schedule)        cmd_schedule ;;
  unschedule)      cmd_unschedule ;;
  set-passphrase)  shift; cmd_set_passphrase "$@" ;;
  show-passphrase) cmd_show_passphrase ;;
  help | -h | --help) cmd_help ;;
  *) die "unknown command: $1 (try 'macbunker help')" ;;
esac
