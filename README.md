# JellyCloud onboarding scripts

Scripts that connect your infrastructure to [JellyCloud](https://docs.jellycloud.io):

- **Cluster installer:** installs the JellyCloud Operator on an existing Kubernetes cluster
  (AKS, EKS, GKE or any other distribution 1.33+) and applies the platform-specific setup.
- **Cloud onboarding:** grants JellyCloud access to your AWS account, Azure subscription,
  GCP project or Oracle Cloud compartment, so it can provision Node Pools there.

| Script | What it does | Run it from |
|---|---|---|
| [`cluster/install.sh`](cluster/) | Installs or upgrades the Operator, configures access mode, `ClusterConfig` and registry access (ECR, Artifact Registry, AKS managed identities) | Any machine with `kubectl` and `helm` access to the cluster |
| [`onboarding/aws/onboard.sh`](onboarding/aws/) | Creates the cross-account IAM role JellyCloud assumes | AWS CloudShell or a machine with the AWS CLI |
| [`onboarding/azure/onboard.sh`](onboarding/azure/) | Creates the JellyCloud service principal and assigns roles on a subscription | Azure Cloud Shell or a machine with the Azure CLI |
| [`onboarding/gcp/onboard.sh`](onboarding/gcp/) | Grants roles on a project to the JellyCloud service account, with no service accounts or keys in your project | Google Cloud Shell or a machine with `gcloud` |
| [`onboarding/oracle/onboard.sh`](onboarding/oracle/) | Creates a compartment-scoped user, group and policy, uploads an API key and validates access | OCI Cloud Shell or a machine with the OCI CLI |

## Quick start

Getting started usually takes two steps. You can do them in either order.

### 1. Connect a cluster

In the [JellyCloud Console](https://console.jellycloud.io), click **Add > Add Cluster**. The Console shows
your tenant API key and the Operator version. Run the installer against your cluster with them:

```bash
JELLY_API_KEY='<api-key>' bash <(curl -fsSL https://get.jellycloud.io/cluster/install.sh) --version <version>
```

Without `JELLY_API_KEY`, the installer asks for the key, and the input is hidden. Add `-y` to run it
without questions, for example from Terraform or CI.

The installer detects whether the cluster is AKS, EKS or GKE. It checks that the cluster is
supported, installs the Operator, waits until it is ready, and offers the optional setup for
that platform. See [cluster/README.md](cluster/) for all options.

### 2. Connect a cloud account (for Node Pools)

Run the script for your cloud in its cloud shell, then enter the values it prints under
**Providers** in the Console.

```bash
# AWS (CloudShell)
bash <(curl -fsSL https://get.jellycloud.io/onboarding/aws/onboard.sh)

# Azure (Cloud Shell, Bash)
bash <(curl -fsSL https://get.jellycloud.io/onboarding/azure/onboard.sh)

# Google Cloud (Cloud Shell)
bash <(curl -fsSL https://get.jellycloud.io/onboarding/gcp/onboard.sh)

# Oracle Cloud (Cloud Shell, as a tenancy administrator)
bash <(curl -fsSL https://get.jellycloud.io/onboarding/oracle/onboard.sh)
```

Other providers (Civo, Crusoe, DigitalOcean, Hetzner, Lambda Labs, Nebius) are connected
with an API key or token in the Console. See [Cloud Providers](https://docs.jellycloud.io/cloud-providers).

## Running the scripts safely

- **Review before you run.** Every script is a single, self-contained file. Read it, or download it
  first and run it locally:
  ```bash
  curl -fsSLO https://get.jellycloud.io/cluster/install.sh
  less install.sh
  bash install.sh --help
  ```
- **Pin a version.** `get.jellycloud.io` always serves the latest version from the `main` branch. To make
  sure the script cannot change between your review and your run, download it from GitHub by release
  tag instead (for example `1.0.0`):
  ```bash
  curl -fsSLO https://github.com/jellycloud-io/onboarding/raw/1.0.0/cluster/install.sh
  ```
- **Prefer `bash <(curl ...)` over `curl ... | bash`.** The scripts ask questions, and with a pipe the
  script itself occupies standard input. Started with `sh`, a script restarts itself under bash.
- **Keep secrets out of your history.** Pass your tenant API key in the `JELLY_API_KEY` environment
  variable or at the installer's prompt, not with `--api-key`, because command-line arguments end up in
  the shell history. The installer never prints the key, and it passes the key to Helm through a
  private temporary values file instead of the command line.
- **Rerunning is safe.** All scripts are idempotent: they detect what already exists and only add
  what is missing. The cluster installer and the AWS, Azure and GCP scripts also have an option to undo
  their changes (`--uninstall` or `--offboard`).

## Repository layout

```
cluster/
  install.sh            Operator installer (AKS / EKS / GKE / other)
  README.md
onboarding/
  aws/onboard.sh        IAM role for JellyCloud
  azure/onboard.sh      Service principal + role assignments
  gcp/onboard.sh        Roles for the JellyCloud service account (or legacy key)
  oracle/onboard.sh     Compartment-scoped user, group, policy + API key
  */README.md
.github/workflows/      CI: syntax check and ShellCheck
```

## Requirements

| Script | Tools | Shell |
|---|---|---|
| `cluster/install.sh` | `kubectl`, `helm` 3.8+ (OCI support), plus `aws` for EKS IRSA setup or `gcloud` for GKE Artifact Registry setup | bash 3.2+ (macOS default works) |
| `onboarding/aws/onboard.sh` | AWS CLI v2 | bash 3.2+ |
| `onboarding/azure/onboard.sh` | Azure CLI | bash 3.2+ |
| `onboarding/gcp/onboard.sh` | `gcloud`, `curl` | bash 3.2+ (Google Cloud Shell recommended) |
| `onboarding/oracle/onboard.sh` | `oci` CLI, `jq`, `openssl` | bash 3.2+ (OCI Cloud Shell recommended) |

## Contributing

Conventions for scripts in this repository:

- **Self-contained.** One file per script, with no shared libraries to source, so a single file can be
  downloaded and run anywhere.
- **Portable.** Every script must work with bash 3.2, which is the macOS default, and must restart
  itself under bash when started with `sh` (copy the guard block at the top of an existing script). That rules out `mapfile`, `declare -A` and `${var,,}`.
- **Idempotent and reversible.** Check before creating, and provide an offboarding or uninstall path.
- **Actionable errors.** Translate cloud CLI errors into what the user should do next. Name the exact
  role or permission that is missing.
- **No secrets in output.** Mask API keys, and wipe key files on exit.
- `bash -n` and `shellcheck --severity=warning` must pass (CI runs both).

## Support

- Documentation: https://docs.jellycloud.io
- Support: https://docs.jellycloud.io/support

## License

Licensed under Apache 2.0, see [LICENSE](LICENSE).
