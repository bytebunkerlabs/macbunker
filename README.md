# macbunker

Daily, encrypted snapshot of everything on a Mac that a disk wipe or a new machine would otherwise lose,
and a one-command restore. Built after a real wipe took `~/.claude`, `~/dev`, SSH keys and shell config
with it while everything in iCloud survived, so it puts snapshots in iCloud Drive by default.

**Just want to use it? Follow the step-by-step [backup and restore guide](GUIDE.md).** This README explains
what the tool captures and how it works.

It captures:

- **AI coding tools:** `~/.claude` (memory, transcripts, settings, plugins), `~/.claude.json` (login, MCP
  servers, per-project trust), Codex, Copilot, Cursor, Gemini and Antigravity (`~/.gemini` with its chat
  history and work files, plus the desktop apps' stores), Claude Desktop (config and sessions, not its VM
  image), and every project-level `.claude/`, `.gemini/`, `.antigravity/`, `.codex/`, `CLAUDE.md`,
  `GEMINI.md`, `AGENTS.md` and `.mcp.json`, gitignored or not, including ones in folders that are not git
  repos
- **Dotfiles and secrets:** SSH and GPG keys, zsh/bash config, oh-my-zsh custom plugins, git and gh config,
  VS Code / Cursor user settings, iTerm2, `~/bin`, AWS/kube/docker credentials
- **App inventory:** a Brewfile with taps, formulae, casks, VS Code extensions, uv tools and npm globals,
  plus a listing of `/Applications` for everything else
- **macOS preferences:** every `defaults` domain, with a curated list applied on restore
- **Git repos:** remote, branch, dirty/unpushed/stash counts for every repo under `MACBUNKER_REPO_ROOTS`
  and (by default) every top-level folder of `~`; full-history bundles for anything with no remote or
  unpushed commits; patches for uncommitted work; untracked files for your own repos (and for repos with no
  remote, including ones never committed); `.env` files no remote will ever have
- **Inventory:** a listing of `~` two levels deep, so you can see what was deliberately left out (model
  weights, VMs, toolchains) and re-download it

Two optional additions turn an external disk into a complete second copy:

- **Extra destinations** (`MACBUNKER_EXTRA_DESTS`): the newest snapshot is also copied there, compared byte
  for byte, and joined by the toolkit, so that folder can restore a new Mac on its own.
- **Full mirror** (`MACBUNKER_MIRROR_DEST`): one current copy of your *whole* home folder, minus
  `mirror-exclude.txt` (model weights by default), in an encrypted disk image that any Mac can open.

Stock macOS only: bash 3.2, bsdtar, LibreSSL, launchd, `osacompile`, `hdiutil`. Restore needs nothing installed.
Tested on macOS 26 (Apple silicon). Snapshots are AES-256-CBC + PBKDF2 encrypted; the passphrase lives in
the login keychain. A typical snapshot is 100-300 MB.

## Install

```bash
git clone https://github.com/bytebunkerlabs/macbunker
cd macbunker
./macbunker.sh init            # add --generate for a random passphrase, --root DIR to install somewhere other than iCloud Drive
macbunker backup               # first snapshot
macbunker show-passphrase      # put it in your password manager NOW
```

`init` copies the toolkit into `iCloud Drive/mac-backups/` (so it survives a wipe and is reachable from a
fresh Mac), creates `macbunker.conf` from the example, stores a passphrase in your keychain, installs the daily
launchd job, and puts a `macbunker` command in `~/.local/bin`. Rerun `init` from a newer checkout to upgrade;
your config files are kept.

## Daily use

```bash
macbunker status          # is the schedule running, how old is the newest snapshot, can it reach the root
macbunker backup          # take one now
macbunker publish         # push any snapshot that is still only on this disk into the root and the extra destinations
macbunker mirror          # refresh the full home mirror now (it also runs after every backup)
macbunker list            # all snapshots
macbunker verify          # decrypt the newest one and prove it is readable
```

Edit `macbunker.conf`, `include.txt`, `exclude.txt`, `mirror-exclude.txt`, `defaults-restore.txt` in the root;
the next backup picks them up.

