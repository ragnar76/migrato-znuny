# migrato-znuny

Bash-Scripte für die schrittweise Migration von **OTRS 6.0** auf **Znuny 7.5 LTS**
über alle Zwischenversionen:

```
OTRS 6.0.x → Znuny 6.1 → 6.2 → 6.3 → 6.4 → 6.5 LTS → 7.0 → 7.1 → 7.2 → 7.3 → 7.5 LTS
```

Entwickelt und getestet auf Debian 13 (trixie) mit Apache 2 + mod_perl, MariaDB 11.8
und Perl 5.40. Die Datenbank war etwa 80 GB groß, die Anhänge lagen darin.

> **Ohne Gewähr.** Vorher eine Probe-Migration auf einer Kopie fahren und Backups machen.

## Die Scripte

| Script | Zweck |
|---|---|
| `znuny-migrate.sh` | Lädt alle Versionen herunter und migriert Version für Version |
| `znuny-article-fs.sh` | Verschiebt Anhänge und Roh-Mails aus der DB ins Dateisystem |
| `znuny-apache.sh` | Stellt den Apache-VirtualHost von `/otrs/` auf `/znuny/` um |
| `make_db.sh` | Legt die Datenbank und den Benutzer `otrs` an, z. B. vor dem Import eines Dumps |
| `znuny-backup.sh` | Nächtliches Komplett-Backup ohne `backup.pl`: DB und Anhänge ungepackt, eine tar-Datei, optional Upload nach S3 |
| `cleanup_test.sh` | Setzt einen Testlauf zurück: löscht DB, Znuny-Verzeichnisse und Anhänge, `/opt/otrs` zeigt wieder auf OTRS 6 |

Alle Scripte laufen als `root`, schreiben ein Log nach `/var/backups/znuny-migration/`
und haben oben einen Konfigurationsblock. `znuny-migrate.sh` ruft `znuny-article-fs.sh`
und `znuny-apache.sh` selbst auf: das ganze Verzeichnis auf den Server kopieren, nicht
nur einzelne Dateien. Lange Läufe am besten in `tmux` oder
`screen` starten, damit ein Verbindungsabbruch sie nicht beendet.

## Empfohlener Ablauf

0. **Datenbank anlegen** (nur für einen Testaufbau mit Dump)

   ```bash
   bash make_db.sh            # bricht ab, wenn DB oder Benutzer schon existieren
   bash make_db.sh --drop     # löscht vorher beide (mit Rückfrage)
   pv DatabaseBackup.sql | mysql --max-allowed-packet=1G otrs
   ```

   `pv` (`apt-get install pv`) zeigt Fortschritt und Restzeit des Imports. Ein Dump
   aus `scripts/backup.pl` mit `-c` ist gepackt, dann
   `pv DatabaseBackup.sql.gz | gunzip | mysql --max-allowed-packet=1G otrs`. Bei
   großen Datenbanken lohnt sich das Packen kaum: Es dauert lange und spart beim
   Import nichts. Bleibt `pv` zwischendurch stehen, baut MariaDB gerade die Indizes
   einer großen Tabelle auf.

   Das Passwort wird verdeckt abgefragt. Es landet weder in der Shell-History
   noch in der Prozessliste. Die Datenbank wird mit `utf8mb3` angelegt, wie
   OTRS 6 es erwartet. Auf `utf8mb4` stellt später die Migration auf 7.1 um.

   **`max_allowed_packet`:** Liegen die Anhänge in der Datenbank, enthält der Dump
   Zeilen mit großen BLOBs. Ist das erlaubte Paket zu klein, bricht der Import mit
   `Got a packet bigger than 'max_allowed_packet' bytes` ab. Der Wert muss auf
   **beiden Seiten** groß genug sein:
   - beim Client mit `--max-allowed-packet=1G`, auch schon beim Erstellen des Dumps mit `mysqldump`;
   - beim Server in der MariaDB-Konfiguration (siehe unten).

   `make_db.sh` prüft den Serverwert und kann ihn bis zum nächsten Neustart hochsetzen.

