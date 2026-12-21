# JellyCloud Operator installer

`install.sh` installs or upgrades the JellyCloud Operator on an **existing** Kubernetes cluster. It also
applies the setup specific to AKS, EKS or GKE.

```bash
JELLY_API_KEY='<api-key>' bash <(curl -fsSL https://get.jellycloud.io/cluster/install.sh) --version <version>
```

The JellyCloud Console (**Add > Add Cluster**) shows the command with your API key and the current version.

## What it does

1. **Connects to the cluster.** It uses the current `kubectl` context, or the one given with `--context`.
2. **Checks every input before changing anything.** The Helm command is fixed:
   `helm upgrade --install jellycloud oci://registry-1.docker.io/jellycloud/supervisor --set apiKey=<key> --version <version>`.
   Only its values are inputs: the API key (`JELLY_API_KEY`, `--api-key` or a hidden prompt), `--version`
   (required), and optionally `--env` and `--minidev`. Invalid values, options that do not apply to the
   platform, and namespaces that do not exist stop the installer before the cluster is changed.
3. **Detects the platform.** It works from the server version (`-eks-`, `-gke.`), the API server URL
   (`*.eks.amazonaws.com`, `*.azmk8s.io`), the context name (`gke_…`, `arn:aws:eks:…`) and the node labels.
   Oracle OKE is detected and handled as `other`. If the platform cannot be detected, the installer asks.
   In non-interactive mode, pass `--platform`. A platform that does not match the cloud of the nodes
   (their `providerID`) is rejected, unless `--force` is given.
4. **Runs pre-flight checks:**
   - Kubernetes 1.33 or newer.
   - Cluster-admin permissions.
   - A node with 2 vCPUs and 4 GB of memory for the Operator.
   - The cluster is not **GKE Autopilot** or **EKS Auto Mode**. Neither is supported, because they do not
     allow external node providers.
5. **Installs the Operator** with `helm upgrade --install … --wait`. Then it waits until all pods in the
   `jelly` namespace are ready and the `ClusterConfig` resource exists.
   - If the release already exists, the installer upgrades it **in its current namespace**.
   - On an upgrade, the installed `env` and `minidev` values are kept unless `--env` or `--minidev` is given.
   - A cluster that runs in selective mode **stays in selective mode**.
6. **Configures access and policies** (optional):
   - `--namespaces`: selective mode (`security.namespaced=true` plus the `namespaced-rbac` chart).
     If the new list drops a namespace, the installer warns and asks for confirmation first.
   - `--scheduling-mode`: the cluster-wide default in `ClusterConfig` (`allowed` or `forbidden`).
7. **Applies the platform-specific setup** (optional, asked interactively):