With an external disk, the routine each time you connect it is one command: `macbunker backup`, wait for the
`mirror: done` line, eject. The [guide](GUIDE.md#3-back-up) shows what a good run prints.

## A complete copy on an external disk

```bash
mkdir /Volumes/BackupSSD/mac-backups        # once; while this folder is missing the disk counts as unplugged
# then in macbunker.conf:
MACBUNKER_EXTRA_DESTS="/Volumes/BackupSSD/mac-backups"
MACBUNKER_MIRROR_DEST="/Volumes/BackupSSD/mac-backups"
```

After every backup, while the disk is plugged in, that folder gets:

```
mac-backups/
  macbunker.sh, *.txt, macbunker.conf, RESTORE-ON-NEW-MAC.command    the toolkit: this folder restores a Mac on its own
  README.md, GUIDE.md                                                how to use it, readable without a network
  snapshots/<timestamp>/                                             the same encrypted snapshots as the root
  home-mirror.sparsebundle                                           encrypted image, same passphrase:
      home/     everything under ~ except mirror-exclude.txt
      extra/    MACBUNKER_MIRROR_EXTRA_PATHS, folders outside ~ (default: Claude Code's temp folder)
      MIRROR-INFO.txt
```

The first mirror run copies everything; later runs copy only what changed and remove what you deleted.
`macbunker status` shows when it last ran and whether anything in `~` is still without a copy.

**Files iCloud has evicted from this Mac** (Desktop & Documents with "Optimize Mac Storage") are part of
`~` too. A plain recursive copy would download all of them onto the internal disk at once. The mirror
instead downloads them a few at a time, copies each into the image and evicts it again. The files are back
to iCloud-only afterwards, but iCloud keeps what it downloaded in its own cache (`~/Library/Caches/CloudKit`)
for a while: `df` shows less free space after a large first run, and macOS hands that cache back by itself
when the space is needed. A file larger than the free space is reported, not skipped silently. Set
`MACBUNKER_MIRROR_HYDRATE=0` to leave iCloud-only files out.

One side effect: fetching a file and evicting it again moves its change time (ctime). Git then no longer
trusts its cached state for such files and re-reads each one, downloading it from iCloud again, on the next
`git status` in a repo under Desktop or Documents. macbunker's own repo scan ignores change times for this
reason; for your own git use, `git config --global core.trustctime false` avoids the one-time slowdown.

**Using the disk on another Mac.** Plug it in and double-click `home-mirror.sparsebundle` (or run
`bash /Volumes/BackupSSD/mac-backups/macbunker.sh mirror open`), enter the passphrase, and your files are
under `home/`. You can work there: anything you add or change on the disk itself is never overwritten or
removed by a later mirror run from the source Mac. Such items are listed in
`~/.macbunker/mirror-changed-on-disk.txt` and `MIRROR-INFO.txt`; copy them back into `~` when you want the Mac
to have them (once both sides match, the mirror tracks the file again). To turn that Mac into a working
copy of this one instead, with Claude Code history and everything else in place, double-click
`RESTORE-ON-NEW-MAC.command` in the same folder (see below; it needs the same short username).

**Disk space on the source Mac.** Snapshots in iCloud Drive also occupy the internal disk until macOS
decides to evict them. `MACBUNKER_EVICT_OLDER=1` hands that space back after each backup: every snapshot but
the newest stays in iCloud only and is downloaded again when you verify or restore it.

## How the daily job works (and the one permission it needs)

A launchd job ticks every 30 minutes and launches `~/Applications/macbunker.app`, a tiny AppleScript
wrapper, which runs `macbunker backup`. The script itself decides whether today's backup is due (at or after
the time in `macbunker.conf`, once per day, tracked in `~/.macbunker/last-backup-date`). A Mac that is asleep
at that time runs it on the first tick after waking. Ticks are logged to `~/.macbunker/logs/scheduler.log`.
(launchd's own calendar scheduling is not used: it only rereads the time zone at boot, so on a Mac set up
in one zone and used in another it fires hours off until the next reboot.)

