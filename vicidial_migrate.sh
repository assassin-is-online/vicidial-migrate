#!/usr/bin/env bash
#
# vicidial_migrate.sh  (v3)
#
# Single-script migration: run FROM THE NEW SERVER. It uses the SSH credentials
# in /root/.env to pull data from the OLD Vicidial server and restore it here.
#
# What it does (all failsafe):
#   0. pre-flight (connectivity, tools, MySQL, schema, disk space)
#   1. temporarily silence the old server's non-interactive shell banner
#      (many Vicidial installs echo a status banner from ~/.bashrc, which
#      corrupts scp/rsync binary streams)
#   2. stop local dialer services
#   3. snapshot the CURRENT new-server DB + configs (rollback point)
#   4. pull the old server's database (mysqldump over ssh, md5 verified)
#   5. restore the DB here (drop/recreate + import) and catch up the schema
#   6. re-point server IP + hostname (old -> this box), fix API URLs, queues,
#      DTLS/WSS/sounds, and all generated Asterisk configs
#   7. (optional --full) also pull web/sounds/config via ADMIN_backup.pl archive
#   8. rebuild Asterisk configs and restart services (verifies liveness)
#   9. copy call recordings (monitorDONE) via rsync (resumable) AFTER the dialer
#      is back up, so downtime is only the DB restore window
#  10. verify and print a PASS/WARN summary
#
# On any failure it removes the remote dump, restores the old server's shell
# config, and (if the DB was not being restored yet) restarts local services.
#
# Usage:
#   vicidial_migrate.sh --force                     # DB + recordings
#   vicidial_migrate.sh --force --skip-recordings   # DB only
#   vicidial_migrate.sh --force --full              # DB + recordings + web/sounds/config
#   vicidial_migrate.sh --dry-run                   # checks only, changes nothing
#   vicidial_migrate.sh --no-install-deps ...       # do not auto-install missing tools
#
# SSH auth (set in /root/.env):
#   SSH_KEY_FILE=/root/key.ppk   # PuTTY .ppk or OpenSSH private key (preferred)
#   SSH_KEY_PASSPHRASE=...       # only if the key is passphrase-protected
#   SSH_PASSWORD=...             # password auth fallback (uses sshpass)
#
# Changelog v3:
#   - support SSH_KEY_FILE (.ppk converted via puttygen or native OpenSSH key)
#   - auto-install missing dependencies (putty/putty-tools, sshpass, etc.)
#     with --no-install-deps to disable
#   - schema catch-up 1748 -> 1749 (custom_six..custom_ten on campaigns/ingroups)
#   - read asterisk_version reliably while Asterisk is stopped ("asterisk -V" fallback)
#
# Changelog v2:
#   - auto-quiet remote shell for scp/rsync (stdout banner corrupted transfers)
#   - retry/verify ADMIN_update_server_ip.pl instead of dying on first non-zero
#   - schema catch-up 1747 -> 1748 (webrtc_ping_url / webrtc_ping_auth_token)
#   - re-point tolerant of missing optional tables; verifies critical rows
#   - also fixes vicidial_api_urls(_archive), inbound caller codes, manager queue
#   - rewrites old host/IP across all of /etc/asterisk (not just 2 files)
#   - resumable recordings rsync with file-count verification
#   - recordings copy now runs AFTER the dialer is restarted (short downtime)
#   - cleanup trap: restores remote .bashrc, removes dump, restarts services
#   - proper PASS/WARN verification summary and exit status
#
set -Eeuo pipefail

ENV_FILE="${ENV_FILE:-/root/.env}"
BACKUP_ROOT="${BACKUP_ROOT:-/root/backups}"
DB="${DB:-asterisk}"
REC_DIR="/var/spool/asterisk/monitorDONE"
STAMP="$(date +%Y%m%d-%H%M%S)"

FORCE=0; DRYRUN=0; SKIP_REC=0; FULL=0; AUTO_INSTALL=1
for a in "$@"; do
  case "$a" in
    --force)           FORCE=1 ;;
    --dry-run)         DRYRUN=1 ;;
    --skip-recordings) SKIP_REC=1 ;;
    --full)            FULL=1 ;;
    --no-install-deps) AUTO_INSTALL=0 ;;
    -h|--help)
      sed -n '2,/^set -Eeuo pipefail/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "unknown option: $a" >&2; exit 1 ;;
  esac
done

# ============================== HELPERS =====================================
log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die()  { log "FATAL: $*"; exit 1; }
warn() { log "WARN: $*"; }

