#!/usr/bin/env bash
# Nächtliches Komplett-Backup von OTRS 6 / Znuny ohne scripts/backup.pl.
#
# Warum nicht backup.pl? Es packt alles mit gzip/bzip2 (bei 80 GB Anhängen
# und DB-Dump kostet das Stunden und spart bei Bildern/PDFs kaum etwas), und
# jeder Patch daran ist beim nächsten Update weg, weil /opt/otrs dann auf das
# neue Versionsverzeichnis zeigt.
#
# Ablauf:
#   1. Datenbank-Dump, ungepackt, mit --single-transaction (keine Tabellensperren)
#   2. danach die Anhänge (ArticleDataDir), ungepackt. Diese Reihenfolge sorgt
#      dafür, dass zu jedem Artikel im Dump auch die Datei im Backup liegt.
#   3. Anwendung + Config, gepackt (klein)
#   4. alles in EINE tar-Datei, optional Upload nach S3, alte Backups löschen
#
# Aufruf als root (z.B. per Cron):  bash znuny-backup.sh
#
# Wiederherstellen:
#   tar xf <name>.tar && cd <name>
#   mysql --max-allowed-packet=1G otrs < DatabaseBackup.sql      (DB vorher mit make_db.sh anlegen)
#   tar xf DataDir.tar -C <Elternverzeichnis von ARTICLE_DIR>     (z.B. /var/lib/znuny)
#   tar xzf Application.tar.gz -C /opt/<versionsverzeichnis>      (nur bei Bedarf)
#   danach: bin/*.SetPermissions.pl, Maint::Config::Rebuild, Maint::Cache::Delete
set -Eeuo pipefail

# ---- Konfiguration ---------------------------------------------------------
# Alles hier kann auch in /etc/znuny-backup.conf stehen (wird eingelesen, falls
# vorhanden). Dort gehören Bucket und AWS-Profil hin – NICHT ins Repo.
HOME_DIR="/opt/otrs"                   # Symlink auf die aktive Version
ARTICLE_DIR="/var/lib/znuny/article"   # leer oder nicht vorhanden -> keine Anhänge im FS
DB="otrs"
MYSQLDUMP_OPTS=()                      # z.B. (--defaults-extra-file=/root/.my-backup.cnf)
BACKUP_DIR="/var/backups/otrs/fullbackup"
NAME_PREFIX="otrs-fullbackup"          # Dateiname: <prefix>-JJJJ-MM-TT_HHMM.tar
KEEP_DAYS=3                            # lokale Backups älter als X Tage löschen
S3_TARGET=""                           # z.B. s3://mein-bucket/otrs/  (leer = kein Upload)
AWS_PROFILE_NAME=""                    # --profile für die aws-CLI (leer = Standard)
AWS_CLI="aws"
DELETE_AFTER_UPLOAD=0                  # 1 = lokale tar-Datei nach erfolgreichem Upload löschen
CONFIG_FILE="${ZNUNY_BACKUP_CONF:-/etc/znuny-backup.conf}"
# ----------------------------------------------------------------------------
# shellcheck source=/dev/null
[[ -f $CONFIG_FILE ]] && . "$CONFIG_FILE"

NAME="${NAME_PREFIX}-$(date +%F_%H%M)"
WORK="$BACKUP_DIR/$NAME"
LOG="$BACKUP_DIR/$NAME.log"

