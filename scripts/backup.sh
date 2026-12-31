#!/usr/bin/env bash
# 文件作用：服务器备份脚本：一致性导出数据库，并打包网站写入的所有文件。
# 作者：蒋林瀞_2413507
# WorldCup Universe: consistent backup of the MySQL database and every file the website writes.
#   db-<timestamp>.sql.gz     mysqldump --single-transaction of DB_DATABASE (no DROP DATABASE; restores into any name)
#   files-<timestamp>.tar.gz  public/uploads (administrator media), data/team + data/personal (coursework, incl. their
#                             uploads/), storage/uploads (private AI uploads), .env. ~390 MB that rarely changes, so
#                             BACKUP_FILES=auto (default) writes it only when those files differ from the last archive in
#                             BACKUP_DIR; always / never force it. A db dump belongs to the newest files archive whose
#                             timestamp is not later than its own.
#   videos-<timestamp>.tar.gz public/assets/media/videos (local open-licence video shelf, ~180 MB). It rarely changes, so
#                             BACKUP_VIDEOS=auto (default) writes it only when the folder differs from the last archive in
#                             BACKUP_DIR; always / never force it. Deployments and updates use never (they do not touch it).
# Usage: sudo bash scripts/backup.sh            (BACKUP_DIR, BACKUP_KEEP_DAYS, BACKUP_FILES, BACKUP_VIDEOS, APP_DIR and
#                                                BACKUP_MIN_FREE_MB may be overridden)
#        sudo bash scripts/backup.sh --files-state   (print the fingerprint of the files part and exit)
# A full disk takes the website down, so nothing is written unless BACKUP_MIN_FREE_MB (3072) would stay free afterwards.
# Credentials are read from .env and handed to mysqldump through a 0600 temp file, never on the command line.
set -euo pipefail

APP_DIR="${APP_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/worldcup-universe}"
BACKUP_KEEP_DAYS="${BACKUP_KEEP_DAYS:-14}"
BACKUP_FILES="${BACKUP_FILES:-auto}"
BACKUP_VIDEOS="${BACKUP_VIDEOS:-auto}"
BACKUP_MIN_FREE_MB="${BACKUP_MIN_FREE_MB:-3072}"
ENV_FILE="$APP_DIR/.env"

env_get() { # last KEY=value in .env, surrounding quotes removed; the file is parsed, never sourced
  local line
  line="$(grep -E "^[[:space:]]*$1=" "$ENV_FILE" | tail -n 1 || true)"
  line="${line#*=}"; line="${line%$'\r'}"
  line="${line#\"}"; line="${line%\"}"; line="${line#\'}"; line="${line%\'}"
  printf '%s' "$line"
}

[[ -r "$ENV_FILE" ]] || { echo "ERROR: $ENV_FILE not readable (run as root or the deploy user)." >&2; exit 1; }

paths=()
for p in public/uploads data/team data/personal storage/uploads .env; do [[ -e "$APP_DIR/$p" ]] && paths+=("$p"); done
files_state() { # names, sizes and times of the files; .env by content, because every deployment rewrites it unchanged
  { for p in "${paths[@]}"; do [[ "$p" == .env ]] || find "$APP_DIR/$p" -type f -printf "$p/%P %s %T@\n"; done | LC_ALL=C sort
    sha256sum < "$ENV_FILE"; } | sha256sum | cut -c1-64
}
if [[ "${1:-}" == "--files-state" ]]; then files_state; exit 0; fi

DB_HOST="$(env_get DB_HOST)"; DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="$(env_get DB_PORT)"; DB_PORT="${DB_PORT:-3306}"
DB_DATABASE="$(env_get DB_DATABASE)"; DB_USERNAME="$(env_get DB_USERNAME)"; DB_PASSWORD="$(env_get DB_PASSWORD)"
[[ "$DB_DATABASE" =~ ^[A-Za-z0-9_]+$ ]] || { echo "ERROR: DB_DATABASE missing or invalid in .env" >&2; exit 1; }

umask 077
mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
DB_OUT="$BACKUP_DIR/db-$STAMP.sql.gz"; FILES_OUT="$BACKUP_DIR/files-$STAMP.tar.gz"; VIDEOS_OUT="$BACKUP_DIR/videos-$STAMP.tar.gz"

# Decide what has to be written, then make sure it fits.
VID="$APP_DIR/public/assets/media/videos"
size_mb() { du -cm "$@" | tail -n 1 | cut -f1; }
WRITE_FILES=0; WRITE_VIDEOS=0; need_mb=0
if [[ "$BACKUP_FILES" != never ]]; then
  FILES_STATE="$(files_state)"; last_files="$(ls -t "$BACKUP_DIR"/files-*.tar.gz 2>/dev/null | head -n 1 || true)"
  if [[ "$BACKUP_FILES" == always || -z "$last_files" || "$FILES_STATE $(basename "$last_files")" != "$(cat "$BACKUP_DIR/.files-state" 2>/dev/null || true)" ]]; then
    WRITE_FILES=1; need_mb=$(( need_mb + $(cd "$APP_DIR" && size_mb "${paths[@]}") ))
  fi
