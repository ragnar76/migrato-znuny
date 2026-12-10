#!/usr/bin/env bash
# Legt die Datenbank und den gleichnamigen Benutzer für OTRS/Znuny an.
# Das Passwort wird abgefragt (ohne Anzeige) und taucht weder in der
# Shell-History noch in der Prozessliste auf.
#
# Aufruf als root:
#   bash make_db.sh            # anlegen, bricht ab wenn DB oder User schon existieren
#   bash make_db.sh --drop     # vorhandene DB + User vorher LÖSCHEN (mit Rückfrage)
#
# Danach z.B.:  pv DatabaseBackup.sql | mysql --max-allowed-packet=1G otrs
#   (pv zeigt Fortschritt und Restzeit; gepackt: pv dump.sql.gz | gunzip | mysql ...)
set -Eeuo pipefail

# ---- Konfiguration ---------------------------------------------------------
DB_NAME="${DB_NAME:-otrs}"
DB_USER="${DB_USER:-$DB_NAME}"
# OTRS 6 erwartet utf8 (= utf8mb3). Die Migration auf Znuny 7.1 stellt
# später selbst auf utf8mb4 um.
DB_CHARSET="${DB_CHARSET:-utf8mb3}"
DB_COLLATION="${DB_COLLATION:-utf8mb3_general_ci}"
# OTRS/Znuny verbinden sich je nach Config.pm über den Socket (localhost)
# oder über TCP (127.0.0.1) -> Benutzer für beide Hosts anlegen
DB_HOSTS=(localhost 127.0.0.1)
# Größtes Paket, das MariaDB annimmt. Mit Anhängen in der DB enthält der Dump
# Zeilen mit großen BLOBs – ist der Wert zu klein, bricht der Import mit
# "Got a packet bigger than 'max_allowed_packet' bytes" ab.
# Znuny selbst verlangt mindestens 64 MB.
PACKET="${PACKET:-1G}"
# ----------------------------------------------------------------------------

DROP=0
[[ ${1:-} == --drop ]] && DROP=1

die() { echo "FEHLER: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "Bitte als root ausführen"
command -v mysql >/dev/null || die "mysql-Client nicht gefunden"
mysql -e "SELECT 1" >/dev/null 2>&1 || die "Kein Zugriff auf MariaDB als root"
[[ $DB_NAME =~ ^[A-Za-z0-9_]+$ && $DB_USER =~ ^[A-Za-z0-9_]+$ ]] \
    || die "DB- und Benutzername dürfen nur Buchstaben, Ziffern und _ enthalten"

db_exists=$(mysql -N -B -e "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='$DB_NAME'")
user_exists=$(mysql -N -B -e "SELECT COUNT(*) FROM mysql.user WHERE user='$DB_USER'")

if (( db_exists || user_exists )); then
    (( db_exists ))   && echo "Datenbank '$DB_NAME' existiert bereits."
    (( user_exists )) && echo "Benutzer '$DB_USER' existiert bereits."
    (( DROP )) || die "Abbruch. Mit --drop werden beide vorher gelöscht."
    if (( db_exists )); then
        size=$(mysql -N -B -e "SELECT ROUND(COALESCE(SUM(data_length+index_length),0)/1024/1024/1024,2)
                               FROM information_schema.tables WHERE table_schema='$DB_NAME'")
        echo "Die Datenbank '$DB_NAME' ($size GB) wird UNWIDERRUFLICH gelöscht."
    fi
    read -rp "Zur Bestätigung den Datenbanknamen eintippen: " confirm
    [[ $confirm == "$DB_NAME" ]] || die "Abbruch, nichts gelöscht."
    mysql -e "DROP DATABASE IF EXISTS \`$DB_NAME\`"
    for h in "${DB_HOSTS[@]}"; do mysql -e "DROP USER IF EXISTS '$DB_USER'@'$h'"; done
    echo "Gelöscht."
fi

# ---- Passwort abfragen -----------------------------------------------------
while true; do
    read -rsp "Passwort für Benutzer '$DB_USER': " pw1; echo
    read -rsp "Passwort wiederholen: " pw2; echo
    [[ -n $pw1 ]] || { echo "Leeres Passwort ist nicht erlaubt."; continue; }
    [[ $pw1 == "$pw2" ]] && break
    echo "Passwörter stimmen nicht überein, bitte noch einmal."
done
unset pw2

# Für SQL escapen (Backslash und einfaches Anführungszeichen)
bs='\' q="'"
pw_sql=${pw1//"$bs"/"$bs$bs"}
pw_sql=${pw_sql//"$q"/"$bs$q"}
unset pw1

# ---- Anlegen ---------------------------------------------------------------
# Das SQL geht über stdin an mysql, damit das Passwort nicht in `ps` auftaucht.
{
    echo "CREATE DATABASE \`$DB_NAME\` CHARACTER SET $DB_CHARSET COLLATE $DB_COLLATION;"
    for h in "${DB_HOSTS[@]}"; do
        echo "CREATE USER '$DB_USER'@'$h' IDENTIFIED BY '$pw_sql';"
        echo "GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'$h';"
    done
    echo "FLUSH PRIVILEGES;"
} | mysql
unset pw_sql

echo
echo "Angelegt: Datenbank '$DB_NAME' ($DB_CHARSET / $DB_COLLATION), Benutzer '$DB_USER'@{${DB_HOSTS[*]}}"
mysql -e "SHOW GRANTS FOR '$DB_USER'@'localhost'"

# ---- max_allowed_packet prüfen ---------------------------------------------
to_bytes() { numfmt --from=iec "$1"; }
want=$(to_bytes "$PACKET")
have=$(mysql -N -B -e "SELECT @@GLOBAL.max_allowed_packet")
echo
echo "max_allowed_packet des Servers: $(numfmt --to=iec "$have") (empfohlen: $PACKET)"
if (( have < want )); then
    echo "Zu klein für den Import eines Dumps mit Anhängen."
    read -rp "Jetzt für die laufende Instanz auf $PACKET setzen (bis zum Neustart)? [j/y/N] " a
    if [[ $a =~ ^[jJyY] ]]; then
        mysql -e "SET GLOBAL max_allowed_packet = $want"
        echo "Gesetzt. Gilt für alle neuen Verbindungen."
    fi
    echo "Dauerhaft in /etc/mysql/mariadb.conf.d/50-server.cnf unter [mariadbd]:"
    echo "    max_allowed_packet = $PACKET"
fi

echo
echo "Nächste Schritte:"
echo "  1. Dump einspielen:   pv <dump>.sql | mysql --max-allowed-packet=$PACKET $DB_NAME"
echo "     (gepackt: pv <dump>.sql.gz | gunzip | mysql ...; pv fehlt? apt-get install pv)"
echo "  2. Passwort in Kernel/Config.pm eintragen: \$Self->{DatabasePw} = '...';"