get_env() {
  local key="$1" val
  val="$(sed -nE "s/^[[:space:]]*${key}=//p" "$ENV_FILE" | tail -n1)"
  val="${val#\"}"; val="${val%\"}"; val="${val#\'}"; val="${val%\'}"
  printf '%s' "$val"
}
gzip_ok()  { gzip -t "$1" 2>/dev/null; }
md5_of()   { md5sum "$1" | awk '{print $1}'; }
is_num()   { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
shell_quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# -------------------- dependency auto-install ------------------------------
PKG_MGR=""; APT_UPDATED=0
detect_pkg_mgr() {
  local m
  for m in dnf yum apt-get apk; do
    if command -v "$m" >/dev/null 2>&1; then PKG_MGR="$m"; return 0; fi
  done
  PKG_MGR=""; return 1
}
pkg_for_cmd() {
  local cmd="$1" fam
  case "$PKG_MGR" in
    dnf|yum) fam=dnf ;;
    apt-get) fam=apt ;;
    apk)     fam=apk ;;
    *) return 1 ;;
  esac
  case "$cmd" in
    puttygen) case "$fam" in apt) echo putty-tools ;; *) echo putty ;; esac ;;
    sshpass)  echo sshpass ;;
    ssh|scp)  case "$fam" in dnf) echo openssh-clients ;; apt) echo openssh-client ;; apk) echo openssh ;; esac ;;
    mysql|mysqldump) case "$fam" in dnf) echo mariadb ;; apt) echo default-mysql-client ;; apk) echo mariadb-client ;; esac ;;
    gzip)     echo gzip ;;
    md5sum|seq) echo coreutils ;;
    rsync)    echo rsync ;;
    perl)     echo perl ;;
    screen)   echo screen ;;
    awk)      echo gawk ;;
    sed)      echo sed ;;
    find)     echo findutils ;;
    tar)      echo tar ;;
    *) return 1 ;;
  esac
}
install_pkg() {
  local pkg="$1" mgr="$PKG_MGR"
  case "$mgr" in
    dnf|yum)
      if ! "$mgr" install -y "$pkg" >>"$INSTALL_LOG" 2>&1; then
        if ! rpm -q epel-release >/dev/null 2>&1; then
          log "  package '$pkg' not found; enabling EPEL and retrying"
          "$mgr" install -y epel-release >>"$INSTALL_LOG" 2>&1 || true
        fi
        "$mgr" makecache >>"$INSTALL_LOG" 2>&1 || true
        "$mgr" install -y "$pkg" >>"$INSTALL_LOG" 2>&1
      fi ;;
    apt-get)
      if [ "$APT_UPDATED" -eq 0 ]; then
        apt-get update >>"$INSTALL_LOG" 2>&1 || true
        APT_UPDATED=1
      fi
      DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg" >>"$INSTALL_LOG" 2>&1 ;;
    apk)
      apk add --no-cache "$pkg" >>"$INSTALL_LOG" 2>&1 ;;
    *) return 1 ;;
  esac
}
ensure_cmd() {
  local cmd="$1" pkg
  command -v "$cmd" >/dev/null 2>&1 && return 0
  if [ "$AUTO_INSTALL" -eq 0 ]; then
    die "required command not found: $cmd (auto-install disabled with --no-install-deps)"
  fi
  pkg="$(pkg_for_cmd "$cmd" || true)"
  [ -n "$pkg" ] || die "required command not found: $cmd (no package mapping for this system)"
  [ -n "$PKG_MGR" ] || die "required command not found: $cmd (no supported package manager found)"
  log "--- installing missing dependency: $cmd (package: $pkg) ---"
  if ! install_pkg "$pkg"; then
    die "could not install package '$pkg' for '$cmd' (see $INSTALL_LOG)"
  fi
  command -v "$cmd" >/dev/null 2>&1 \
    || die "package '$pkg' installed but command '$cmd' still not found (see $INSTALL_LOG)"
  log "  installed: $cmd"
}

# -------------------- SSH auth setup ----------------------------------------
AUTH_MODE="password"; KEY_IS_PPK=0
prepare_ssh_auth() {
  if [ "$AUTH_MODE" = "key" ] && [ "$KEY_IS_PPK" -eq 1 ]; then
    TMP_KEY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vicidial-migrate-key.XXXXXX")" \
      || die "could not create temporary directory for converted key"
    chmod 700 "$TMP_KEY_DIR"
    SSH_KEY_PATH="$TMP_KEY_DIR/id_openssh"
    log "--- converting PuTTY PPK to temporary OpenSSH key ---"
    local -a gen_args=("$SSH_KEY_FILE" -O private-openssh -o "$SSH_KEY_PATH")
    if [ -n "$SSH_KEY_PASSPHRASE" ]; then
      printf '%s\n' "$SSH_KEY_PASSPHRASE" > "$TMP_KEY_DIR/passphrase"
      chmod 600 "$TMP_KEY_DIR/passphrase"
      gen_args=(--old-passphrase "$TMP_KEY_DIR/passphrase" "${gen_args[@]}")
    fi
    if ! puttygen "${gen_args[@]}" >/dev/null 2>&1 </dev/null; then
      die "failed to convert '$SSH_KEY_FILE' (if passphrase-protected, set SSH_KEY_PASSPHRASE in $ENV_FILE)"
    fi
    [ -s "$SSH_KEY_PATH" ] || die "puttygen produced no key"
    chmod 600 "$SSH_KEY_PATH"
  elif [ "$AUTH_MODE" = "key" ]; then
    SSH_KEY_PATH="$SSH_KEY_FILE"
  fi
}
build_connect_cmds() {
  if [ "$AUTH_MODE" = "key" ]; then
    local -a kopts=(-i "$SSH_KEY_PATH" -o IdentitiesOnly=yes -o BatchMode=yes
                    -o PasswordAuthentication=no -o PubkeyAuthentication=yes)
    SSH_CMD=(ssh "${kopts[@]}" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -p "$SSH_PORT")
    SCP_CMD=(scp "${kopts[@]}" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -P "$SSH_PORT")
    RSYNC_SSH="ssh -i $(shell_quote "$SSH_KEY_PATH") -o IdentitiesOnly=yes -o BatchMode=yes -o PasswordAuthentication=no -o PubkeyAuthentication=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -p $SSH_PORT"
  else
    export SSHPASS="$SSH_PASSWORD"
    SSH_CMD=(sshpass -e ssh -o BatchMode=no -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -p "$SSH_PORT")
    SCP_CMD=(sshpass -e scp -o BatchMode=no -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -P "$SSH_PORT")
    RSYNC_SSH="ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -p $SSH_PORT"
  fi
}

