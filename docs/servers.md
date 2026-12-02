# Servers (CHW-92)

How a tenant's servers are built and hardened. The tenant file (`tenants/<tenant>.yml`) holds the names, types, location, admin user and the path of the admin SSH public key. No secret lives in it.

## Requirements on the admin machine

`hcloud` (with a context named in the tenant file), `yq`, `ssh`, `shellcheck`. Secrets use `sops` with an `age` key kept in the password manager.

## Base hardening

`hosts/cloud-init/base.yaml.tmpl`, rendered by `scripts/render-cloud-init.sh tenants/<tenant>.yml`:

- one admin user with the SSH key and sudo; root login and password login off; the root password locked;
- fail2ban on SSH;
- security updates every day, with a reboot at 04:00 UTC when one is needed;
- 4 GB swap, `vm.swappiness = 10`;
- Docker and the Compose plugin from the Ubuntu archive.

Each server has its own Hetzner Cloud Firewall, named in the tenant file (`servers.<role>.firewall`). Both allow 80, 443 and ping from anywhere. SSH differs:

- **prod** (`marone-erp-fw`): SSH from the admin IP only. When the admin's public IP changes, SSH times out: compare `curl https://api.ipify.org` with the port 22 rule, add a rule for the new IP, then remove the old one (`hcloud firewall delete-rule` needs the rule's `--description` too).
- **test** (`marone-erp-test-fw`): SSH from anywhere, so a changing admin IP does not lock the admin out. The server still accepts SSH keys only, refuses root and passwords, and fail2ban bans repeated failures. To close it again, move the test server back to `marone-erp-fw`.

## Build or rebuild a server

A rebuild wipes the disk and keeps the IP. Delete and rebuild protection must be lifted together (the API refuses different values) and turned back on together.

```bash
scripts/render-cloud-init.sh tenants/<tenant>.yml > /tmp/user-data.yaml
hcloud server disable-protection <server> delete rebuild
hcloud server rebuild <server> --image <image> --user-data-from-file /tmp/user-data.yaml
hcloud server enable-protection <server> delete rebuild
ssh-keygen -R <ip>
```

Hetzner prints a new root password on rebuild; cloud-init locks it. Do not copy it anywhere.

Check from the admin machine: `ssh -o PreferredAuthentications=none root@<ip>` answers `Permission denied (publickey)`; then `ssh <admin user>@<ip> 'cloud-init status --long'` says `done`.

## ERPNext stack (CHW-93, CHW-97)

The tenant file holds the apps (`apps:`, in install order) and the stack (`stack:`): image name, Compose project, the frappe_docker tag and build settings, and one block per role (`stack.test`) with the image tag, the site name, the bound HTTP address and the domain. A role without a `stack.<role>` block cannot be deployed. No secret lives in the tenant file; secrets are in `tenants/<tenant>.secrets.yml`, encrypted with sops (README, "Tenant secrets").

### Image

`.github/workflows/build-image.yml`, started by hand (Actions > Build tenant image, input `tenant`, `role`). It checks out frappe_docker at `stack.build.frappe_docker_ref`, writes `apps.json` from the tenant file with `scripts/apps-json.sh` (private repos read with the `APPS_READ_TOKEN` secret), passes it as the BuildKit secret `apps_json`, smoke-tests the image (apps present, Frappe ≥ 16.60, Chromium, no token in the image) and pushes `ghcr.io/<owner>/erp-<tenant>:<commit>-<date>` and `:<role>`.

`stack.build.containerfile` is `images/custom/Containerfile`: it is the frappe_docker Containerfile that takes `PYTHON_VERSION`, `NODE_VERSION`, `INSTALL_CHROMIUM` and `INSTALL_WKHTMLTOPDF`. `images/layered/Containerfile` builds faster on top of the prebuilt `frappe/base:version-16` and `frappe/build:version-16`, but ignores these four arguments: Python, Node and Chromium are those of the upstream image, and wkhtmltopdf stays in it.

### Compose file

`scripts/stack-config.sh tenants/<tenant>.yml <role>` prints the final compose file: frappe_docker's `compose.yaml` with `compose.mariadb.yaml`, `compose.mariadb-secrets.yaml`, `compose.redis.yaml` and `compose.noproxy.yaml`. The frontend is published on `stack.<role>.http_bind` (`127.0.0.1:8080`) only, every service restarts `unless-stopped`, and every Host header is served by the site (`FRAPPE_SITE_NAME_HEADER`). The output holds no secret: MariaDB reads its root password from `/opt/erp/<tenant>/secrets/db_root_password` on the server. `IMAGE_TAG=<commit>-<date>` deploys a fixed build instead of the moving tag.

