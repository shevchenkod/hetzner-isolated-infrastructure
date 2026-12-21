# Backups

Provider snapshots protect against a broken update. They do not protect against a deleted project, a compromised API token or a bad database migration noticed a week later. This design adds encrypted, versioned copies on a separate provider.

Layers:

| What | Tool | Where | Frequency |
|---|---|---|---|
| Application data set (database dump, uploads) | application script | Local disk, 30 sets | Daily |
| Full server (files plus streamed database dump) | restic | Off-site storage box | Daily |
| Firewall configuration | encrypted export | Private repository | Daily |
| Whole VM | provider snapshot | Provider | Before major changes |

The storage box is a flat-rate SFTP host at another provider or another account. Backup traffic leaves through the firewall NAT like any other outbound traffic.

## restic over SFTP

The backup script below uses `restic backup --stdin-from-command`, which needs restic 0.17.0 or newer. Ubuntu 24.04 packages 0.16.4, which is too old. Install an upstream release binary instead (download the archive and `SHA256SUMS` from the project page, verify the checksum, install to `/usr/local/bin/restic`) and check it with `restic version`. The script below enforces the minimum itself and aborts early, so an old binary can never produce a broken backup.

On each server, as root:

```bash
install -d -m 700 /etc/restic-backup
head -c 32 /dev/urandom | base64 > /etc/restic-backup/password
chmod 600 /etc/restic-backup/password
```

Store a copy of that password somewhere else (a password manager). Without it the repository is unreadable, by design.

`/root/.ssh/config` on the server:

```text
Host backup-box
    HostName backup.example.com
    Port 23
    User backupuser
    IdentityFile /root/.ssh/backup_ed25519
    BatchMode yes
    ServerAliveInterval 60
```

Use a separate repository, password and SFTP credential per environment: `app-prod` and `app-stage` each get their own repository path, their own `/etc/restic-backup/password`, and ideally their own storage-box sub-account and key. A compromised stage server then cannot read or delete production backups. The same applies to every additional server.

Keep the per-server settings in `/etc/restic-backup/config` (mode 600):

```bash
RESTIC_REPOSITORY=sftp:backup-box:restic/app-prod   # app-stage on the stage server
RESTIC_PASSWORD_FILE=/etc/restic-backup/password
```

Initialise the repository once:

```bash
set -a; . /etc/restic-backup/config; set +a
restic init
```

`/usr/local/sbin/restic-backup`:

```bash
#!/bin/bash
set -euo pipefail
set -a; . /etc/restic-backup/config; set +a

min=0.17.0
cur=$(restic version | awk '{print $2}')
if [ "$(printf '%s\n%s\n' "$min" "$cur" | sort -V | head -n1)" != "$min" ]; then
  echo "restic $cur is older than $min" >&2
  exit 1
fi

# The dump is produced by restic itself (--stdin-from-command). If the command
# fails, restic exits non-zero and creates no snapshot, so a broken dump can
# never become the latest snapshot.
restic backup --tag db --stdin-filename db/appdb.dump --stdin-from-command -- \
  docker exec app-db pg_dump -U app -Fc appdb

restic backup / --one-file-system --exclude-caches \
  --exclude /proc --exclude /sys --exclude /dev --exclude /run \
  --exclude /tmp --exclude /var/tmp --exclude /swapfile --tag files

# One forget run per tag. Filter semantics: repeated "--tag a --tag b" is OR
# (snapshots with a or b), while "--tag a,b" is AND (snapshots carrying both
# tags). The snapshots here carry one tag each, so an AND filter would match
# none; one run per tag keeps each retention policy separate.
restic forget --tag db --keep-daily 14 --keep-weekly 8 --keep-monthly 6 --prune
restic forget --tag files --keep-daily 14 --keep-weekly 8 --keep-monthly 6 --prune

mkdir -p /var/lib/restic-backup && date -u +%s > /var/lib/restic-backup/last-success
```

Before the first real run of the retention lines, add `--dry-run` and read the list of snapshots that would be kept and removed. Keep `--dry-run` until the result matches your expectation, then remove it. Run `restic snapshots --tag db` and `restic snapshots --tag files` to see both groups.

## systemd timer

`/etc/systemd/system/restic-backup.service`:

```ini
[Unit]
Description=restic backup to the off-site box
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/restic-backup
Nice=10
IOSchedulingClass=idle
```

`/etc/systemd/system/restic-backup.timer`:

```ini
[Unit]
Description=Daily restic backup

[Timer]
OnCalendar=*-*-* 04:45:00
RandomizedDelaySec=10m
Persistent=true

[Install]
WantedBy=timers.target
```

Installing the unit files does nothing by itself:

```bash
systemctl daemon-reload
systemctl enable --now restic-backup.timer
systemctl start restic-backup.service   # first run by hand
restic snapshots && restic stats
```

Alert when `/var/lib/restic-backup/last-success` is older than 26 hours.

## Restore test

A listing of snapshots proves nothing. Test a real restore at least once, and again after each major change:

A fresh recovery VM has nothing on it: no restic, no repository settings, no credentials. Provision all of that first, from your password manager, not from the lost server:

1. On a scratch VM (never on production), install restic 0.17.0 or newer.
2. Recreate `/etc/restic-backup/config` (repository URL) and `/etc/restic-backup/password`, both mode 600.
3. Recreate the SFTP access: the `backup-box` entry in `/root/.ssh/config`, the key, and the storage box host key in `known_hosts`. Prefer a separate restore-only key or sub-account, but note that restic writes small lock files into the repository even for reads, so a strictly read-only credential fails with a lock error. Either allow the credential to create files under the repository `locks/` path, or add `--no-lock` to read-only commands such as `restic snapshots` and `restic restore` (safe on a repository nobody is pruning at the moment).
4. Load the settings into the shell, then check access:

   ```bash
   set -a; . /etc/restic-backup/config; set +a
   restic snapshots
   ```

5. `restic restore latest --tag files --target /mnt/restore`, then `restic restore latest --tag db --target /mnt/db` and load the dump into a fresh database container with `pg_restore`.
6. Before starting the restored application, disable the backup timer and every outbound job (mail, webhooks, cron, queue workers), so the copy neither sends mail nor writes into the live repository.
7. Start the application against the restored data and run its health check.
8. Record the time it took. That number is your real recovery time.

Also run `restic check --read-data-subset=5%` weekly to catch repository corruption early.
