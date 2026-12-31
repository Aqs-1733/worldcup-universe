#!/usr/bin/env bash
# 文件作用：异地备份：把每日备份加密后推送到 GitHub 私有仓库。
# 作者：蒋林瀞_2413507
# WorldCup Universe: encrypted off-site copy of the production data in a PRIVATE GitHub repository.
#
#   sudo bash scripts/offsite-backup.sh             # run once now (wcu-offsite-backup.timer runs it nightly)
#   sudo bash scripts/offsite-backup.sh --no-push   # build and encrypt the snapshot, commit nothing (test)
#
# What is copied: the database dump plus public/uploads (administrator images/videos), data/team + data/personal
# (coursework), storage/uploads and .env - exactly scripts/backup.sh's db + files archives. The files part (~390 MB) is
# uploaded only when it changed; encryption makes every copy unique, so a nightly full copy would add that much each day:
#   snapshots/<time>/  database dump of that night (~1 MB)       files/<time>/  files part, used by every snapshot from
#   <time> until the next files/ entry. Snapshots from before 2027 hold both in one bundle (summary.json has no "files_set").
# No clone stays on the server: each run fetches only the newest commit's directory listing, pushes, and cleans up.
# The local open-licence
# video shelf is left out unless OFFSITE_INCLUDE_VIDEOS=1 (180 MB, rarely changes, kept in the server's own backups).
# Why it is safe on GitHub: the bundle is encrypted with the team's PUBLIC key (scripts/backup-crypt.php); the server
# cannot decrypt it, and only the holder of the secret key (kept off the server) can. The repository must be private
# anyway, and the deploy key used to push can write to that one repository only.
#
# Configuration /etc/worldcup-universe/offsite.conf (root, 0600), e.g.
#   OFFSITE_REPO=git@github.com:OWNER/worldcup-universe-backups.git
#   OFFSITE_SSH_KEY=/etc/worldcup-universe/offsite_deploy_ed25519
#   OFFSITE_PUBLIC_KEY=/etc/worldcup-universe/backup-public.key
#   OFFSITE_KEEP=14                       # snapshots kept in the working tree (older ones remain in git history)
#   OFFSITE_GIT_NAME=... OFFSITE_GIT_EMAIL=...
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"            # helper scripts next to this one
APP_DIR="${APP_DIR:-$(cd "$HERE/.." && pwd)}"                    # the installation whose data is copied
CONF=/etc/worldcup-universe/offsite.conf
STATE_DIR=/var/lib/worldcup-universe; STATUS="$STATE_DIR/offsite-last.json"
WORK_ROOT=/var/backups/worldcup-universe/offsite
MIN_FREE_MB="${OFFSITE_MIN_FREE_MB:-3072}"    # must stay free for the website while this runs
PUSH=1; [[ "${1:-}" == "--no-push" ]] && PUSH=0
[[ $EUID -eq 0 ]] || { echo "ERROR: run with sudo." >&2; exit 1; }
[[ -r "$CONF" ]] || { echo "ERROR: $CONF missing; off-site backup is not configured (see the deployment guide in data/team)." >&2; exit 1; }
# shellcheck disable=SC1090
source "$CONF"
: "${OFFSITE_REPO:?}" "${OFFSITE_SSH_KEY:?}" "${OFFSITE_PUBLIC_KEY:?}"
OFFSITE_KEEP="${OFFSITE_KEEP:-14}"; OFFSITE_INCLUDE_VIDEOS="${OFFSITE_INCLUDE_VIDEOS:-0}"
KNOWN_HOSTS=/etc/worldcup-universe/github_known_hosts
export GIT_SSH_COMMAND="ssh -i $OFFSITE_SSH_KEY -o IdentitiesOnly=yes -o UserKnownHostsFile=$KNOWN_HOSTS -o StrictHostKeyChecking=yes -o BatchMode=yes"