### Deploy

```bash
SSH=/c/Windows/System32/OpenSSH/ssh.exe scripts/deploy.sh tenants/<tenant>.yml test
```

The script decrypts the secrets in memory, copies `compose.yaml`, `stack.env` and `scripts/remote/deploy-on-server.sh` to `/opt/erp/<tenant>` as the admin user, and sends the secrets on SSH stdin. On the server it writes the MariaDB password file (folder `0700`), logs in to GHCR with the pull token, pulls, logs out, runs `up -d`, waits for the configurator, creates the site on the first run, installs the missing apps in the tenant file order (erpnext, hrms, the three generic apps, the tenant app), migrates and enables the scheduler. It refuses `prod` without `--prod`. The server address comes from `hcloud server ip`, or from `DEPLOY_HOST`.

The work on the server runs detached and logs to `/opt/erp/<tenant>/deploy.log`. If the SSH connection drops, it goes on: follow it with `ssh <admin user>@<ip> tail -f /opt/erp/<tenant>/deploy.log`. Running the deploy again is safe: each step skips what is done.

MariaDB keeps the root password of its first start. The script refuses to run when the sops value differs from the file on the server.

### Access without a domain

Nothing listens on the public interface. Open a tunnel and browse to the site:

```bash
ssh -L 8080:127.0.0.1:8080 <admin user>@<ip>
# then http://localhost:8080 (Administrator / admin_password from sops)
```

The site answers on any Host header, so no hosts-file entry is needed.

### TLS, once a domain exists

1. Point an A record for the domain to the server IP.
2. In the tenant file, set `stack.<role>.domain` and `stack.<role>.letsencrypt_email`.
3. Run the deploy again. `stack-config.sh` then uses `compose.https.yaml` instead of `compose.noproxy.yaml`: Traefik listens on 80 and 443 (open in the Hetzner firewall), gets a Let's Encrypt certificate for `Host(<domain>)` and redirects HTTP to HTTPS. The site keeps its name (`test.local`); `FRAPPE_SITE_NAME_HEADER` still routes every request to it.
4. The deploy also sets the site's public URL (`host_name` = `https://<domain>`), used in links, emails and redirects.

The loopback port 8080 is gone with the https override; use the domain.

The marone test server uses `erp-test.maroneprofessional.com`: an A record at the domain's DNS host (Squarespace). The apex and `www` stay on the client's online shop and the MX records on Google Workspace; `erp` is kept free for prod.

## Monitoring (CHW-96)

`scripts/monitor-install.sh tenants/<tenant>.yml <role>` (prod needs `--prod`) installs `scripts/remote/erp-monitor.sh` on the server as `/usr/local/bin/erp-monitor`, run every minute as root by `erp-monitor.timer`, then sends a test email. Run it again after changing the script or the secrets.

Checks, each emailed once when it fails, again every 6 hours while it stays failed, and once when it is back. An email that could not be sent is tried again the next minute:

| Check | Fails when | Emails after |
| -- | -- | -- |
| disque | `/` is 80 % used or more | 1 minute |
| mémoire | less than 10 % of memory available | 5 minutes |
| charge | 5-minute load above twice the cores | 5 minutes |
| conteneurs | a service of the compose file is not running or its container is gone (the configurator excepted) | 2 minutes |
| site | `/api/method/ping` does not answer 200 from the server itself: through the proxy when there is a domain, else on `stack.<role>.http_bind` | 2 minutes |
| certificat | the domain's certificate ends in less than 14 days (checked hourly) | 1 check |
| autre serveur | the public site of another role of the tenant does not answer 200 | 2 minutes; 30 minutes while it answers 503 (maintenance during its migrate) |
| sauvegarde | where backups are installed: the last backup, retention or check failed, or no good database backup for 9 hours or full backup for 32 hours (counted from the install before the first one) | 1 minute |

