#!/usr/bin/env bash
# Setzt einen Testlauf der Migration zurück, damit er von vorn beginnen kann:
#   - Apache und Daemon stoppen
#   - Datenbank und DB-Benutzer löschen
#   - alle /opt/znuny-*-Verzeichnisse und die Symlinks /opt/otrs, /opt/znuny löschen
#   - /opt/otrs wieder auf die OTRS-6-Installation zeigen lassen
#   - Artikelverzeichnis (Anhänge im Dateisystem) leeren
#   - Status, Logs und Sicherungen des Laufs ins Archiv verschieben
#   - Apache-VirtualHost auf den Stand vor znuny-apache.sh zurücksetzen
#
# Bleibt erhalten: OTRS-6-Verzeichnis, heruntergeladene Znuny-Tarballs,
# MariaDB-Konfiguration, /etc/hosts-Sperren, installierte Perl-Module.
#
# Aufruf als root:
#   bash cleanup_test.sh --dry-run   # nur anzeigen, was passieren würde
#   bash cleanup_test.sh
set -Eeuo pipefail

# ---- Konfiguration ---------------------------------------------------------
BASE_DIR="/opt"
OTRS6_DIR="/opt/otrs-6.40"            # bleibt erhalten, /opt/otrs zeigt danach wieder hierhin
DB_NAME="otrs"
DB_USER="otrs"
ARTICLE_DIR="/var/lib/znuny/article"
MIGRATION_DIR="/var/backups/znuny-migration"
VHOST_FILE="/etc/apache2/sites-available/000-default.conf"
WEB_SERVICE="apache2"
# ----------------------------------------------------------------------------

DRY=0
[[ ${1:-} == --dry-run ]] && DRY=1