fi
if [[ -d "$VID" && "$BACKUP_VIDEOS" != never ]]; then
  state="$(find "$VID" -type f -printf '%P %s %T@\n' | sort | sha256sum | cut -c1-64)"
  last="$(cat "$BACKUP_DIR/.videos-state" 2>/dev/null || true)"
  if [[ "$BACKUP_VIDEOS" == always || "$state" != "$last" ]] || ! ls "$BACKUP_DIR"/videos-*.tar.gz >/dev/null 2>&1; then
    WRITE_VIDEOS=1; need_mb=$(( need_mb + $(size_mb "$VID") ))
  fi
fi
free_mb="$(df -Pm "$BACKUP_DIR" | awk 'NR==2{print $4}')"
if (( free_mb < need_mb + BACKUP_MIN_FREE_MB )); then
  echo "ERROR: not enough disk space: ${free_mb} MB free, this backup needs about ${need_mb} MB and must leave ${BACKUP_MIN_FREE_MB} MB for the website. Nothing was written." >&2
  exit 5
fi

CNF="$(mktemp)"; trap 'rm -f "$CNF" "$DB_OUT.part" "$FILES_OUT.part" "$VIDEOS_OUT.part"' EXIT
escaped="${DB_PASSWORD//\\/\\\\}"; escaped="${escaped//\"/\\\"}"
printf '[client]\nhost=%s\nport=%s\nuser=%s\npassword="%s"\ndefault-character-set=utf8mb4\n' "$DB_HOST" "$DB_PORT" "$DB_USERNAME" "$escaped" > "$CNF"

mysqldump --defaults-extra-file="$CNF" --single-transaction --quick --routines --triggers --hex-blob \
  --no-tablespaces --set-gtid-purged=OFF "$DB_DATABASE" 2>/dev/null | gzip -6 > "$DB_OUT.part" \
  || mysqldump --defaults-extra-file="$CNF" --single-transaction --quick --routines --triggers --hex-blob \
       --no-tablespaces "$DB_DATABASE" | gzip -6 > "$DB_OUT.part"   # MariaDB has no --set-gtid-purged
gzip -t "$DB_OUT.part" && mv "$DB_OUT.part" "$DB_OUT"

if [[ $WRITE_FILES -eq 1 ]]; then
  tar -czf "$FILES_OUT.part" -C "$APP_DIR" "${paths[@]}"
  mv "$FILES_OUT.part" "$FILES_OUT"; printf '%s %s\n' "$FILES_STATE" "$(basename "$FILES_OUT")" > "$BACKUP_DIR/.files-state"
  FILES_MSG=", $FILES_OUT ($(du -h "$FILES_OUT" | cut -f1))"
elif [[ "$BACKUP_FILES" == never ]]; then FILES_MSG=""
else FILES_MSG=", files unchanged since $last_files"
fi

VIDEOS_MSG=""
if [[ -d "$VID" && "$BACKUP_VIDEOS" != never ]]; then
  if [[ $WRITE_VIDEOS -eq 1 ]]; then
    tar -czf "$VIDEOS_OUT.part" -C "$APP_DIR" public/assets/media/videos
    mv "$VIDEOS_OUT.part" "$VIDEOS_OUT"; printf '%s\n' "$state" > "$BACKUP_DIR/.videos-state"
    VIDEOS_MSG=", $VIDEOS_OUT ($(du -h "$VIDEOS_OUT" | cut -f1))"
  else
    VIDEOS_MSG=", videos unchanged since $(ls -t "$BACKUP_DIR"/videos-*.tar.gz | head -n 1)"
  fi
fi

find "$BACKUP_DIR" -maxdepth 1 -type f -name 'db-*.sql.gz' -mtime +"$BACKUP_KEEP_DAYS" -delete
# A files archive serves every dump until the next archive: delete it only when its successor is not
# later than the oldest remaining dump, so every dump keeps the archive it belongs to. The newest is always kept.
oldest_db="$(ls "$BACKUP_DIR" | sed -nE 's/^db-([0-9]{8}-[0-9]{6})\.sql\.gz$/\1/p' | sort | head -n 1)"
prev=""
while IFS= read -r stamp; do
  [[ -z "$prev" || -z "$oldest_db" || "$stamp" > "$oldest_db" ]] || rm -f -- "$BACKUP_DIR/files-$prev.tar.gz"
  prev="$stamp"
done < <(ls "$BACKUP_DIR" | sed -nE 's/^files-([0-9]{8}-[0-9]{6})\.tar\.gz$/\1/p' | sort)
# The video archive is only rewritten on change, so the newest one is kept whatever its age.
newest_videos="$(ls -t "$BACKUP_DIR"/videos-*.tar.gz 2>/dev/null | head -n 1 || true)"
find "$BACKUP_DIR" -maxdepth 1 -type f -name 'videos-*.tar.gz' -mtime +"$BACKUP_KEEP_DAYS" ! -path "$newest_videos" -delete
echo "Backup written: $DB_OUT ($(du -h "$DB_OUT" | cut -f1))$FILES_MSG$VIDEOS_MSG"
