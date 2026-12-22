# Back up and restore with macbunker

A step-by-step guide, written for macbunker 1.5.0. For how the tool works inside, see the
[README](README.md). A copy of this guide sits in every backup folder, next to `RESTORE-ON-NEW-MAC.command`,
so it is there when you need it without a network.

**Contents**

1. [What you end up with](#1-what-you-end-up-with)
2. [Set up, once](#2-set-up-once)
3. [Back up](#3-back-up)
4. [Restore](#4-restore)
5. [When something looks wrong](#5-when-something-looks-wrong)
6. [Command reference](#6-command-reference)
7. [Where things live](#7-where-things-live)

---

## 1. What you end up with

| | Snapshots | Full copy (optional) |
|---|---|---|
| **Where** | iCloud Drive > `mac-backups/snapshots/`, and on the external disk if you add one | External disk only, inside `home-mirror.sparsebundle` |
| **Holds** | What a new Mac cannot get back from anywhere else: AI tool history and settings (Claude Code, Gemini, Antigravity, Codex, Copilot, Cursor), dotfiles, SSH and GPG keys, the list of installed apps, macOS preferences, and the unpushed and uncommitted work of every git repo | Your whole home folder, except what `mirror-exclude.txt` names (model weights by default) |
| **History** | One per day, the last 14 kept | The current state only: a file you delete on the Mac leaves the copy on the next run |
| **Each run** | A complete new archive | Only what changed since the last run |
| **Used for** | Setting up a new or wiped Mac; going back to an earlier day | Getting any file back; working from the disk on another Mac |

Both are encrypted with one passphrase.

> **Without the passphrase nothing can be restored, by anyone.** It is stored in this Mac's keychain, which
> a wipe destroys and which does not travel to another Mac. Step 2.2 is not optional.

---

## 2. Set up, once

### 2.1 Install

```bash
git clone https://github.com/bytebunkerlabs/macbunker
cd macbunker
./macbunker.sh init
```

`init` asks for a passphrase (12 characters or more; run `./macbunker.sh init --generate` to have a random
one made instead), copies the tool into iCloud Drive > `mac-backups`, and installs the daily job.

If Terminal says `macbunker: command not found` afterwards, the command is at `~/.local/bin/macbunker`: add
`~/.local/bin` to your `PATH`, or type the full path.

### 2.2 Save the passphrase

```bash
macbunker show-passphrase
```

Put what it prints in your password manager now.

### 2.3 Let the daily job read your files

Open **System Settings > Privacy & Security > Full Disk Access**, click **+**, press <kbd>Cmd</kbd>+<kbd>Shift</kbd>+<kbd>G</kbd>,
type `~/Applications`, choose **macbunker**, and turn it on.

Without this the daily job can be refused access to iCloud Drive and to an external disk, and cannot read
folders macOS protects (Mail, Messages, other apps' data). Nothing is lost if you skip it, but snapshots
then wait on the Mac until you run `macbunker publish` from Terminal.

### 2.4 Take the first backup and check it

```bash
macbunker backup
macbunker status
```

`status` should show a `latest:` line dated today that ends in `complete`, and `schedule: daily at 13:30`.

### 2.5 Optional: add an external disk

This gives you a second copy of the snapshots that needs no iCloud, plus the full copy of your home folder.

1. Plug the disk in and make a folder on it. The name of the disk is yours; `BackupSSD` is used below.

   ```bash
   mkdir /Volumes/BackupSSD/mac-backups
   ```

2. Open `macbunker.conf` (in iCloud Drive > `mac-backups`) and set these two lines:

   ```bash
   MACBUNKER_EXTRA_DESTS="/Volumes/BackupSSD/mac-backups"     # a copy of the snapshots
   MACBUNKER_MIRROR_DEST="/Volumes/BackupSSD/mac-backups"     # the full copy of your home folder
   ```

3. Run the first backup with the disk connected, from Terminal:

   ```bash
   macbunker backup
   ```

   The first run copies your whole home folder, which takes hours on a large one. Files that exist only in
   iCloud (Desktop and Documents with "Optimize Mac Storage") are downloaded a few at a time, copied, and
   handed back to iCloud. Later runs take minutes.

4. To leave folders out of the full copy, list them in `mirror-exclude.txt` (same folder as
   `macbunker.conf`). Model weights are left out by default.

---

## 3. Back up

### 3.1 Every day, automatically

Nothing to do. The job runs once a day at 13:30 (`MACBUNKER_SCHEDULE_HOUR` and `MACBUNKER_SCHEDULE_MINUTE`
in `macbunker.conf`). A Mac that is asleep at that time runs it within 30 minutes of waking. Closing the lid
pauses a run that is in progress; it carries on when the Mac wakes.

If the external disk is connected at that moment, it is updated too (this needs step 2.3). If it is not, the
snapshot still goes to iCloud and the log says the disk was skipped.

### 3.2 Right now

```bash
macbunker backup
```

### 3.3 Each time you connect the external disk

1. Plug the disk in.
2. Run:

   ```bash
   macbunker backup
   ```

3. Wait for the last line, then eject the disk.

What a good run prints (shortened: each line also starts with the date and time, and your sizes will differ):

```
snapshot 2026-03-14_133002 built locally (240M)
copied snapshot 2026-03-14_133002 to /Volumes/BackupSSD/mac-backups and verified it byte for byte (240M)
published snapshot 2026-03-14_133002 to ~/Library/Mobile Documents/com~apple~CloudDocs/mac-backups/snapshots (240M)
done: 14 snapshot(s) in ~/Library/Mobile Documents/com~apple~CloudDocs/mac-backups/snapshots, newest 2026-03-14_133002
mirror: comparing this Mac with /Volumes/BackupSSD/mac-backups/home-mirror.sparsebundle
mirror: /Users/you: 412318 item(s), 412240 in the mirror: 96 to copy, 3 to fetch from iCloud, 18 to remove
mirror: done. 412318 of 412318 item(s) have a copy (86Gi used in the image)
```

- `copied snapshot ... verified it byte for byte`: the snapshot is on the disk.
- `published snapshot`: the snapshot is in the iCloud Drive folder. iCloud then uploads it in the background;
  keep the Mac awake and online until that finishes.
- `mirror: done. N of M item(s) have a copy`: the full copy is up to date. If N is lower than M, the next
  line names a file listing what has no copy; see [section 5](#5-when-something-looks-wrong).

The disk receives the newest snapshot each time it is connected, so it holds snapshots for the days you
plugged it in, not for every day.

### 3.4 Check that backups are healthy

```bash
macbunker status     # newest snapshot and its age, the schedule, the disk, the full copy
macbunker list       # every snapshot, its size, and whether it is complete
macbunker verify     # decrypt the newest snapshot and check it against its checksum
```

`verify` ends with `verify OK for <snapshot>`. Run it once in a while: it proves the snapshot decrypts and
is intact.

---

## 4. Restore

Pick the case that matches.

| You want | Use | Section |
|---|---|---|
| A file or folder back, as it is in the latest backup | The full copy on the external disk | [4.1](#41-get-files-back-from-the-full-copy) |
| A file from the snapshot set as it was on an earlier day, or with no external disk | One snapshot, by hand | [4.2](#42-get-one-file-out-of-a-snapshot) |
| A new or wiped Mac set up like the old one | The restore command | [4.3](#43-restore-a-new-or-wiped-mac) |
| To work from the disk on someone else's Mac without changing it | Open the full copy there | [4.4](#44-work-from-the-disk-on-another-mac) |

### 4.1 Get files back from the full copy

On the Mac that makes the backups, with the disk connected:

```bash
macbunker mirror open
```

It prints where the copy is mounted and how to close it:

```
/Volumes/macbunker-mirror
Your files are under /Volumes/macbunker-mirror/home. Run 'macbunker mirror close' when you are done.
```

Copy what you need with Finder, or in Terminal:

```bash
cp -Rp "/Volumes/macbunker-mirror/home/Documents/some folder" ~/Documents/
```

Then close it, and only after that eject the disk:

```bash
macbunker mirror close
```

On a Mac that does not have macbunker: double-click `home-mirror.sparsebundle` on the disk and enter the
passphrase when macOS asks for a password. It appears in Finder as **macbunker-mirror**; eject it there when
you are done.

Inside the copy:

```
home/              everything under your home folder
extra/             folders outside your home folder that were added (by default Claude Code's temp folder)
MIRROR-INFO.txt    when it was last refreshed, what was left out on purpose, and what has no copy
```

### 4.2 Get one file out of a snapshot

Use this for a file as it was on an earlier day, or when you only have the iCloud copy. It works on any Mac
and needs only the passphrase.

1. See which snapshots exist: `macbunker list`, or look in `mac-backups/snapshots/`.
2. In Terminal, go into the snapshot's folder. In iCloud Drive that is:

   ```bash
   cd ~/Library/Mobile\ Documents/com~apple~CloudDocs/mac-backups/snapshots/2026-03-14_133002
   ```

   On the external disk: `cd /Volumes/BackupSSD/mac-backups/snapshots/2026-03-14_133002`

3. Write a list of what is inside to a text file (type the passphrase when asked), then open that file:

   ```bash
   openssl enc -d -aes-256-cbc -md sha256 -pbkdf2 -iter 200000 -in home.tar.gz.enc | tar -tzf - > ~/snapshot-contents.txt
   ```

4. Extract what you need into a new folder. Paths are written as they appear in that list, relative to your
   home folder:

   ```bash
   mkdir ~/recovered
   openssl enc -d -aes-256-cbc -md sha256 -pbkdf2 -iter 200000 -in home.tar.gz.enc \
     | tar -xzf - -C ~/recovered .ssh/config .zshrc
   ```

`bad decrypt` means the passphrase was wrong. On a large snapshot each command reads the whole archive and
takes a few minutes. A snapshot that iCloud has removed from this Mac's disk is downloaded first.

Unpushed and uncommitted repo work is in the second archive, `repos.tar.gz.enc`; the same two commands work
on it. `repos.tsv` next to it lists every repo and what was saved for it.

### 4.3 Restore a new or wiped Mac

This puts back the AI tool history and settings, dotfiles, keys, apps, preferences and repos from a
snapshot. Files that exist only in the full copy (Pictures, Mail, Messages, large project folders) are
copied back afterwards as in 4.1.

**Before you start**

- Create the user account with the **same short username** as on the old Mac. Claude Code and other tools
  store everything by full path (`/Users/<name>/...`), so a different name orphans their history.
- Have the passphrase ready.
- Close Claude Code, Codex and similar tools. Run the restore from **Terminal**, not from a terminal inside
  one of those tools: the restore replaces their state folders while it runs.
- Leave free space: the snapshot is unpacked into a work folder before anything is put in place.

**Step 1. Get the backup folder onto the Mac**

- From the external disk: plug it in. The folder is `/Volumes/BackupSSD/mac-backups`. No iCloud needed.
- From iCloud: sign in, turn on iCloud Drive, and wait until Finder shows `mac-backups` with the newest
  snapshot folder inside.

**Step 2. Optional: see the plan without changing anything**

```bash
bash /Volumes/BackupSSD/mac-backups/macbunker.sh restore --dry-run --repos mine
```

From iCloud the path is `"$HOME/Library/Mobile Documents/com~apple~CloudDocs/mac-backups/macbunker.sh"`.

A dry run still decrypts the snapshot into `~/macbunker-restore-<time>/` to build the plan. Delete that
folder afterwards; the last lines of the output give the exact command.

**Step 3. Restore**

In Finder, open the backup folder and double-click **`RESTORE-ON-NEW-MAC.command`**. Or in Terminal:

```bash
bash /Volumes/BackupSSD/mac-backups/macbunker.sh restore --repos mine
```

It shows what it is about to do and waits for `y`, then asks for the passphrase:

```
macbunker 1.5.0 restore
  snapshot:  2026-03-14_133002  (240M)
  taken on:  Sat Mar 14 13:30:02 EDT 2026 from Old MacBook Pro
  target:    /Users/you on New MacBook Pro
  steps:     xcode-clt homebrew+apps dotfiles+~/.claude defaults repos=mine tools schedule
  replaced files go to: /Users/you/macbunker-restore-2026-03-20_091500/replaced/

Proceed? [y/N] y
macbunker passphrase:
```

Then, in this order, it:

1. installs the Xcode Command Line Tools and Homebrew, then every app and package in the saved Brewfile;
2. installs oh-my-zsh if your saved shell config uses it;
3. puts back every saved file and folder. Anything already there is moved to
   `~/macbunker-restore-<time>/replaced/`, never deleted;
4. applies the saved macOS preferences listed in `defaults-restore.txt`;
5. brings back your git repos: cloned from their remote, or from a saved bundle when they had no remote or
   unpushed commits, with uncommitted changes, untracked files and `.env` files put back on top;
6. puts back project-level AI files (`CLAUDE.md`, `.claude/`, `GEMINI.md`, `.gemini/`, `AGENTS.md`, `.mcp.json`
   and similar), without overwriting any that are already there;
7. installs Claude Code and uv if the old Mac had them;
8. reloads your launch agents and turns the daily backup on again.

It ends with `restore finished` and a short list of things only you can do. It is safe to run again.

**Step 4. Finish by hand**

1. System Settings > Privacy & Security > Full Disk Access: turn on **macbunker** (as in 2.3) and your
   terminal app.
2. Sign in again where needed: App Store, password manager, `claude`, `gh auth login`, VPN.
3. Restart the Mac once.
4. Copy back what only the full copy holds (Pictures, Mail, large folders) as in 4.1.
5. Check the result, look through `~/macbunker-restore-<time>/replaced/`, then delete the whole
   `~/macbunker-restore-<time>/` folder. Besides the replaced files it holds a decrypted copy of the
   snapshot, keys included.

**Options**

| Option | Effect |
|---|---|
| `--dry-run` | Show the plan, change nothing |
| `--snapshot NAME` | Restore that snapshot instead of the newest (names as shown by `macbunker list`) |
| `--repos mine` | Bring back your own repos: those whose remote belongs to an owner in `MACBUNKER_REPO_OWNERS`, and those with no remote |
| `--repos all` | Also re-clone other people's repos you had checked out |
| `--repos none` | Leave repos alone (the default when you type the command yourself; the double-click file uses `mine`) |
| `--all-defaults` | Apply every saved preference domain, not only the list in `defaults-restore.txt` |
| `--no-brew` `--no-home` `--no-defaults` `--no-repos` `--no-tools` | Skip that step |
| `--yes` | Do not ask before starting |

A repo folder that already exists on the Mac is never touched. Its saved changes stay in
`~/macbunker-restore-<time>/stage/repos/` for you to apply by hand.

### 4.4 Work from the disk on another Mac

Plug the disk in, double-click `home-mirror.sparsebundle`, and enter the passphrase. Your files are under
`home/` in the **macbunker-mirror** volume, and you can open and edit them there.

Anything you add or change on the disk itself is kept: later backups from your own Mac never overwrite or
remove it. Those items are listed in `~/.macbunker/mirror-changed-on-disk.txt` on your Mac after its next
backup. Copy them back into your home folder when you want your Mac to have them.

Eject **macbunker-mirror** before you unplug the disk.

---

## 5. When something looks wrong

| What you see | What it means | What to do |
|---|---|---|
| `status` says `pending: N snapshot(s) only on this disk` | The daily job built the snapshot but was not allowed to write it to iCloud Drive | Run `macbunker publish` in Terminal, then give macbunker Full Disk Access (2.3) |
| `status` says `** latest snapshot is older than 2 days **` | The daily job is not running or is failing | Run `macbunker backup` in Terminal and read what it prints. If `status` says `schedule: NOT installed`, run `macbunker schedule` |
| `extra destination not mounted, skipped` or `mirror destination not mounted, mirror skipped` | The external disk was not connected, or its `mac-backups` folder is missing | Connect the disk and run `macbunker backup` |
| `extra destination is not writable from this process` | The daily job has no permission for the disk | Give macbunker Full Disk Access (2.3), or run `macbunker backup` from Terminal |
| `mirror: N item(s) have no copy yet` | Some files could not be read | Open `~/.macbunker/mirror-missing.txt`. Files under `Library/` that belong to macOS itself cannot be read by any program and will always be listed; anything else is retried on the next run |
| `mirror: N folder(s) ... could not be read (macOS privacy protection)` | The program running the backup lacks Full Disk Access | Give it to macbunker (2.3) and to your terminal app |
| `mirror: N of M item(s) would be removed ... so nothing was removed` | More than half of the copy would be deleted, which usually means a folder was unreadable or moved | If the deletion is right, run once with `MACBUNKER_MIRROR_FORCE_DELETE=1 macbunker mirror` |
| `decrypt failed ... wrong passphrase?` or `bad decrypt` | The passphrase does not match the one the snapshot was made with | Use the passphrase from your password manager. A changed passphrase applies only to snapshots taken after the change |
| `checksum mismatch ... not fully synced` | The snapshot file is incomplete (usually still downloading from iCloud) or damaged | Wait for iCloud to finish and try again, or use another snapshot with `--snapshot` |
| The disk will not eject | A backup is still writing to it, or the full copy is open | Wait for the run to finish, or run `macbunker mirror close`. Do not force the eject |
| A backup seems stuck after you closed the lid | Sleep pauses it | Open the lid; it carries on |
| The Mac shows much less free space after the first full copy | iCloud keeps what it downloaded in its own cache for a while | Nothing: macOS gives the space back when it is needed |
| `git status` is slow once in a repo under Desktop or Documents after the first full copy | Fetching an iCloud-only file and handing it back changes its "changed" time, so git re-reads it | Wait it out once, or run `git config --global core.trustctime false` |
| You lost the passphrase | | There is no way around it. If the old Mac still works, run `macbunker show-passphrase` there |

Logs of every run are in `~/.macbunker/logs/`.

---

## 6. Command reference

| Command | What it does |
|---|---|
| `macbunker backup` | Take a snapshot now, put it in iCloud Drive and on the external disk, refresh the full copy |
| `macbunker backup --no-mirror` | The same without refreshing the full copy |
| `macbunker mirror` | Refresh only the full copy |
| `macbunker mirror open` / `close` | Mount or unmount the full copy to get files back |
| `macbunker publish` | Move snapshots that are still only on this Mac into iCloud Drive and onto the disk |
| `macbunker status` | Newest snapshot, schedule, disk and full-copy state |
| `macbunker list` | Every snapshot with size and completeness |
| `macbunker verify [SNAPSHOT]` | Decrypt a snapshot and check it, changing nothing |
| `macbunker restore [options]` | Restore this Mac from a snapshot (4.3) |
| `macbunker show-passphrase` | Print the passphrase |
| `macbunker set-passphrase` | Change it; applies to snapshots taken from then on |
| `macbunker schedule` / `unschedule` | Turn the daily job on or off |
| `macbunker help` | The full list of commands and options |

---

## 7. Where things live

| Path | What |
|---|---|
| `~/Library/Mobile Documents/com~apple~CloudDocs/mac-backups/` | The backup folder in iCloud Drive: the tool, its settings, `snapshots/`, `RESTORE-ON-NEW-MAC.command` |
| `.../mac-backups/macbunker.conf` | Settings: schedule time, how many snapshots to keep, the external disk |
| `.../mac-backups/include.txt`, `exclude.txt` | What goes into a snapshot |
| `.../mac-backups/mirror-exclude.txt` | What is left out of the full copy |
| `/Volumes/<disk>/mac-backups/` | The same on the external disk, plus `home-mirror.sparsebundle` |
| `~/.macbunker/logs/` | Logs of every run |
| `~/.macbunker/mirror-missing.txt` | Items that had no copy after the last full-copy run |
| `~/.macbunker/mirror-changed-on-disk.txt` | Items changed on the disk itself and therefore left alone |
| `~/macbunker-restore-<time>/` | Work folder of a restore; delete it when you are done |
| `~/Applications/macbunker.app` | The small app the daily job runs as; this is what gets Full Disk Access |