The wrapper exists because of macOS privacy controls: a launchd job that is just `/bin/bash` is silently
denied access to iCloud Drive and Documents and is never prompted. An app has its own identity, so macOS
can ask once. **On the first scheduled run, click Allow when asked whether macbunker may access iCloud Drive
and your Documents folder**, or add `~/Applications/macbunker.app` under System Settings > Privacy & Security >
Full Disk Access. With an external disk or the full mirror, give it Full Disk Access: the mirror reads all
of `~`, including folders macOS protects (Mail, Messages, other apps' data), and writes to a removable
volume. Folders it is not allowed to read are reported and their existing copies are left alone.

The local copy of the script that the schedule runs (`~/.macbunker/macbunker.sh`) is only ever replaced by a
complete copy that parses, and the job is allowed to download toolkit files iCloud has evicted. (An earlier
version copied it with a plain `cp`; when iCloud evicted the source on a full disk, the copy was left empty
and the schedule silently did nothing until someone ran `macbunker status`.)

Even without that permission nothing is lost: each backup is built in `~/.macbunker/snapshots/` first and only
then copied into the root. If the copy is refused, the snapshot waits there and `macbunker status` says so;
running `macbunker publish` (or any `macbunker backup`) from Terminal pushes it up.

## Restoring onto a wiped or brand-new Mac

1. Create the user with the **same short username as the source Mac**. `~/.claude/projects/` and
   `~/.claude.json` key everything by absolute path, so a different username orphans memory and transcripts.
2. Sign in to iCloud, turn on iCloud Drive, and wait until Finder shows `mac-backups` with the newest
   snapshot folder present (`macbunker` will force-download what it needs, but the folder must exist).
   Or plug in the external disk: its `mac-backups` folder works the same way, with no iCloud needed.
3. Easiest: in Finder, open iCloud Drive > `mac-backups` and double-click **`RESTORE-ON-NEW-MAC.command`**
   (close any Claude Code or Codex session first). It runs the restore below in Terminal. Or open
   **Terminal** (not a session inside Claude Code or Codex: restore replaces their state directories
   while it runs) and:

   ```bash
   bash "$HOME/Library/Mobile Documents/com~apple~CloudDocs/mac-backups/macbunker.sh" restore --repos mine
   ```

   Or from a fresh clone of this repo: `./macbunker.sh restore --repos mine` (it finds the iCloud root on its
   own; set `MACBUNKER_ROOT` if you installed elsewhere). Add `--dry-run` first to see the plan.

   It will, in order: install Xcode Command Line Tools, Homebrew and everything in the Brewfile; install
   oh-my-zsh if your `.zshrc` uses it; put back every path in `include.txt` (anything already there is moved
   to `~/macbunker-restore-<ts>/replaced/`, never deleted; protected `~/Library` folders are merged into);
   apply the preference domains in `defaults-restore.txt`; re-clone your repos (bundles for anything that was
   unpushed, patches for uncommitted work, `.env` files); install Claude Code and uv if they were present;
   reinstall launch agents, rebuild `macbunker.app` and re-enable the schedule.
4. Do the manual bits it prints at the end (Full Disk Access for macbunker.app and your terminal, app sign-ins,
   Time Machine) and reboot once.
5. When you are happy with the result, delete `~/macbunker-restore-<ts>/`. Besides the files that were
   replaced it holds a decrypted copy of the snapshot, keys included. A `--dry-run` leaves the same folder
   behind, because the snapshot has to be decrypted to build the plan.

To get single files back instead of restoring a whole Mac, from the full mirror or out of one snapshot by
hand, see [the guide](GUIDE.md#4-restore).

`--repos all` also re-clones third-party checkouts. `--repos none` (default) leaves repos alone; `repos.tsv`
in the snapshot tells you what existed and where. A repo that already exists on the target is never touched;
its saved patches stay in the work dir for you to apply by hand.

## What a snapshot contains

```
snapshots/2026-09-07_181501/
  manifest.txt        host, macOS version, hardware, tool versions, how to restore
  Brewfile            brew bundle dump (taps, formulae, casks, vscode, uv, npm, mas)
  apps.txt            /Applications listing
  repos.tsv           every repo: path, remote, branch, dirty, unpushed, stashes, what was captured
  home.tar.gz.enc     encrypted: include.txt paths + _macbunker/defaults/*.plist + metadata
  home.sha256         checksum of the plaintext archive (verified on restore)
  repos.tar.gz.enc    encrypted: git bundles, patches, untracked files, .env files
  repos.sha256
  toolkit/            copy of macbunker.sh and its config as of this snapshot
  .complete           written last; restore refuses to trust a snapshot without it
```

## What is not captured

In the snapshots: app binaries (reinstalled via Brewfile; the rest are listed in `apps.txt`), Keychain
(iCloud Keychain handles it), Mail/Messages/Photos, browser profiles, Docker images, Python venvs and
node_modules (rebuild them), model weights, untracked files in third-party clones, repos listed in
`MACBUNKER_REPO_SKIP`, repos whose `.git` is over the bundle size cap. The snapshots are a second layer, not
a Time Machine replacement.

The full mirror has no such list: it leaves out only what `mirror-exclude.txt` names and anything outside
`~` that is not in `MACBUNKER_MIRROR_EXTRA_PATHS` (system files, `/Applications`, Homebrew).

## Security notes

- The archives contain private keys, tokens and `.env` files. They are only ever written encrypted: tar,
  gzip and openssl run as one stream, so no plaintext archive touches the disk.
- The full mirror is an AES-256 encrypted sparse bundle with the same passphrase. While it is mounted its
  contents are readable like any volume; it is unmounted when a run ends.
- Encryption is `openssl enc -aes-256-cbc -md sha256 -pbkdf2 -iter 200000`, chosen because it works
  identically with the LibreSSL shipped in macOS and Homebrew's OpenSSL. Integrity comes from the SHA-256 of
  the plaintext, checked before anything is restored.
- The passphrase is a generic-password item in the login keychain (service `macbunker`), readable only by
  `/usr/bin/security`. The login keychain does not sync between Macs: keep the passphrase in a password
  manager or the snapshots are unreadable after a wipe.
- Changing the passphrase (`macbunker set-passphrase`) only affects new snapshots; old ones keep the old one
  until they age out, and an existing mirror image keeps the one it was created with.

## License

MIT