log()  { printf '%s [INFO] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '%s [WARN] %s\n' "$(date '+%F %T')" "$*"; }
die()  { printf '%s [FAIL] %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }
trap 'die "Abbruch in Zeile $LINENO: $BASH_COMMAND"' ERR
run() {  # führt aus oder zeigt im Probelauf nur an
    if (( DRY )); then printf '    [dry-run] %s\n' "$*"; else "$@"; fi
}

[[ $EUID -eq 0 ]] || die "Bitte als root ausführen"
[[ -d $OTRS6_DIR/bin ]] || die "$OTRS6_DIR nicht gefunden – ohne OTRS 6 gibt es nichts, wohin zurückgesetzt werden kann"

# ---- Bestandsaufnahme ------------------------------------------------------
mapfile -t ZNUNY_DIRS < <(find "$BASE_DIR" -maxdepth 1 -type d -name 'znuny-[0-9]*' | sort -V)
db_exists=$(mysql -N -B -e "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='$DB_NAME'")
db_size=$(mysql -N -B -e "SELECT ROUND(COALESCE(SUM(data_length+index_length),0)/1024/1024/1024,2)
                          FROM information_schema.tables WHERE table_schema='$DB_NAME'")
art_size="leer"
[[ -d $ARTICLE_DIR ]] && [[ -n $(ls -A "$ARTICLE_DIR") ]] && art_size=$(du -sh "$ARTICLE_DIR" | cut -f1)
# Älteste Apache-Sicherung = Stand vor dem ersten znuny-apache.sh
VHOST_BACKUP=$(find "$MIGRATION_DIR" -maxdepth 2 -path '*/apache-*/*' -name "$(basename "$VHOST_FILE")" 2>/dev/null | sort | head -n1)
ARCHIVE="${MIGRATION_DIR}-archiv-$(date +%Y%m%d-%H%M%S)"

echo
echo "Folgendes wird gelöscht bzw. zurückgesetzt:"
echo "  Datenbank:         $DB_NAME ($( ((db_exists)) && echo "$db_size GB" || echo 'existiert nicht')) und Benutzer $DB_USER"
echo "  Znuny-Verzeichnisse: ${ZNUNY_DIRS[*]:-(keine)}"
echo "  Symlinks:          $BASE_DIR/otrs -> $(readlink "$BASE_DIR/otrs" 2>/dev/null || echo '-'), $BASE_DIR/znuny -> $(readlink "$BASE_DIR/znuny" 2>/dev/null || echo '-')"
echo "                     danach: $BASE_DIR/otrs -> $(basename "$OTRS6_DIR")"
echo "  Anhänge:           $ARTICLE_DIR ($art_size)"
echo "  Status/Logs:       $MIGRATION_DIR -> $ARCHIVE"
echo "  Apache-VirtualHost: ${VHOST_BACKUP:-KEINE Sicherung gefunden – bleibt unverändert}"
echo
echo "Erhalten bleiben: $OTRS6_DIR, Downloads, MariaDB-Konfiguration, /etc/hosts, Perl-Module."
echo

if (( ! DRY )); then
    read -rp ">>> Zum Bestätigen 'aufräumen' eintippen: " confirm
    [[ $confirm == aufräumen ]] || die "Abbruch, nichts geändert."
fi

# ---- 1. Dienste stoppen ----------------------------------------------------
log "Stoppe $WEB_SERVICE und Daemon"
run systemctl stop "$WEB_SERVICE"
for d in "$BASE_DIR/otrs/bin/znuny.Daemon.pl" "$BASE_DIR/otrs/bin/otrs.Daemon.pl"; do
    if [[ -x $d ]]; then run su -s /bin/bash -c "$d stop" otrs || true; break; fi
done
if command -v crontab >/dev/null && crontab -u otrs -l >/dev/null 2>&1; then
    log "Entferne Crontab von otrs"
    run crontab -u otrs -r
fi

# ---- 2. Datenbank ----------------------------------------------------------
log "Lösche Datenbank $DB_NAME und Benutzer $DB_USER"
run mysql -e "DROP DATABASE IF EXISTS \`$DB_NAME\`"
for h in localhost 127.0.0.1; do run mysql -e "DROP USER IF EXISTS '$DB_USER'@'$h'"; done
# Test-Einstellungen aus dem letzten Lauf zurücksetzen (nur Laufzeit)
run mysql -e "SET GLOBAL innodb_flush_log_at_trx_commit = 1; SET GLOBAL slow_query_log = 0;"

# ---- 3. Verzeichnisse + Symlinks -------------------------------------------
for d in "${ZNUNY_DIRS[@]}"; do
    [[ $d == "$BASE_DIR"/znuny-[0-9]* ]] || die "Unerwarteter Pfad: $d"
    log "Lösche $d"
    run rm -rf --one-file-system -- "$d"
done
for l in "$BASE_DIR/znuny" "$BASE_DIR/otrs"; do
    if [[ -L $l ]]; then
        run rm -f -- "$l"
    elif [[ -e $l ]]; then
        die "$l ist kein Symlink – bitte von Hand prüfen"
    fi
done
log "Symlink $BASE_DIR/otrs -> $(basename "$OTRS6_DIR")"
run ln -s "$(basename "$OTRS6_DIR")" "$BASE_DIR/otrs"

# ---- 4. Anhänge im Dateisystem ---------------------------------------------
if [[ -d $ARTICLE_DIR ]]; then
    log "Leere $ARTICLE_DIR (kann bei Millionen Dateien ein paar Minuten dauern)"
    run find "$ARTICLE_DIR" -mindepth 1 -delete
fi

# ---- 5. Apache-VirtualHost zurücksetzen ------------------------------------
if [[ -n $VHOST_BACKUP ]]; then
    log "Stelle $VHOST_FILE aus $VHOST_BACKUP wieder her"
    run cp -a "$VHOST_FILE" "$VHOST_FILE.vor-cleanup"
    run cp -a "$VHOST_BACKUP" "$VHOST_FILE"
else
    warn "Keine Apache-Sicherung gefunden – VirtualHost bitte von Hand prüfen"
fi

# ---- 6. Status, Logs, Sicherungen archivieren ------------------------------
# Wichtig: migration.state und before-znuny-*/previous-link würden sonst den
# nächsten Lauf glauben lassen, die Versionen seien schon erledigt.
if [[ -d $MIGRATION_DIR ]]; then
    log "Verschiebe $MIGRATION_DIR nach $ARCHIVE"
    run mv -T "$MIGRATION_DIR" "$ARCHIVE"
fi

echo
log "Fertig. Apache bleibt aus, bis OTRS 6 wieder eine Datenbank hat."
echo "Nächste Schritte:"
echo "  1. bash make_db.sh   – dasselbe Passwort wie in Config.pm verwenden:"
echo "        grep DatabasePw $OTRS6_DIR/Kernel/Config.pm"
echo "  2. zcat <dump>.sql.gz | mysql --max-allowed-packet=1G $DB_NAME"
echo "  3. Mails sperren: mysql $DB_NAME -e \"UPDATE mail_account SET valid_id = 2;\""
echo "     (DoNotSendEmail steht noch in $OTRS6_DIR/Kernel/Config.pm – bitte prüfen)"
echo "  4. apachectl configtest && systemctl start $WEB_SERVICE"