mkdir -p "$STATE_DIR" "$WORK_ROOT"; chmod 700 "$WORK_ROOT"
exec 9>/run/lock/wcu-offsite.lock; flock -n 9 || { echo "Another off-site backup is running."; exit 0; }
STAMP="$(date +%Y%m%d-%H%M%S)"; WORK="$WORK_ROOT/work-$STAMP"; REPO="$WORK/repo"
FILES_STATE_FILE="$STATE_DIR/offsite-files.state"    # "<fingerprint> <files set>" of the last pushed files part
record() { # result message [extra json]
  printf '{"time":"%s","snapshot":"%s","result":"%s","message":"%s"%s}\n' "$(date '+%F %T')" "$STAMP" "$1" "${2//\"/\'}" "${3:-}" > "$STATUS"
}
trap 'rc=$?; rm -rf "$WORK"; if [[ $rc -ne 0 ]]; then record failed "exit $rc; see journalctl -u wcu-offsite-backup"; fi' EXIT
[[ ! -f "$APP_DIR/storage/runtime/maintenance.flag" ]] || { record skipped "maintenance mode is on"; echo "Maintenance mode is on; skipped."; exit 0; }
umask 077
find "$WORK_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'work-*' -exec rm -rf {} +   # left by a killed run; the lock is ours
mkdir -p "$WORK/bundle" "$WORK/files"

# Newest commit only, without file contents (blob:none) and without a checkout: a few KB whatever the repository's size.
repo_ls() { git -C "$REPO" ls-tree --name-only HEAD "$1/" 2>/dev/null | sed "s#^$1/##" | grep -E '^[0-9]{8}-[0-9]{6}$' | sort || true; }
if [[ $PUSH -eq 1 ]]; then
  git clone -q --depth 1 --filter=blob:none --no-checkout "$OFFSITE_REPO" "$REPO"
  git -C "$REPO" config gc.auto 0
fi
files_state="$(APP_DIR="$APP_DIR" bash "$HERE/backup.sh" --files-state)"
FILES_SET=""; read -r last_state last_set 2>/dev/null < "$FILES_STATE_FILE" || true
# Reuse only the newest set, and only if the repository really has it.
if [[ $PUSH -eq 1 && "${last_state:-}" == "$files_state" && -n "${last_set:-}" && "$(repo_ls files | tail -n 1)" == "$last_set" ]]; then FILES_SET="$last_set"; fi
NEW_FILES=0; need_mb=0
if [[ -z "$FILES_SET" ]]; then
  NEW_FILES=1; FILES_SET="$STAMP"
  for p in public/uploads data/team data/personal storage/uploads; do [[ -d "$APP_DIR/$p" ]] && need_mb=$(( need_mb + 3 * $(du -sm "$APP_DIR/$p" | cut -f1) )); done
fi
free_mb="$(df -Pm "$WORK_ROOT" | awk 'NR==2{print $4}')"
if (( free_mb < need_mb + MIN_FREE_MB )); then
  echo "ERROR: not enough disk space: ${free_mb} MB free, this run needs about ${need_mb} MB and must leave ${MIN_FREE_MB} MB." >&2; exit 5
fi

# 1. Database + files. Holding the news-sync lock keeps the dump and the row counts below from the same moment.
echo "==> Backup (database, uploads, coursework, .env)"
# The lock file belongs to www-data (the sync runs as www-data); root may not open it for writing in the sticky /run/lock
# (fs.protected_regular), and creating it as root would lock the sync out. Read-only is enough for flock.
NEWS_LOCK=/run/lock/wcu-news-sync.lock
[[ -e "$NEWS_LOCK" ]] || runuser -u www-data -- touch "$NEWS_LOCK"
exec 8<"$NEWS_LOCK"; flock -w 900 8 || { echo "ERROR: news sync still running after 15 min." >&2; exit 1; }
videos=never; [[ "$OFFSITE_INCLUDE_VIDEOS" == 1 ]] && videos=always
BACKUP_DIR="$WORK/bundle" BACKUP_KEEP_DAYS=36500 BACKUP_FILES=$([[ $NEW_FILES -eq 1 ]] && echo always || echo never) \
  BACKUP_VIDEOS=$videos BACKUP_MIN_FREE_MB=0 APP_DIR="$APP_DIR" bash "$HERE/backup.sh"
