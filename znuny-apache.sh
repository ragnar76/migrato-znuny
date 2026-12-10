#!/usr/bin/env bash
# Stellt die Apache-VirtualHosts von /otrs/ auf /znuny/ um (Znuny 7).
# Aufruf als root:  bash znuny-apache.sh <hostname>   (z.B. znuny.example.com)
set -Eeuo pipefail

HOST="${1:-}"
[[ -n $HOST ]] || { echo "Aufruf: $0 <hostname des VirtualHosts>" >&2; exit 1; }
BACKUP="/var/backups/znuny-migration/apache-$(date +%Y%m%d-%H%M%S)"
CONSOLE="/opt/znuny/bin/znuny.Console.pl"

[[ $EUID -eq 0 ]] || { echo "Bitte als root ausführen" >&2; exit 1; }

# VirtualHost-Dateien finden (-R folgt den Symlinks in sites-enabled; Symlinks in sites-enabled auflösen, damit sed
# die echte Datei ändert und nicht den Link durch eine Kopie ersetzt)
mapfile -t FILES < <(grep -RlF "$HOST" /etc/apache2/sites-enabled/ | xargs -r readlink -f | sort -u)
(( ${#FILES[@]} )) || { echo "Keine VirtualHost-Datei mit $HOST gefunden" >&2; exit 1; }

mkdir -p "$BACKUP"
for f in "${FILES[@]}"; do
    cp -a "$f" "$BACKUP/"
    echo ">>> Passe an: $f (Sicherung in $BACKUP)"
    sed -i \
        -e 's|^\(\s*\)DocumentRoot /opt/otrs\s*$|\1DocumentRoot /opt/znuny|' \
        -e 's|<Directory "/opt/otrs">|<Directory "/opt/znuny">|' \
        -e 's|\(RedirectMatch 301 \^/\$ https://[^/]*\)/otrs/index\.pl|\1/znuny/index.pl|' \
        -e 's|^\(\s*\)RedirectMatch 301 \^/\$ /otrs/index\.pl|\1RedirectMatch 301 ^/$ /znuny/index.pl\n\1RedirectMatch 301 ^/otrs/(.*)$ /znuny/$1\n\1RedirectMatch 301 ^/otrs-web/(.*)$ /znuny-web/$1|' \
        -e '/^\s*#\s*Include .*apache2-httpd\.include\.conf/d' \
        "$f"
    diff -u "$BACKUP/$(basename "$f")" "$f" || true
done

if ! apachectl configtest; then
    echo "!!! configtest fehlgeschlagen – stelle Sicherung wieder her" >&2
    for f in "${FILES[@]}"; do cp -a "$BACKUP/$(basename "$f")" "$f"; done
    exit 1
fi
# Läuft Apache gerade nicht (z.B. mitten in znuny-migrate.sh), gilt die neue
# Konfiguration beim nächsten Start
if systemctl is-active -q apache2; then
    systemctl reload apache2
    echo ">>> Apache neu geladen"
else
    echo ">>> Apache läuft nicht – Konfiguration gilt ab dem nächsten Start"
fi

echo
echo "===== SysConfig: Pfade prüfen ====="
for s in ScriptAlias Frontend::WebPath; do
    su -s /bin/bash -c "$CONSOLE Admin::Config::Read --setting-name $s" otrs || true
done
echo
echo "===== Geänderte SysConfig-Werte mit altem otrs-Pfad ====="
mysql otrs -e "SELECT name, effective_value FROM sysconfig_modified
               WHERE effective_value LIKE '%otrs-web%' OR effective_value LIKE '%/otrs/%';"
echo
echo "===== Kernel/Config.pm: fest eingetragene Pfade ====="
grep -nE "ScriptAlias|WebPath|otrs-web|/otrs/" /opt/znuny/Kernel/Config.pm || echo "(keine)"