mkdir -p "$BACKUP_DIR"
exec > >(tee -a "$LOG") 2>&1
log()  { printf '%s [INFO] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '%s [WARN] %s\n' "$(date '+%F %T')" "$*"; }
die()  { printf '%s [FAIL] %s\n' "$(date '+%F %T')" "$*"; exit 1; }
trap 'die "Abbruch in Zeile $LINENO: $BASH_COMMAND"' ERR
# Halbfertiges Arbeitsverzeichnis bei Abbruch wegräumen
trap '[[ -d $WORK ]] && rm -rf --one-file-system "$WORK"' EXIT
gb() { awk '{printf "%.1f", $1/1024/1024/1024}'; }

[[ $EUID -eq 0 ]] || die "Bitte als root ausführen"
[[ -d $HOME_DIR/Kernel ]] || die "$HOME_DIR ist keine OTRS/Znuny-Installation"

# Nie zwei Backups gleichzeitig
exec 9>/run/znuny-backup.lock
flock -n 9 || die "Es läuft schon ein Backup"

# tar: Exit 1 heißt "Datei hat sich beim Lesen geändert" -> nur Warnung
tar_ok() {
    local rc=0
    tar "$@" || rc=$?
    (( rc == 0 )) && return 0
    (( rc == 1 )) && { warn "tar: Dateien haben sich während des Lesens geändert (unkritisch)"; return 0; }
    return "$rc"
}

# ---- Platz prüfen ----------------------------------------------------------
DB_BYTES=$(mysql "${MYSQLDUMP_OPTS[@]}" -N -B -e \
    "SELECT COALESCE(SUM(data_length),0) FROM information_schema.tables WHERE table_schema='$DB'")
ART_BYTES=0
HAS_ARTICLES=0
if [[ -n $ARTICLE_DIR && -d $ARTICLE_DIR && -n $(ls -A "$ARTICLE_DIR") ]]; then
    HAS_ARTICLES=1
    ART_BYTES=$(du -sb "$ARTICLE_DIR" | cut -f1)
fi
NEED=$(( (DB_BYTES + ART_BYTES) * 2 ))   # Einzeldateien + Gesamt-tar
FREE=$(( $(df --output=avail -B1 "$BACKUP_DIR" | tail -n1) ))
log "DB ca. $(gb <<<"$DB_BYTES") GB, Anhänge $(gb <<<"$ART_BYTES") GB, frei $(gb <<<"$FREE") GB"
(( FREE > NEED )) || die "Zu wenig Platz unter $BACKUP_DIR (gebraucht ca. $(gb <<<"$NEED") GB)"

mkdir -p "$WORK"
START=$(date +%s)

# ---- 1. Datenbank ----------------------------------------------------------
log "Datenbank-Dump"
mysqldump "${MYSQLDUMP_OPTS[@]}" --single-transaction --no-tablespaces \
    --max-allowed-packet=1G "$DB" > "$WORK/DatabaseBackup.sql"
tail -n1 "$WORK/DatabaseBackup.sql" | grep -q 'Dump completed' \
    || die "Dump unvollständig (Endmarke fehlt)"
log "Dump fertig: $(du -h "$WORK/DatabaseBackup.sql" | cut -f1)"

# ---- 2. Anhänge ------------------------------------------------------------
if (( HAS_ARTICLES )); then
    log "Anhänge aus $ARTICLE_DIR (ungepackt)"
    tar_ok -cf "$WORK/DataDir.tar" -C "$(dirname "$ARTICLE_DIR")" "$(basename "$ARTICLE_DIR")"
    log "Anhänge fertig: $(du -h "$WORK/DataDir.tar" | cut -f1)"
else
    log "Keine Anhänge im Dateisystem (liegen in der DB)"
fi

# ---- 3. Anwendung + Config -------------------------------------------------
REAL_HOME=$(readlink -f "$HOME_DIR")
log "Anwendung $REAL_HOME"
# Anhänge unter var/article sind schon in DataDir.tar bzw. nicht genutzt
tar_ok -czf "$WORK/Application.tar.gz" -C "$REAL_HOME" \
    --exclude=./var/tmp --exclude=./var/article --exclude=js-cache --exclude=css-cache --exclude=.git .
basename "$REAL_HOME" > "$WORK/VERSION"

# ---- 4. Eine Datei, Upload, Aufräumen -------------------------------------
log "Packe $NAME.tar"
tar -cf "$BACKUP_DIR/$NAME.tar" -C "$BACKUP_DIR" "$NAME"
rm -rf --one-file-system "$WORK"
log "Backup fertig nach $(( ($(date +%s) - START) / 60 )) Minuten: $BACKUP_DIR/$NAME.tar ($(du -h "$BACKUP_DIR/$NAME.tar" | cut -f1))"

if [[ -n $S3_TARGET ]]; then
    aws_args=()
    [[ -n $AWS_PROFILE_NAME ]] && aws_args=(--profile "$AWS_PROFILE_NAME")
    log "Upload nach $S3_TARGET"
    "$AWS_CLI" s3 cp "$BACKUP_DIR/$NAME.tar" "$S3_TARGET" "${aws_args[@]}" --only-show-errors
    log "Upload fertig"
    (( DELETE_AFTER_UPLOAD )) && rm -f "$BACKUP_DIR/$NAME.tar"
fi

log "Lösche lokale Backups älter als $KEEP_DAYS Tage"
find "$BACKUP_DIR" -maxdepth 1 -type f \( -name "${NAME_PREFIX}-*.tar" -o -name "${NAME_PREFIX}-*.log" \) \
    -mtime +"$KEEP_DAYS" -print -delete
log "Fertig"
