#!/usr/bin/env bash
# Verschiebt Artikel-Inhalte (Anhänge + Roh-Mails) aus der Datenbank ins
# Dateisystem und stellt OTRS 6 / Znuny auf ArticleStorageFS um.
#
# Nutzt den offiziellen Weg: Admin::Article::StorageSwitch. Der kopiert jeden
# Artikel ins Ziel und löscht ihn erst danach aus der Quelle.
#
# Aufruf als root, am besten in tmux:
#   bash znuny-article-fs.sh           # Wartungsfenster: Apache + Daemon aus
#   bash znuny-article-fs.sh --live    # im laufenden Betrieb (Produktion)
#   bash znuny-article-fs.sh --yes     # ohne Rückfragen (verwaiste Datensätze
#                                      # werden gesichert und gelöscht)
#   --tolerant                         # Artikel, die beim Kopieren scheitern, in der
#                                      # DB lassen und weitermachen (CheckAllStorageBackends
#                                      # bleibt an, damit sie lesbar bleiben)
#   --no-start                         # Apache danach nicht wieder starten
#                                      # (so ruft znuny-migrate.sh das Script auf)
set -Eeuo pipefail

# ---- Konfiguration ---------------------------------------------------------
HOME_DIR=""                # leer = automatisch: /opt/znuny, sonst /opt/otrs
OTRS_USER="otrs"
WEB_GROUP="www-data"
WEB_SERVICE="apache2"
DB="otrs"
# Bewusst AUSSERHALB des Versionsverzeichnisses (/opt/otrs-6.40, /opt/znuny-x.y),
# damit die Updates die Anhänge weder kopieren müssen noch verlieren.
# ACHTUNG: Nach dem Umzug nicht mehr ändern – die Pfade hängen daran.
ARTICLE_DIR="/var/lib/znuny/article"
OPTIMIZE_TABLES=1          # danach Tabellen verkleinern (Platz freigeben)
# innodb_flush_log_at_trx_commit während des Umzugs auf 2 setzen und danach
# zurücksetzen. Macht StorageSwitch um ein Vielfaches schneller; bei einem
# Absturz des DB-Servers geht höchstens die letzte Sekunde verloren.
FAST_FLUSH=1
LOG="/var/backups/znuny-migration/article-fs-$(date +%Y%m%d-%H%M%S).log"
# ----------------------------------------------------------------------------

LIVE=0 YES=0 NO_START=0 TOLERANT=0
for arg in "$@"; do
    case $arg in
        --live)     LIVE=1 ;;
        --yes)      YES=1 ;;
        --no-start) NO_START=1 ;;
        --tolerant) TOLERANT=1 ;;
        *) echo "Unbekannte Option: $arg (erlaubt: --live --yes --tolerant --no-start)" >&2; exit 2 ;;
    esac
done

if [[ -z $HOME_DIR ]]; then
    for d in /opt/znuny /opt/otrs; do [[ -d $d/bin ]] && { HOME_DIR=$d; break; }; done
fi
[[ -n $HOME_DIR ]] || { echo "Weder /opt/znuny noch /opt/otrs gefunden" >&2; exit 1; }

# OTRS 6: bin/otrs.*.pl, Znuny 7: bin/znuny.*.pl
PREFIX=otrs
[[ -x $HOME_DIR/bin/znuny.Console.pl ]] && PREFIX=znuny
CONSOLE="$HOME_DIR/bin/$PREFIX.Console.pl"
DAEMON="$HOME_DIR/bin/$PREFIX.Daemon.pl"

STORAGE_KEY="Ticket::Article::Backend::MIMEBase::ArticleStorage"
STORAGE_FS="Kernel::System::Ticket::Article::Backend::MIMEBase::ArticleStorageFS"
DIR_KEY="Ticket::Article::Backend::MIMEBase::ArticleDataDir"
CHECKALL_KEY="Ticket::Article::Backend::MIMEBase::CheckAllStorageBackends"

