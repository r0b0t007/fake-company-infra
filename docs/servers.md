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

The container and site checks wait while a deploy holds `/opt/erp/<tenant>/.deploy.lock` (read with `lslocks`, never taken by the monitor). Docker calls have a time limit, so a stuck daemon does not stop the other alerts. Every day at 07:00 UTC a summary (disk, memory, load, containers, ERPNext Error Log entries of the last 24 hours, certificate) shows that the monitor itself runs: if it stops arriving, the monitor or the server is down. A server that is down entirely is reported by the other server (`autre serveur`), so each role with a domain watches the others.

The alerts go to `alert_email` through the SMTP account in the tenant secrets (`alert_smtp_*`, see the example file). The SMTP login sits on the server in `/etc/erp-monitor/smtp.curlrc`, readable by root only.

On the server: `journalctl -u erp-monitor` for the runs, `sudo erp-monitor --test-mail`, `sudo erp-monitor --summary`. `DRY_RUN=1` prints the emails instead of sending them.

Hetzner Cloud has no alert rules of its own: disk, memory and load are checked here. The deploy removes unused images before pulling and at its end, as each new image is several GB.