| Platform | Setup | What the installer creates |
|---|---|---|
| **EKS** | Pull private images from **Amazon ECR** on JellyCloud nodes. These nodes cannot use the EKS instance profile. | By default an IAM role for `jelly/jelly-node`, registered in `ClusterConfig`. Optionally a pull-secret CronJob per namespace. See [EKS: Amazon ECR](#eks-amazon-ecr). |
| **GKE** | Pull images from **Artifact Registry** through Workload Identity. | A GCP service account (`jellycloud-gar-reader` by default), granted `roles/artifactregistry.reader`. Kubernetes SA `jelly/jelly-node` is bound to it (`roles/iam.workloadIdentityUser`), and it is registered in `ClusterConfig` under `spec.credentials.gcp.serviceAccount`. |
| **AKS** | Clusters with **several managed identities**: choose the identity JellyCloud uses. | `spec.credentials.azure.clientID` in `ClusterConfig` (whole cluster) or in a `WorkloadConfig` per namespace. See [AKS: managed identities](#aks-managed-identities). |
| Other | — | Nothing. Any conformant Kubernetes 1.33+ works without extra setup. |

The steps follow [Cluster Setup](https://docs.jellycloud.io/configuration/cluster-setup).

### EKS: Amazon ECR

JellyCloud nodes run outside your EKS node groups, so they cannot use the EC2 instance profile to pull
from ECR. The installer offers two ways, chosen with `--ecr-mode` or interactively.

**`jelly-node` (default, recommended).** JellyCloud nodes authenticate as the Kubernetes service account
`jelly/jelly-node` and fetch ECR credentials themselves, for every namespace. The installer:

1. Creates the IAM role `jellycloud-ecr-<cluster>` with `AmazonEC2ContainerRegistryReadOnly`, or updates it
   if it exists. The trust policy allows only `system:serviceaccount:jelly:jelly-node` through the cluster's
   IAM OIDC provider (IRSA). To use your own role instead, pass `--ecr-role-arn`. That role must trust
   `system:serviceaccount:jelly:jelly-node` and allow ECR reads.
2. Registers the role in the `ClusterConfig`:

   ```yaml
   spec:
     credentials:
       aws:
         roleARN: arn:aws:iam::<account>:role/jellycloud-ecr-<cluster>
   ```

Nothing is created in your namespaces, and no pull secrets are needed.

**`cronjob` (optional).** Use it when the `jelly-node` role is not an option, for example when only a static
access key is allowed. Pass `--ecr-mode cronjob --ecr-namespaces apps,web` (`--ecr-namespaces` alone also
selects this mode). In each namespace the installer creates:

- the ServiceAccount `registry-refresher`, the Role `ecr-secret-writer` and a RoleBinding;
- the CronJob `ecr-token-refresh`, which refreshes the `ecr-pull` secret every 6 hours. Its pods carry the
  annotation `scheduling.jellycloud.io/mode: forbidden`, so they stay on the regular EKS nodes;
- the first token, right away, by running the CronJob once.

The installer then attaches `ecr-pull` to the workload service account (`--ecr-service-account`, default
`default`). The refresher authenticates with IRSA: the same `jellycloud-ecr-<cluster>` role, trusted by the
`registry-refresher` service accounts. Or it uses a static access key: set `AWS_ECR_ACCESS_KEY_ID` and
`AWS_ECR_SECRET_ACCESS_KEY`.

Both modes can share the role: when the installer updates it, it keeps the service accounts the role
already trusts.

### AKS: managed identities

Only clusters with several managed identities need this. Single-identity clusters work without setup.

- **Whole cluster:** `--aks-client-id <guid>` sets `spec.credentials.azure.clientID` in the `ClusterConfig`.
- **Some namespaces:** `--aks-client-id <guid> --aks-namespaces data,ml` creates this `WorkloadConfig` in each
  namespace. It has no `target`, so it applies to every workload in the namespace:

  ```yaml
  apiVersion: controller.jellycloud.io/v1alpha1
  kind: WorkloadConfig
  metadata:
    name: jellycloud-azure-identity
    namespace: data
    labels:
      app.kubernetes.io/managed-by: jellycloud-installer
  spec:
    credentials:
      azure:
        clientID: "<client-id>"
  ```

The namespace label `azure.jellycloud.io/client-id` is deprecated. If one of the given namespaces still has
it, the installer removes it, because the label would take precedence over the `WorkloadConfig`.

The Client ID is shown in the Azure Portal under **Managed Identities > (identity) > Overview**. Do not use
the Object (principal) ID.

## Examples

The examples below assume `export JELLY_API_KEY='<api-key>'`.

Interactive. The installer asks for the API key if it is not set, and for the optional steps:

```bash
./install.sh --version 0.43.1
```

Headless (IaC or CI): no questions, every input is a parameter:

```bash
./install.sh -y --version 0.43.1 --context my-cluster
```

Selective mode, with JellyCloud scheduling only workloads that opt in:

```bash
./install.sh --namespaces team-a,team-b --scheduling-mode forbidden
```

EKS with ECR images, credentials through `jelly-node` (IRSA role created automatically):

```bash
./install.sh --ecr-mode jelly-node
```

EKS with an existing IAM role (it must trust `system:serviceaccount:jelly:jelly-node`):

```bash
./install.sh --ecr-role-arn arn:aws:iam::123456789012:role/my-ecr-reader
```

EKS with a pull-secret CronJob in the `apps` and `web` namespaces instead:

```bash
./install.sh --ecr-mode cronjob --ecr-namespaces apps,web
```

GKE with Artifact Registry in another project:

```bash
./install.sh --gar-service-account jellycloud-gar-reader --gar-project my-registry-project
```

GKE with Artifact Registry, when your organization blocks service account creation
(`iam.disableServiceAccountCreation`): have your platform team create a service account, then pass its
email. The installer uses the existing account. It grants it `roles/artifactregistry.reader` and binds it
to `jelly/jelly-node` through Workload Identity. No service account or key is created:

```bash
./install.sh --gar-service-account image-pulls@my-project.iam.gserviceaccount.com
```

AKS with one managed identity for the whole cluster, and a dedicated one for the `data` namespace:

```bash
./install.sh --aks-client-id 00000000-0000-0000-0000-000000000000
./install.sh --aks-client-id 11111111-1111-1111-1111-111111111111 --aks-namespaces data
```

Preview without changing anything:

```bash
./install.sh --dry-run
```

Disconnect the cluster:

```bash
./install.sh --uninstall
```

## Options

| Option | Description |
|---|---|
| `--version V` | **Required.** Supervisor chart version, as shown in the Console |
| `--api-key KEY` | Tenant API key. Prefer `JELLY_API_KEY` or the prompt, because arguments end up in the shell history. |
| `--env NAME` | JellyCloud environment (default: the chart default, or the installed value on upgrade) |
| `--minidev NAME` | JellyCloud mini dev environment (default: the installed value on upgrade) |
| `--context NAME` | kubectl context (default: current). For another kubeconfig file, set `KUBECONFIG`. |
| `--platform aks\|eks\|gke\|other` | Skip auto-detection |
| `--cluster-name`, `--cluster-location`, `--project` | Cloud identity of the cluster, used for the EKS and GKE steps. Detected from the context name when possible. |
| `--namespaces A,B` | Selective mode. Always pass the **complete** list. |
| `--seamless` | Switch from selective mode back to cluster-wide access |
| `--rbac-version V` | Version of the `namespaced-rbac` chart (default: the Supervisor version) |
| `--scheduling-mode allowed\|forbidden` | Cluster-wide default mode of operation |
| `--ecr-mode jelly-node\|cronjob` | EKS: how JellyCloud nodes get ECR credentials (default: `jelly-node`, or `cronjob` when `--ecr-namespaces` is given) |
| `--ecr-role-arn ARN` | EKS: existing IAM role for IRSA |
| `--ecr-namespaces A,B` | EKS, `cronjob` mode: namespaces that pull from ECR |
| `--ecr-service-account SA` | EKS, `cronjob` mode: service account that gets the pull secret (default: `default`) |
| `--ecr-region R` | EKS, `cronjob` mode: ECR region (default: cluster region) |
| `--gar-service-account SA` | GKE: GCP service account name or email |
| `--gar-project ID` | GKE: project hosting the registries |
| `--aks-client-id GUID`, `--aks-namespaces A,B` | AKS: managed identity, for the whole cluster or only for the given namespaces |
| `--skip-cloud-setup` | Install the Operator only |
| `--timeout S` | Readiness timeout in seconds (default: 600) |
| `-y`, `--yes` | Non-interactive. Optional steps run only when their options are given. |
| `--dry-run` | Print the changes without applying them |
| `--force` | Continue even if a blocking pre-flight check fails |
| `--uninstall` | `helm uninstall` the Operator and the `namespaced-rbac` release |

The EKS options (`--ecr-*`), the GKE options (`--gar-*`, `--project`) and the AKS options (`--aks-*`) are
rejected on other platforms and with `--skip-cloud-setup`.

## Headless mode and exit codes

With `-y`, the installer asks nothing. Optional steps run only when their options are given, and a
missing required value stops it with exit code 2. All checks that need no change to the cluster run
before the Operator is installed.

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | Aborted, or an unexpected error |
| 2 | Invalid or missing input |
| 3 | Cannot access the cluster (context, credentials, network) |
| 4 | Prerequisites or pre-flight checks failed (tools, Kubernetes version, permissions, unsupported platform) |
| 5 | The Operator install or configuration failed (Helm, `ClusterConfig`) |
| 6 | The Operator did not become ready within `--timeout` |
| 7 | The platform setup failed (ECR, Artifact Registry, AKS identity) |

## Permissions

- **Kubernetes:** cluster-admin. The Operator installs CRDs and cluster-scoped RBAC.
- **EKS ECR setup** (both modes, unless you pass `--ecr-role-arn` or use an access key):
  - `eks:DescribeCluster`, `iam:GetOpenIDConnectProvider`, `iam:GetRole`, `iam:CreateRole`,
    `iam:UpdateAssumeRolePolicy` and `iam:AttachRolePolicy`.
  - The cluster needs an IAM OIDC provider. If it is missing, create it with
    `eksctl utils associate-iam-oidc-provider --cluster <name> --approve`.
- **GKE Artifact Registry setup:** `roles/iam.serviceAccountAdmin` and `roles/resourcemanager.projectIamAdmin`
  (or Owner) on the project. Workload Identity must be enabled on the cluster. With an existing service
  account passed in `--gar-service-account`, `roles/iam.serviceAccountAdmin` on that account and
  `roles/resourcemanager.projectIamAdmin` on the registry project are enough.

## Uninstall

`--uninstall` runs `helm uninstall` for the Operator. On disconnect, JellyCloud stops the workloads
running on its nodes and purges its metadata. Persistent volumes are kept. JellyCloud deletes them
after 24 hours if the cluster is not reconnected.

Some resources stay in place, because your workloads may still use them:

- Kubernetes resources the installer created for registry access (`cronjob` mode) and the AKS
  `WorkloadConfig`s. They carry the label
  `app.kubernetes.io/managed-by=jellycloud-installer`, and the installer prints the command to delete them.
- The cloud-side IAM role or GCP service account. Delete these yourself if you no longer need them.