# State used by the cleanup trap
SNAP_DIR=""; SERVICES_STOPPED=0; RESTORE_STARTED=0
REMOTE_SHELL_PATCHED=0; RDUMP_PATH=""; DEST=""; REMOTE_HOME="/root"
TMP_KEY_DIR=""; SSH_KEY_PATH=""; RSYNC_SSH=""
SSH_CMD=(); SCP_CMD=()
INSTALL_LOG="/tmp/vicidial_migrate_install.log"

remote_run()  { "${SSH_CMD[@]}" "$DEST" "$@" >/dev/null 2>&1; }
# Last stdout line only: ignores the old server's login banner.
remote_last() { "${SSH_CMD[@]}" "$DEST" "$@" 2>/dev/null | tr -d '\r' | tail -n1 || true; }

start_services() {
  systemctl start crond 2>/dev/null || systemctl start cron 2>/dev/null || warn "could not start cron"
  screen -wipe >/dev/null 2>&1 || true
  if ! asterisk -rx 'core show version' >/dev/null 2>&1; then
    screen -dmS asterisk /usr/sbin/asterisk -vvvvvvvvvvvvvvvvvvvvvgcT 2>/dev/null \
      || warn "could not launch asterisk screen"
  fi
  for _ in $(seq 1 30); do
    asterisk -rx 'core show version' >/dev/null 2>&1 && break
    sleep 2
  done
  if asterisk -rx 'core show version' >/dev/null 2>&1; then
    log "  asterisk: $(asterisk -rx 'core show version' 2>/dev/null | awk '{print $1, $2}')"
  else
    warn "asterisk did not become responsive"
    return 1
  fi
  perl /usr/share/astguiclient/ADMIN_keepalive_ALL.pl >>"${SNAP_DIR:-/tmp}/keepalive.log" 2>&1 \
    || warn "ADMIN_keepalive_ALL.pl returned non-zero"
  sleep 3
  SERVICES_STOPPED=0
  return 0
}

stop_services() {
  log "--- stopping local dialer services ---"
  systemctl stop crond 2>/dev/null || true
  asterisk -rx 'core stop now' >/dev/null 2>&1 || true
  sleep 2
  local s
  for s in $(screen -ls 2>/dev/null | grep -oE '[0-9]+\.(AST[A-Za-z0-9_]*|asterisk|Timeclock|Gaps[0-9]*)' || true); do
    screen -S "$s" -X quit >/dev/null 2>&1 || true
  done
  pkill -f '/usr/share/astguiclient/FastAGI' >/dev/null 2>&1 || true
  sleep 1
  screen -wipe >/dev/null 2>&1 || true
  SERVICES_STOPPED=1
}

cleanup() {
  local rc=$?
  trap - EXIT ERR
  if [ "$RESTORE_STARTED" -eq 0 ]; then
    if [ "$SERVICES_STOPPED" -eq 1 ]; then
      log "cleanup: restarting local dialer services"
      start_services || true
    fi
  else
    log "cleanup: DB restore had started; NOT auto-starting asterisk (verify DB integrity first)"
    systemctl start crond 2>/dev/null || true
  fi
  if [ -n "$RDUMP_PATH" ] && [ -n "$DEST" ]; then
    "${SSH_CMD[@]}" "$DEST" "rm -f '$RDUMP_PATH'" >/dev/null 2>&1 || true
  fi
  if [ "$REMOTE_SHELL_PATCHED" -eq 1 ] && [ -n "$DEST" ]; then
    "${SSH_CMD[@]}" "$DEST" 'bash -s' >/dev/null 2>&1 <<'REMOTE_RESTORE' || true
f="$HOME/.bashrc"
[ -f "$f.vicidial-migrate.bak" ] && mv -f "$f.vicidial-migrate.bak" "$f"
REMOTE_RESTORE
  fi
  if [ -n "$TMP_KEY_DIR" ] && [ -d "$TMP_KEY_DIR" ]; then
    rm -rf "$TMP_KEY_DIR" >/dev/null 2>&1 || true
  fi
  exit "$rc"
}
trap 'log "ERROR: failed at line $LINENO"' ERR
trap cleanup EXIT

# Tempoarily prepend a guard to the remote ~/.bashrc so non-interactive
# sessions (scp/rsync run the login shell) print nothing on stdout.
prepare_remote_shell() {
  local noisy
  noisy="$("${SSH_CMD[@]}" "$DEST" 'true' 2>/dev/null || true)"
  [ -z "$noisy" ] && return 0

  log "--- remote login shell prints a banner; adding temporary quiet guard ---"
  "${SSH_CMD[@]}" "$DEST" 'bash -s' >/dev/null <<'REMOTE_GUARD' || warn "could not patch remote ~/.bashrc"
f="$HOME/.bashrc"
[ -f "$f" ] || exit 1
grep -q 'vicidial-migrate quiet guard' "$f" && exit 0
[ -f "$f.vicidial-migrate.bak" ] || cp -a "$f" "$f.vicidial-migrate.bak"
{
  echo '# >>> vicidial-migrate quiet guard >>>'
  echo 'case $- in *i*) ;; *) return 0 ;; esac'
  echo '# <<< vicidial-migrate quiet guard <<<'
  cat "$f"
} > "$f.mig.tmp" && mv "$f.mig.tmp" "$f"
REMOTE_GUARD
  REMOTE_SHELL_PATCHED=1

  noisy="$("${SSH_CMD[@]}" "$DEST" 'true' 2>/dev/null || true)"
  if [ -n "$noisy" ]; then
    die "remote shell still writes to stdout (check /etc/profile.d on old server); scp/rsync would corrupt"
  fi
}

