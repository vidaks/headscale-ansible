# headscale-ansible

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![CI](https://github.com/vidaks/headscale-ansible/actions/workflows/ci.yml/badge.svg)](https://github.com/vidaks/headscale-ansible/actions/workflows/ci.yml)
[![ansible-core](https://img.shields.io/badge/ansible--core-2.15%2B-blue.svg)](https://docs.ansible.com/)

This Ansible role deploys [Headscale](https://headscale.net/), a self-hosted coordination server for Tailscale clients, as a rootful Podman Quadlet on Fedora Server behind a Traefik reverse proxy. Headscale manages WireGuard public keys and network policies. The VPN tunnels themselves run between the clients, not through this server.

Upstream does not support a Tailscale client on the machine that runs Headscale. It can cause problems with subnet routers, relay nodes and MagicDNS.

## Features

- **Hardened container**: `ReadOnly`, `DropCapability=all`, `NoNewPrivileges`, UID 65532 and a memory limit.
- **Traefik route**: writes a dynamic configuration file. Traefik terminates TLS and forwards plain HTTP, including the protocol upgrade that Tailscale clients use.
- **No side effects on the host network**: the role stops with an error if the default route or `/etc/resolv.conf` changed during the run.

## Prerequisites

- Fedora Server with Podman and firewalld.
- Traefik with a file provider that watches a directory, an entry point named `websecure`, and valid TLS certificates for your domain. The file provider must define the middlewares `crowdsec`, `rate-limit` and `security-headers`, because the route uses them.
- A public or private DNS record pointing your Headscale domain to the host.

## Quick Start

### 1. Install dependencies

```bash
ansible-galaxy collection install -r requirements.yml
```

### 2. Configure vault password

`ansible.cfg` names this file, so it must exist. The role itself needs no secret. Encrypt any that you add in `group_vars/all/vault.yml`.

```bash
umask 077
printf '%s' 'your-vault-passphrase' > .vault_pass
chmod 600 .vault_pass
```

### 3. Define inventory

Create `inventory.ini`:

```ini
[headscale_nodes]
server.example.com ansible_connection=local ansible_host=127.0.0.1 ansible_python_interpreter=/usr/bin/python3
```

### 4. Configure variables

Create `group_vars/all/vars.yml`:

```yaml
---
headscale_server_url: "https://headscale.example.com"
headscale_domain: "headscale.example.com"
headscale_dns_magic_domain: "ts.example.com"
headscale_host_ip: "192.0.2.10"
headscale_traefik_dynamic_dir: "/path/to/traefik/dynamic"
headscale_admin_user: "admin"
```

`inventory.ini`, `group_vars/` and `.vault_pass` are gitignored. Keep real domains and addresses there.

### 5. Run playbook

```bash
ansible-playbook site.yml --check --diff
ansible-playbook site.yml
ansible-playbook verify.yml
ansible-playbook site.yml
```

The second run must report `changed=0`.

## Client Onboarding

Devices join with a pre-auth key. Run all Headscale commands inside the container:

```bash
sudo podman exec headscale headscale <command>
```

### Add a user

```bash
sudo podman exec headscale headscale users create alice --email alice@example.com
sudo podman exec headscale headscale users list
```

Note the numeric ID in the list. The key commands use it.

### Generate a pre-auth key

This key works once, within 24 hours:

```bash
sudo podman exec headscale headscale preauthkeys create --user 1 --expiration 24h
```

| Option | Description |
|---|---|
| `--user <id>` | Numeric ID of the owning user. |
| `--expiration <dur>` | Duration before key expires (for example `1h`, `24h`). |
| `--reusable` | Permits multiple devices to authenticate with the same key. |
| `--ephemeral` | Discards nodes automatically when they disconnect. |
| `--tags <tag,...>` | Assigns ACL tags to the node. |

List or expire keys:

```bash
sudo podman exec headscale headscale preauthkeys list
sudo podman exec headscale headscale preauthkeys expire --id 5
```

### Connect a client device

- **Linux**:
  ```bash
  sudo tailscale up --login-server https://headscale.example.com --authkey <key>
  ```
- **macOS (CLI)**:
  ```bash
  tailscale up --login-server https://headscale.example.com --authkey <key>
  ```
- **iOS / iPadOS**:
  1. Open the Tailscale app.
  2. Tap the user icon, then select **Log in…**.
  3. Select **Use custom coordination server** from the menu.
  4. Enter `https://headscale.example.com`.
  5. Enter the pre-auth key when prompted.

Verify registered nodes on the server:

```bash
sudo podman exec headscale headscale nodes list
```

## Role Variables

[defaults/main.yml](roles/headscale/defaults/main.yml) lists every variable.

### Required Variables

| Variable | Description |
|---|---|
| `headscale_server_url` | Public HTTPS URL for this Headscale instance. |
| `headscale_domain` | Hostname used in Traefik routing rules. |
| `headscale_dns_magic_domain` | MagicDNS search domain for tailnet peers. |
| `headscale_host_ip` | Host IPv4 address used by Traefik to reach the container. |
| `headscale_traefik_dynamic_dir` | Directory path where Traefik reads dynamic routing files. |
| `headscale_admin_user` | Username owning operator nodes, used in ACL auto-approvers. |

### Common Options

| Variable | Default | Description |
|---|---|---|
| `headscale_host_port` | `8080` | Port published on `headscale_host_ip`. |
| `headscale_metrics_host_port` | `9091` | Prometheus metrics port on `127.0.0.1`. |
| `headscale_config_dir` | `/mnt/config/headscale` | Host path for configuration files. |
| `headscale_data_dir` | `/mnt/config/headscale/data` | Host path for SQLite database storage. |
| `headscale_magic_dns` | `false` | Enables MagicDNS support. |
| `headscale_dns_global_nameservers` | `[1.1.1.1, 1.0.0.1]` | DNS resolvers pushed to clients. Must not be empty, or Headscale does not start. |
| `headscale_dns_extra_records` | `[]` | Extra DNS records served to tailnet devices. |
| `headscale_trusted_proxy_networks` | `[]` | More subnets that may reach the backend port, for a proxy with several networks. |
| `headscale_watchdog_enabled` | `true` | Runs the watchdog timer. |

## Deploys and Rollback

1. The role records the running image, pulls the pinned one and checks that its version matches `headscale_version`.
2. It writes the configuration, the unit, the firewall rules and the Traefik route.
3. When the image changes, it copies the SQLite database to `db.sqlite.pre-upgrade-<UTC time>` in `headscale_data_dir`. A failed copy does not stop the deploy. The role never deletes these copies.
4. It restarts Headscale if the configuration, the ACL or the unit changed, and checks the internal and external health endpoints.
5. When a check fails, it restores the previous image and restarts, and the play ends with an error.

The rollback covers the image only. A migrated database can be unreadable for the previous image. Then restore the copy that the error message names, with the commands in that message. A later run with the same bad pin copies the database again, and that newer copy can already be migrated. If the image did not change, a bad configuration or ACL file stays in place and the play reports that Headscale may be down.

## Self-Healing Watchdog

`headscale-watchdog.timer` checks the external health endpoint every 2 minutes. The script needs no external service. When the endpoint does not answer, the action depends on the cause:

- **Host network, WAN or TLS certificate**: it sends an alert and restarts nothing, because a restart cannot repair these.
- **Headscale is stopped or unhealthy**: it restarts Headscale.
- **Container routing**: it reloads the container network rules, then restarts Traefik if `headscale_watchdog_traefik_restart_enabled` is set, then restarts Headscale. It stops as soon as the endpoint answers.

After 3 repairs in an hour, the watchdog allows one repair every 15 minutes. It repairs nothing during a deploy.

## Trusted Network Scope

The rule in `firewall.yml` drops traffic to `headscale_host_ip:headscale_host_port` from outside `headscale_trusted_network`, so LAN and WAN clients must use the proxy.

The default is the whole container bridge (`10.88.0.0/16`), because the proxy can get a new address when it restarts. Every container on that bridge can therefore reach the backend without the proxy. This is an accepted risk: a rule for one address needs a fixed proxy address, which can collide with an address that another container already has.

When `headscale_trusted_network` or `headscale_trusted_proxy_networks` changes, the role removes the old rules for the current address and port. After you change the address or the port, remove the old rules from the runtime and the permanent configuration with `firewall-cmd --direct --remove-rule`, because the role cannot tell them from the rules of another service.

## Upgrades

```bash
scripts/headscale-upgrade.sh           # report new releases
scripts/headscale-upgrade.sh --apply   # install patch releases
```

The script needs `gh` (logged in), `jq`, `skopeo`, `sqlite3` and `python3`, and `scripts/release-gate.sh` from the plexarr repository. It looks for that file in `../plexarr/scripts/`. Set `RELEASE_GATE` to its path when it is somewhere else.

A new image waits 7 days from the first daily check that saw its digest. The daily check in plexarr runs this script with `--json`, because the days count only when something looks up the digest each day. `--apply` also scans the image for malware advisories before the pin moves, and a scan that cannot finish stops the upgrade. `--skip-wait` skips the wait, not the scan: use it only for a security fix that an independent advisory confirms. The Ansible role does neither check, so a pin that you edit by hand skips both without a warning.

Database migrations are forward-only, so `--apply` never installs a minor or major version. To install one by hand:

1. Read the upstream release notes and copy the database.
2. Run `scripts/headscale-upgrade.sh --check <version>`. It applies the same wait and scan, and prints the new `headscale_version` and `headscale_digest`.
3. Set both in `roles/headscale/defaults/main.yml`. When they do not match, the role stops before it touches the running service.
4. Run the commands in [Run playbook](#5-run-playbook).

## Verification

```bash
ansible-playbook verify.yml
```

The playbook changes nothing and can run at any time. It checks that:

- The Headscale container is active.
- Internal `/health` returns HTTP 200.
- External `headscale_server_url/health` returns HTTP 200.
- Traefik dynamic routing files exist.

`site.yml` runs the same checks, and also compares the default route and `/etc/resolv.conf` with their state before the run.

## Removal

```bash
sudo systemctl disable --now headscale-watchdog.timer
sudo rm /etc/systemd/system/headscale-watchdog.{service,timer} /usr/local/bin/headscale-watchdog.sh
sudo systemctl stop headscale
sudo rm /etc/containers/systemd/headscale.container
sudo systemctl daemon-reload
sudo rm <headscale_traefik_dynamic_dir>/headscale.yml
```

List the firewall rules with `sudo firewall-cmd --permanent --direct --get-rules ipv4 mangle PREROUTING`, and remove those for the Headscale port with `--remove-rule`, with and without `--permanent`. The configuration and the database in `headscale_config_dir` and the watchdog state in `/var/lib/headscale-watchdog` stay on disk until you delete them.

## Contributing

Contributions and issue reports are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) for details. Report security vulnerabilities according to [SECURITY.md](SECURITY.md).

## License

This project is licensed under the [MIT License](LICENSE).
