#!/usr/bin/env bash
#
# znuny-migrate.sh – schrittweise Migration OTRS 6.0 -> Znuny 7.5 LTS
#
# Vorher (einmal, noch unter OTRS 6, wenn ARTICLE_TO_FS=1):
#   Anhänge aus der DB ins Dateisystem verschieben (znuny-article-fs.sh)
#
# Ablauf pro Version:
#   1. Dienste stoppen (Webserver, Daemon, Cron)
#   2. Backup (DB + Konfiguration) mit scripts/backup.pl der AKTUELLEN Version
#   3. Config.pm, TicketCounter, ggf. var/article in die neue Version kopieren
#   4. Symlink umbiegen
#   5. Rechte setzen, Perl-Module prüfen
#   6. MigrateToZnunyX_Y.pl der neuen Version ausführen
#   7. Pakete aktualisieren, Config neu bauen, Cache leeren
#   8. ab Znuny 7 einmal den Apache-VirtualHost auf /znuny/ umstellen
#      (znuny-apache.sh, wenn APACHE_HOST gesetzt ist)
#   9. Dienste starten
#
# Der Fortschritt wird in $STATE_FILE gespeichert -> das Script kann nach
# einem Fehler einfach erneut gestartet werden und macht beim letzten
# nicht abgeschlossenen Schritt weiter.
#
# Aufruf:
#   ./znuny-migrate.sh download        # nur herunterladen + entpacken
#   ./znuny-migrate.sh migrate         # alle Schritte, Pause nach jeder Version
#   ./znuny-migrate.sh migrate --yes   # ohne Pausen und Rückfragen (autonom)
#   ./znuny-migrate.sh status          # zeigt, wo man steht
#
set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Konfiguration – ANPASSEN
# ---------------------------------------------------------------------------
BASE_DIR="/opt"                     # hier liegen otrs-6.0.40, znuny-* und der Symlink
LINK_NAME="otrs"                    # /opt/otrs -> otrs-6.0.40
OTRS_USER="otrs"
WEB_GROUP="www-data"                # Debian/Ubuntu: www-data, RHEL: apache
WEB_SERVICE="apache2"               # systemd-Unit des Webservers
BACKUP_DIR="/var/backups/znuny-migration"
DOWNLOAD_DIR="/var/tmp/znuny-download"
RELEASE_URL="https://download.znuny.org/releases"
STATE_FILE="${BACKUP_DIR}/migration.state"
LOG_FILE="${BACKUP_DIR}/migration.log"

# Zielversionen in Reihenfolge.
# "6.1"   -> neuester Patchlevel von 6.1 wird automatisch ermittelt
# "7.5.2" -> genau diese Version
# "7.4?"  -> optional: wird übersprungen, wenn es kein Release dazu gibt
VERSIONS=(6.1 6.2 6.3 6.4 6.5 7.0 7.1 7.2 7.3 "7.4?" 7.5.2)

# Backups vor jedem Schritt (1 = an, 0 = aus; aus ist nur für Dev-Systeme gedacht)
DO_BACKUP=0

# Daemon + Cron nach jedem Schritt starten? Der Daemon holt Mails ab und
# verschickt welche -> auf einem Dev-System mit Produktions-Mailkonten AUS lassen.
# Für die Migration selbst wird der Daemon nicht gebraucht.
START_DAEMON=0

# Datenbank-Abfrage als root (für die Dateiliste der installierten Pakete)
DB_CMD=(mysql otrs -N -B -e)

# Fehlende Perl-Module per apt-get nachinstallieren (Paketnamen liefert CheckModules.pl)
AUTO_INSTALL_PERL=1
PERL_INSTALL_OPTIONAL=1                         # auch optionale Module installieren
PERL_SKIP_PKGS="libdbd-odbc-perl"               # nie installieren (Leerzeichen-getrennt)

# Die Hilfsscripte liegen im selben Verzeichnis wie dieses Script
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Vor der Migration die Anhänge ins Dateisystem verschieben (znuny-article-fs.sh).
# Unter OTRS 6 deutlich schneller als später, und die utf8mb4-Umstellung in 7.1
# muss die großen Anhang-Tabellen dann nicht mehr umschreiben.
ARTICLE_TO_FS=1