# ============================== PRE-FLIGHT ==================================
[ "$(id -u)" -eq 0 ] || die "must run as root"
[ -f "$ENV_FILE" ] || die "env file not found: $ENV_FILE"

OLD_IP="$(get_env SSH_HOST)"
OLD_HOST="$(get_env SSH_SERVER_NAME)"
SSH_PORT="$(get_env SSH_PORT)"; [ -n "$SSH_PORT" ] || SSH_PORT=22
SSH_USER="$(get_env SSH_USER)"; [ -n "$SSH_USER" ] || SSH_USER=root
SSH_PASSWORD="$(get_env SSH_PASSWORD)"
SSH_KEY_FILE="$(get_env SSH_KEY_FILE)"
SSH_KEY_PASSPHRASE="$(get_env SSH_KEY_PASSPHRASE)"
[ -n "$OLD_IP" ] || die "SSH_HOST not set in $ENV_FILE"
[ -n "$OLD_HOST" ] || OLD_HOST="$OLD_IP"

# Key auth takes precedence if SSH_KEY_FILE is set; otherwise password auth.
if [ -n "$SSH_KEY_FILE" ]; then
  AUTH_MODE="key"
  case "$SSH_KEY_FILE" in
    "~/"*) SSH_KEY_FILE="${HOME:-/root}/${SSH_KEY_FILE#"~/"}" ;;
  esac
  case "$SSH_KEY_FILE" in
    /*) ;;
    *) SSH_KEY_FILE="$(cd "$(dirname "$ENV_FILE")" && pwd)/$SSH_KEY_FILE" ;;
  esac
  [ -f "$SSH_KEY_FILE" ] || die "SSH_KEY_FILE not found: $SSH_KEY_FILE"
  [ -r "$SSH_KEY_FILE" ] || die "SSH_KEY_FILE not readable: $SSH_KEY_FILE"
  if head -n1 "$SSH_KEY_FILE" 2>/dev/null | grep -q '^PuTTY-User-Key-File-'; then
    KEY_IS_PPK=1
  fi
else
  AUTH_MODE="password"
  [ -n "$SSH_PASSWORD" ] || die "set SSH_KEY_FILE or SSH_PASSWORD in $ENV_FILE"
fi

detect_pkg_mgr || true
for c in ssh scp gzip mysql mysqldump rsync md5sum perl screen awk sed find seq tar; do
  ensure_cmd "$c"
done
if [ "$AUTH_MODE" = "key" ] && [ "$KEY_IS_PPK" -eq 1 ]; then
  ensure_cmd puttygen
elif [ "$AUTH_MODE" = "password" ]; then
  ensure_cmd sshpass
fi

NEW_IP="$(hostname -I | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true)"
NEW_HOST="$(hostname -f)"
[ -n "$NEW_IP" ] || die "could not determine local IPv4 address"
[ -n "$NEW_HOST" ] || NEW_HOST="$NEW_IP"

DEST="$SSH_USER@$OLD_IP"
prepare_ssh_auth
build_connect_cmds

TARGET_SCHEMA="$(sed -nE 's/^[[:space:]]*ExpectedDBSchema[[:space:]]*=>[[:space:]]*//p' /etc/astguiclient.conf 2>/dev/null | tail -n1 | tr -d '[:space:]' || true)"
is_num "$TARGET_SCHEMA" || TARGET_SCHEMA="0"

log "=== VICIDIAL MIGRATION (old -> new) ==="
log "  old: $OLD_IP ($OLD_HOST)"
log "  new: $NEW_IP ($NEW_HOST)"
if [ "$AUTH_MODE" = "key" ]; then
  log "  auth: ssh key ($SSH_KEY_FILE)"
else
  log "  auth: password"
fi
log "  mode: db$( [ "$SKIP_REC" -eq 1 ] && echo '' || echo ' + recordings')$( [ "$FULL" -eq 1 ] && echo ' + full(web/sounds/config)' || echo '' )"

if [ "$DRYRUN" -eq 0 ]; then
  prepare_remote_shell
fi

REMOTE_HOME="$(remote_last 'echo "$HOME"')"
[ -n "$REMOTE_HOME" ] || REMOTE_HOME="/root"

# connectivity + remote DB sanity
OLD_LEADS="$(remote_last "mysql -N -e \"SELECT COUNT(*) FROM ${DB}.vicidial_list;\"")"
is_num "$OLD_LEADS" || die "cannot connect/query remote DB on $OLD_IP (got: ${OLD_LEADS:0:80})"
OLD_SCHEMA="$(remote_last "mysql -N -e \"SELECT db_schema_version FROM ${DB}.system_settings;\"")"
is_num "$OLD_SCHEMA" || OLD_SCHEMA="unknown"
log "  old leads count: $OLD_LEADS | old schema: $OLD_SCHEMA | local code schema: $TARGET_SCHEMA"

if is_num "$OLD_SCHEMA" && [ "$TARGET_SCHEMA" -gt 0 ] && [ "$OLD_SCHEMA" -gt "$TARGET_SCHEMA" ]; then
  die "old DB schema ($OLD_SCHEMA) is NEWER than this server's code ($TARGET_SCHEMA); downgrade is not supported"