The container and site checks wait while a deploy holds `/opt/erp/<tenant>/.deploy.lock` (read with `lslocks`, never taken by the monitor). Docker calls have a time limit, so a stuck daemon does not stop the other alerts. Every day at 07:00 UTC a summary (disk, memory, load, containers, ERPNext Error Log entries of the last 24 hours, certificate) shows that the monitor itself runs: if it stops arriving, the monitor or the server is down. A server that is down entirely is reported by the other server (`autre serveur`), so each role with a domain watches the others.

The alerts go to `alert_email` through the SMTP account in the tenant secrets (`alert_smtp_*`, see the example file). The SMTP login sits on the server in `/etc/erp-monitor/smtp.curlrc`, readable by root only.

On the server: `journalctl -u erp-monitor` for the runs, `sudo erp-monitor --test-mail`, `sudo erp-monitor --summary`. `DRY_RUN=1` prints the emails instead of sending them.

Hetzner Cloud has no alert rules of its own: disk, memory and load are checked here. The deploy removes unused images before pulling and at its end, as each new image is several GB.

## Backups (CHW-95)

Two layers, both checked by the monitor:

| Layer | What | Kept | Where |
| -- | -- | -- | -- |
| Server image | Hetzner daily backup of the whole disk, prod only; a snapshot before each prod deploy (`servers.prod.snapshot_before_deploy`) | 7 daily images (window 10-14 UTC); pre-deploy snapshots 7 days | Hetzner |
| ERPNext backup | `bench backup`: database (uncompressed, so restic deduplicates it) and site config every 6 hours (01, 07, 13, 19 UTC). The 01:00 run is full: it also sends the site's `public/files` and `private/files` folders as they are (only new or changed files travel; no tar copy on disk). A full run missed for 25 hours is done by the next run. Encrypted and compressed by restic | database-only: 2 days; full: 7 daily, 4 weekly, 12 monthly, 10 yearly | the client's Google Drive, `<backup.drive_folder>/<tenant>-<role>` |

The ERPNext backups leave Hetzner, so a lost Hetzner account or region does not take them along. The trade-off of Drive: the server's Google token can delete what it wrote (a Storage Box can refuse that). Deleted files stay in the Drive trash for 30 days, and a Workspace admin can bring back emptied trash for 25 more days; the server images are a second copy. The token only reaches the files rclone created (`drive.file`), not the rest of the Drive.

### Install

1. The client signs in to Google once, on the admin machine, with the account that will hold the backups:
   ```bash
   winget install Rclone.Rclone
   rclone authorize "drive" "eyJzY29wZSI6ImRyaXZlLmZpbGUifQ"   # the base64 of {"scope":"drive.file"}
   ```
   Copy what it prints between the arrows (a code starting with `eyJ` on recent rclone, a JSON line `{"access_token":...}` on older ones), in single quotes, into `backup_rclone_token` with `sops edit tenants/<tenant>.secrets.yml`. `backup_restic_password` must be set too; keep a copy of it in the password manager: without it, the backups cannot be read.
2. Run, as for a deploy:
   ```bash
   scripts/backup-install.sh tenants/<tenant>.yml <role>     # prod needs --prod
   ```
   It installs restic and rclone, `/usr/local/bin/erp-backup` and `erp-backup.timer`, writes `/etc/erp-backup` (root only), creates the repository and starts a first full backup under systemd (follow it with `journalctl -fu erp-backup`). Running it again updates the scripts; it refuses a restic password different from the one on the server.

### The tenant's own Google client (recommended)

The command above uses rclone's built-in Google client, which every rclone user shares: Google throttles it (`RATE_LIMIT_EXCEEDED`, opening the repository can take a minute, runs can time out). A client of the tenant's own has its own quota:

1. In https://console.cloud.google.com, signed in with the client's Workspace account: create a project (e.g. "ERP sauvegardes"), enable the **Google Drive API**, set the OAuth consent screen to **Internal** (Workspace users only; its tokens do not expire after 7 days), then Credentials > Create credentials > OAuth client ID > **Desktop app**. Note the client ID and the client secret.
2. Authorize with that client (PowerShell):
   ```powershell
   $cfg = '{"client_id":"<client ID>","client_secret":"<client secret>","scope":"drive.file"}'
   rclone authorize "drive" ([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($cfg)).TrimEnd('='))
   ```
   Put the code it prints in `backup_rclone_token` as before. The code does not hold the client: add it too, from the JSON file Google gives when the client is created (Download JSON), without copying the values by hand:
   ```powershell
   $c = (Get-Content <path to client_secret_….json> -Raw | ConvertFrom-Json).installed
   $c.client_id | ConvertTo-Json | sops set --value-stdin tenants\<tenant>.secrets.yml '["backup_rclone_client_id"]'
   $c.client_secret | ConvertTo-Json | sops set --value-stdin tenants\<tenant>.secrets.yml '["backup_rclone_client_secret"]'
   ```
   Then run `backup-install.sh` again. It renews the token once during the install: a token made with another client than the one in the secrets stops it there (`unauthorized_client`), instead of failing an hour later.

