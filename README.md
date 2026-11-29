# docker-postgres-backup-kit

![shellcheck](https://github.com/linksysadmin/docker-postgres-backup-kit/actions/workflows/shellcheck.yml/badge.svg)

Bash scripts that keep a PostgreSQL database running in Docker safe: daily dumps with verification, encrypted offsite copies, a monthly restore rehearsal and a watchdog that alerts when something breaks.

I built and run this setup in production for a booking system (Next.js, PostgreSQL, Nginx in Docker on a single VPS). This repository is a cleaned-up, configurable version of it without any client data.

## What is inside

| Script | Runs | What it does |
| --- | --- | --- |
| `scripts/backup-db.sh` | daily | `pg_dump -Fc` inside the database container, checks the dump with `pg_restore --list`, encrypts it with GPG, sends it to Telegram and/or an rclone remote, keeps the last N dumps |
| `scripts/restore-rehearsal.sh` | monthly | restores the newest dump into a throwaway `postgres` container and compares row counts of key tables with the live database |
| `scripts/watchdog.sh` | every 5 min | checks the app health URL (inside and through HTTPS), containers, disk, backup age, offsite delivery, TLS certificates and the last rehearsal; sends an alert when a check changes state |

```
cron ──> backup-db.sh ──> dump ──> pg_restore --list ──> gpg ──> Telegram / rclone
cron ──> restore-rehearsal.sh ──> throwaway postgres ──> row counts vs live DB
cron ──> watchdog.sh ──> 8 checks ──> state file ──> alert on OK/FAIL change
```

## Design decisions

- **A dump that nobody restored is not a backup.** The rehearsal restores the newest dump every month and fails if key tables are empty or the dump is too old.
- **Nothing leaves the server unencrypted.** Only the public GPG key is on the server. If encryption is not possible, the dump stays local and the run is marked as failed.
- **Failed uploads catch up.** A dump gets a `.sent` marker only after a successful offsite copy, so after a network or Telegram outage the next run sends everything that was missed.
- **No alert spam.** The watchdog keeps a state file and alerts only on OK to FAIL and FAIL to OK changes, with a reminder every 6 hours while a problem lasts.
- **The watchdog watches the backups too**, so a silently broken cron job shows up within a day.
- **Logs trim themselves**, so the scripts can run for years without logrotate.

## Requirements

Docker, bash 4.3+, curl, gpg, openssl, GNU coreutils. Optional: rclone. Telegram accepts files up to 50 MB from bots; for bigger databases use rclone.

## Setup

1. Copy the repository to `/opt/backup-kit` and the config to `/etc/backup-kit/backup.env`:

   ```bash
   sudo cp -r . /opt/backup-kit
   sudo install -d -m 700 /etc/backup-kit
   sudo install -m 600 config/backup.env.example /etc/backup-kit/backup.env
   ```

2. Create a GPG key pair on your workstation (not on the server) and import only the public key on the server:

   ```bash
   # workstation
   gpg --quick-generate-key "App Backup" rsa4096 encrypt never
   gpg --armor --export "App Backup" > app-backup.pub.asc
   # server
   sudo install -d -m 700 /etc/backup-kit/gnupg
   sudo gpg --homedir /etc/backup-kit/gnupg --import app-backup.pub.asc
   ```

   Keep the private key offline (password manager or encrypted USB). Without it the offsite copies cannot be read.

3. Fill in `/etc/backup-kit/backup.env`. Every setting is explained in the file; empty values switch the related feature off.

4. Run each script once by hand and read the logs in `/var/log/backup-kit/`:

   ```bash
   sudo /opt/backup-kit/scripts/backup-db.sh
   sudo /opt/backup-kit/scripts/restore-rehearsal.sh
   sudo /opt/backup-kit/scripts/watchdog.sh --print
   ```

5. Install the schedule: `sudo install -m 644 cron/backup-kit.cron /etc/cron.d/backup-kit`.

## Restore

From a local dump:

```bash
docker exec -i app-db pg_restore -U app -d app --clean --if-exists < /var/backups/postgres/app-2026-11-29_0305.dump
```

From an offsite copy, on the machine that has the private key:

```bash
gpg -d app-2026-11-29_0305.dump.gpg > app-2026-11-29_0305.dump
```

## Try it locally

```bash
docker compose -f example/docker-compose.yml up -d
export BACKUP_ENV=example/backup.env
./scripts/backup-db.sh;          tail -n 3 demo/logs/backup-db.log
./scripts/restore-rehearsal.sh;  tail -n 4 demo/logs/restore-rehearsal.log
./scripts/watchdog.sh --print
docker compose -f example/docker-compose.yml down -v
```

The demo has no offsite target and no GPG key, so `backup-db.sh` warns that the dumps stay local.

## License

MIT