1. **Autonomer Lauf:** OTRS 6 liegt unter `/opt/otrs` (Symlink), Datenbank und
   Benutzer sind eingerichtet und der Dump ist importiert. Dann reicht:

   ```bash
   APACHE_HOST=znuny.example.com bash znuny-migrate.sh migrate --yes
   ```

   Das Script verschiebt zuerst die Anhänge ins Dateisystem (`znuny-article-fs.sh`,
   abschaltbar mit `ARTICLE_TO_FS=0`), migriert dann Version für Version und stellt
   beim ersten Znuny-7-Schritt den Apache-VirtualHost um. Mit `--yes` stellt es keine
   Rückfragen: Verwaiste Anhänge werden gesichert und gelöscht, fehlt ein
   Migrationsscript, bricht es ab. Ohne `APACHE_HOST` bleibt Apache unverändert.

   Die einzelnen Schritte lassen sich auch von Hand ausführen:

2. **Anhänge ins Dateisystem, noch unter OTRS 6** (optional, aber sehr zu empfehlen)

   ```bash
   bash znuny-article-fs.sh --live
   ```

   Liegen die Anhänge in der Datenbank, muss die utf8mb4-Umstellung in Znuny 7.1
   die Anhang-Tabelle per `ALTER TABLE` komplett neu aufbauen. Bei großen
   Datenbanken dauert das Stunden und braucht viel Platz im temporären Verzeichnis.
   Ziehen die Anhänge vorher ins Dateisystem um, sind die Tabellen fast leer und die
   Migration wird viel schneller. Mit `--live` geht der Umzug im laufenden Betrieb,
   auch Tage vor dem Migrationstermin. Ohne `--live` werden Apache und Daemon gestoppt.
   `--yes` beantwortet alle Rückfragen mit Ja.

   Ist der Umzug schon erledigt, erkennt `znuny-migrate.sh` das an der SysConfig und
   überspringt den Vorab-Export.

3. **Migration**

   ```bash
   bash znuny-migrate.sh download    # alle Versionen laden und entpacken
   bash znuny-migrate.sh migrate     # Version für Version, mit Pause dazwischen
   bash znuny-migrate.sh status      # Stand anzeigen
   ```

   Nach einem Fehler einfach erneut starten. Das Script merkt sich jeden
   erledigten Teilschritt und macht dort weiter.

4. **Apache umstellen**

   ```bash
   bash znuny-apache.sh znuny.example.com
   ```

## Was `znuny-migrate.sh` pro Version macht

1. Apache, Daemon und Cron stoppen
2. optional Backup mit `scripts/backup.pl` (`DO_BACKUP=1`)
3. Konfiguration übernehmen: `Config.pm`, `TicketCounter.log`, die generierten
   `Kernel/Config/Files/ZZZ*.pm` und eigene Config-Dateien
4. Symlink `/opt/otrs` atomar auf die neue Version umbiegen
5. `var/`-Verzeichnisse anlegen, Rechte setzen, fehlende Perl-Module per `apt` nachinstallieren
6. Dateien installierter Pakete (z. B. FAQ, Survey) in die neue Version kopieren
7. `scripts/MigrateToZnunyX_Y.pl` ausführen
8. Pakete aktualisieren (`UpgradeAll` + `ReinstallAll`), Config neu bauen, Cache leeren
9. einmal beim ersten Znuny-7-Schritt: `znuny-apache.sh $APACHE_HOST`
10. Apache starten. Daemon und Cron nur, wenn `START_DAEMON=1` gesetzt ist.

## Was `znuny-article-fs.sh` macht

1. Bestandsaufnahme: Anzahl und Größe der Daten, freier Platz
2. SysConfig setzen, und zwar in dieser Reihenfolge:
   - `CheckAllStorageBackends` an, damit Znuny in DB und Dateisystem sucht
   - Zielverzeichnis (`ArticleDataDir`)
   - `ArticleStorageFS` als Speicher-Backend
3. `Admin::Article::StorageSwitch` ausführen. Der Befehl kopiert jeden Artikel
   und löscht ihn erst danach aus der DB.
4. Kontrolle: Was liegt noch in der DB?
5. Verwaiste Datensätze aufräumen. Das sind Anhänge von Artikeln, deren Ticket
   nicht mehr existiert. `StorageSwitch` geht Ticket für Ticket vor und findet
   sie deshalb nie. Das Script zeigt sie an und sichert sie nach Rückfrage in
   ein Dump. Dann löscht es sie.
