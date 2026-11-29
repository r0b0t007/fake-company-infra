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

The Hetzner Cloud Firewall named in the tenant file allows SSH from the admin IP only, and 80, 443 and ping from anywhere.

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