fi
if is_num "$OLD_SCHEMA" && [ "$TARGET_SCHEMA" -gt 0 ] && [ "$OLD_SCHEMA" -lt "$TARGET_SCHEMA" ]; then
  SCHEMA_OK=0
  if [ "$TARGET_SCHEMA" = "1748" ] && [ "$OLD_SCHEMA" = "1747" ]; then SCHEMA_OK=1; fi
  if [ "$TARGET_SCHEMA" = "1749" ] \
     && { [ "$OLD_SCHEMA" = "1747" ] || [ "$OLD_SCHEMA" = "1748" ]; }; then SCHEMA_OK=1; fi
  if [ "$SCHEMA_OK" -eq 0 ]; then
    warn "no auto schema upgrade from $OLD_SCHEMA to $TARGET_SCHEMA; supported: 1747->1748, 1747/1748->1749"
  fi
fi

# disk space for recordings
if [ "$SKIP_REC" -eq 0 ]; then
  NEED_KB="$(remote_last "du -sk '$REC_DIR' 2>/dev/null | awk '{print \$1}'")"
  if is_num "$NEED_KB"; then
    AVAIL_KB="$(df -Pk "$(dirname "$REC_DIR")" | awk 'NR==2{print $4}')"
    if is_num "$AVAIL_KB" && [ "$AVAIL_KB" -lt $(( NEED_KB + NEED_KB / 10 )) ]; then
      die "not enough disk space for recordings: need ~$((NEED_KB/1024/1024))GB, have $((AVAIL_KB/1024/1024))GB"
    fi
    log "  recordings to copy: ~$((NEED_KB/1024/1024))GB, local free: $((AVAIL_KB/1024/1024))GB"
  fi
fi

if [ "$DRYRUN" -eq 1 ]; then
  log "DRY-RUN: pre-flight OK, nothing was changed."
  log "  would: stop local dialer, snapshot local DB+configs, pull old DB ($OLD_LEADS leads), restore, re-point $OLD_IP->$NEW_IP, rebuild confs, restart"
  [ "$SKIP_REC" -eq 1 ] || log "  would: rsync recordings from $OLD_IP:$REC_DIR"
  [ "$FULL" -eq 1 ] && log "  would: also pull web/sounds/config from old (ADMIN_backup.pl)"
  exit 0
fi

[ "$FORCE" -eq 1 ] || die "refusing to run without --force (use --dry-run first)"

# ============================== STOP + SNAPSHOT =============================
stop_services

mkdir -p "$BACKUP_ROOT"
SNAP_DIR="$BACKUP_ROOT/pre_migrate_${STAMP}"
mkdir -p "$SNAP_DIR"
log "--- snapshot current new-server state ---"
mysqldump --routines --triggers --events --hex-blob --lock-tables \
  --default-character-set=utf8mb4 "$DB" 2>/dev/null | gzip -1 > "$SNAP_DIR/current_${DB}_${STAMP}.sql.gz"
gzip_ok "$SNAP_DIR/current_${DB}_${STAMP}.sql.gz" || die "snapshot failed"
tar czf "$SNAP_DIR/current_configs_${STAMP}.tar.gz" --ignore-failed-read \
  /etc/asterisk /etc/astguiclient.conf /var/www/html/vicidial /var/www/html/agc 2>/dev/null \
  || warn "config snapshot incomplete"
log "  rollback snapshot: $SNAP_DIR"

# ============================== PULL DB FROM OLD ============================
log "--- pulling DB from old server ---"
RDUMP="migrate_${DB}_${STAMP}.sql.gz"
RDUMP_PATH="$REMOTE_HOME/$RDUMP"
remote_run "set -o pipefail; mysqldump --routines --triggers --events --hex-blob --lock-tables --default-character-set=utf8mb4 ${DB} 2>/dev/null | gzip -1 > '$RDUMP_PATH'" \
  || die "remote mysqldump failed"
RMD5_REMOTE="$(remote_last "md5sum '$RDUMP_PATH'" | awk '{print $1}')"
[ -n "$RMD5_REMOTE" ] || die "could not read remote md5"
"${SCP_CMD[@]}" "$DEST:$RDUMP_PATH" "$SNAP_DIR/$RDUMP" || die "scp of dump failed"
gzip_ok "$SNAP_DIR/$RDUMP" || die "dump failed gzip test"
[ "$(md5_of "$SNAP_DIR/$RDUMP")" = "$RMD5_REMOTE" ] || die "dump md5 mismatch (transfer corrupted)"
remote_run "rm -f '$RDUMP_PATH'" || true
RDUMP_PATH=""
log "  dump verified: $SNAP_DIR/$RDUMP"

