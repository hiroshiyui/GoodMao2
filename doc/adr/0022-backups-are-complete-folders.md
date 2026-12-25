# 22. Backups are complete folders on the server, pulled off-host

- **Status:** Accepted
- **Date:** 2026-12-25
- **Deciders:** GoodMao maintainers

## Context

Until now the hosting provider's daily whole-server snapshot was the only backup. It covers the
database and the media together, but its unit of recovery is the whole server, which also runs
Baudrate: undoing one bad migration would take the other site back a day too. It depends on the
same provider account as the server, and nothing in this project could tell whether it ran.

Baudrate has had its own backups since its ADR 0028, and its restore has been rehearsed. GoodMao
takes the same design rather than a second one to learn.

## Decision

1. **A backup is a folder**, `daily/<YYYYMMDDTHHMMSSZ>/`: a `pg_dump -Fc` dump checked with
   `pg_restore --list`, a copy of the media store, `CHECKSUMS.sha256` and `MANIFEST.json`
   (`Goodmao2.Backup.Snapshots`).
2. **The media is included, `_staging` is not.** Photos, videos and avatars exist nowhere else,
   so a backup without them restores a timeline of broken images. `_staging` holds raw uploads
   for the moments before purification, with their EXIF/GPS, which this app promises not to
   keep. An upload caught there at backup time is lost by a restore, like anything else sent
   after the backup.
3. **Unchanged media is hard-linked** to the previous backup, so each folder is complete while a
   week of them costs about one copy.
4. **Complete or absent.** A backup is renamed into place after every step succeeded. A file that
   cannot be read fails the run; it is never skipped.
5. **Retention counts backups** (7 nightly, 3 pre-deploy) and runs only after a new one succeeded.
   A run refuses to start if it would leave less than 1 GiB or 10% of the disk free.
6. **systemd schedules it**, as the app user, at idle priority, able to write only the backup
   directory. **The deploy dumps the database right before migrating.**
7. **Off-host copies are pulled** by another machine, with a key that can only run a read-only
   rsync of the backups. The server holds no credential for the copies, and the pulling side
   assumes the server may be hostile: it writes the checksums too, so they prove transport, not
   honesty (`scripts/pull-backups.sh`).
8. **A database restore replaces the `public` schema in one transaction**, instead of
   `pg_restore --clean`. `--clean` drops only what the dump knows, so a table a later migration
   added with a foreign key to an old one makes it fail, and undoing a migration is what the
   pre-deploy dump is for.

## Consequences

- A bad migration or a lost photo can be undone without touching Baudrate, and without the
  provider. Provider snapshots stay on, as the way to rebuild the whole server.
- **Backups on the server do not survive the server.** Only a pulled copy (or the provider) does,
  so disaster recovery needs the pull to be set up and running.
- Restoring needs the same `SECRET_KEY_BASE`, or TOTP secrets, share links and the VAPID key
  cannot be decrypted. No backup contains it; it lives in the SOPS file.
- What someone deletes stays in backups until they rotate out: 7 days on the server, and 30
  copies on the pulling machine. Backups hold every account's data, so both places must be private.
- Backup files are `0640` in a group of their own, although the media store is `0600`: the pull
  account has to read them. A restore puts the private modes back.

## Alternatives considered

- **Provider snapshots only.** The previous answer; see Context.
- **A nightly archive of the media.** The same photos again every night, for no compression.
- **Pushing copies from the server.** It would need a credential on the server that whoever took
  the server over could use to delete the copies.