With `drive.file`, a client sees only the files it created: after a change of client, the repository made with the old one is invisible to the new one, which starts a new repository. Change the client before the first real backups, or keep the old token to read the old repository.

On the server: `sudo erp-backup --snapshots`, `sudo erp-backup --full`, `journalctl -u erp-backup`. Backups and deploys wait for each other: both hold `/run/erp-backup.lock` while they work, so a deploy never recreates the containers under a backup or a restore test. The full run clears stale repository locks and forgets old snapshots; on Sundays it also prunes the repository and reads back 10 % of the data (`restic check`). A failed retention or check stays reported by the monitor until a later one succeeds.

`deploy.sh` takes the pre-deploy snapshot after checking no other deploy runs on the server. While Hetzner answers that the server is locked (its daily backup, in the 10-14 UTC window) it retries for about 30 minutes; any other error stops the deploy. `SKIP_SNAPSHOT=1` deploys without one.

### Restore test

`sudo erp-backup --restore-test` restores the latest full backup (database and attachments) into a scratch site `restore-check.local` on the same server, with its scheduler paused and its emails muted. It prints a few counts next to the live site's, checks that every attachment record has its file on disk, then drops the scratch site. Run it after the install and then every month. It needs room for a second copy of the database and the attachments.

### Restore for real

A rebuilt server must not back up before the restore: its empty site would become the newest snapshot, and within two days the retention would push out the database snapshots taken before the loss.

1. Rebuild the server and deploy: the stack runs with an empty site.
2. Install the backups with the timer off: `scripts/backup-install.sh tenants/<tenant>.yml <role> --no-start` (`--prod` for prod).
3. On the server, `sudo erp-backup --snapshots` and note two IDs (never `latest`): the newest `full` snapshot (attachments and site config) and the newest `db` one (database), if it is newer than the full one.
4. Restore:

```bash
sites=/var/lib/docker/volumes/<project>_sites/_data
s=$sites/<site>
r=$s/private/erp-restore
cd /opt/erp/<tenant>
docker compose stop scheduler queue-short queue-long websocket
# Database and site config from the full snapshot; the attachments straight into their folders.
sudo erp-backup --restic restore <FULL_ID>:$s/private/erp-backup --target $r
sudo erp-backup --restic restore <FULL_ID>:$s/public/files --target $s/public/files
sudo erp-backup --restic restore <FULL_ID>:$s/private/files --target $s/private/files
# Only when a db snapshot is newer than the full one: its database replaces the full one's.
sudo bash -c "rm $r/*-database.sql" && sudo erp-backup --restic restore <DB_ID>:$s/private/erp-backup --target $r --include '*-database.sql'
# restic makes what it creates root-only: give it all to the container's user.
sudo chown -R --reference=$s/site_config.json $r $s/public/files $s/private/files
docker compose exec backend bash
# in the container, from /home/frappe/frappe-bench:
d=sites/<site>/private/erp-restore
bench --site <site> set-maintenance-mode on
bench --site <site> set-config encryption_key "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["encryption_key"])' $d/*-site_config_backup.json)"   # skip if the backup has none
bench --site <site> restore $d/*-database.sql --db-root-username root
bench --site <site> migrate
bench --site <site> set-maintenance-mode off
rm -rf $d
exit
docker compose start scheduler queue-short queue-long websocket
sudo systemctl enable --now erp-backup.timer
```

`--db-root-username root` asks for the MariaDB root password (`db_root_password` in sops). The `encryption_key` of the backup is needed to read the passwords saved in ERPNext (email accounts, integrations). If System Settings > Encrypt Backups is ever turned on, the restore also needs `--encryption-key` with `backup_encryption_key` from the same site config backup; these backups do not need it, restic encrypts them.

Without the server (Hetzner lost): `rclone` with the same token and `restic -r rclone:erp-backup:<folder>/<tenant>-<role>` work from any machine with the password.