# Hostname des Apache-VirtualHosts, z.B. "znuny.example.com". Gesetzt -> beim
# ersten Znuny-7-Schritt wird der VirtualHost auf /znuny/ umgestellt
# (znuny-apache.sh). Leer -> Apache bleibt unverändert. Alternativ beim Aufruf:
#   APACHE_HOST=znuny.example.com ./znuny-migrate.sh migrate --yes
APACHE_HOST="${APACHE_HOST:-}"

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------
log()  { printf '%s [INFO] %s\n'  "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE"; }
warn() { printf '%s [WARN] %s\n'  "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&2; }
die()  { printf '%s [FAIL] %s\n'  "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&2; exit 1; }
trap 'die "Abbruch in Zeile $LINENO: $BASH_COMMAND"' ERR

as_otrs() {   # Befehl als OTRS-User im aktuellen Symlink-Verzeichnis ausführen
    su -s /bin/bash -c "cd '${BASE_DIR}/${LINK_NAME}' && $*" "$OTRS_USER"
}

# Znuny 7 hat einige bin/otrs.* nach bin/znuny.* umbenannt -> dynamisch suchen
find_bin() {  # find_bin <dir> <Name ohne Präfix, z.B. Console.pl>
    local dir=$1 name=$2 f
    for f in "$dir/bin/znuny.$name" "$dir/bin/otrs.$name"; do
        [[ -x $f ]] && { echo "${f#"$dir"/}"; return 0; }
    done
    return 1
}

# Laufzeitverzeichnisse, die im Tarball fehlen, aber von SysConfig-Settings
# (z.B. Daemon::PID::Path -> var/run/) als existierend vorausgesetzt werden
ensure_var_dirs() {
    local dir=$1 d
    for d in var/run var/tmp var/log var/spool var/article; do
        if [[ ! -d $dir/$d ]]; then
            log "Lege $dir/$d an"
            mkdir -p "$dir/$d"
        fi
        chown "$OTRS_USER:$WEB_GROUP" "$dir/$d"
    done
}

# Dateien der installierten Pakete (FAQ, Survey, ...) in die neue Version
# kopieren. Die Migrationsscripte laden z.B. DynamicField-Module von FAQ und
# brechen ab, wenn diese fehlen. Quelle: die alte Version, sonst die neueste
# ältere Installation, in der die Datei existiert.
copy_package_files() {
    local new_dir=$1 old_dir=$2 loc src cand n=0 locs
    mapfile -t locs < <("${DB_CMD[@]}" \
        "SELECT content FROM package_repository WHERE install_status = 'installed'" \
        | grep -oE 'Location="[^"]+"' | sed -E 's/^Location="(.*)"$/\1/' | sort -u)
    for loc in "${locs[@]}"; do
        [[ -e $new_dir/$loc ]] && continue
        src=""
        for cand in "$old_dir" $(ls -d "$BASE_DIR"/znuny-* "$BASE_DIR"/otrs-* 2>/dev/null | sort -rV); do
            [[ $cand == "$new_dir" ]] && continue
            if [[ -e $cand/$loc ]]; then src=$cand; break; fi
        done
        if [[ -z $src ]]; then
            warn "Paketdatei $loc in keiner alten Version gefunden"
            continue
        fi
        mkdir -p "$(dirname "$new_dir/$loc")"
        cp -a "$src/$loc" "$new_dir/$loc"
        n=$((n + 1))
    done
    log "${#locs[@]} Paketdateien bekannt, $n in $new_dir übernommen"
    # mkdir -p legt neue Unterordner (scripts/test/..., doc/...) als root an ->
    # Rechte für die ganze Installation neu setzen, sonst scheitert ReinstallAll
    set_permissions "$new_dir"
}

# Rechte setzen. Znuny 7 (bin/znuny.SetPermissions.pl) verlangt --znuny-user,
# Znuny 6 / OTRS (bin/otrs.SetPermissions.pl) heißt die Option --otrs-user.
set_permissions() {
    local dir=$1 bin
    bin=$(find_bin "$dir" "SetPermissions.pl") || die "SetPermissions.pl nicht gefunden"
    log "Setze Rechte ($bin)"
    case $bin in
        */znuny.*) (cd "$dir" && "$bin" --znuny-user="$OTRS_USER" --web-group="$WEB_GROUP") ;;
        *)         (cd "$dir" && "$bin" --otrs-user="$OTRS_USER"  --web-group="$WEB_GROUP") ;;
    esac
}

