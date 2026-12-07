# offline-repo-sync

Keep an **offline (air-gapped) RHEL-compatible server** up to date with plain `dnf`, using nothing but a **shared folder**, and transfer **only what is new**.

Works with Rocky Linux, AlmaLinux and RHEL 8/9 (anything with `dnf` 4).

**Contents**
[1. What it does](#1-what-it-does-in-60-seconds) ·
[2. Quick start](#2-quick-start) ·
[3. Adapting it to your environment](#3-adapting-it-to-your-environment) ·
[4. The day-to-day routine](#4-the-day-to-day-routine) ·
[5. Messages and what to do](#5-messages-and-what-to-do-about-them) ·
[6. How it works](#6-how-it-works) ·
[7. Try it in VirtualBox first](#7-try-it-in-virtualbox-first) ·
[8. Limits and security](#8-limits-and-security-notes) ·
[9. Files](#9-files-in-this-repository)

---

## 1. What it does (in 60 seconds)

**The problem.** The offline server has no internet, so updates have to be carried over. A common first attempt is "copy every RPM that changed in the last 24 hours". It breaks the first time a run is skipped or a copy fails: the repository metadata then lists packages that are not on disk, and `dnf` stops with `Cannot download ... All mirrors were tried`.

**The idea.** Do not guess by time. Let the offline server *report what it has*, and ship exactly the difference.

```
      ONLINE server                    SHARE (/share/offline-repo)                OFFLINE server
  ┌──────────────────┐             ┌────────────────────────────┐            ┌──────────────────┐
  │ full mirror      │ ◄── (1) ─── │ have.txt                   │ ◄─ (1) ─── │ local repository │
  │ /srv/mirror      │             │   what the offline server  │            │ /var/local-repo  │
  │ (dnf reposync)   │             │   already has              │            │                  │
  │                  │ ─── (2) ──► │ delta/                     │ ── (3) ──► │ dnf upgrade      │
  └──────────────────┘             │   only the missing RPMs    │            └──────────────────┘
                                   │   + metadata + checksums   │
                                   └────────────────────────────┘
  (1) offline writes its inventory   (2) online ships the difference   (3) offline verifies, imports, checks
```

Why this is robust:

- **Skipped runs fix themselves.** The delta is always "mirror minus what you have", never "last 24 hours".
- **Damaged or missing files fix themselves.** The inventory contains file names *and sizes*, so a truncated RPM counts as missing and is sent again.
- **A damaged transfer is refused.** The delta carries SHA256 checksums, and the offline server checks them before importing anything.
- **Metadata always arrives last**, after the RPMs it refers to, and the offline script checks that every package listed in the metadata really exists *before* you run `dnf upgrade`.
- **Small transfers.** After the first (baseline) run only new packages travel over the share.

**Requirements**

| Where | What |
|---|---|
| Both servers | Rocky / AlmaLinux / RHEL 8 or 9, `root`, `rsync`, a shared folder mounted on both that both can **write** to (NFS, CIFS, VirtualBox shared folder, ...) |
| Online server | internet access (or an existing mirror), `dnf-plugins-core` (provides `dnf reposync`, only if this repo does the download), disk space for the full mirror |
| Offline server | disk space for the local repository |

---

## 2. Quick start

> Replace paths and repo names with your own after reading [section 3](#3-adapting-it-to-your-environment).
> Defaults used here: share mounted at `/share`, scripts in `/opt/offline-repo-sync`, repo `baseos`.

### A. Put the scripts on both servers

```bash
# online server
git clone https://github.com/<your-account>/offline-repo-sync.git /opt/offline-repo-sync
cp -r /opt/offline-repo-sync /share/            # hand a copy to the offline server via the share

# offline server
cp -r /share/offline-repo-sync /opt/offline-repo-sync

# both servers
chmod +x /opt/offline-repo-sync/*.sh
cp /opt/offline-repo-sync/offline-repo.conf.example /etc/offline-repo.conf
vi /etc/offline-repo.conf                       # at least check REPOS and the share paths
```

### B. Online server, one-time preparation

```bash
dnf install -y rsync dnf-plugins-core
dnf repolist                                    # note the repo IDs, e.g. baseos / appstream
touch /share/.mounted                           # marker file, only with the share mounted!
```

> Already have a mirror that another job keeps up to date? Set `MIRROR_UPDATE="external"`, see [3.3](#33-existing-mirror-with-several-folders).

### C. Offline server, one-time preparation

```bash
# rsync must already be installed (no internet to install it later)
mkdir -p /root/repos.bak && mv /etc/yum.repos.d/*.repo /root/repos.bak/     # no other repos!
cp /opt/offline-repo-sync/examples/local.repo.example /etc/yum.repos.d/local.repo
vi /etc/yum.repos.d/local.repo                  # section names and paths must match offline-repo.conf

/opt/offline-repo-sync/offline-import.sh
```

On a brand-new offline server this first run writes an empty inventory and then reports that the local repo is unreadable. That is **expected**, there is nothing in it yet.

### D. First cycle (the baseline)

```bash
# online server: first look how much would be shipped, then do it
DRYRUN=1 /opt/offline-repo-sync/online-sync.sh
/opt/offline-repo-sync/online-sync.sh

# offline server
/opt/offline-repo-sync/offline-import.sh        # must end with: OK: repository is consistent
dnf upgrade
```

The first run ships the **whole** repository once (for Rocky 8: BaseOS about 2 GB, AppStream about 12 GB). From then on, a cycle only carries what is new.

### Already have a local repository on the offline server?

Run `offline-import.sh` first (step C). It builds the inventory from what is already there, so the first delta only contains what is really missing.
The directory names must match the repo IDs: `/var/local-repo/<repo-id>/...`. If your old directories are named differently (for example `ubi-8-baseos-rpms`), rename them, otherwise everything counts as missing. `DRYRUN=1` shows the size before anything is written.

---

## 3. Adapting it to your environment

All settings live in **one file**, `/etc/offline-repo.conf`, used by both scripts. Copy `offline-repo.conf.example` and keep only the lines you change.
(Use another location with `OFFLINE_REPO_CONF=/path/to/file ./online-sync.sh`.)

### 3.1 Settings

| Setting | Default | Meaning | Used on |
|---|---|---|---|
| `REPOS` | `baseos` | What to ship, space separated. Repo IDs (`dnf repolist`) with `MIRROR_UPDATE="builtin"`, or folders relative to `MIRROR_DIR` with `"external"`, e.g. `epel rhel/baseos`. Each must directly contain `repodata/`. **Same on both servers.** | both |
| `SHARE_DIR` | `/share` | Mount point of the shared folder | both |
| `SHARE_MARKER` | `.mounted` | File that must exist inside `SHARE_DIR`. Protects against writing into an unmounted (empty) directory | both |
| `EXCHANGE_DIR` | `/share/offline-repo` | Working folder on the share for `delta/` and `have.txt` | both |
| `MIRROR_DIR` | `/srv/mirror` | Full mirror. Stays on the online server. Use a persistent disk, not `/tmp` | online |
| `MIRROR_UPDATE` | `builtin` | `builtin`: the script runs `dnf reposync` itself. `external`: another job already maintains the mirror, the script only reads it | online |
| `REPOSYNC_OPTS` | `--newest-only --download-metadata --delete` | Options for `dnf reposync` (only with `builtin`) | online |
| `LOCK_FILE` | `/var/lock/offline-repo-online.lock` | Prevents two parallel runs | online |
| `LOCAL_REPO_DIR` | `/var/local-repo` | Local repository, one sub-directory per repo ID | offline |
| `LOCAL_REPO_PREFIX` | `local-` | Prefix of the repo IDs in `local.repo`: prefix + `REPOS` entry with `/` replaced by `-` (`local-baseos`, `local-rhel-baseos`) | offline |
| `OFFLINE_LOCK_FILE` | `/var/lock/offline-repo-offline.lock` | Prevents two parallel runs | offline |

### 3.2 "I want to ..."

| I want to ... | Change |
|---|---|
| Use **Rocky / Alma 8 or 9** | Nothing special, repo IDs are `baseos`, `appstream` (and `extras`, `crb`) |
| Use **RHEL** | `REPOS="rhel-8-for-x86_64-baseos-rpms rhel-8-for-x86_64-appstream-rpms"` (the online server needs a valid subscription). Section names in `local.repo` become `local-` plus these IDs |
| Also update **AppStream** packages | Add `appstream` to `REPOS` on **both** servers and add the `[local-appstream]` section to `local.repo`. One-time baseline of about 12 GB |
| Use a **different share path** | `SHARE_DIR`, `EXCHANGE_DIR`, and create the marker: `touch <SHARE_DIR>/.mounted` |
| I **already have a mirror** kept by another job (cron) | `MIRROR_UPDATE="external"`, `MIRROR_DIR` = its top folder, `REPOS` = the repo folders. See [3.3](#33-existing-mirror-with-several-folders) |
| My mirror has **several folders** (`epel`, `rhel/...`) | List each repo folder in `REPOS` as a path relative to `MIRROR_DIR` |
| Keep the mirror on **another disk** | `MIRROR_DIR` |
| Put the local repo **somewhere else** | `LOCAL_REPO_DIR` **and** `baseurl` in `local.repo` |
| Keep **all versions**, not only the newest | Remove `--newest-only` from `REPOSYNC_OPTS` (needed if you depend on AppStream module streams) |
| Use a **proxy** on the online server | `proxy=http://host:port` in `/etc/dnf/dnf.conf` |
| Let **other servers** use the offline repository | Serve `LOCAL_REPO_DIR` with nginx or httpd and use an `http://` `baseurl` on the clients |
| **Verify RPM signatures** (recommended) | `gpgcheck=1` and `gpgkey=` in `local.repo`, see `examples/local.repo.example` |
| Rename the repo IDs in `local.repo` | Change `LOCAL_REPO_PREFIX` to match the section names |

Both scripts must see the **same `REPOS`** and the **same `EXCHANGE_DIR` content**.

### 3.3 Existing mirror with several folders

If a job of your own already keeps the mirror up to date (for example a daily `reposync` cron job), let it do that and only tell this tool where the mirror is: `MIRROR_UPDATE="external"`. The script then only **reads** the mirror and never changes or deletes anything in it.

Example layout (the names below `rhel/` are only an example):

```
/data/repos/8/
├── epel/                                   has repodata/ directly inside  ->  REPOS entry: epel
└── rhel/
    ├── rhel-8-for-x86_64-baseos-rpms/      has repodata/                  ->  rhel/rhel-8-for-x86_64-baseos-rpms
    └── rhel-8-for-x86_64-appstream-rpms/   has repodata/                  ->  rhel/rhel-8-for-x86_64-appstream-rpms
```

**The rule:** a `REPOS` entry is a folder that *directly* contains `repodata/`. A group folder such as `rhel/`, which only holds other repositories, is not a repository: list its sub-folders instead. To find them:

```bash
find /data/repos/8 -maxdepth 4 -type d -name repodata
```

Every result, without the trailing `/repodata` and without the `/data/repos/8/` prefix, is one `REPOS` entry. Configuration (**same `MIRROR_UPDATE`/`REPOS` meaning on both servers**):

```bash
# online server: /etc/offline-repo.conf
MIRROR_UPDATE="external"
MIRROR_DIR="/data/repos/8"
REPOS="epel rhel/rhel-8-for-x86_64-baseos-rpms rhel/rhel-8-for-x86_64-appstream-rpms"
```

On the offline server the same structure is created below `LOCAL_REPO_DIR` (`/var/local-repo/epel`, `/var/local-repo/rhel/...`). Repo IDs cannot contain `/`, so it becomes `-`:

| `REPOS` entry | `baseurl` in `local.repo` | Repo ID (section name) |
|---|---|---|
| `epel` | `file:///var/local-repo/epel/` | `local-epel` |
| `rhel/rhel-8-for-x86_64-baseos-rpms` | `file:///var/local-repo/rhel/rhel-8-for-x86_64-baseos-rpms/` | `local-rhel-rhel-8-for-x86_64-baseos-rpms` |

**When a new folder appears in the mirror later**, nothing is shipped automatically. That is deliberate, so you are never surprised by a transfer of tens of gigabytes. To include it:

1. Add it to `REPOS` in the config of **both** servers.
2. Add a section for it to `local.repo` on the offline server.
3. Run `DRYRUN=1 online-sync.sh` and look at the size, then run a normal cycle.

Folders that are not listed in `REPOS` are ignored.

**Good to know**

- The tool ships exactly what the mirror contains. If your job keeps all versions of every package (no `--newest-only`), the first delta contains all of them. `DRYRUN=1` shows the size before anything is written.
- Every folder needs `repodata/` that matches its RPMs (created by `dnf reposync --download-metadata` or by `createrepo_c`).
- Never run `online-sync.sh` while your mirror job is still writing. Chain them, see [4.3](#43-automating-it-optional).

---

## 4. The day-to-day routine

About five minutes of work per update cycle. Typical rhythm: weekly or monthly.

### 4.1 The steps

| # | Where | Command | Expected last line |
|---|---|---|---|
| 1 | online | `/opt/offline-repo-sync/online-sync.sh` | `INFO: delta published: ... (N RPMs, X GB)` |
| 2 | (share) | wait until `/share/offline-repo/delta` is visible on the offline server | |
| 3 | offline | `/opt/offline-repo-sync/offline-import.sh` | `OK: repository is consistent, ready for: dnf upgrade` |
| 4 | offline | `dnf check-update` then `dnf upgrade` | |
| 5 | offline | `dnf needs-restarting -r` (package `dnf-utils`), reboot if it asks for it | |

Rules of thumb:

- Run the online script **only after** the previous delta was imported. Otherwise it does nothing and ends with exit code 3.
- **Never run `dnf upgrade` when step 3 ended with an error** (exit code 2). Fix it first, see [section 5](#5-messages-and-what-to-do-about-them).
- Running `offline-import.sh` without a waiting delta is harmless: it only refreshes the inventory and runs the check.

### 4.2 What a normal run looks like

Online server:

```
2026-12-06 02:00:03 INFO: syncing repo baseos
2026-12-06 02:04:41 INFO: to ship: 38 RPMs, 0.62 GB
2026-12-06 02:05:10 INFO: delta published: /share/offline-repo/delta (38 RPMs, 0.62 GB)
```

Offline server:

```
2026-12-06 08:00:02 INFO: verifying checksums
2026-12-06 08:00:09 INFO: importing RPMs
2026-12-06 08:00:11 INFO: importing metadata
2026-12-06 08:00:11 INFO: delta imported
2026-12-06 08:00:12 INFO: inventory written: 1630 RPMs
2026-12-06 08:00:14 INFO: repo 'local-baseos': 1590 packages checked
2026-12-06 08:00:14 OK: repository is consistent, ready for: dnf upgrade
```

`to ship: 0 RPMs` is normal when only metadata changed. A (tiny) delta is still published so the metadata stays in sync, and the offline server imports it as usual.

### 4.3 Automating it (optional)

Both scripts are cron-friendly: they print one line per step, log with timestamps and use exit codes: 0 = ok, 1 = error, 2 = repository inconsistent (offline script), 3 = skipped because a delta is still waiting (online script).

**If another job already maintains your mirror** (`MIRROR_UPDATE="external"`), run the sync **after** that job, never in parallel. Chain them in one cron line so the sync only starts when the mirror job succeeded:

```bash
# online server, /etc/cron.d/...   (the parentheses send both outputs to the log)
0 2 * * *  root  ( /path/to/your-mirror-job.sh && /opt/offline-repo-sync/online-sync.sh ) >> /var/log/offline-repo-sync.log 2>&1
```

If this runs daily but the offline server imports weekly, the sync ends with `WARNING: previous delta not imported yet ... nothing done` (exit code 3) on most days. That is normal, not an error.

```bash
# online server: /etc/cron.d/offline-repo-sync
0 2 * * 1  root  /opt/offline-repo-sync/online-sync.sh  >> /var/log/offline-repo-sync.log 2>&1

# offline server: /etc/cron.d/offline-repo-sync  (a few hours later, the share must have delivered the delta)
0 8 * * 1  root  /opt/offline-repo-sync/offline-import.sh >> /var/log/offline-repo-sync.log 2>&1
```

Let your monitoring look for `ERROR` in the log or for a non-zero exit code. Keep `dnf upgrade` itself manual (or schedule it separately) so a human sees the result of the import first.

### 4.4 If your share is replicated slowly

If the share reaches the other server with a delay (for example through several copy steps):

- The online server may still see an **old `have.txt`**. It then ships a few RPMs the offline server already has. That is harmless, only redundant.
- The online server may still see the **old `delta` folder** and refuse with `previous delta not imported yet`. Wait until the removal has arrived and run it again.
- Leave enough time between the online run and the offline import, or simply run the import again later. It is safe to repeat.

---

## 5. Messages and what to do about them

Every message starts with a timestamp and a level: `INFO`, `WARNING`, `ERROR` or `OK`.

### 5.1 `online-sync.sh`

| Message | Meaning | What to do |
|---|---|---|
| `ERROR: must be run as root` | Started as a normal user | Use `sudo` or root |
| `ERROR: config file not found: ...` | No `/etc/offline-repo.conf` | `cp offline-repo.conf.example /etc/offline-repo.conf` |
| `ERROR: required command missing: X` | Tool not installed | `dnf install -y rsync` (or the named tool) |
| `ERROR: dnf reposync is not available` | Plugin missing (only with `builtin`) | `dnf install -y dnf-plugins-core` |
| `ERROR: MIRROR_UPDATE must be 'builtin' or 'external'` | Typo in the config | Fix `MIRROR_UPDATE` |
| `ERROR: MIRROR_UPDATE=builtin needs plain repo IDs, but 'X' is a path` | `REPOS` contains folder paths but the script is set to download itself | For an existing mirror set `MIRROR_UPDATE="external"`, otherwise use repo IDs |
| `INFO: MIRROR_UPDATE=external, using the existing mirror ... (not downloading)` | Informational | |
| `ERROR: another online-sync.sh run is still active` | Previous run (or cron) still working | Wait, check with `ps aux` for `reposync` |
| `ERROR: share not mounted: .../.mounted not found` | Share is not mounted, or the marker was never created | Mount the share. Once, with the share mounted: `touch /share/.mounted` |
| `WARNING: previous delta not imported yet ..., nothing done` (exit code 3) | `delta/` or `delta.importing/` still exists on the share. Nothing was changed | Normal while the offline server has not imported yet. Run `offline-import.sh` there. If it was imported long ago and the folder is stale, delete it. See also [4.4](#44-if-your-share-is-replicated-slowly) |
| `ERROR: reposync failed for repo 'X'` | Download failed | Look at the `dnf` error above it, see [5.4](#54-dnf-reposync-on-the-online-server). Check the repo ID with `dnf repolist` |
| `ERROR: no repository metadata in <dir>/repodata` | The `REPOS` entry is not a repository folder: wrong name, a group folder, or the mirror job has not finished | Find the right folders with `find <MIRROR_DIR> -maxdepth 4 -type d -name repodata`, see [3.3](#33-existing-mirror-with-several-folders) |
| `WARNING: ... have.txt not found, assuming the offline server has nothing yet` | No inventory on the share | Normal on the very first run. Otherwise `offline-import.sh` was never run, or the share lost the file. Use `DRYRUN=1` first: **everything** would be shipped |
| `INFO: to ship: N RPMs, X GB` | The size of the delta | If it is much bigger than expected see [5.6](#56-common-situations) |
| `INFO: dry run, nothing written to the share` | `DRYRUN=1` was set | Run again without it |
| `WARNING: removing delta.bad from an earlier failed import` | The offline server had rejected the last delta | Informational, a new delta replaces it |
| `ERROR: copying RPMs to the share failed` | Typically share full or not writable | `df -h /share`, check permissions |
| `ERROR: staged RPM count (a) does not match expected (b)` | Files were lost while copying to the share | Run again. If it repeats, check the share health |
| `INFO: delta published: ...` | Success | Continue on the offline server |

### 5.2 `offline-import.sh`

| Message | Meaning | What to do |
|---|---|---|
| `ERROR: share not mounted: ...` | Share missing | Mount it |
| `ERROR: another offline-import.sh run is still active` | Parallel run | Wait |
| `ERROR: both delta and delta.importing exist ...` | Unusual state on the share | Look at both folders. Usually delete the older one, then run again |
| `WARNING: leftover delta.importing found ..., resuming` | An earlier import was interrupted | Nothing, it continues where it stopped |
| `FAILED` next to a file name, then `ERROR: CHECKSUM ERROR: delta is damaged, NOT imported` | The delta was damaged on the way | Nothing was imported and the local repo is untouched. The folder was moved to `delta.bad`. Run `online-sync.sh` again, it creates a fresh delta. If it keeps happening, the share or the transfer path corrupts data |
| `ERROR: import of RPMs failed (disk full? permissions?)` | Copy into `LOCAL_REPO_DIR` failed | `df -h /var/local-repo`. Metadata was **not** updated, so the repo is still consistent. Fix and run again (it resumes) |
| `ERROR: metadata import failed for repo 'X'` | The delta has no metadata for X | `REPOS` differs between the two servers. Make them identical |
| `INFO: delta imported` | Success | |
| `INFO: no delta on the share, only refreshing inventory and check` | Nothing waiting | Fine. Used to re-check or to refresh `have.txt` |
| `INFO: inventory written: N RPMs` | `have.txt` updated for the next online run | |
| `ERROR: dnf cannot read repo 'local-X'` | `local.repo` wrong, or no metadata yet | Check section name = `LOCAL_REPO_PREFIX` + repo ID, `baseurl` path, and `ls LOCAL_REPO_DIR/X/repodata`. Expected before the first baseline import |
| `ERROR: MISSING: /path/file.rpm` | The metadata lists a package that is not on disk. **This is the original "404" problem, caught before dnf runs** | Run `offline-import.sh` (writes the inventory), then `online-sync.sh`, then `offline-import.sh` again. The missing files are shipped automatically |
| `ERROR: repo 'local-X' lists no packages` | Empty or unusable metadata | Same as above, or the first baseline was not imported |
| `INFO: repo 'local-X': N packages checked` | Check passed for this repo | |
| `ERROR: N problem(s) found, do NOT run dnf upgrade yet` (exit code 2) | Summary of the lines above | Fix first, then run `dnf upgrade` |
| `OK: repository is consistent, ready for: dnf upgrade` | All good | Continue with `dnf upgrade` |

### 5.3 `dnf` on the offline server

| Message | Likely cause | Fix |
|---|---|---|
| `Cannot download Packages/.../x.rpm: All mirrors were tried` | RPM listed in the metadata is missing or unreadable | Run `offline-import.sh` and follow `MISSING:`. Then the sync cycle again |
| `Failed to download metadata for repo 'local-baseos': Cannot download repomd.xml` | `baseurl` wrong or `repodata/` missing | Check `baseurl`, `ls /var/local-repo/baseos/repodata/repomd.xml` |
| `Failed to download metadata for repo 'baseos': Cannot prepare internal mirrorlist: Curl error (6)` or `Cannot find a valid baseurl for repo` | The original Rocky/Alma/RHEL repos are still enabled and dnf tries the internet | Move the other `.repo` files out of `/etc/yum.repos.d/` |
| `Metadata file does not match checksum` | Metadata files are from different syncs | `dnf clean all`. Then run the sync cycle again so the metadata is replaced as a whole |
| `Public key for x.rpm is not installed` / `GPG check FAILED` / `NOKEY` | `gpgcheck=1` but the vendor key is not imported | Check `gpgkey=` in `local.repo`; `rpm --import /etc/pki/rpm-gpg/<key file>` |
| `Problem: package X requires Y, but none of the providers can be installed` or `nothing provides Y needed by X` | The dependency is in a repo you do not mirror (often AppStream) | Add the repo to `REPOS` (section 3.2) |
| `[Errno 13] Permission denied` on repo files | SELinux label | `restorecon -R /var/local-repo` |
| `Nothing to do` / `No match for argument` | Up to date, or the package is not in the mirrored repos | |

### 5.4 `dnf reposync` on the online server

| Message | Likely cause | Fix |
|---|---|---|
| `Failed to synchronize cache for repo 'X'` | No internet, mirror problem | Test `dnf makecache` manually |
| `Curl error (6): Couldn't resolve host name` | DNS | Check DNS and network |
| `Curl error (28): Timeout was reached` | Slow link or mirror | Run again, it continues where it stopped |
| `Curl error (35)` / `(60): SSL ... certificate problem` | Proxy or TLS inspection | Configure `proxy=` and the proxy CA certificate |
| `Status code: 404 for https://...` | Mirror syncing right now, or wrong repo | Run again a bit later, check the repo ID |
| `Error: Unknown repo: 'X'` | `REPOS` contains a name that is not configured | Use the IDs from `dnf repolist` |
| `This system is not registered ...` (RHEL) | Online server not subscribed | `subscription-manager register` |

### 5.5 Shell, share and `rsync`

| Message | Cause | Fix |
|---|---|---|
| `bad interpreter: Permission denied` | No execute permission (or share/folder mounted `noexec`) | `chmod +x *.sh`, or run with `bash online-sync.sh` |
| `bad interpreter: No such file or directory`, `/bin/bash^M` | Windows line endings | `sed -i 's/\r$//' *.sh` (the repo contains a `.gitattributes` to prevent this) |
| `No space left on device (28)` | A disk is full | `df -h` on the mirror disk, the share and the offline disk |
| `rsync: failed to set times/permissions ...` | Share type without those features (CIFS, shared folders) | The scripts only use `-rt`/`-O`. Check the mount options of the share |
| `rsync error: some files/attrs were not transferred (code 23)` | One of the above | Read the lines before it |
| `Stale file handle` | NFS server restarted | Remount the share |
| New files do not show up on the other server | Directory caching or replication delay | Wait a few seconds / minutes and list again |

### 5.6 Common situations

**The delta is much bigger than expected.**
It is normal on the first run. Otherwise one of these: the inventory `have.txt` is missing or old (offline import was not run, or the share has a delay); the directory names on the offline server differ from the repo IDs; `--newest-only` was added or removed. Compare:

```bash
head -3 /share/offline-repo/have.txt          # should look like:  baseos/Packages/a/abc-1.0-1.el8.x86_64.rpm 123456
```

Use `DRYRUN=1` until the number looks right.

**`MISSING:` is still reported after a full cycle.**
The metadata lists a newest package the mirror does not contain. With `--newest-only` and AppStream module streams this can happen. Remove `--newest-only`.

**I want to start from scratch.**
Offline: empty `LOCAL_REPO_DIR/<repo>` and delete `have.txt`. Online: nothing needed, the mirror can stay. Then run the baseline again ([section 2D](#d-first-cycle-the-baseline)).

**The online mirror was lost** (disk replaced, `/tmp` cleaned). Run `online-sync.sh`: it downloads again from the internet, but only the delta travels to the share.

---

## 6. How it works

**Files on the share** (`EXCHANGE_DIR`):

| Name | Written by | Meaning |
|---|---|---|
| `have.txt` | offline | One line per RPM it has: `relative/path size`. This is the inventory |
| `delta.tmp/` | online | Delta under construction. The offline server never touches it |
| `delta/` | online | Finished delta: new RPMs, the repo metadata, `SHA256SUMS`. Appears with one atomic rename |
| `delta.importing/` | offline | Delta currently being imported (so an interrupted import can resume) |
| `delta.bad/` | offline | A delta that failed its checksum test, kept for inspection |

**The cycle**

1. Offline (end of every run): writes `have.txt`.
2. Online: `dnf reposync` updates the full mirror. `mirror − have.txt` gives the list of missing RPMs (name **and** size must match, so truncated files count as missing).
3. Online: copies the missing RPMs and the metadata into `delta.tmp/`, writes `SHA256SUMS`, renames to `delta/`.
4. Offline: renames `delta/` to `delta.importing/`, verifies the checksums, imports **RPMs first, metadata last**, removes the delta, writes a new `have.txt`.
5. Offline: asks `dnf` for the newest packages in the metadata and checks that each file exists. Only then you run `dnf upgrade`.

**Safety features**

- No time windows anywhere.
- The marker file stops both scripts from working in an unmounted share.
- The online script does nothing (exit code 3) while a delta is waiting, so a delta is never overwritten while it is being imported.
- Atomic renames: the other side never sees a half-written delta or inventory.
- Checksums protect against corruption on the way (several copy hops, flaky share).
- Lock files prevent parallel runs.
- A failed import stops *before* the metadata is replaced, so the repository stays usable and consistent.

---

## 7. Try it in VirtualBox first

You do not need the real servers to test this. The full test below with BaseOS only needs about 2 GB of data.

### 7.1 Set up

| | VM `online` | VM `offline` |
|---|---|---|
| OS | Rocky Linux 8 minimal (or Alma 8) | clone of `online` |
| Network | bridged adapter (internet) | **adapter disabled** (a real air gap) |
| Disk | at least 15 GB | at least 10 GB |

1. Install the `online` VM. Install `rsync`, `dnf-plugins-core` and the packages for the VirtualBox Guest Additions, then the Guest Additions themselves:
   ```bash
   dnf install -y rsync dnf-plugins-core kernel-devel-$(uname -r) kernel-headers gcc make perl bzip2 tar elfutils-libelf-devel
   # Devices -> Insert Guest Additions CD image
   mount /dev/cdrom /mnt && /mnt/VBoxLinuxAdditions.run && reboot
   ```
2. Shut down, **clone** it to `offline` (new MAC address), and disable the network adapter of the clone. It already contains `rsync` and the Guest Additions, so it needs no internet.
3. Add a **shared folder** to both VMs (Settings, Shared Folders): a folder on your host, name `share`, **mount point `/share`**, Auto-mount and Make Permanent ticked. Start both VMs.
4. On `online`: `touch /share/.mounted`. On `offline`: `ls -a /share` must show the marker.
5. Install the scripts on both VMs as in [section 2](#2-quick-start) with `REPOS="baseos"`. Use `gpgcheck=0` in `local.repo` for the test.

### 7.2 Tests

**Test 1, baseline.** Online: `online-sync.sh`. Offline: `offline-import.sh`. Expect `OK: repository is consistent`. Then `dnf install -y tmux` and `dnf upgrade --assumeno` work without download errors.

**Test 2, your original problem (missing and truncated files).** On offline:

```bash
cd /var/local-repo/baseos
find . -name '*.rpm' | shuf -n 20 | xargs rm
f=$(find . -name '*.rpm' | shuf -n 1); truncate -s 100 "$f"
/opt/offline-repo-sync/offline-import.sh      # prints ERROR: MISSING ... lines, exit code 2
```

Then online: `online-sync.sh` (expect about 21 RPMs), offline: `offline-import.sh`. Expect `OK`. No manual search for what is missing.

**Test 3, damaged transfer.** Repeat Test 2 up to the online run, then damage the delta before importing:

```bash
f=$(find /share/offline-repo/delta -name '*.rpm' | head -1)
printf 'X' | dd of="$f" bs=1 seek=100 conv=notrunc
/opt/offline-repo-sync/offline-import.sh      # CHECKSUM ERROR, nothing imported
```

Run `online-sync.sh` again, then the import. Expect `OK`.

**Test 4, real updates.** When the distribution publishes updates (check after a few days), run a normal cycle. Look at `du -sh /share/offline-repo/delta` before the import: that is your real transfer size per cycle.

---

## 8. Limits and security notes

- **Only the repos in `REPOS` are updated.** Packages installed from a repo you do not mirror (typically AppStream) get no updates, and installing them fails on missing dependencies. Check on an offline server with `dnf list installed | grep '@appstream'` (the last column shows the repo a package was installed from).
- **AppStream module streams** (nodejs, postgresql, ...) may be incomplete with `--newest-only`. After the first import check `dnf module list`; remove `--newest-only` if streams you need are missing.
- **Checksums protect against damage, not against tampering.** Whoever can write to the share can change RPMs and `SHA256SUMS` together. Use **`gpgcheck=1`** so `dnf` verifies the vendor signature of every RPM on the offline server.
- **Old versions stay on the offline server.** Older RPM versions are not deleted from `LOCAL_REPO_DIR`. Clean up occasionally if disk space matters (`dnf repomanage` can list old versions).
- This is a lightweight alternative to systems such as Red Hat Satellite, Foreman/Katello or Pulp. If you need approval workflows, snapshots per environment or reporting, use one of those.
- Tested logic: the scripts were exercised against a simulated repository (baseline, new and changed packages, deleted and truncated files, corrupted delta, interrupted import, parallel runs). Run the VirtualBox test with the real repositories before production.

---

## 9. Files in this repository

| File | Purpose |
|---|---|
| `online-sync.sh` | Runs on the online server: mirror, compute delta, publish |
| `offline-import.sh` | Runs on the offline server: verify, import, write inventory, check |
| `offline-repo.conf.example` | Configuration template, copy to `/etc/offline-repo.conf` |
| `examples/local.repo.example` | `dnf` repo definition for the offline server |
| `.gitattributes` | Keeps Unix line endings for the scripts |
| `_config.yml` | Optional: lets GitHub Pages render this README as a website |

**Publishing as a GitHub Pages site (optional):** repository Settings, Pages, "Deploy from a branch", branch `main`, folder `/ (root)`. The README becomes the home page.
