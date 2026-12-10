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
- [ ] Anhänge exportieren (`znuny-article-fs.sh`)
  - [ ] vorher `innodb_flush_log_at_trx_commit = 2` setzen (nur auf dem Dev-System), danach wieder `1`
  - [ ] verwaiste Anhänge aufräumen (Artikel ohne Ticket), dann `OPTIMIZE TABLE`; macht das Script jetzt selbst
- [ ] Auf Znuny 7.5.x upgraden (`znuny-migrate.sh`)
- [ ] Irgendwo zwischendrin den Link von otrs auf znuny ändern (`/opt/otrs -> /opt/znuny`)
- [ ] Apache umstellen (`znuny-apache.sh <hostname>`)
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
- [ ] Ausfallzeit mit dem Produktsupport abstimmen
- [ ] Mail-Sperren auf der Produktion **nicht** übernehmen
