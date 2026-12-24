<div align="center">

# ViciDial Migrate

**A single-script, failsafe migration for moving a ViciDial server to a new box.**

Run it **on the new server** — it pulls the database, recordings and config over SSH from the old server, re-points every IP/hostname reference, rebuilds Asterisk, and verifies the result.

[![Version](https://img.shields.io/badge/version-v3-22c55e?style=for-the-badge)](https://github.com/assassin-is-online/vicidial-migrate)
[![Bash](https://img.shields.io/badge/bash-4%2B-1e293b?style=for-the-badge&logo=gnubash&logoColor=white)](https://www.gnu.org/software/bash/)
[![Platform](https://img.shields.io/badge/platform-Linux-f59e0b?style=for-the-badge&logo=linux&logoColor=white)](https://www.kernel.org/)
[![ViciDial](https://img.shields.io/badge/ViciDial-2.14-0ea5e9?style=for-the-badge)](https://www.vicidial.com/)
[![Schema](https://img.shields.io/badge/schema-1747%20%E2%86%92%201749-8b5cf6?style=for-the-badge)](#schema-upgrades)

</div>

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [How It Works](#how-it-works)
- [Requirements](#requirements)
- [Quick Start](#quick-start)
- [Configuration (`/root/.env`)](#configuration-rootenv)
- [Command-Line Usage](#command-line-usage)
- [What Gets Migrated](#what-gets-migrated)
- [Migration Pipeline (Step by Step)](#migration-pipeline-step-by-step)
- [Schema Upgrades](#schema-upgrades)
- [Verification & Exit Status](#verification--exit-status)
- [Backups, Logs & Rollback](#backups-logs--rollback)
- [Post-Migration Checklist](#post-migration-checklist)
- [Troubleshooting](#troubleshooting)
- [Safety Notes & Limitations](#safety-notes--limitations)
- [Repository Layout](#repository-layout)

---

## Overview

`vicidial_migrate.sh` moves an existing ViciDial CE installation from an **old** server to a **new** server in one guided run.

You execute it **on the new server as `root`**. It connects to the old server over SSH, dumps and pulls the `asterisk` database, rewrites the new server's IP and hostname throughout the database and Asterisk configuration, rebuilds the dialer configuration, restarts services, and then copies the call recordings in the background with a resumable `rsync`.

The script is built for a **fresh ViciDial install on the new server** that runs the same (or newer) code and database schema as the old server. Before changing anything, it saves a rollback snapshot of the new server. If anything fails, a cleanup trap restarts local services, deletes the temporary dump on the old server, and restores the old server's shell configuration.

> [!IMPORTANT]
> The script **does not stop or decommission the old server**. It only reads from it (plus a temporary shell-quiet tweak that is restored on exit). For a clean cutover, freeze writes on the old server — stop its Asterisk and cron, or block SIP/web traffic — before the final run, and leave the old server untouched until the new one has been verified.

### The idea in one sentence

> **Instead of configuring the new server by hand, run one command on it and let it pull everything from the old server and re-point itself.**

---

## Features

- 🧭 **Runs from the new server only** — no agent, installer or extra files needed on the old server, just SSH access.
- 🛡️ **Failsafe by design** — pre-flight checks for root, tools, SSH, database, schema compatibility and disk space before any change.
- 📸 **Rollback snapshot first** — the new server's current database and configs are saved under `/root/backups/` before the restore starts.
- 🔐 **Flexible SSH auth** — OpenSSH keys, PuTTY `.ppk` keys (auto-converted with `puttygen`), passphrase-protected `.ppk` keys, or password auth via `sshpass`.
- 📦 **Automatic dependency install** — missing tools (`sshpass`, `puttygen`, `rsync`, `mysql` client, `screen`, …) are installed via `dnf`, `yum`, `apt-get` or `apk` (disable with `--no-install-deps`).
- 🗄️ **Verified database transfer** — remote `mysqldump | gzip`, `scp`, gzip integrity test and MD5 comparison before anything is dropped.
- ⬆️ **Schema catch-up** — upgrades older databases to the new server's schema (`1747 → 1748` and `1747/1748 → 1749`).
- 🔁 **Complete server re-point** — runs ViciDial's `ADMIN_update_server_ip.pl`, fixes URLs/API entries/webservers/templates/caller codes/recording links, rewrites `/etc/asterisk` and `/etc/astguiclient.conf`, and flags `rebuild_conf_files='Y'`.
- 🎙️ **Resumable recordings copy** — `rsync --partial` of `monitorDONE` runs **after** the dialer is back online, so the bulk transfer adds no downtime.
- 🧰 **Optional `--full` mode** — also pulls web, sounds, voicemail, config and bin files using ViciDial's own `ADMIN_backup.pl` archive.
- 🩺 **Self-verifying** — finishes with a PASS/WARN checklist (leads, schema, server IP, leftover old references, Asterisk liveness, recording links) and a meaningful exit code.
- 🧹 **Self-cleaning** — restores the old server's `.bashrc`, removes the remote dump, deletes temporary converted keys, and prints the rollback snapshot path.

---

## How It Works

```text
   OLD SERVER (source)                              NEW SERVER  (run as root)
   ───────────────────                              ─────────────────────────
   asterisk DB  ────── mysqldump | gzip ── scp ───▶  restore + schema catch-up
   monitorDONE  ────── rsync (resumable) ─────────▶  copied AFTER restart
   ADMIN_backup ────── scp (with --full) ─────────▶  web / sounds / voicemail / conf / bin
                                                     │
                                                     ├─ stop local dialer
                                                     ├─ snapshot local DB + configs
                                                     ├─ re-point old IP/host → new
                                                     ├─ rebuild + restart services
                                                     └─ verify → PASS / WARN
```

| Phase | What happens | Dialer downtime? |
|---|---|---|
| 1. Pre-flight | Connectivity, tools, SSH, DB reachability, schema check, disk space, optional dry-run | None |
| 2. Snapshot | Stops local dialer, dumps new-server DB and configs for rollback | Starts |
| 3. Pull DB | Remote `mysqldump`, MD5 verified `scp` to the new server | Yes |
| 4. Restore | Drop/recreate DB, import dump, run schema catch-up | Yes |
| 5. Re-point | `ADMIN_update_server_ip.pl`, SQL fix-ups, config rewrite | Yes |
| 6. Optional full archive | `ADMIN_backup.pl` pull and extraction (`--full` only) | Yes |
| 7. Rebuild + restart | `rebuild_conf_files='Y'`, start Asterisk, `ADMIN_keepalive_ALL.pl` | Ends |
| 8. Recordings | Resumable `rsync` of `/var/spool/asterisk/monitorDONE` | No |
| 9. Verify | Checklist and PASS/WARN summary | No |

---

## Requirements

### New server (run from here)

| Requirement | Details |
|---|---|
| OS | Linux with `bash` 4+, `systemd`, `screen` and `asterisk` installed |
| ViciDial | Fresh ViciDial CE install (typically 2.14) with `/usr/share/astguiclient` and `/etc/astguiclient.conf` |
| User | `root` |
| Local DB access | `mysql` and `mysqldump` work as root without a password (standard ViciDial setup) |
| SSH client | `ssh`, `scp`, `rsync` (auto-installed if missing) |
| Disk | Enough free space for the DB dump, rollback snapshot, and recordings (~110% of old `monitorDONE`) |
| Schema | `ExpectedDBSchema` in `/etc/astguiclient.conf` must be **equal to or newer than** the old DB schema |

### Old server (source)

| Requirement | Details |
|---|---|
| SSH access | `root` (or `SSH_USER`) login on `SSH_PORT` with a key or password |
| Commands | `mysql`, `mysqldump`, `gzip`, `md5sum`, `find`, `du`, `rsync`, `perl` and the astguiclient scripts under `/usr/share/astguiclient` |
| DB access | Passwordless `mysql` / `mysqldump` for the SSH user (standard ViciDial setup) |
| For `--full` | `perl /usr/share/astguiclient/ADMIN_backup.pl` must work on the old server |

### Network & access

- The new server must reach the old server on `SSH_PORT` (default `22`).
- The old server may print a login banner from `~/.bashrc` — the script detects this and temporarily adds a quiet guard (restored on exit). If `/etc/profile.d` prints to stdout, the script stops and tells you.

> [!NOTE]
> The script assumes both servers use the same database name — `asterisk` by default. Override it with the `DB` environment variable only if your installation is non-standard.

---

## Quick Start

### 1. Clone the repository on the new server

```bash
git clone https://github.com/assassin-is-online/vicidial-migrate.git
cd vicidial-migrate
chmod +x vicidial_migrate.sh
```

Or download just the script:

```bash
curl -fsSLO https://raw.githubusercontent.com/assassin-is-online/vicidial-migrate/main/vicidial_migrate.sh
chmod +x vicidial_migrate.sh
```

### 2. Create `/root/.env`

```bash
cp .env.example /root/.env
chmod 600 /root/.env
nano /root/.env
```

Minimal example (SSH key authentication):

```dotenv
SSH_HOST=203.0.113.10
SSH_SERVER_NAME=dialer.old-domain.com
SSH_PORT=22
SSH_USER=root
SSH_KEY_FILE=/root/key.ppk
```

Minimal example (password authentication):

```dotenv
SSH_HOST=203.0.113.10
SSH_SERVER_NAME=dialer.old-domain.com
SSH_PORT=22
SSH_USER=root
SSH_PASSWORD="yourOldServerRootPassword"
```

### 3. Run a dry run

```bash
./vicidial_migrate.sh --dry-run --no-install-deps
```

The dry run performs every pre-flight check — SSH login, old DB reachability, lead count, schema compatibility, recording size vs. local free space — and exits **without changing anything**. Drop `--no-install-deps` if you want missing tools installed during pre-flight.

### 4. (Recommended) take a VM snapshot of both servers

Take a hypervisor snapshot or full backup of the old and new servers before the real run. The script's own rollback snapshot only covers the new server.

### 5. Freeze the old server (for a clean cutover)

Stop new activity on the old server so the pulled DB and recordings are consistent:

```bash
# On the OLD server
systemctl stop crond
asterisk -rx 'core stop now'
```

### 6. Run the migration

```bash
# Database + call recordings (most common)
./vicidial_migrate.sh --force

# Database only
./vicidial_migrate.sh --force --skip-recordings

# Database + recordings + web/sounds/voicemail/conf/bin archive
./vicidial_migrate.sh --force --full
```

### 7. Watch for `=== MIGRATION OK ===`

At the end the script prints a verification block and either `=== MIGRATION OK ===` (exit `0`) or `WARN: migration finished with issues` (exit `1`). Review the [Post-Migration Checklist](#post-migration-checklist), test calls, then decommission the old server when you are confident.

---

## Configuration (`/root/.env`)

The script reads `KEY=value` lines from `/root/.env` by default. Quotes around values are optional. **Do not use inline comments** — the parser treats everything after `=` as the value. Keep the file readable only by root:

```bash
chmod 600 /root/.env
```

### Connection settings

| Key | Required | Default | Description |
|---|---|:---:|---|
| `SSH_HOST` | ✅ | — | IP address (or hostname) of the **old** server. Also used as the old IP when re-pointing. |
| `SSH_SERVER_NAME` | — | `SSH_HOST` | Hostname/FQDN of the **old** server as ViciDial knows it. Used to rewrite hostname references. Set it whenever the old server has a hostname. |
| `SSH_PORT` | — | `22` | SSH port on the old server. |
| `SSH_USER` | — | `root` | SSH user on the old server. Must be able to run `mysql`, `mysqldump`, `rsync` and the astguiclient scripts. |

### Authentication settings

| Key | Required | Description |
|---|---|:---:|
| `SSH_KEY_FILE` | one of key/password | Path to a private key: OpenSSH or PuTTY `.ppk`. Absolute path, `~/...`, or a path relative to the `.env` file's directory. **Takes precedence over `SSH_PASSWORD`.** |
| `SSH_KEY_PASSPHRASE` | — | Passphrase when the key is encrypted. Used for `.ppk` conversion. |
| `SSH_PASSWORD` | one of key/password | Password for the old server. Used only when `SSH_KEY_FILE` is empty. Requires `sshpass` (auto-installed). |

#### Using an OpenSSH key (recommended)

```bash
# On the NEW server
ssh-keygen -t ed25519 -f /root/.ssh/id_migrate -N ""
ssh-copy-id -i /root/.ssh/id_migrate.pub root@203.0.113.10
chmod 600 /root/.ssh/id_migrate
```

```dotenv
SSH_KEY_FILE=/root/.ssh/id_migrate
```

#### Using a PuTTY `.ppk` key

Copy the `.ppk` to the new server (e.g. `/root/key.ppk`), then:

```dotenv
SSH_KEY_FILE=/root/key.ppk
SSH_KEY_PASSPHRASE=yourKeyPassphrase
```

- The script detects `.ppk` files by their `PuTTY-User-Key-File-` header and converts them to a temporary OpenSSH key with `puttygen` (in a `chmod 700` directory that is deleted on exit).
- Leave `SSH_KEY_PASSPHRASE` empty for an unencrypted `.ppk`.

> [!TIP]
> Encrypted **OpenSSH** keys cannot prompt for a passphrase in the script's non-interactive SSH mode. Use an unencrypted OpenSSH key, or convert the key to `.ppk` (PuTTYgen → *Conversions → Export OpenSSH key* / save as `.ppk`) and set `SSH_KEY_PASSPHRASE`.

#### Password authentication

```dotenv
SSH_PASSWORD="yourOldServerRootPassword"
```

Password mode uses `sshpass -e` with the password passed through the `SSHPASS` environment variable (not on the command line).

### Environment variables (optional overrides)

These are read from the environment, **not** from `.env`:

| Variable | Default | Description |
|---|---|---|
| `ENV_FILE` | `/root/.env` | Path to the credentials/connection file. |
| `BACKUP_ROOT` | `/root/backups` | Where rollback snapshots and migration logs are written. |
| `DB` | `asterisk` | ViciDial database name (must match on old and new servers). |

```bash
BACKUP_ROOT=/data/backups ./vicidial_migrate.sh --dry-run
```

---

## Command-Line Usage

```text
vicidial_migrate.sh [--dry-run] [--force] [--skip-recordings] [--full] [--no-install-deps] [-h|--help]
```

| Flag | Description |
|---|---|
| `--dry-run` | Run pre-flight checks only and exit. Does not stop services, snapshot, restore, or modify anything. Missing tools may still be auto-installed unless `--no-install-deps` is also given. |
| `--force` | **Required for a real migration.** Confirms you understand the local database will be dropped and replaced. |
| `--skip-recordings` | Do not copy `monitorDONE`. Also skips the remote recordings size/disk-space check. |
| `--full` | Also pull the old server's `ADMIN_backup.pl` archive and extract `CONF`, `BIN`, `WEB`, `SOUNDS` and `VOICEMAIL` onto the new server. **Overwrites those directories on the new server.** |
| `--no-install-deps` | Never install packages; abort if a required command is missing. |
| `-h`, `--help` | Print the built-in usage/help text and exit. |

Flags can be combined in any order.

### Examples

```bash
# Show built-in help
./vicidial_migrate.sh --help

# Pre-flight only, never install anything
./vicidial_migrate.sh --dry-run --no-install-deps

# Database + recordings (default full migration)
./vicidial_migrate.sh --force

# Database only (fastest cutover, copy recordings later)
./vicidial_migrate.sh --force --skip-recordings

# Database + recordings + web/sounds/voicemail/conf/bin archive
./vicidial_migrate.sh --force --full

# Dry run against an alternate env file / backup directory
ENV_FILE=/root/test.env BACKUP_ROOT=/data/backups ./vicidial_migrate.sh --dry-run
```

### Exit status

| Code | Meaning |
|---:|---|
| `0` | Migration completed and every verification check passed — or a dry run finished successfully. |
| `1` | Pre-flight failed, the migration aborted (cleanup trap ran), or verification reported one or more WARN issues. |

---

## What Gets Migrated

| Area | Default | With `--full` | Notes |
|---|:---:|:---:|---|
| `asterisk` database | ✅ | ✅ | All tables, routines, triggers and events (`mysqldump --routines --triggers --events --hex-blob`). |
| Schema catch-up | ✅ | ✅ | Supported upgrades only — see [Schema Upgrades](#schema-upgrades). |
| Server IP / hostname re-point | ✅ | ✅ | `ADMIN_update_server_ip.pl` plus direct SQL fix-ups (see pipeline). |
| Asterisk configs | ✅ | ✅ | Old host/IP rewritten across `/etc/asterisk` and `VARserver_ip` in `/etc/astguiclient.conf`; `rebuild_conf_files='Y'` lets ViciDial regenerate them. |
| Call recordings | ✅ | ✅ | `rsync -a --partial` of `/var/spool/asterisk/monitorDONE`, resumable, file counts compared. |
| Web files (`/var/www/html/...`) | ❌ | ✅ | Pulled via `ADMIN_backup.pl` archive (`WEB`). |
| Sounds, voicemail, conf, bin | ❌ | ✅ | `SOUNDS`, `VOICEMAIL`, `CONF`, `BIN` components. `LINUX` is not extracted. |
| OS packages, Asterisk/ViciDial code | ❌ | ❌ | New server must already have its ViciDial install. |
| Crontab, SSL certs, firewall/NAT, DNS, SIP/DID provider routing | ❌ | ❌ | Configure manually after migration. |

### Database fixes performed during re-point

The script updates the migrated database so it no longer points at the old server:

- **`servers`** — `server_ip` (via `ADMIN_update_server_ip.pl`), `alt_server_ip = <new host>`, `recording_web_link = 'ALT_IP'`, `web_socket_url = wss://<new host>:8089/ws`, `asterisk_version` (detected from `asterisk -V`, with `core show version` tried first and `18.21.0-vici` as the last-resort default), `rebuild_conf_files = 'Y'`.
- **`system_settings`** — `sounds_web_server = https://<new host>`.
- **`vicidial_conf_templates`, `vicidial_webservers`, `vicidial_urls`, `vicidial_api_urls`, `vicidial_api_urls_archive`** — old hostname replaced with the new hostname.
- **`vicidial_inbound_caller_codes`** — `server_ip` old → new.
- **Recording log tables** (`recording_log`, `recording_log_archive`, `twoday_recording_log`, `recording_log_deletion_queue`, `gateway_recording_log`) — `location` old IP/host → new.
- **`vicidial_manager`** — stale rows for the old `server_ip` are deleted.

> [!NOTE]
> The SQL fix-ups are best-effort: if an optional table is missing, the script logs a WARN and continues. Two critical checks are enforced — `servers.server_ip` must equal the new IP and no `servers` row may still reference the old IP — otherwise the script aborts.
>
> If your deployment uses a custom WSS port/path or web URL scheme, review `web_socket_url` and `sounds_web_server` after migration.

---

## Migration Pipeline (Step by Step)

### Step 0 — Pre-flight

1. Verifies it is running as `root` and the env file exists.
2. Reads SSH settings, resolves `SSH_KEY_FILE` (including `~/` and paths relative to the env file), and detects `.ppk` keys.
3. Ensures required commands exist, auto-installing them unless `--no-install-deps` is set. Install log: `/tmp/vicidial_migrate_install.log`.
4. Determines the **new** server's IP (first IPv4 from `hostname -I`), hostname (`hostname -f`) and expected schema (`ExpectedDBSchema` in `/etc/astguiclient.conf`).
5. In a real run only, checks the old server's login shell. If it prints a banner on non-interactive logins (which would corrupt `scp`/`rsync` streams), it prepends a temporary quiet guard to the old server's `~/.bashrc` (backed up to `~/.bashrc.vicidial-migrate.bak` and restored on exit).
6. Connects to the old server and reads the lead count and `db_schema_version` from its `asterisk` database.
7. **Schema check**: aborts if the old schema is newer than the new server's code/schema; warns if there is no supported auto-upgrade path.
8. **Disk check** (unless `--skip-recordings`): requires local free space of at least ~110% of the old `monitorDONE` size.
9. `--dry-run` stops here and prints what would be done.
10. Real runs require `--force`.

### Step 1 — Stop local dialer services

Stops `crond`, runs `asterisk -rx 'core stop now'`, quits the ViciDial/Asterisk `screen` sessions (`AST*`, `asterisk`, `Timeclock`, `Gaps*`), and kills `FastAGI` processes.

### Step 2 — Snapshot the new server (rollback point)

Creates `$BACKUP_ROOT/pre_migrate_<timestamp>/` (default `/root/backups/pre_migrate_<timestamp>/`) containing:

- `current_<db>_<timestamp>.sql.gz` — compressed `mysqldump` of the new server's **current** database.
- `current_configs_<timestamp>.tar.gz` — tar of `/etc/asterisk`, `/etc/astguiclient.conf`, `/var/www/html/vicidial`, `/var/www/html/agc`.

This is your rollback point. See [Backups, Logs & Rollback](#backups-logs--rollback).

### Step 3 — Pull the old database

1. On the old server: `mysqldump --routines --triggers --events --hex-blob --lock-tables --default-character-set=utf8mb4 <db> | gzip -1 > ~/migrate_<db>_<timestamp>.sql.gz`.
2. Reads the remote MD5, copies the dump with `scp` into the snapshot directory, tests it with `gzip -t`, and compares MD5 checksums.
3. Deletes the temporary dump from the old server.
4. Keeps a local copy of the pulled dump in the snapshot directory.

### Step 4 — Restore and catch up the schema

1. Reads the existing database's default character set and collation.
2. Drops and recreates the database, then imports the pulled dump.
3. Verifies the imported database is queryable and logs the lead count.
4. Applies supported schema catch-up steps (see [Schema Upgrades](#schema-upgrades)).

### Step 5 — Re-point to the new server

1. If the IP changed, runs `perl /usr/share/astguiclient/ADMIN_update_server_ip.pl --old-server_ip=<old> --server_ip=<new> --auto` up to 3 times, waiting for the `SERVER IP ADDRESS CHANGE FOR VICIDIAL FINISHED` marker. Log: `<snapshot>/update_server_ip.log`.
2. Runs the database fix-ups listed in [What Gets Migrated](#what-gets-migrated).
3. Replaces the old hostname and old IP across every file in `/etc/asterisk`, and sets `VARserver_ip` in `/etc/astguiclient.conf`.

### Step 6 — Optional full archive (`--full`)

1. Runs `ADMIN_backup.pl --archive_path=/root` on the old server and finds the newest `/root/*_ALL_*.tar.gz`.
2. Copies the archive into the snapshot directory and extracts the `CONF`, `BIN`, `WEB`, `SOUNDS` and `VOICEMAIL` components onto `/` (the `LINUX` component is skipped).
3. Rewrites the old hostname in `/etc/asterisk` again.

> [!WARNING]
> `--full` **overwrites** web, sounds, voicemail, config and bin files on the new server. It is intended for a fresh new server that should inherit the old server's customizations, not for merging with existing changes.

### Step 7 — Rebuild configs and restart

1. Sets `servers.rebuild_conf_files = 'Y'`.
2. Starts `crond`, launches Asterisk in a `screen` session if it is not already running (waiting up to ~60 seconds for it to answer), and runs `ADMIN_keepalive_ALL.pl`.
3. Log: `<snapshot>/keepalive.log`.

### Step 8 — Copy recordings

Unless `--skip-recordings` is set:

```text
rsync -a --partial --stats <old>:<REC_DIR>/ <REC_DIR>/
```

where `REC_DIR=/var/spool/asterisk/monitorDONE`. The transfer runs **after** the dialer is back up, so downtime is limited to the DB restore window. It is resumable: if interrupted, re-running `rsync` (or the migration) continues where it stopped. Local and remote file counts are logged and compared. Log: `<snapshot>/recordings_rsync.log`.

### Step 9 — Verification

See [Verification & Exit Status](#verification--exit-status). The script prints the rollback snapshot path at the end.

### On failure (cleanup trap)

Whatever happens, the exit trap runs:

- If the DB restore had **not** started yet and services were stopped, it **restarts the local dialer services**.
- If a failure happened **during** the DB restore, it does **not** auto-start Asterisk (to avoid running on a half-imported database); it only starts `crond` and prints a message to verify DB integrity first.
- Removes the temporary dump from the old server.
- Restores the old server's `~/.bashrc` from `~/.bashrc.vicidial-migrate.bak`.
- Deletes the temporary converted-key directory.

---

## Schema Upgrades

The script compares the old database's `system_settings.db_schema_version` with the new server's `ExpectedDBSchema` (from `/etc/astguiclient.conf`).

| Old schema | New schema | Auto-upgrade | What is added |
|---:|---:|:---:|---|
| `1747` | `1748` | ✅ | `system_settings.webrtc_ping_url`, `system_settings.webrtc_ping_auth_token` |
| `1748` | `1749` | ✅ | `custom_six` … `custom_ten` (`TEXT`) on `vicidial_campaigns` and `vicidial_inbound_groups`, NULLs normalized to empty strings |
| `1747` | `1749` | ✅ | Both steps above, applied in order |
| any | older than old | ❌ | Aborts: *"old DB schema is NEWER than this server's code; downgrade is not supported"* |
| other older | — | ⚠️ | Warns that no auto-upgrade exists; continues, but final verification will flag the schema mismatch |

- Each column is added only if it does not already exist, so a partially upgraded database is handled safely.
- Each step updates `db_schema_version` and `db_schema_update_date` in `system_settings`.

---

## Verification & Exit Status

A migration is reported as **`=== MIGRATION OK ===`** (exit `0`) only when every check passes. Otherwise the script prints `WARN: migration finished with issues` and exits `1`.

| Check | Requirement |
|---|---|
| Leads imported | `vicidial_list` has more than 0 rows |
| Schema version | New DB `db_schema_version` equals `ExpectedDBSchema` |
| Server IP | `servers.server_ip` equals the new server IP |
| Config residue | No old hostname/IP references remain in `/etc/asterisk` or `/etc/astguiclient.conf` |
| Phone/carrier/DID rows | No `phones`, `vicidial_server_carriers` or `vicidial_inbound_dids` rows use the old IP |
| Recording links | No `recording_log` / `recording_log_archive` `location` values use the old IP or hostname |
| Recordings | `rsync` did not fail (skipped counts as pass) |
| Asterisk | `asterisk -rx 'core show version'` responds |

### Reading the final report

```text
[... ] --- verification ---
[... ]   leads: old=152340 new=152340
[... ]   users=42 phones=88 schema=1749 server_ip=203.0.113.25
[... ]   asterisk: 88 sip peers [Monitored: 80 online, 8 offline Unmonitored: 0 online, 0 offline]
[... ]   screens: 11 | recordings: ok | old-host residue: 0 | old-IP rows: 0 | old recording links: 0
[... ] === MIGRATION OK ===
[... ] rollback snapshot: /root/backups/pre_migrate_20260101-120000/current_asterisk_20260101-120000.sql.gz
```

- `leads: old=… new=…` differing is only informational — the old server may still have been live during the dump.
- `old-IP rows` covers `phones`, `vicidial_server_carriers`, `vicidial_inbound_dids` (`server_ip` and `filter_server_ip`).
- Any WARN line indicates what needs manual attention before going live.

---

## Backups, Logs & Rollback

### Snapshot directory contents

Everything for a run lives in `$BACKUP_ROOT/pre_migrate_<timestamp>/` (default `/root/backups/`):

| File | Contents |
|---|---|
| `current_<db>_<timestamp>.sql.gz` | Pre-migration database of the **new** server (rollback point) |
| `current_configs_<timestamp>.tar.gz` | Pre-migration `/etc/asterisk`, `/etc/astguiclient.conf`, `/var/www/html/vicidial`, `/var/www/html/agc` |
| `migrate_<db>_<timestamp>.sql.gz` | The dump pulled from the old server |
| `*_ALL_*.tar.gz` + `full/` | Full backup archive from the old server (`--full` only) |
| `update_server_ip.log` | Output of `ADMIN_update_server_ip.pl` |
| `repoint.log` | SQL re-point errors (warns) |
| `recordings_rsync.log` | rsync log for recordings |
| `keepalive.log` | Output of `ADMIN_keepalive_ALL.pl` |

Other logs:

| Path | Contents |
|---|---|
| `/tmp/vicidial_migrate_install.log` | Auto-install output for missing dependencies |

### Manual rollback (new server)

The script has no automatic rollback mode; use the snapshot it created. Example for the default `asterisk` database:

```bash
STAMP=20260101-120000                  # timestamp of the run (see the printed snapshot path)
SNAP=/root/backups/pre_migrate_$STAMP

# 1. Stop dialer services
asterisk -rx 'core stop now'
systemctl stop crond
pkill -f '/usr/share/astguiclient/FastAGI' || true

# 2. Restore the pre-migration database
mysql -e 'DROP DATABASE IF EXISTS `asterisk`; CREATE DATABASE `asterisk`;'
zcat "$SNAP/current_asterisk_$STAMP.sql.gz" | mysql asterisk

# 3. Restore pre-migration configs
tar xzf "$SNAP/current_configs_$STAMP.tar.gz" -C /

# 4. Restart services and keepalive
systemctl start crond
screen -dmS asterisk /usr/sbin/asterisk -vvvvvvvvvvvvvvvvvvvvvgcT
perl /usr/share/astguiclient/ADMIN_keepalive_ALL.pl
```

- If your database is not named `asterisk`, substitute its name consistently.
- If the database had a non-default charset/collation, recreate it with the same settings before importing.
- The snapshot reflects the **new server's** state before migration. The old server is untouched (other than the temporary dump/banner guard) and remains your ultimate fallback.

> [!CAUTION]
> Re-running the script **after** the new server is live will overwrite the new server's database and configs with the old server's data. Only re-run before cutover, or after switching traffic back to the old server.

---

## Post-Migration Checklist

- [ ] Confirm the final report shows `=== MIGRATION OK ===` (exit code `0`).
- [ ] Log in to the ViciDial admin and agent screens.
- [ ] Place a test outbound call and receive a test inbound call (DID routing / carrier IP whitelisting may still point at the old server IP).
- [ ] Test the WebRTC softphone — the script sets `web_socket_url = wss://<new host>:8089/ws`; adjust if you use a custom port, proxy or certificate.
- [ ] Verify audio/sounds load — check `sounds_web_server = https://<new host>`.
- [ ] Play back a recent and an old recording (checks recording links and the `monitorDONE` copy).
- [ ] Review carriers, DIDs and phones under Admin → Carriers / Inbound / Phones for any remaining old IP references.
- [ ] Update DNS records and firewall/NAT rules to point at the new server.
- [ ] Confirm SSL certificates, web server config and crontab entries on the new server.
- [ ] If recordings were skipped or failed, copy them:
  ```bash
  rsync -a --partial --stats -e "ssh -i /root/.ssh/id_migrate" \
    root@OLD_IP:/var/spool/asterisk/monitorDONE/ /var/spool/asterisk/monitorDONE/
  ```
  (Use an OpenSSH key for `ssh`, or convert a `.ppk` first: `puttygen key.ppk -O private-openssh -o /root/.ssh/id_migrate && chmod 600 /root/.ssh/id_migrate`.)
- [ ] Keep the old server stopped/offline for a few days as a fallback, then decommission it.
- [ ] Remove `SSH_PASSWORD` from `/root/.env` once key authentication is working.

---

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `required command not found: …` | Missing tool and `--no-install-deps` was used, or unsupported package manager | Re-run without `--no-install-deps`, install the tool manually, or check `/tmp/vicidial_migrate_install.log`. |
| `could not install package …` | Package repo/network issue | Inspect `/tmp/vicidial_migrate_install.log`; install the package manually and re-run. |
| `failed to convert '<key>'` | `.ppk` is passphrase-protected but `SSH_KEY_PASSPHRASE` is missing/wrong | Set `SSH_KEY_PASSPHRASE` in `/root/.env` (or use an unencrypted key). |
| SSH key auth fails with an encrypted OpenSSH key | Script runs SSH non-interactively (`BatchMode`) and cannot prompt | Use an unencrypted OpenSSH key, or convert the key to `.ppk` and set `SSH_KEY_PASSPHRASE`. |
| `remote shell still writes to stdout` | Old server prints a banner from `/etc/profile.d` (not `~/.bashrc`) | Remove/quiet the profile.d script so non-interactive SSH prints nothing, then re-run. |
| `cannot connect/query remote DB` | SSH works but `mysql` on the old server needs credentials or the DB name differs | Verify `mysql -e "SELECT 1"` works as the SSH user on the old server; check `DB=` override. |
| `old DB schema (…) is NEWER than this server's code` | New server has older ViciDial code than the old server | Upgrade the new server's ViciDial code so its `ExpectedDBSchema` is equal or newer. |
| `no auto schema upgrade from X to Y` warning | Schema gap other than 1747→1748 or 1747/1748→1749 | Upgrade manually first; final verification will otherwise fail on the schema check. |
| `not enough disk space for recordings` | Local free space is below ~110% of old `monitorDONE` | Free disk space, move `REC_DIR` to a larger filesystem, or use `--skip-recordings` and copy recordings later. |
| `dump md5 mismatch (transfer corrupted)` | Banner output corrupted the transfer, or network issue | Re-run; confirm the remote shell is quiet after the guard is applied. |
| `ADMIN_update_server_ip.pl did not report completion` | Script returned non-zero or timed out | Read `<snapshot>/update_server_ip.log`, confirm the old server IP was correct in `.env`, re-run. |
| `servers.server_ip is still '…' (expected …)` | IP re-point did not complete | Check `update_server_ip.log`; migrate again (before cutover) or update ViciDial's server IP via `ADMIN_update_server_ip.pl`. |
| `schema X != expected Y` in verification | Catch-up did not run (unsupported upgrade or `--full` restored an older DB) | Confirm `ExpectedDBSchema` and `db_schema_version`; upgrade the schema. |
| `recordings rsync failed` | Network interruption, permissions, or `rsync` missing on old server | See `<snapshot>/recordings_rsync.log`; re-run the manual `rsync` above — it resumes with `--partial`. |
| `recording file counts differ` | Old server was still writing recordings during the copy | Expected if the old server is live; re-run the `rsync` after freezing the old server. |
| `asterisk did not become responsive` | Asterisk failed to start after config rebuild | Check `screen -ls`, `asterisk -rx 'core show version'`, `/var/log/asterisk/full`, and `keepalive.log`. |
| Verification WARN about old IP/host residue | Some table or config was not covered (e.g. custom table, custom config under `/var/www`) | Search manually (`grep -rn OLD_IP /etc/asterisk`, review the tables listed above) and fix. |
| `--full` produced no archive | `ADMIN_backup.pl` failed on old server | Run `perl /usr/share/astguiclient/ADMIN_backup.pl --archive_path=/root` on the old server and check `/tmp/mig_abk.log`. |
| Script aborted mid-restore | Any failure during DB restore | Services are intentionally **not** auto-started; inspect the error, then either fix and re-run or restore the rollback snapshot. |

---

## Safety Notes & Limitations

- **Freeze the old server before the final run.** The script reads a live database and live recordings. Stopping `crond` and Asterisk on the old server avoids lead-count differences and partial recordings. The script does this for you on the **new** server only.
- **Fresh new server assumed.** The new server's database is dropped and replaced. Any data created on the new server after its installation is overwritten (but saved in the rollback snapshot).
- **Hypervisor snapshot recommended.** Take a full VM snapshot of both servers first if available.
- **Old server changes are temporary**, except the `--full` backup archive left under `/root` on the old server. The quiet guard on `~/.bashrc` and the remote dump are cleaned up automatically.
- **Not migrated:** OS packages/updates, Asterisk/ViciDial binaries and code, cron jobs, SSL certificates, web server config, firewall/NAT, DNS, and carrier/DID provider routing. With `--full`, ViciDial's web/sounds/voicemail/conf/bin directories are copied.
- **Secrets stay out of Git.** `.env`, `*.ppk`, `*.pem`, `*.key`, logs and backups are listed in `.gitignore`. Commit only the script, `.env.example` and docs.
- **File permissions.** Run as root; `chmod 600 /root/.env` and `chmod 600` any private key file.
- **No passwordless MySQL?** The script assumes the local `mysql` and `mysqldump` commands work for root without prompting on both servers, as in standard ViciDial installs.

---

## Repository Layout

```text
vicidial-migrate/
├── vicidial_migrate.sh     # the migration script (run on the NEW server as root)
├── .env.example            # template for /root/.env — copy and edit
├── .gitignore              # keeps secrets, keys, logs and backups out of Git
├── .gitattributes          # enforces LF line endings for shell scripts
└── README.md               # this file
```

---

<div align="center">

**Migrate safely — dry-run first, snapshot both sides, verify before decommissioning the old server.**

</div>