# Liest aus der CheckModules-Ausgabe die apt-Paketnamen fehlender Module
missing_perl_pkgs() {  # missing_perl_pkgs <CheckModules-Ausgabe>
    grep 'Not installed' <<<"$1" \
        | { if (( PERL_INSTALL_OPTIONAL )); then cat; else grep -v '(optional'; fi; } \
        | grep -oE "apt-get install -y [^']+" | sed 's/^apt-get install -y //' \
        | tr ' ' '\n' | grep -E '^[a-z0-9.+-]+$' \
        | grep -vxF -f <(tr ' ' '\n' <<<"$PERL_SKIP_PKGS" | grep .) \
        | sort -u | tr '\n' ' ' || true
}

# Perl-Module prüfen, Fehlendes nachinstallieren, bei fehlenden Pflichtmodulen abbrechen
install_perl_modules() {
    local dir=$1 bin out pkgs required
    bin=$(find_bin "$dir" "CheckModules.pl") || die "CheckModules.pl nicht gefunden"
    log "Prüfe Perl-Module"
    out=$(cd "$dir" && "$bin" 2>&1 || true)
    echo "$out" >> "$LOG_FILE"
    pkgs=$(missing_perl_pkgs "$out")
    if [[ -n ${pkgs// /} ]]; then
        if (( AUTO_INSTALL_PERL )) && command -v apt-get >/dev/null; then
            log "Installiere fehlende Perl-Pakete: $pkgs"
            local p
            for p in $pkgs; do
                if apt-cache show "$p" >/dev/null 2>&1; then
                    DEBIAN_FRONTEND=noninteractive apt-get install -y "$p" 2>&1 | tee -a "$LOG_FILE" \
                        || warn "Installation von $p fehlgeschlagen"
                else
                    warn "Paket $p gibt es in dieser Distribution nicht – ggf. per cpanm installieren"
                fi
            done
            out=$(cd "$dir" && "$bin" 2>&1 || true)
            echo "$out" >> "$LOG_FILE"
        else
            warn "Fehlende Perl-Pakete (nicht automatisch installiert): $pkgs"
        fi
    fi
    required=$(grep -E 'Not installed|FAILED|required!' <<<"$out" | grep -v '(optional' || true)
    if [[ -n $required ]]; then
        echo "$required" >&2
        die "Pflicht-Perl-Module fehlen (siehe oben). Nachinstallieren (apt oder: apt-get install cpanminus build-essential && cpanm <Modul>) und Script erneut starten."
    fi
}

state_done()  { grep -qxF "$1" "$STATE_FILE" 2>/dev/null; }
state_mark()  { echo "$1" >> "$STATE_FILE"; }

RELEASE_LIST=""
resolve_version() {  # 6.1 -> 6.1.x (neuester Patchlevel), 7.5.2 -> 7.5.2, "7.4?" -> 7.4.x oder ""
    local v=$1 optional=0
    [[ $v == *\? ]] && { optional=1; v=${v%\?}; }
    [[ -n $RELEASE_LIST ]] || RELEASE_LIST=$(curl -fsSL "$RELEASE_URL/")
    local esc=${v//./\\.} latest
    if [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        grep -qF "znuny-${v}.tar.gz" <<<"$RELEASE_LIST" && latest=$v || latest=""
    else
        latest=$(grep -oE "znuny-${esc}\.[0-9]+\.tar\.gz" <<<"$RELEASE_LIST" \
            | sed -E 's/^znuny-(.*)\.tar\.gz$/\1/' | sort -uV | tail -n1 || true)
    fi
    if [[ -z $latest ]]; then
        (( optional )) && { warn "Kein Release für $v gefunden – wird übersprungen"; echo ""; return 0; }
        die "Kein Release für $v auf $RELEASE_URL gefunden"
    fi
    echo "$latest"
}

current_target() { readlink "${BASE_DIR}/${LINK_NAME}"; }

# Ist ArticleStorageFS eingestellt (z.B. durch znuny-article-fs.sh)?
storage_is_fs() {
    local v
    v=$("${DB_CMD[@]}" "SELECT effective_value FROM sysconfig_modified
                        WHERE name = 'Ticket::Article::Backend::MIMEBase::ArticleStorage'")
    [[ $v == *ArticleStorageFS* ]]
}

# ---------------------------------------------------------------------------
# Download
# ---------------------------------------------------------------------------
download_all() {
    mkdir -p "$DOWNLOAD_DIR"
    local v full tgz
    for v in "${VERSIONS[@]}"; do
        full=$(resolve_version "$v")
        [[ -n $full ]] || continue
        tgz="znuny-${full}.tar.gz"
        if [[ -d "${BASE_DIR}/znuny-${full}" ]]; then
            log "znuny-${full} bereits entpackt"; continue
        fi
        log "Lade $tgz"
        curl -fSL -o "$DOWNLOAD_DIR/$tgz" "$RELEASE_URL/$tgz"
        # Prüfsumme, falls vom Server angeboten
        if curl -fsSL -o "$DOWNLOAD_DIR/$tgz.sha256" "$RELEASE_URL/$tgz.sha256" 2>/dev/null; then
            (cd "$DOWNLOAD_DIR" && sha256sum -c "$tgz.sha256") || die "Prüfsumme falsch: $tgz"
        else
            warn "Keine .sha256 für $tgz gefunden – Prüfsumme übersprungen"
        fi
        tar -xzf "$DOWNLOAD_DIR/$tgz" -C "$BASE_DIR"
        [[ -d "${BASE_DIR}/znuny-${full}" ]] || die "Nach dem Entpacken fehlt ${BASE_DIR}/znuny-${full}"
        echo "$full" > "${BASE_DIR}/znuny-${full}/.migration-version"
    done
}

# ---------------------------------------------------------------------------
# Dienste
# ---------------------------------------------------------------------------
stop_services() {
    log "Stoppe $WEB_SERVICE, Daemon und Cron"
    systemctl stop "$WEB_SERVICE" || warn "$WEB_SERVICE ließ sich nicht stoppen"
    local d; d="${BASE_DIR}/$(current_target)"
    if bin=$(find_bin "$d" "Daemon.pl"); then as_otrs "$bin stop" || true; fi
    if command -v crontab >/dev/null; then as_otrs "bin/Cron.sh stop" || true; fi
}

start_services() {
    local d bin; d="${BASE_DIR}/$(current_target)"
    if (( START_DAEMON )); then
        log "Starte Daemon und Cron"
        if command -v crontab >/dev/null; then
            as_otrs "bin/Cron.sh start"
        else
            warn "crontab nicht installiert (Paket 'cron') – Cron-Jobs werden nicht eingerichtet"
        fi
        bin=$(find_bin "$d" "Daemon.pl") && as_otrs "$bin start"
    else
        warn "Daemon/Cron werden nicht gestartet (START_DAEMON=0) – kein Mail-Abruf/-Versand"
        bin=$(find_bin "$d" "Daemon.pl") && { as_otrs "$bin stop" >/dev/null 2>&1 || true; }
    fi
    log "Starte $WEB_SERVICE"
    if ! systemctl start "$WEB_SERVICE"; then
        warn "$WEB_SERVICE startet nicht. Konfigurationstest:"
        apachectl configtest 2>&1 | tee -a "$LOG_FILE" || true
        # mod_perl-Fehler beim Laden von Znuny landen nicht im Journal, sondern hier:
        local elog
        # globales Log + alle ErrorLog-Dateien aus den aktiven VirtualHosts
        for elog in /var/log/apache2/error.log /var/log/httpd/error_log \
                    $(grep -rhoE '^\s*ErrorLog\s+"?/\S+' /etc/apache2/sites-enabled/ 2>/dev/null \
                        | awk '{print $2}' | tr -d '"' | sort -u); do
            [[ -f $elog ]] || continue
            warn "Letzte Zeilen aus $elog:"
            tail -n 40 "$elog" 2>&1 | tee -a "$LOG_FILE"
        done
        die "$WEB_SERVICE konnte nicht gestartet werden (Details oben)"
    fi
}

# ---------------------------------------------------------------------------
# Ein Migrationsschritt alt -> neu
# ---------------------------------------------------------------------------
migrate_step() {
    local full=$1
    local new_dir="${BASE_DIR}/znuny-${full}"
    local old_rel old_dir
    old_rel=$(current_target)
    # Bei Wiederaufnahme nach dem Symlink-Schritt die echte Vorgängerversion nehmen
    if [[ -f ${BACKUP_DIR}/before-znuny-${full}/previous-link ]]; then
        old_rel=$(<"${BACKUP_DIR}/before-znuny-${full}/previous-link")
    fi
    old_dir="${BASE_DIR}/${old_rel}"
    local mm=${full%.*}             # 7.5.2 -> 7.5
    local key="znuny-${full}"

    [[ -d $new_dir ]] || die "$new_dir fehlt – erst '$0 download' ausführen"
    log "===== Migration ${old_rel} -> znuny-${full} ====="

    # --- 1. Dienste stoppen -------------------------------------------------
    state_done "$key:stopped" || { stop_services; state_mark "$key:stopped"; }

    # --- 2. Backup mit dem backup.pl der alten Version ----------------------
    local bdir="${BACKUP_DIR}/before-${key}"
    mkdir -p "$bdir"; chown "$OTRS_USER" "$bdir"
    if (( ! DO_BACKUP )); then
        state_done "$key:backup" || { warn "Backup deaktiviert (DO_BACKUP=0)"; state_mark "$key:backup"; }
    elif ! state_done "$key:backup"; then
        log "Backup nach $bdir (Anhänge liegen in der DB -> kann dauern)"
        su -s /bin/bash -c "cd '$old_dir' && scripts/backup.pl -d '$bdir' -t fullbackup -c gzip" "$OTRS_USER"
        state_mark "$key:backup"
    fi

    # --- 3. Konfiguration & Laufzeitdaten übernehmen ------------------------
    if ! state_done "$key:config"; then
        log "Kopiere Konfiguration von $old_rel"
        cp -a "$old_dir/Kernel/Config.pm" "$new_dir/Kernel/Config.pm"
        [[ -f $old_dir/var/log/TicketCounter.log ]] && \
            cp -a "$old_dir/var/log/TicketCounter.log" "$new_dir/var/log/"
        # Artikel im Dateisystem (nur falls doch vorhanden, z.B. Altbestand)
        if [[ -d $old_dir/var/article ]] && [[ -n $(ls -A "$old_dir/var/article") ]]; then
            warn "var/article ist nicht leer – wird mitkopiert"
            rsync -a "$old_dir/var/article/" "$new_dir/var/article/"
        fi
        # Cron-Dateien aus den .dist-Vorlagen der NEUEN Version erzeugen
        for f in "$new_dir"/var/cron/*.dist; do
            if [[ -e $f && ! -e ${f%.dist} ]]; then cp -a "$f" "${f%.dist}"; fi
        done
        # Generierte Deployments (ZZZAAuto, ZZZACL, ZZZProcessManagement ...)
        # übernehmen – ohne ZZZAAuto.pm fehlt der neuen Version die komplette
        # SysConfig, bis Maint::Config::Rebuild gelaufen ist.
        for f in "$old_dir"/Kernel/Config/Files/ZZZ*.pm; do
            [[ -e $f ]] || continue
            cp -a "$f" "$new_dir/Kernel/Config/Files/"
        done
        # Eigene Config-Dateien mitnehmen
        for f in "$old_dir"/Kernel/Config/Files/*.pm; do
            [[ -e $f ]] || continue
            case $(basename "$f") in ZZZ*) continue ;; esac
            [[ -e $new_dir/Kernel/Config/Files/$(basename "$f") ]] || {
                warn "Eigene Config-Datei $(basename "$f") übernommen – bitte prüfen"
                cp -a "$f" "$new_dir/Kernel/Config/Files/"; }
        done
        # Custom-Verzeichnis nur melden, NICHT kopieren (Anpassungen gehen sonst kaputt)
        if [[ -d $old_dir/Custom ]] && [[ -n $(ls -A "$old_dir/Custom") ]]; then
            warn "$old_dir/Custom enthält Dateien – manuell gegen $full prüfen!"
        fi
        state_mark "$key:config"
    fi

    # --- 4. Symlink umbiegen (atomar) ---------------------------------------
    if ! state_done "$key:symlink"; then
        log "Symlink ${LINK_NAME} -> znuny-${full}"
        ln -sfn "znuny-${full}" "${BASE_DIR}/${LINK_NAME}.new"
        mv -T "${BASE_DIR}/${LINK_NAME}.new" "${BASE_DIR}/${LINK_NAME}"
        echo "$old_rel" > "${BACKUP_DIR}/before-${key}/previous-link"
        state_mark "$key:symlink"
    fi
    # Znuny 7 hat /opt/znuny als festen Pfad in apache2-perl-startup.pl und
    # apache2-httpd.include.conf -> /opt/znuny auf den Symlink zeigen lassen
    if grep -qs '/opt/znuny' "$new_dir/scripts/apache2-perl-startup.pl" && [[ ! -e /opt/znuny ]]; then
        log "Znuny 7 erwartet /opt/znuny – lege Symlink /opt/znuny -> ${BASE_DIR}/${LINK_NAME} an"
        ln -s "${BASE_DIR}/${LINK_NAME}" /opt/znuny
    fi

    # --- 5. Rechte & Perl-Module --------------------------------------------
    if ! state_done "$key:perms"; then
        ensure_var_dirs "$new_dir"
        set_permissions "$new_dir"
        install_perl_modules "$new_dir"
        state_mark "$key:perms"
    fi

    # --- 5b. Paketdateien übernehmen (vor der Migration nötig) --------------
    if ! state_done "$key:pkgfiles"; then
        log "Übernehme Dateien installierter Pakete"
        copy_package_files "$new_dir" "$old_dir"
        state_mark "$key:pkgfiles"
    fi

    # --- 6. Datenbankmigration ----------------------------------------------
    if ! state_done "$key:dbmigrate"; then
        local mig="scripts/MigrateToZnuny${mm/./_}.pl"
        if [[ -x $new_dir/$mig ]]; then
            log "Starte $mig"
            as_otrs "$mig --verbose" 2>&1 | tee -a "$LOG_FILE"
            [[ ${PIPESTATUS[0]} -eq 0 ]] || die "$mig fehlgeschlagen"
        else
            # Patch-Release ohne eigenes Migrationsscript
            local any; any=$(ls "$new_dir"/scripts/MigrateToZnuny*.pl 2>/dev/null || true)
            warn "$mig nicht vorhanden. Gefunden: ${any:-nichts}. Bitte Release-Notes prüfen."
            # Mit --yes nicht auf eine Eingabe warten, sondern sicher abbrechen
            (( ASSUME_YES )) && die "$mig fehlt – Migration angehalten, bitte prüfen"
            read -rp "Ohne DB-Migration weitermachen? [j/y/N] " a; [[ $a =~ ^[jJyY] ]] || die "Abgebrochen"
        fi
        state_mark "$key:dbmigrate"
    fi

    # --- 7. Pakete, Config, Cache -------------------------------------------
    if ! state_done "$key:post"; then
        ensure_var_dirs "$new_dir"
        local console; console=$(find_bin "$new_dir" "Console.pl")
        log "Installierte Pakete:"
        as_otrs "$console Admin::Package::List" | tee -a "$LOG_FILE" || true
        as_otrs "$console Admin::Package::UpgradeAll" | tee -a "$LOG_FILE" \
            || warn "Paket-Upgrade mit Fehlern – Pakete manuell prüfen"
        # Die Paketdateien (FAQ, Survey, ...) liegen nur im ALTEN Verzeichnis.
        # Pakete ohne neuere Version installiert UpgradeAll nicht neu -> hier nachholen.
        log "Installiere alle Pakete neu (Dateien in die neue Version bringen)"
        as_otrs "$console Admin::Package::ReinstallAll" | tee -a "$LOG_FILE" \
            || warn "ReinstallAll mit Fehlern – Pakete manuell prüfen"
        as_otrs "$console Maint::Config::Rebuild"
        as_otrs "$console Maint::Cache::Delete"
        state_mark "$key:post"
    fi

    # --- 8. Apache-VirtualHost auf /znuny/ (einmal, ab Znuny 7) -------------
    if (( ${full%%.*} >= 7 )) && ! state_done "apache"; then
        if [[ -n $APACHE_HOST ]]; then
            log "Stelle Apache-VirtualHost $APACHE_HOST auf /znuny/ um"
            bash "$SCRIPT_DIR/znuny-apache.sh" "$APACHE_HOST" 2>&1 | tee -a "$LOG_FILE"
            [[ ${PIPESTATUS[0]} -eq 0 ]] || die "znuny-apache.sh fehlgeschlagen"
            state_mark "apache"
        else
            warn "APACHE_HOST leer – VirtualHost bleibt auf /otrs/, Znuny 7 ist unter /znuny/ erreichbar,"
            warn "sobald 'bash $SCRIPT_DIR/znuny-apache.sh <hostname>' gelaufen ist"
        fi
    fi

    # --- 9. Dienste starten -------------------------------------------------
    start_services
    state_mark "$key:done"
    log "===== znuny-${full} fertig ====="
}

# ---------------------------------------------------------------------------
# Hauptprogramm
# ---------------------------------------------------------------------------
[[ $EUID -eq 0 ]] || { echo "Bitte als root ausführen." >&2; exit 1; }
mkdir -p "$BACKUP_DIR"; touch "$STATE_FILE" "$LOG_FILE"
[[ -L "${BASE_DIR}/${LINK_NAME}" ]] || die "${BASE_DIR}/${LINK_NAME} ist kein Symlink"

cmd=${1:-}; shift || true
ASSUME_YES=0; [[ ${1:-} == --yes ]] && ASSUME_YES=1

case $cmd in
    download) download_all ;;
    status)
        echo "Symlink: ${BASE_DIR}/${LINK_NAME} -> $(current_target)"
        grep ':done$' "$STATE_FILE" || echo "Noch keine Version abgeschlossen." ;;
    migrate)
        for f in znuny-article-fs.sh znuny-apache.sh; do
            [[ -f $SCRIPT_DIR/$f ]] || die "$SCRIPT_DIR/$f fehlt – das ganze Repo-Verzeichnis auf den Server kopieren"
        done
        download_all
        # Anhänge ins Dateisystem – nur vor dem ersten Znuny-Schritt
        if (( ARTICLE_TO_FS )) && ! state_done "article-fs"; then
            if grep -q '^znuny-' "$STATE_FILE"; then
                warn "Migration läuft schon – Anhänge werden nicht mehr vorab verschoben"
            elif storage_is_fs; then
                log "Anhänge sind schon auf ArticleStorageFS umgestellt – Vorab-Export übersprungen"
            else
                log "Verschiebe Anhänge ins Dateisystem (znuny-article-fs.sh)"
                yes_arg=(); (( ASSUME_YES )) && yes_arg=(--yes)
                # --tolerant: Anhänge, an denen OTRS 6 scheitert ("Corrupt file"),
                # bleiben in der DB und werden nach der Migration verschoben
                bash "$SCRIPT_DIR/znuny-article-fs.sh" "${yes_arg[@]}" --tolerant --no-start 2>&1 | tee -a "$LOG_FILE"
                [[ ${PIPESTATUS[0]} -eq 0 ]] || die "znuny-article-fs.sh fehlgeschlagen"
            fi
            state_mark "article-fs"
        fi
        for v in "${VERSIONS[@]}"; do
            full=$(resolve_version "$v")
            [[ -n $full ]] || continue
            state_done "znuny-${full}:done" && { log "znuny-${full} bereits erledigt"; continue; }
            migrate_step "$full"
            if (( ! ASSUME_YES )); then
                echo
                echo ">>> znuny-${full} läuft. Bitte jetzt im Browser testen (Login, Ticket, Anhang)."
                read -rp ">>> Weiter zur nächsten Version? [j/y/N] " a
                [[ $a =~ ^[jJyY] ]] || { log "Angehalten nach znuny-${full}"; exit 0; }
            fi
        done
        # Nachlauf: was unter OTRS 6 nicht verschoben werden konnte, jetzt mit Znuny
        # (auch wenn znuny-article-fs.sh vorher von Hand lief)
        if storage_is_fs && ! state_done "article-fs-final"; then
            left=$("${DB_CMD[@]}" "SELECT (SELECT COUNT(*) FROM article_data_mime_attachment)
                                        + (SELECT COUNT(*) FROM article_data_mime_plain)")
            if (( left > 0 )); then
                log "$left Anhänge/Roh-Mails noch in der DB – verschiebe sie jetzt mit $(current_target)"
                yes_arg=(); (( ASSUME_YES )) && yes_arg=(--yes)
                bash "$SCRIPT_DIR/znuny-article-fs.sh" "${yes_arg[@]}" --tolerant 2>&1 | tee -a "$LOG_FILE"
                [[ ${PIPESTATUS[0]} -eq 0 ]] || die "znuny-article-fs.sh (Nachlauf) fehlgeschlagen"
            fi
            state_mark "article-fs-final"
        fi
        log "Migration abgeschlossen: $(current_target)" ;;
    *)
        echo "Aufruf: $0 {download|migrate [--yes]|status}" >&2; exit 2 ;;
esac
