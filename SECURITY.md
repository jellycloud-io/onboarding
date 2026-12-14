# Security policy

These scripts run with elevated permissions in your cloud account and cluster, so we take reports seriously.

## Reporting a vulnerability

Please **do not open a public issue or pull request** for security problems.

Report privately through GitHub: **Security → Report a vulnerability** on this repository
(<https://github.com/jellycloud-io/onboarding/security/advisories/new>).

Include the affected script, the steps to reproduce and the impact. We aim to acknowledge reports within 3 business days.

## Verifying what you run

Pin the scripts to a release tag rather than `main`, and review a script before running it:

```bash
curl -fsSL https://raw.githubusercontent.com/jellycloud-io/onboarding/<tag>/cluster/install.sh -o install.sh
less install.sh
bash install.sh
```
