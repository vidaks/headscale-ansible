# Security Policy

## Supported Versions

Only the latest commit on branch `main` receives security updates.

## Reporting a Vulnerability

Report security vulnerabilities privately rather than in public issues:

- Open a private report through GitHub [Security Advisories](https://github.com/vidaks/headscale-ansible/security/advisories/new).
- If that channel is unavailable, open an issue requesting private contact instructions without including vulnerability details.

## Security Architecture

- Credentials: Give pre-auth keys a short lifetime, expire unused keys, and never paste a key in an issue or a log. Keep secrets encrypted in `group_vars/all/vault.yml`.
- Git: Keep hostnames, domain names, IP addresses and the vault password in gitignored files (`group_vars/`, `inventory.ini`, `.vault_pass`). Tracked files contain placeholders only.
- Network isolation: An nftables mangle PREROUTING rule drops direct traffic to the container port before DNAT, so clients must use the reverse proxy. Containers on the trusted bridge can still reach the port.
- Root: The watchdog runs as root and restarts containers. Read the script before you turn on `headscale_watchdog_traefik_restart_enabled`.
- Migrations: Database migrations are forward-only. Copy the database before a minor or major upgrade.