# ============================== RESTORE DB ==================================
log "--- restoring DB ---"
CHARSET="$(mysql -N -e "SELECT DEFAULT_CHARACTER_SET_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$DB';" 2>/dev/null)"
COLLATE="$(mysql -N -e "SELECT DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$DB';" 2>/dev/null)"
CHARSET="${CHARSET:-utf8}"; COLLATE="${COLLATE:-utf8_unicode_ci}"
RESTORE_STARTED=1
mysql -e "DROP DATABASE IF EXISTS \`$DB\`; CREATE DATABASE \`$DB\` DEFAULT CHARACTER SET $CHARSET COLLATE $COLLATE;"
zcat "$SNAP_DIR/$RDUMP" | mysql --default-character-set=utf8mb4 "$DB"
NEW_IMPORTED="$(mysql -N -e "SELECT COUNT(*) FROM \`$DB\`.vicidial_list;" 2>/dev/null)"
is_num "$NEW_IMPORTED" || die "imported DB is not queryable"
log "  imported: leads=$NEW_IMPORTED"

# ---- schema catch-up: old server 1747 -> this code 1748 ----
# 1748 delta = system_settings.webrtc_ping_url + webrtc_ping_auth_token
CUR_SCHEMA="$(mysql -N -e "SELECT db_schema_version FROM \`$DB\`.system_settings;" 2>/dev/null || true)"
if is_num "$CUR_SCHEMA" && [ "$CUR_SCHEMA" -lt 1748 ]; then
  log "--- upgrading DB schema $CUR_SCHEMA -> 1748 ---"
  if [ "$(mysql -N -e "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='$DB' AND table_name='system_settings' AND column_name='webrtc_ping_url';" 2>/dev/null)" = "0" ]; then
    mysql -e "ALTER TABLE \`$DB\`.system_settings ADD webrtc_ping_url VARCHAR(255) default '';"
  fi
  if [ "$(mysql -N -e "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='$DB' AND table_name='system_settings' AND column_name='webrtc_ping_auth_token';" 2>/dev/null)" = "0" ]; then
    mysql -e "ALTER TABLE \`$DB\`.system_settings ADD webrtc_ping_auth_token VARCHAR(255) default '';"
  fi
  mysql -e "UPDATE \`$DB\`.system_settings SET db_schema_version='1748', db_schema_update_date=NOW();" \
    || die "schema catch-up failed"
  log "  schema: $(mysql -N -e "SELECT db_schema_version FROM \`$DB\`.system_settings;" 2>/dev/null)"
fi

# ---- schema catch-up: 1748 -> 1749 ----
# 1749 delta = custom_six..custom_ten TEXT on campaigns and inbound groups
CUR_SCHEMA="$(mysql -N -e "SELECT db_schema_version FROM \`$DB\`.system_settings;" 2>/dev/null || true)"
if is_num "$CUR_SCHEMA" && [ "$CUR_SCHEMA" -lt 1749 ] && [ "$TARGET_SCHEMA" -ge 1749 ]; then
  log "--- upgrading DB schema $CUR_SCHEMA -> 1749 ---"
  for tbl in vicidial_campaigns vicidial_inbound_groups; do
    for col in custom_six custom_seven custom_eight custom_nine custom_ten; do
      if [ "$(mysql -N -e "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='$DB' AND table_name='$tbl' AND column_name='$col';" 2>/dev/null)" = "0" ]; then
        mysql -e "ALTER TABLE \`$DB\`.$tbl ADD $col TEXT;" \
          || die "schema catch-up 1749 failed adding $tbl.$col"
      fi
    done
    mysql -e "UPDATE \`$DB\`.$tbl SET custom_six='',custom_seven='',custom_eight='',custom_nine='',custom_ten='' WHERE custom_six IS NULL OR custom_seven IS NULL OR custom_eight IS NULL OR custom_nine IS NULL OR custom_ten IS NULL;" \
      || die "schema catch-up 1749 failed normalizing $tbl custom fields"
  done
  mysql -e "UPDATE \`$DB\`.system_settings SET db_schema_version='1749', db_schema_update_date=NOW();" \
    || die "schema catch-up 1749 failed updating version"
  log "  schema: $(mysql -N -e "SELECT db_schema_version FROM \`$DB\`.system_settings;" 2>/dev/null)"
fi
RESTORE_STARTED=0

# ============================== RE-POINT IP/HOSTNAME ========================
log "--- re-pointing server ($OLD_IP -> $NEW_IP, $OLD_HOST -> $NEW_HOST) ---"
IPLOG="$SNAP_DIR/update_server_ip.log"
if [ "$OLD_IP" != "$NEW_IP" ]; then
  : > "$IPLOG"
  attempt=0
  while [ "$attempt" -lt 3 ]; do
    attempt=$((attempt + 1))
    if ! perl /usr/share/astguiclient/ADMIN_update_server_ip.pl \
          --old-server_ip="$OLD_IP" --server_ip="$NEW_IP" --auto >>"$IPLOG" 2>&1; then
      warn "ADMIN_update_server_ip.pl attempt $attempt returned non-zero"
    fi
    grep -q "SERVER IP ADDRESS CHANGE FOR VICIDIAL FINISHED" "$IPLOG" && break
    sleep 2
  done
  grep -q "SERVER IP ADDRESS CHANGE FOR VICIDIAL FINISHED" "$IPLOG" \
    || warn "ADMIN_update_server_ip.pl did not report completion after $attempt attempt(s) (see $IPLOG)"
fi

# Asterisk is stopped at this point, so "core show version" usually fails.
# Fall back to "asterisk -V", which works without a running daemon.
detect_asterisk_version() {
  local v=""
  v="$(asterisk -rx 'core show version' 2>/dev/null | awk 'NR==1{print $2}' || true)"
  [ -n "$v" ] || v="$(asterisk -V 2>/dev/null | awk 'NR==1{print $2}' || true)"
  [ -n "$v" ] || v="18.21.0-vici"
  printf '%s' "$v"
}
ASTVER="$(detect_asterisk_version)"

sql_try() {
  local q="$1" what="$2"
  if mysql -e "$q" 2>>"$SNAP_DIR/repoint.log"; then
    log "  ok: $what"
  else
    warn "SQL failed ($what); continuing"
  fi
}
sql_try "UPDATE \`$DB\`.servers SET alt_server_ip='$NEW_HOST', recording_web_link='ALT_IP', web_socket_url='wss://$NEW_HOST:8089/ws', asterisk_version='$ASTVER', rebuild_conf_files='Y';" "servers"
sql_try "UPDATE \`$DB\`.system_settings SET sounds_web_server='https://$NEW_HOST';" "system_settings.sounds_web_server"
sql_try "UPDATE \`$DB\`.vicidial_conf_templates SET template_contents=REPLACE(template_contents,'$OLD_HOST','$NEW_HOST') WHERE template_contents LIKE '%$OLD_HOST%';" "vicidial_conf_templates"
sql_try "UPDATE \`$DB\`.vicidial_webservers SET webserver='$NEW_HOST', hostname='$NEW_HOST' WHERE webserver='$OLD_HOST';" "vicidial_webservers"
sql_try "UPDATE \`$DB\`.vicidial_urls SET url=REPLACE(url,'$OLD_HOST','$NEW_HOST') WHERE url LIKE '%$OLD_HOST%';" "vicidial_urls"
sql_try "UPDATE \`$DB\`.vicidial_api_urls SET url=REPLACE(url,'$OLD_HOST','$NEW_HOST') WHERE url LIKE '%$OLD_HOST%';" "vicidial_api_urls"
sql_try "UPDATE \`$DB\`.vicidial_api_urls_archive SET url=REPLACE(url,'$OLD_HOST','$NEW_HOST') WHERE url LIKE '%$OLD_HOST%';" "vicidial_api_urls_archive"
sql_try "UPDATE \`$DB\`.vicidial_inbound_caller_codes SET server_ip='$NEW_IP' WHERE server_ip='$OLD_IP';" "vicidial_inbound_caller_codes"
for rtbl in recording_log recording_log_archive twoday_recording_log recording_log_deletion_queue gateway_recording_log; do
  sql_try "UPDATE \`$DB\`.$rtbl SET location=REPLACE(REPLACE(location,'$OLD_IP','$NEW_IP'),'$OLD_HOST','$NEW_HOST') WHERE location LIKE '%$OLD_IP%' OR location LIKE '%$OLD_HOST%';" "$rtbl links"
done
sql_try "DELETE FROM \`$DB\`.vicidial_manager WHERE server_ip='$OLD_IP';" "stale vicidial_manager rows"

# critical checks
SRV_IP="$(mysql -N -e "SELECT server_ip FROM \`$DB\`.servers LIMIT 1;" 2>/dev/null)"
[ "$SRV_IP" = "$NEW_IP" ] || die "servers.server_ip is still '$SRV_IP' (expected $NEW_IP)"
if [ "$(mysql -N -e "SELECT COUNT(*) FROM \`$DB\`.servers WHERE server_ip='$OLD_IP';" 2>/dev/null)" != "0" ]; then
  die "old server IP still present in servers table"
fi

# rewrite generated configs (host and IP) and the client conf
OLD_HOST_RE="${OLD_HOST//./\\.}"
OLD_IP_RE="${OLD_IP//./\\.}"
while IFS= read -r f; do
  sed -i "s/$OLD_HOST_RE/$NEW_HOST/g" "$f"
done < <(grep -rl "$OLD_HOST" /etc/asterisk 2>/dev/null || true)
while IFS= read -r f; do
  sed -i "s/$OLD_IP_RE/$NEW_IP/g" "$f"
done < <(grep -rl "$OLD_IP" /etc/asterisk 2>/dev/null || true)
sed -i "s|^VARserver_ip[[:space:]]*=>.*|VARserver_ip => $NEW_IP|" /etc/astguiclient.conf 2>/dev/null || true

# ============================== FULL (web/sounds/config) ====================
if [ "$FULL" -eq 1 ]; then
  log "--- pulling full archive (web/sounds/config) from old ---"
  warn "--full overwrites WEB/SOUNDS/VOICEMAIL/CONF/BIN on this server"
  RARC="$(remote_last "perl /usr/share/astguiclient/ADMIN_backup.pl --archive_path=/root >/tmp/mig_abk.log 2>&1 || { tail -5 /tmp/mig_abk.log; exit 1; }; ls -t /root/*_ALL_*.tar.gz 2>/dev/null | head -n1")"
  [ -n "$RARC" ] || die "remote ADMIN_backup.pl produced no archive"
  ARC_BASE="$(basename "$RARC")"
  "${SCP_CMD[@]}" "$DEST:$RARC" "$SNAP_DIR/$ARC_BASE" || die "scp of archive failed"
  log "  extracting components (CONF/BIN/WEB/SOUNDS/VOICEMAIL, skipping LINUX)..."
  mkdir -p "$SNAP_DIR/full"
  tar xzf "$SNAP_DIR/$ARC_BASE" -C "$SNAP_DIR/full" 2>/dev/null || warn "archive extraction incomplete"
  TMPD="$(find "$SNAP_DIR/full" -type d -name temp | head -n1)"
  if [ -n "$TMPD" ]; then
    for t in CONF BIN WEB SOUNDS VOICEMAIL; do
      f="$(find "$TMPD" -name "*_${t}_*.tar" | head -n1)"
      if [ -n "$f" ]; then
        tar xpf "$f" -C / 2>/dev/null || warn "component $t extraction failed"
      else
        warn "component $t not found in archive"
      fi
    done
  else
    warn "archive temp dir not found; skipped component extraction"
  fi
  while IFS= read -r f; do
    sed -i "s/$OLD_HOST_RE/$NEW_HOST/g" "$f"
  done < <(grep -rl "$OLD_HOST" /etc/asterisk 2>/dev/null || true)
fi

# ============================== REBUILD + RESTART ============================
log "--- rebuilding configs and restarting ---"
mysql -e "UPDATE \`$DB\`.servers SET rebuild_conf_files='Y';" 2>/dev/null || warn "could not set rebuild_conf_files"
start_services || warn "services did not fully start"

# ============================== RECORDINGS ==================================
# Copied AFTER services are back up so the dialer is not down for the transfer.
REC_STATUS="skipped"
if [ "$SKIP_REC" -eq 0 ]; then
  log "--- copying recordings (resumable, dialer stays up) ---"
  mkdir -p "$REC_DIR"
  RSYNC_LOG="$SNAP_DIR/recordings_rsync.log"
  RSYNC_PREFIX=()
  if [ "$AUTH_MODE" = "password" ]; then RSYNC_PREFIX=(sshpass -e); fi
  if "${RSYNC_PREFIX[@]}" rsync -a --partial --stats -e "$RSYNC_SSH" \
       "$DEST:$REC_DIR/" "$REC_DIR/" >"$RSYNC_LOG" 2>&1; then
    REC_STATUS="ok"
  else
    REC_STATUS="FAILED"
    warn "recordings rsync failed (see $RSYNC_LOG)"
  fi
  LOCAL_REC_N="$(find "$REC_DIR" -type f 2>/dev/null | wc -l)"
  REMOTE_REC_N="$(remote_last "find '$REC_DIR' -type f 2>/dev/null | wc -l")"
  is_num "$REMOTE_REC_N" || REMOTE_REC_N="?"
  log "  recordings: local=$LOCAL_REC_N remote=$REMOTE_REC_N files"
  if is_num "$REMOTE_REC_N" && [ "$LOCAL_REC_N" != "$REMOTE_REC_N" ]; then
    warn "recording file counts differ (old server may still be writing)"
  fi
fi

# ============================== VERIFY ======================================
log "--- verification ---"
FAIL=0
NEW_LEADS="$(mysql -N -e "SELECT COUNT(*) FROM \`$DB\`.vicidial_list;" 2>/dev/null)"
NEW_USERS="$(mysql -N -e "SELECT COUNT(*) FROM \`$DB\`.vicidial_users;" 2>/dev/null)"
NEW_PHONES="$(mysql -N -e "SELECT COUNT(*) FROM \`$DB\`.phones;" 2>/dev/null)"
NEW_SCHEMA="$(mysql -N -e "SELECT db_schema_version FROM \`$DB\`.system_settings;" 2>/dev/null)"
SRV_IP="$(mysql -N -e "SELECT server_ip FROM \`$DB\`.servers LIMIT 1;" 2>/dev/null)"
RESIDUE="$(grep -rn "$OLD_HOST\|$OLD_IP" /etc/asterisk /etc/astguiclient.conf 2>/dev/null | wc -l || true)"
OLD_IP_REFS="$(mysql -N -e "SELECT (SELECT COUNT(*) FROM \`$DB\`.phones WHERE server_ip='$OLD_IP') + (SELECT COUNT(*) FROM \`$DB\`.vicidial_server_carriers WHERE server_ip='$OLD_IP') + (SELECT COUNT(*) FROM \`$DB\`.vicidial_inbound_dids WHERE server_ip='$OLD_IP' OR filter_server_ip='$OLD_IP');" 2>/dev/null || echo "?")"
OLD_REC_LINKS="$(mysql -N -e "SELECT (SELECT COUNT(*) FROM \`$DB\`.recording_log WHERE location LIKE '%$OLD_IP%' OR location LIKE '%$OLD_HOST%') + (SELECT COUNT(*) FROM \`$DB\`.recording_log_archive WHERE location LIKE '%$OLD_IP%' OR location LIKE '%$OLD_HOST%');" 2>/dev/null || echo "?")"
PEERS="$(asterisk -rx 'sip show peers' 2>/dev/null | tail -1 || true)"
SCREENS="$(screen -ls 2>/dev/null | grep -c Detached || true)"

is_num "$NEW_LEADS" && [ "$NEW_LEADS" -gt 0 ] || { warn "no leads in new DB"; FAIL=1; }
[ "$NEW_SCHEMA" = "$TARGET_SCHEMA" ] || { warn "schema $NEW_SCHEMA != expected $TARGET_SCHEMA"; FAIL=1; }
[ "$SRV_IP" = "$NEW_IP" ] || { warn "server_ip $SRV_IP != $NEW_IP"; FAIL=1; }
[ "$RESIDUE" -eq 0 ] || { warn "$RESIDUE old host/IP references remain in configs"; FAIL=1; }
if is_num "$OLD_IP_REFS" && [ "$OLD_IP_REFS" -ne 0 ]; then
  warn "$OLD_IP_REFS phones/carriers/DIDs still reference the old IP"; FAIL=1
fi
if is_num "$OLD_REC_LINKS" && [ "$OLD_REC_LINKS" -ne 0 ]; then
  warn "$OLD_REC_LINKS recording links still reference the old IP/host"; FAIL=1
fi
if [ "$REC_STATUS" = "FAILED" ]; then FAIL=1; fi
asterisk -rx 'core show version' >/dev/null 2>&1 || { warn "asterisk not responding"; FAIL=1; }

log "  leads: old=$OLD_LEADS new=$NEW_LEADS$( [ "$OLD_LEADS" = "$NEW_LEADS" ] || echo ' (differs: old server still live?)' )"
log "  users=$NEW_USERS phones=$NEW_PHONES schema=$NEW_SCHEMA server_ip=$SRV_IP"
log "  asterisk: ${PEERS:-unavailable}"
log "  screens: $SCREENS | recordings: $REC_STATUS | old-host residue: $RESIDUE | old-IP rows: $OLD_IP_REFS | old recording links: $OLD_REC_LINKS"

if [ "$FAIL" -eq 0 ]; then
  log "=== MIGRATION OK ==="
else
  log "WARN: migration finished with issues (see above)"
fi
log "rollback snapshot: $SNAP_DIR/current_${DB}_${STAMP}.sql.gz"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
