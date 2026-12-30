# Contributing

Contributions are welcome. Please open an issue to discuss non-trivial changes before submitting a pull request.

## Guidelines

- All plays must be idempotent. A second apply must report `changed=0`.
- All tasks must support check mode (`--check`).
- Respect defensive defaults: restrictive default values, no DNS or default route side effects, and no restart handlers. Restarts must remain explicit and change-gated.
- Do not commit secrets, private IP addresses, or environment hostnames. Keep local values in gitignored files (`group_vars/`, `inventory.ini`).

## Local Development

Clone the repository and install dependencies:

```bash
git clone https://github.com/vidaks/headscale-ansible && cd headscale-ansible
ansible-galaxy collection install -r requirements.yml
ansible-lint
ansible-playbook site.yml --syntax-check
```

Test on a Fedora host with Podman and Traefik:

```bash
ansible-playbook site.yml --check --diff
ansible-playbook site.yml
ansible-playbook verify.yml
ansible-playbook site.yml
```

The second run must report `changed=0`.

## Code Style

- Use Fully Qualified Collection Names (FQCN) for all modules.
- Set `become` on tasks, never on the play.
- A comment says why, not what.

## Reporting Bugs and Security Issues

Use the GitHub issue templates for bugs and features. Never open a public issue for a security vulnerability: follow [SECURITY.md](SECURITY.md).

All contributions are subject to the [MIT License](LICENSE).