6. `OPTIMIZE TABLE`, um den Platz in der DB freizugeben. Das geschieht nur,
   wenn danach nichts mehr in der DB liegt.

Das Script erkennt selbst, ob es unter OTRS 6 (`bin/otrs.*.pl`) oder Znuny 7
(`bin/znuny.*.pl`) läuft. Ab Znuny 7.5 übergibt es `--source`, das neuere
Versionen verlangen.

Das Zielverzeichnis ist standardmäßig `/var/lib/znuny/article`. Es liegt bewusst
außerhalb der Versionsverzeichnisse, so müssen künftige Updates die Anhänge
nicht mitkopieren. **Den Pfad nach dem Umzug nicht mehr ändern, und das
Verzeichnis in die Datensicherung aufnehmen!**

## Stolpersteine (alle in den Scripten berücksichtigt)

- **Znuny 7 benennt um:** `bin/znuny.*.pl` statt `bin/otrs.*.pl`.
  `SetPermissions.pl` will `--znuny-user` statt `--otrs-user`.
- **Znuny 7 erwartet `/opt/znuny`.** Ohne diesen Pfad startet Apache stumm nicht,
  weil `apache2-perl-startup.pl` `/opt/znuny` in `@INC` einträgt. Das Script legt
  den Symlink `/opt/znuny → /opt/otrs` an.
- **URLs ändern sich:** `/znuny/` und `/znuny-web/` statt `/otrs/` und `/otrs-web/`
  (siehe `znuny-apache.sh`).
- **`apache2-httpd.include.conf` darf nicht in einem `<VirtualHost>` stehen.** Sonst
  bricht Apache mit `MaxRequestsPerChild cannot occur within <VirtualHost>` ab.
  Abhilfe: global einbinden, zum Beispiel so:

  ```bash
  ln -s /opt/otrs/scripts/apache2-httpd.include.conf /etc/apache2/conf-available/zzz_znuny.conf
  a2enconf zzz_znuny
  ```

- **Die generierten `ZZZ*.pm` müssen mit in die neue Version.** Sonst fehlt die
  SysConfig, und die 7.2-Migration bricht mit
  `Can't use an undefined value as a HASH reference … CommunicationChannel.pm` ab.
- **Paketdateien** (FAQ usw.) liegen im Versionsverzeichnis. Sie müssen *vor* der
  DB-Migration kopiert werden, sonst bricht z. B. die 6.3-Migration mit
  `Can't locate Kernel/System/DynamicField/ObjectType/FAQ.pm` ab.
- **`Package::RepositoryList … Its not an array!`** lässt sich beheben mit:

  ```bash
  Admin::Config::Update --setting-name Package::RepositoryList --reset
  ```
- **Znuny 7.3 braucht `Net::SAML2`.** Das gibt es unter Debian trixie nicht als
  Paket, also per CPAN installieren:

  ```bash
  apt-get install cpanminus build-essential libxml2-dev libssl-dev
  cpanm Net::SAML2
  ```
- **utf8mb4-Umstellung in 7.1 mit MariaDB:** Die temporären Dateien gehen nach
  `tmpdir`, nicht nach `innodb_tmpdir`. Liegt `/tmp` im RAM (tmpfs), läuft es voll:
  `Error 168` bzw. `errno 28`. Abhilfe in der MariaDB-Konfiguration:

  ```ini
  [mariadbd]
  tmpdir                  = /var/lib/mysql-tmp
  innodb_tmpdir           = /var/lib/mysql-tmp
  innodb_log_file_size    = 2G
  innodb_buffer_pool_size = 4G
  max_allowed_packet      = 1G    # Import großer Dumps; Znuny verlangt mindestens 64M
  ```

  Noch besser: die Anhänge vorher ins Dateisystem verschieben (siehe oben).
