# TODO

## Erneuter Durchlauftest mit Hilfe der Scripte

- [ ] Aufräumen vom ersten Durchlauf (`cleanup_test.sh` erledigt alle Unterpunkte inkl. Datenbank)
  - [ ] Application löschen (`/opt/otrs-6.40` und `/opt/znuny-*`, die Symlinks `/opt/otrs` und `/opt/znuny`)
  - [ ] Statusdatei `/var/backups/znuny-migration/migration.state` löschen,
        sonst meldet `znuny-migrate.sh` alle Versionen als „bereits erledigt“
  - [ ] Artikelverzeichnis `/var/lib/znuny/article` leeren
  - [ ] Apache-VirtualHost zurück auf den OTRS-6-Stand bringen
        (Sicherung unter `/var/backups/znuny-migration/apache-20261210-054941/`).
        Sonst leitet Apache `/otrs/` auf `/znuny/` um, und OTRS 6 ist nicht erreichbar.
- [ ] Datenbank löschen
- [ ] Neue Datenbank und neuen User anlegen (`make_db.sh --drop` erledigt das Löschen gleich mit)
- [ ] Alte OTRS-Datenbank erneut importieren (`mysql --max-allowed-packet=1G`, Serverwert vorher prüfen)
- [ ] **Direkt nach dem Import, noch vor dem ersten Start: Mails sperren**
  - [ ] `Kernel/Config.pm`: `$Self->{'SendmailModule'} = 'Kernel::System::Email::DoNotSendEmail';`
  - [ ] `mysql otrs -e "UPDATE mail_account SET valid_id = 2;"`
  - [ ] Daemon und Cron nicht starten
  - [ ] prüfen, dass die Einträge in `/etc/hosts` noch da sind
- [ ] OTRS 6 zum Laufen bringen
- [ ] Repo-Verzeichnis auf den Server kopieren (die Scripte rufen sich gegenseitig auf)
- [ ] Autonomer Lauf: `APACHE_HOST=<hostname> bash znuny-migrate.sh migrate --yes`
  - Anhänge exportieren inkl. Flush-Einstellung, verwaiste Anhänge, `OPTIMIZE TABLE`
  - Upgrade bis Znuny 7.5.x, Symlinks `/opt/otrs` und `/opt/znuny`
  - Apache-Umstellung beim ersten Znuny-7-Schritt
- [ ] `CheckAllStorageBackends` wieder ausschalten
- [ ] Browsertest: Login, alte und neue Tickets, Dateianhänge (PDF, DOCX), FAQ, Survey
- [ ] **Dauer jeder Phase notieren** (Import, Anhang-Export, jede Migrationsstufe)
      → Grundlage für die Planung der Ausfallzeit in der Produktion

## Speedtest der Volltextsuche

- [ ] SQL-Befehle fürs Logging absetzen (Slow-Query-Log an, `long_query_time = 0.5`)
- [ ] Analysieren
  - [ ] Collation der Spalte `article_search_index.article_value` ansehen
  - [ ] `LIKE` ohne Collation-Angabe gegen `LIKE … COLLATE utf8mb4_bin` messen
  - [ ] Vergleichswert: dieselbe Suche („3cx“) vorher/nachher, derzeit ca. 6,1 s in der DB
- [ ] SQL irgendwie fixen. Mögliche Ansätze:
  - [ ] kleinerer Suchindex: Stoppwörter, Mindest-Wortlänge, dann `Maint::Ticket::FulltextIndex --rebuild`
  - [ ] Ticket-Archivierung für alte, geschlossene Tickets
  - [ ] binäre Collation (greift ins Znuny-Schema ein)
  - [ ] MariaDB-`FULLTEXT`-Index mit eigenem Suchmodul in `Custom/`, oder ein fertiges Add-on recherchieren
- [ ] Slow-Query-Log wieder ausschalten

## Vor dem Produktiv-Lauf

- [ ] MariaDB-Einstellungen auf der Produktion übernehmen (`tmpdir`, `innodb_tmpdir`, `innodb_log_file_size`, `innodb_buffer_pool_size`, `max_allowed_packet`)
- [ ] `Net::SAML2` per cpanm installieren
- [ ] `/var/lib/znuny/article` in die Datensicherung aufnehmen
- [ ] in `znuny-migrate.sh` `DO_BACKUP=1` und `START_DAEMON=1` setzen
- [ ] Backup umstellen: `znuny-backup.sh` statt gepatchtem `backup.pl` + eigenem Script
  - [ ] `/etc/znuny-backup.conf` mit Bucket, AWS-Profil und Pfad zur aws-CLI anlegen
  - [ ] einmal von Hand laufen lassen, Dauer notieren, Upload in S3 prüfen
  - [ ] Restore auf dem Dev-System testen
  - [ ] Cron-Eintrag des alten Backup-Scripts ersetzen
  - [ ] bis dahin im gepatchten `backup.pl` von OTRS 6 `--single-transaction` ergänzen
- [ ] Ausfallzeit mit dem Produktsupport abstimmen
- [ ] Mail-Sperren auf der Produktion **nicht** übernehmen