mkdir -p "$(dirname "$LOG")"
exec > >(tee -a "$LOG") 2>&1
log()  { printf '%s [INFO] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '%s [WARN] %s\n' "$(date '+%F %T')" "$*"; }
die()  { printf '%s [FAIL] %s\n' "$(date '+%F %T')" "$*"; exit 1; }
trap 'die "Abbruch in Zeile $LINENO: $BASH_COMMAND"' ERR

console() { su -s /bin/bash -c "cd '$HOME_DIR' && $CONSOLE $*" "$OTRS_USER"; }
sql()     { mysql "$DB" -N -B -e "$1"; }
gb()      { awk '{printf "%.2f", $1/1024/1024/1024}'; }
confirm() { (( YES )) && { log "$1 -> ja (--yes)"; return 0; }
            local a; read -rp ">>> $1 [j/y/N] " a; [[ $a =~ ^[jJyY] ]]; }
read_setting() { console "Admin::Config::Read --setting-name $1" | grep -v -e '^Gathering' -e '^Done' -e '^$'; }

[[ $EUID -eq 0 ]] || die "Bitte als root ausführen"
[[ -x $CONSOLE ]] || die "$CONSOLE nicht gefunden"
SWITCH_HELP=$(console "Admin::Article::StorageSwitch --help") \
    || die "Admin::Article::StorageSwitch nicht vorhanden"
# Neuere Znuny-Versionen verlangen --source, OTRS 6 kennt die Option nicht
SWITCH_ARGS="--target ArticleStorageFS"
grep -q -- '--source' <<<"$SWITCH_HELP" && SWITCH_ARGS+=" --source ArticleStorageDB"
# OTRS 6 meldet bei manchen Anhängen "Corrupt file" (Prüfsumme nach dem Kopieren
# stimmt nicht) und bricht ab; Znuny 7.5 verschiebt dieselben Daten fehlerfrei.
# Mit --tolerant bleiben solche Artikel in der DB und werden später verschoben.
(( TOLERANT )) && SWITCH_ARGS+=" --tolerant"

# ---- 1. Bestandsaufnahme ---------------------------------------------------
log "System: $(readlink -f "$HOME_DIR") ($PREFIX.Console.pl), Modus: $( ((LIVE)) && echo 'laufender Betrieb' || echo 'Wartungsfenster')"
log "Aktuelle Einstellungen:"
read_setting "$STORAGE_KEY"
read_setting "$DIR_KEY"

TABLES="'article_data_mime_attachment','article_data_mime_plain'"
DATA_BYTES=$(sql "SELECT COALESCE(SUM(data_length+index_length),0) FROM information_schema.tables
                  WHERE table_schema='$DB' AND table_name IN ($TABLES)")
ATT_ROWS=$(sql "SELECT COUNT(*) FROM article_data_mime_attachment")
PLAIN_ROWS=$(sql "SELECT COUNT(*) FROM article_data_mime_plain")
log "In der DB: $ATT_ROWS Anhänge, $PLAIN_ROWS Roh-Mails, zusammen ca. $(gb <<<"$DATA_BYTES") GB"

mkdir -p "$ARTICLE_DIR"
FREE_BYTES=$(( $(df --output=avail -B1 "$ARTICLE_DIR" | tail -n1) ))
log "Frei unter $ARTICLE_DIR: $(gb <<<"$FREE_BYTES") GB"
(( FREE_BYTES > DATA_BYTES * 2 )) || die "Zu wenig Platz (Faustregel: doppelte Datenmenge frei)"

echo
confirm "Anhänge jetzt nach $ARTICLE_DIR verschieben?" || { log "Abgebrochen"; exit 0; }

if (( FAST_FLUSH )); then
    OLD_FLUSH=$(sql "SELECT @@GLOBAL.innodb_flush_log_at_trx_commit")
    if [[ $OLD_FLUSH != 2 ]]; then
        log "Setze innodb_flush_log_at_trx_commit = 2 (vorher $OLD_FLUSH, wird am Ende zurückgesetzt)"
        sql "SET GLOBAL innodb_flush_log_at_trx_commit = 2"
        # auch bei Abbruch zurücksetzen
        trap 'sql "SET GLOBAL innodb_flush_log_at_trx_commit = $OLD_FLUSH" \
                  && echo "innodb_flush_log_at_trx_commit wieder $OLD_FLUSH"' EXIT
    fi
fi

# ---- 2. Dienste stoppen (nur Wartungsfenster) ------------------------------
if (( ! LIVE )); then
    log "Stoppe $WEB_SERVICE und Daemon"
    systemctl stop "$WEB_SERVICE"
    su -s /bin/bash -c "$DAEMON stop" "$OTRS_USER" || true
fi

# ---- 3. Zielverzeichnis + Einstellungen ------------------------------------
log "Lege $ARTICLE_DIR an (Besitzer $OTRS_USER:$WEB_GROUP, setgid)"
chown -R "$OTRS_USER:$WEB_GROUP" "$(dirname "$ARTICLE_DIR")"
chmod 2770 "$(dirname "$ARTICLE_DIR")" "$ARTICLE_DIR"

# Reihenfolge ist wichtig für den laufenden Betrieb: erst "in beiden Speichern
# suchen", dann Zielpfad, dann neues Speicher-Backend. So findet das System
# alte Anhänge (noch in der DB) und neue (schon im Dateisystem) jederzeit.
log "Aktiviere $CHECKALL_KEY"
console "Admin::Config::Update --setting-name $CHECKALL_KEY --value 1"
log "Setze $DIR_KEY = $ARTICLE_DIR"
console "Admin::Config::Update --setting-name $DIR_KEY --value '$ARTICLE_DIR'"
log "Setze $STORAGE_KEY = ArticleStorageFS"
console "Admin::Config::Update --setting-name $STORAGE_KEY --value '$STORAGE_FS'"
console "Maint::Config::Rebuild"
console "Maint::Cache::Delete"
if (( LIVE )); then
    log "Lade $WEB_SERVICE neu, damit mod_perl die neue Konfiguration nutzt"
    systemctl reload "$WEB_SERVICE"
    su -s /bin/bash -c "$DAEMON stop && $DAEMON start" "$OTRS_USER" \
        || warn "Daemon-Neustart fehlgeschlagen – bitte manuell prüfen"
fi

# ---- 4. Verschieben --------------------------------------------------------
log "Starte StorageSwitch – das dauert bei dieser Datenmenge (Stunden möglich)"
log "Fortschritt in einem 2. Fenster: watch -n 60 'du -sh $ARTICLE_DIR; df -h /'"
START=$(date +%s)
console "Admin::Article::StorageSwitch $SWITCH_ARGS"
log "StorageSwitch fertig nach $(( ($(date +%s) - START) / 60 )) Minuten"
if (( TOLERANT )); then
    FAILED=$(grep -c 'Corrupt file' "$LOG" || true)
    (( FAILED == 0 )) || warn "$FAILED Anhänge übersprungen (Corrupt file) – bleiben in der DB, siehe $LOG"
fi

# ---- 5. Kontrolle + verwaiste Datensätze ----------------------------------
# StorageSwitch geht Ticket für Ticket vor. Artikel, deren Ticket nicht mehr
# existiert (z.B. Tickets gelöscht, Artikel aber nicht), findet er nie. Diese
# "verwaisten" Anhänge sind in der Oberfläche nicht erreichbar -> Datenmüll.
ORPHAN_JOIN="LEFT JOIN article a ON a.id = x.article_id LEFT JOIN ticket t ON t.id = a.ticket_id"
count_left()   { sql "SELECT COUNT(*) FROM $1"; }
count_orphan() { sql "SELECT COUNT(*) FROM $1 x $ORPHAN_JOIN WHERE t.id IS NULL"; }

ATT_LEFT=$(count_left article_data_mime_attachment)
PLAIN_LEFT=$(count_left article_data_mime_plain)
FILES=$(find "$ARTICLE_DIR" -type f | wc -l)
log "Noch in der DB: $ATT_LEFT Anhänge, $PLAIN_LEFT Roh-Mails"
log "Im Dateisystem: $FILES Dateien, $(du -sh "$ARTICLE_DIR" | cut -f1)"

if (( ATT_LEFT > 0 || PLAIN_LEFT > 0 )); then
    ATT_ORPHAN=$(count_orphan article_data_mime_attachment)
    PLAIN_ORPHAN=$(count_orphan article_data_mime_plain)
    log "Davon verwaist (Artikel oder Ticket existiert nicht mehr): $ATT_ORPHAN Anhänge, $PLAIN_ORPHAN Roh-Mails"
    if (( ATT_ORPHAN > 0 || PLAIN_ORPHAN > 0 )); then
        sql "SELECT a.id AS artikel, a.ticket_id, a.create_time, COUNT(*) AS anhaenge
             FROM article_data_mime_attachment x $ORPHAN_JOIN
             WHERE t.id IS NULL GROUP BY a.id, a.ticket_id, a.create_time
             ORDER BY a.create_time LIMIT 20" | sed 's/^/    /'
        ORPHAN_DUMP="$(dirname "$LOG")/verwaiste-anhaenge-$(date +%Y%m%d-%H%M%S).sql.gz"
        if confirm "Verwaiste Datensätze sichern ($ORPHAN_DUMP) und löschen?"; then
            # Nur noch Reste in den Tabellen -> komplette Tabellen sichern ist klein
            mysqldump --single-transaction --no-create-info "$DB" \
                article_data_mime_attachment article_data_mime_plain | gzip > "$ORPHAN_DUMP"
            log "Gesichert: $ORPHAN_DUMP ($(du -h "$ORPHAN_DUMP" | cut -f1))"
            sql "DELETE x FROM article_data_mime_attachment x $ORPHAN_JOIN WHERE t.id IS NULL"
            sql "DELETE x FROM article_data_mime_plain x $ORPHAN_JOIN WHERE t.id IS NULL"
            ATT_LEFT=$(count_left article_data_mime_attachment)
            PLAIN_LEFT=$(count_left article_data_mime_plain)
            log "Nach dem Aufräumen noch in der DB: $ATT_LEFT Anhänge, $PLAIN_LEFT Roh-Mails"
        else
            log "Verwaiste Datensätze bleiben in der DB"
        fi
    fi
fi

if (( ATT_LEFT > 0 || PLAIN_LEFT > 0 )); then
    warn "Es liegen noch Daten in der DB. CheckAllStorageBackends bleibt an, damit sie lesbar bleiben."
    warn "Nach dem Update auf Znuny 7.5 dieses Script erneut laufen lassen (znuny-migrate.sh macht das selbst)."
    warn "Tabellen werden deshalb NICHT verkleinert."
    OPTIMIZE_TABLES=0
fi
chown -R "$OTRS_USER:$WEB_GROUP" "$ARTICLE_DIR"

# ---- 6. Platz in der DB freigeben ------------------------------------------
if (( OPTIMIZE_TABLES )); then
    log "Verkleinere Tabellen (OPTIMIZE TABLE)"
    sql "OPTIMIZE TABLE article_data_mime_attachment, article_data_mime_plain" >/dev/null
    NEW_BYTES=$(sql "SELECT COALESCE(SUM(data_length+index_length),0) FROM information_schema.tables
                     WHERE table_schema='$DB' AND table_name IN ($TABLES)")
    log "Tabellengröße jetzt: $(gb <<<"$NEW_BYTES") GB (vorher $(gb <<<"$DATA_BYTES") GB)"
fi

# ---- 7. Dienste starten ----------------------------------------------------
console "Maint::Cache::Delete"
if (( ! LIVE && ! NO_START )); then
    systemctl start "$WEB_SERVICE"
    log "Daemon bleibt aus – bei Bedarf: su -s /bin/bash -c '$DAEMON start' $OTRS_USER"
fi
log "Fertig. Log: $LOG"
log "Jetzt im Browser alte und neue Tickets mit Anhängen öffnen."
log "WICHTIG: $ARTICLE_DIR ab sofort in die Datensicherung aufnehmen!"