- **OTRS 6: `StorageSwitch` bricht mit `Corrupt file: … (TicketID:…/ArticleID:…)` ab.**
  Bei manchen Anhängen stimmt unter OTRS 6 die Prüfsumme nach dem Kopieren nicht,
  Znuny 7.5 verschiebt dieselben Daten ohne Fehler. Der Anhang bleibt in der DB, es geht
  nichts verloren. Abhilfe: `znuny-article-fs.sh --tolerant` überspringt solche
  Artikel. `znuny-migrate.sh` macht das selbst und verschiebt die Reste nach dem
  letzten Migrationsschritt mit Znuny 7.5. Das passiert auch, wenn der Export vorher
  von Hand lief. Bis dahin bleibt `CheckAllStorageBackends` an.
- **`StorageSwitch` ist langsam bei vielen kleinen Anhängen.** Hilfreich ist für die
  Dauer des Umzugs `innodb_flush_log_at_trx_commit = 2`. Das hat den Umzug etwa um den
  Faktor 5 beschleunigt. `znuny-article-fs.sh` setzt den Wert selbst und danach wieder
  zurück, auch bei einem Abbruch (`FAST_FLUSH=0` schaltet das ab).

## Backup mit `znuny-backup.sh`

`scripts/backup.pl` packt alles mit gzip oder bzip2. Eine Option ohne Kompression gibt
es nicht, und ein Patch daran ist beim nächsten Update weg, weil `/opt/otrs` dann auf
das neue Versionsverzeichnis zeigt. `znuny-backup.sh` macht dasselbe selbst:

1. Datenbank-Dump, ungepackt, mit `--single-transaction` (keine Tabellensperren)
2. danach die Anhänge als ungepacktes tar. In dieser Reihenfolge hat jeder Artikel
   im Dump auch seine Datei im Backup.
3. Anwendung und Config gepackt (klein)
4. alles in eine Datei `otrs-fullbackup-<Datum>.tar`, optional Upload nach S3,
   lokale Backups älter als `KEEP_DAYS` löschen

Bucket und AWS-Profil gehören nicht ins Repo, sondern nach `/etc/znuny-backup.conf`:

```bash
S3_TARGET="s3://<bucket>/otrs/"
AWS_PROFILE_NAME="<profil>"
AWS_CLI="/usr/local/bin/aws"
```

Cron, z. B. jede Nacht um 1 Uhr:

```
0 1 * * * root /opt/migrato-znuny/znuny-backup.sh >/dev/null 2>&1
```

Das Log liegt neben dem Backup. Bricht das Script ab, endet es mit Exit-Code 1 und
räumt das halbfertige Backup weg. Wie man zurückspielt, steht oben im Script.

## Testlauf wiederholen

```bash
bash cleanup_test.sh --dry-run   # zeigt nur an, was passieren würde
bash cleanup_test.sh             # will zur Bestätigung 'aufräumen' getippt bekommen
```

Das Script löscht Datenbank und DB-Benutzer, alle `/opt/znuny-*`-Verzeichnisse
und den Inhalt von `/var/lib/znuny/article`. `/opt/otrs` zeigt danach wieder auf
die OTRS-6-Installation, und der Apache-VirtualHost kommt aus der ältesten
Sicherung von `znuny-apache.sh` zurück. Status, Logs und Sicherungen des Laufs
wandern nach `/var/backups/znuny-migration-archiv-<Zeitstempel>`, so beginnt der
nächste Lauf wirklich von vorn. Erhalten bleiben die OTRS-6-Installation, die
heruntergeladenen Tarballs, die MariaDB-Konfiguration und die Perl-Module.

## Testsystem mit Produktionsdaten

Wer auf einer Kopie der Produktion testet, sollte verhindern, dass das Testsystem
Mails abruft oder verschickt:

- In `Kernel/Config.pm`:

  ```perl
  $Self->{'SendmailModule'} = 'Kernel::System::Email::DoNotSendEmail';
  ```
- Mailkonten deaktivieren:

  ```bash
  mysql otrs -e "UPDATE mail_account SET valid_id = 2;"
  ```
- In `znuny-migrate.sh` `START_DAEMON=0` lassen. Das ist die Voreinstellung.
- Optional die Mailserver in `/etc/hosts` auf `127.0.0.1` umleiten.

Vor dem Produktivbetrieb müssen diese Sperren wieder raus.