if [[ $NEW_FILES -eq 1 ]]; then mv "$WORK"/bundle/files-*.tar.gz "$WORK/files/"; fi
env_get() { local l; l="$(grep -E "^[[:space:]]*$1=" "$APP_DIR/.env" | tail -n1 || true)"; l="${l#*=}"; l="${l%$'\r'}"; l="${l#\"}"; l="${l%\"}"; printf '%s' "$l"; }
DB="$(env_get DB_DATABASE)"; CNF="$WORK/my.cnf"; pw="$(env_get DB_PASSWORD)"; pw="${pw//\\/\\\\}"; pw="${pw//\"/\\\"}"
printf '[client]\nhost=%s\nport=%s\nuser=%s\npassword="%s"\n' "$(env_get DB_HOST)" "$(env_get DB_PORT)" "$(env_get DB_USERNAME)" "$pw" > "$CNF"
union="$(mysql --defaults-extra-file="$CNF" -N -e "SET SESSION group_concat_max_len=1000000; SELECT GROUP_CONCAT(CONCAT('SELECT ''',TABLE_NAME,''',COUNT(*) FROM \`',TABLE_NAME,'\`') SEPARATOR ' UNION ALL ') FROM information_schema.TABLES WHERE TABLE_SCHEMA='$DB' AND TABLE_TYPE='BASE TABLE'")"
counts="$(mysql --defaults-extra-file="$CNF" -N "$DB" -e "$union" | awk 'BEGIN{ORS=""; print "{"} {printf "%s\"%s\":%s", (NR>1?",":""), $1, $2} END{print "}"}')"
exec 8>&-
uploads="$(find "$APP_DIR/public/uploads" "$APP_DIR/data/team/uploads" "$APP_DIR/data/personal/uploads" -type f ! -name .gitkeep 2>/dev/null | wc -l)"

# 2. Encrypt each part for the team's public key, split under GitHub's 50 MB warning size.
echo "==> Encrypt"
commit="$(runuser -u "$(stat -c %U "$APP_DIR")" -- git -C "$APP_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
seal() { # source-dir output-dir extra-json : tar, encrypt, split, summary.json; removes the source as soon as it is packed
  local src="$1" out="$2" extra="$3" contents sha bytes parts
  contents="$(cd "$src" && ls | tr '\n' ' ' | sed 's/ $//')"
  tar -cf "$WORK/plain.tar" -C "$src" --exclude='.*-state' .; rm -rf "$src"
  sha="$(sha256sum "$WORK/plain.tar" | cut -c1-64)"; bytes="$(stat -c %s "$WORK/plain.tar")"
  php "$HERE/backup-crypt.php" encrypt "$OFFSITE_PUBLIC_KEY" "$WORK/plain.tar" "$WORK/sealed.wcub"; rm -f "$WORK/plain.tar"
  mkdir -p "$out"; split -b 45M -d -a 3 "$WORK/sealed.wcub" "$out/backup.wcub.part-"; rm -f "$WORK/sealed.wcub"
  parts="$(cd "$out" && ls backup.wcub.part-* | awk 'BEGIN{ORS=""} {printf "%s\"%s\"", (NR>1?",":""), $0}')"
  cat > "$out/summary.json" <<JSON
{"snapshot":"$STAMP","created":"$(date '+%F %T %z')","app_commit":"$commit","plain_sha256":"$sha","plain_bytes":$bytes,
 "parts":[$parts],"contents":"$contents",$extra}
JSON
}
if [[ $NEW_FILES -eq 1 ]]; then seal "$WORK/files" "$WORK/out/files/$STAMP" "\"uploaded_files\":$uploads"; fi
seal "$WORK/bundle" "$WORK/out/snapshots/$STAMP" "\"files_set\":\"$FILES_SET\",\"uploaded_files\":$uploads,\"row_counts\":$counts"
size="$(du -sh "$WORK/out" | cut -f1)"
if [[ $PUSH -eq 0 ]]; then
  mv "$WORK/out" "$WORK_ROOT/test-$STAMP"
  record built "not pushed (--no-push); kept in $WORK_ROOT/test-$STAMP" ",\"size\":\"$size\""
  echo "Built and encrypted $size in $WORK_ROOT/test-$STAMP (not pushed)."; exit 0
fi

# 3. Commit to the private repository; a normal fast-forward push, never a force push.
echo "==> Push to $OFFSITE_REPO"
git -C "$REPO" config user.name "${OFFSITE_GIT_NAME:-WorldCup Universe server}"; git -C "$REPO" config user.email "${OFFSITE_GIT_EMAIL:-backup@localhost}"
# read-tree, commit and a thin push would each download every old snapshot (GBs) into this partial clone; the plumbing
# below only handles names and object ids.
if git -C "$REPO" rev-parse -q --verify HEAD >/dev/null; then
  branch="$(git -C "$REPO" symbolic-ref --short HEAD)"; parent=(-p HEAD)
  git -C "$REPO" ls-tree -r -z HEAD | git -C "$REPO" update-index -z --index-info
else
  branch=main; parent=()                                                               # first snapshot into an empty repository
fi
cp -rl "$WORK/out/." "$REPO/"; printf '%s\n' "$STAMP" > "$REPO/LATEST"
cat > "$REPO/README.md" <<'MD'
# WorldCup Universe - encrypted production backups

Written nightly by the production server (`scripts/offsite-backup.sh` in the application repository).
`snapshots/<time>/` is one encrypted bundle with that night's database dump. Uploaded files, coursework and `.env` are in
`files/<time>/`, written only when they changed; `files_set` in a snapshot's `summary.json` names the one it belongs to
(older snapshots without `files_set` contain everything themselves). `summary.json` holds non-sensitive metadata (sizes,
row counts, checksum). Without the team's secret key the parts are unreadable. To restore on Windows run
`fetch-backup.bat` from the application, see the deployment guide in data/team.
MD
# Only the paths written above are added; everything else stays in the index as fetched, without its contents.
git -C "$REPO" add -- LATEST README.md "snapshots/$STAMP"
if [[ $NEW_FILES -eq 1 ]]; then git -C "$REPO" add -- "files/$STAMP"; fi
drop() { git -C "$REPO" ls-files -z -- "$1/" | git -C "$REPO" update-index -z --force-remove --stdin; }
mapfile -t snaps < <({ repo_ls snapshots; echo "$STAMP"; } | sort -u)
while (( ${#snaps[@]} > OFFSITE_KEEP )); do drop "snapshots/${snaps[0]}"; snaps=("${snaps[@]:1}"); done
# A files set serves the snapshots until the next set: drop it once its successor covers the oldest snapshot kept.
prev=""
while IFS= read -r set; do
  [[ -z "$prev" || "$set" > "${snaps[0]}" ]] || drop "files/$prev"
  prev="$set"
done < <({ repo_ls files; [[ $NEW_FILES -eq 0 ]] || echo "$STAMP"; } | sort -u)
tree="$(git -C "$REPO" write-tree --missing-ok)"
new="$(git -C "$REPO" commit-tree "$tree" ${parent[@]+"${parent[@]}"} -m "backup $STAMP (app $commit, $size)")"
git -C "$REPO" push -q --no-thin origin "$new:refs/heads/$branch"
printf '%s %s\n' "$files_state" "$FILES_SET" > "$FILES_STATE_FILE"
record ok "pushed snapshots/$STAMP" ",\"size\":\"$size\",\"repo\":\"$OFFSITE_REPO\""
echo "Off-site backup $STAMP pushed ($size; files part $([[ $NEW_FILES -eq 1 ]] && echo uploaded || echo "unchanged, set $FILES_SET"); keeping $OFFSITE_KEEP snapshots)."
