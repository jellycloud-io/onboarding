# JellyCloud Operator installer

`install.sh` installs or upgrades the JellyCloud Operator on an **existing** Kubernetes cluster. It also
applies the setup specific to AKS, EKS or GKE.

```bash
JELLY_API_KEY='<api-key>' bash <(curl -fsSL https://get.jellycloud.io/cluster/install.sh) --version <version>
```

The JellyCloud Console (**Add > Add Cluster**) shows the command with your API key and the current version.

## API key

The installer needs the tenant API key, shown in the Console under **Add > Add Cluster**. It takes it from:

1. `JELLY_API_KEY`, as in the command above;
2. `--api-key KEY` (not recommended: command-line arguments end up in the shell history);
3. a prompt. When neither is set, an interactive run asks for the key and you paste it. The input is hidden:

```bash
bash <(curl -fsSL https://get.jellycloud.io/cluster/install.sh) --version <version>
```

A non-interactive run (`-y`, or no terminal) does not ask. It stops with exit code 2 until `JELLY_API_KEY`
is set. The installer never prints the key, never writes it to the values file, and keeps it out of the
process list: it passes the key to `helm` through a temporary private file.

The installer runs helm with your settings, waits for it to finish, and then sets the cluster settings in
the `ClusterConfig` resource that the Operator creates. A Helm values file, `jellycloud-values.yaml` in
the current directory, holds the tolerations for node taints, when the cluster needs them. The same file
works with plain `helm`, for example in CI or GitOps. See [Values file](#values-file).

## What it does

1. **Checks the inputs and defines the platform.**
   - It connects to the cluster: the current `kubectl` context, or the one given with `--context`.
   - It checks the API key (`JELLY_API_KEY`, `--api-key`, or asks for it, see [API key](#api-key)), `--version` (required) and the
     other options, and that the chart version exists.
   - It detects the platform from the nodes, unless `--platform` is given:
     - first their `providerID`: `aws://` is EKS, `gce://` is GKE, `azure://` is AKS, Oracle (`ocid1.…`) is `other`;
     - then their labels: `eks.amazonaws.com/…`, `cloud.google.com/gke-…`, `kubernetes.azure.com/…`.

     If neither matches, the installer asks. In non-interactive mode it stops: pass `--platform`.
     On GKE it needs the project, location and cluster name. They are read from a `gke_<project>_<location>_<name>`
     context. If the context was renamed, the installer asks for them, or in non-interactive mode stops:
     pass `--project`, `--cluster-location` and `--cluster-name`.
   - It asks for the platform settings that are missing (interactive runs only): the ECR role, the GCP
     service account or the Azure managed identity. A setting the `ClusterConfig` already has is kept and
     not asked again.
2. **Checks the node taints and writes the values file when needed.** If the values file exists, an
   interactive run asks whether to use it as is or to check the node taints and generate its tolerations
   again; `-y` uses it as is. Then the pre-flight checks:
   - Kubernetes 1.33 or newer.
   - Cluster-admin permissions.
   - A node with 2 vCPUs and 4 GB of memory that the Operator pods can run on. A node is skipped if it has a
     `NoSchedule` or `NoExecute` taint they do not tolerate. If every node has such a taint, an interactive run
     offers to tolerate it, and writes the tolerations to the values file (see [Taints](#taints)).
   - The cluster is not **GKE Autopilot** or **EKS Auto Mode**. Neither is supported, because they do not
     allow external node providers.
   - The values pass the chart's own schema (`helm template`, no cluster changes).
   - The platform settings: on EKS the ECR role exists; on GKE the service account exists or will be
     created, and Workload Identity is enabled. These are read-only cloud calls.

   It shows a summary and asks for confirmation. On GKE it then sets up Artifact Registry access (see
   [GKE: Artifact Registry](#gke-artifact-registry)), before helm.
3. **Installs the Operator** with `helm upgrade --install … [-f <values file>] --wait`:
   - New installs go to the namespace of the `kubectl` context (`default` if it has none).
   - If the release already exists, the installer upgrades it **in its current namespace**, and keeps its
     environment (`env`) unless `--env` or the values file gives one.
   - A cluster that runs in selective mode **stays in selective mode**.

   When helm has finished and there are settings to set, it waits until the Operator has created the
   `ClusterConfig` with its defaults. With `--namespaces` it also installs the `namespaced-rbac` chart.
4. **Updates the `ClusterConfig`** with the settings given as options or answers: cluster name, scheduling
   mode, ECR role, GCP service account, Azure client ID. Settings that were not given keep their current
   values, so changes made in the Console or with `kubectl` stay. The installer adds no defaults of its own.

The steps follow [Cluster Setup](https://docs.jellycloud.io/configuration/cluster-setup).

## Values file

The values file holds only what Helm needs beyond the API key: the tolerations of the JellyCloud pods
(`common.tolerations`). The installer writes it when you accept the tolerations it suggests, or pass
`--toleration`. When it changes the tolerations of an existing file, it keeps the other keys of the file.
It never stores the API key in the file: it passes the key to `helm` through a temporary private file.
Comments are not kept.

```yaml
common:
  tolerations:
  - key: dedicated
    operator: Equal
    value: db
    effect: NoSchedule
```

To use the file without the installer:

```bash
helm upgrade --install jellycloud oci://registry-1.docker.io/jellycloud/supervisor --version <version> \
  --namespace <namespace> -f jellycloud-values.yaml --set apiKey=<key>
```

## ClusterConfig settings

The installer sets these fields of the `ClusterConfig` (`kubectl get clusterconfig cluster-config -o yaml`)
after helm, with one `kubectl patch`:

| Option | Field |
|---|---|
| `--cluster-name` | `spec.global.clusterName` |
| `--scheduling-mode` | `spec.scheduling.mode` |
| `--ecr-role-arn` | `spec.credentials.aws.roleARN` |
| `--gar-service-account` | `spec.credentials.gcp.serviceAccount` |
| `--aks-client-id` | `spec.credentials.azure.clientID` |

An option not given leaves its field as it is. `''` removes the field. When the Operator creates the
`ClusterConfig`, it fills in the cluster name and, on AKS, the kubelet identity.

## Platform setup

| Platform | Setup | What the installer changes |
|---|---|---|
| **EKS** | Pull private images from **Amazon ECR** on JellyCloud nodes. These nodes cannot use the EKS instance profile. | Nothing by default. Optionally a dedicated IAM role for `jelly/jelly-node`. See [EKS: Amazon ECR](#eks-amazon-ecr). |
| **GKE** | Pull images from **Artifact Registry** through Workload Identity. | Nothing by default. With a GCP service account: see [GKE: Artifact Registry](#gke-artifact-registry). |
| **AKS** | Choose the managed identity JellyCloud nodes use. | Nothing by default (the kubelet identity). Optionally a dedicated identity. See [AKS: managed identities](#aks-managed-identities). |
| Other | — | Nothing. Any conformant Kubernetes 1.33+ works without extra setup. |

### EKS: Amazon ECR

JellyCloud creates the image pull secrets for ECR images itself, in every namespace. It authenticates as
the Kubernetes service account `jelly/jelly-node`. Nothing is created in your namespaces, and you do not
attach pull secrets to your workloads.

By default it uses the cluster's existing IAM roles. To give it a dedicated IAM role instead (IRSA), pass
`--ecr-role-arn ARN`, or enter the ARN when the installer asks. An empty answer, or `--ecr-role-arn ''`, goes
back to the existing roles. Create the role yourself, for example in Terraform; the installer creates and
changes nothing in IAM. It checks that the role exists (`aws iam get-role`) and stops if it does not, and
warns when the trust policy does not allow `jelly/jelly-node`. Without the `aws` CLI, with
`--skip-cloud-setup`, or when your AWS login is for another account than the role's, the check is
skipped. The role needs:

- a trust policy for `system:serviceaccount:jelly:jelly-node` through the cluster's IAM OIDC provider;
- the `AmazonEC2ContainerRegistryReadOnly` policy, or equivalent ECR read access.

The installer sets the role in the `ClusterConfig` (`spec.credentials.aws.roleARN`). The Operator annotates
`jelly/jelly-node` with it and restarts the JellyCloud node pods. When the `ClusterConfig` already has a role,
the installer keeps it and does not ask.

### GKE: Artifact Registry

JellyCloud nodes pull from Artifact Registry as the Kubernetes service account `jelly/jelly-node`, through a
GCP service account (Workload Identity). Pass it with `--gar-service-account` (name or email), or enter it
when the installer asks. An empty answer, or `-y` without it, skips this setup. When the `ClusterConfig`
already has a service account, the installer keeps it and does not ask.

The installer checks whether the service account exists:

| Service account | What the installer does |
|---|---|
| **Exists** | Uses it as is: it must already read your registries (`roles/artifactregistry.reader`). |
| **New name** | Creates it in the cluster's project and grants it `roles/artifactregistry.reader` on the project (or on `--gar-project`). |

In both cases it then binds the service account to `jelly/jelly-node` (`roles/iam.workloadIdentityUser`
for `<project>.svc.id.goog[jelly/jelly-node]`), and sets it in the `ClusterConfig`
(`spec.credentials.gcp.serviceAccount`).

The installer checks the service account and Workload Identity before the summary, and makes the changes
after you confirm and **before** `helm`: when a gcloud call fails, nothing is installed. The binding does not
need `jelly/jelly-node` to exist yet. The `ClusterConfig` is updated after `helm`. A service account from
another project must already exist. Workload Identity must be enabled on the cluster.

**Changing or removing it.** Pass another service account, or `--gar-service-account ''` to remove it. The
previous service account keeps its roles, because it may be used elsewhere. Its binding to `jelly/jelly-node`
is no longer needed: an interactive run offers to remove it, and `-y` prints the `gcloud` command to remove it.

### AKS: managed identities

By default JellyCloud nodes use the cluster's kubelet identity: the Operator sets it in the `ClusterConfig`
(`spec.credentials.azure.clientID`) when it creates it. To use a dedicated managed identity for the whole
cluster, pass `--aks-client-id <guid>`, or enter it when the installer asks on a new install. An empty answer
keeps the kubelet identity. `--aks-client-id ''` removes the client ID from the `ClusterConfig`.

The Client ID is shown in the Azure Portal under **Managed Identities > (identity) > Overview**. Do not use
the Object (principal) ID.

To use another identity in some namespaces only, apply a `WorkloadConfig` without a `target` in each of
them. It applies to every workload in the namespace:

```yaml
apiVersion: controller.jellycloud.io/v1alpha1
kind: WorkloadConfig
metadata:
  name: azure-identity
  namespace: data
spec:
  credentials:
    azure:
      clientID: "<client-id>"
```

## Taints

If your nodes have taints, the Operator pods need matching tolerations, in `common.tolerations` of the values
file. Pass them with `--toleration KEY[=VALUE][:EFFECT[:SECONDS]]`, once per taint:

| `--toleration` | Toleration |
|---|---|
| `workload=database:NoSchedule` | `key: workload`, `operator: Equal`, `value: database`, `effect: NoSchedule` |
| `dedicated:NoExecute:3600` | `key: dedicated`, `operator: Exists`, `effect: NoExecute`, `tolerationSeconds: 3600` |
| `''` | No tolerations (clears the list) |

`--toleration` options replace the whole list in the values file, and the installer writes the file. For
other forms, edit the file. If every node has a `NoSchedule` or `NoExecute` taint that the pods do not
tolerate, an interactive run lists the taints and offers to tolerate them. A `-y` run stops (exit code 4)
unless `--ignore-checks` is given.

## Examples

The examples below assume `export JELLY_API_KEY='<api-key>'`, except the first one.

Interactive. Without `JELLY_API_KEY`, the installer asks for the API key (hidden input), then for the
optional steps:

```bash
./install.sh --version 0.44.0
```

Headless (IaC or CI): no questions, the settings come from the options (and the values file, if it exists):

```bash
./install.sh -y --version 0.44.0 --context my-cluster --values clusters/my-cluster.yaml
```

Upgrade, with the existing values file as is and the `ClusterConfig` settings kept:

```bash
./install.sh -y --version 0.45.0
```

Change a setting of the `ClusterConfig`:

```bash
./install.sh --version 0.44.0 --scheduling-mode allowed
```

Selective mode, with JellyCloud scheduling only workloads that opt in:

```bash
./install.sh --version 0.44.0 --namespaces team-a,team-b --scheduling-mode forbidden
```

Nodes tainted for a database workload:

```bash
./install.sh --version 0.44.0 --toleration workload=database:NoSchedule
```

EKS with a dedicated IAM role for ECR pulls (it must trust `system:serviceaccount:jelly:jelly-node`):

```bash
./install.sh --version 0.44.0 --ecr-role-arn arn:aws:iam::123456789012:role/my-ecr-reader
```

GKE with a new service account that reads the registries of another project:

```bash
./install.sh --version 0.44.0 --gar-service-account jellycloud-gar-reader --gar-project my-registry-project
```

AKS with a dedicated managed identity:

```bash
./install.sh --version 0.44.0 --aks-client-id 00000000-0000-0000-0000-000000000000
```

See the commands without changing the cluster (the values file is written, when needed), then run them:

```bash
./install.sh --version 0.44.0 --dry-run
./install.sh --version 0.44.0
```

Disconnect the cluster:

```bash
./install.sh --uninstall
```

## Options

Options marked *clearable* accept `''`: it removes the setting from the `ClusterConfig`.

| Option | Description |
|---|---|
| `--version V` | **Required.** Supervisor chart version, as shown in the Console |
| `--api-key KEY` | Tenant API key. Prefer `JELLY_API_KEY`, or let an interactive run ask for it (hidden input), because arguments end up in the shell history. See [API key](#api-key). |
| `-f`, `--values FILE` | Values file with the tolerations (default: `jellycloud-values.yaml`). Written when tolerations are needed. If it exists, interactive runs ask whether to use it as is or to generate its tolerations again. |
| `--env NAME` | JellyCloud environment (default: the values file, else the installed release, else `prod`) |
| `--toleration SPEC` | Toleration for the Operator pods, repeatable. See [Taints](#taints). |
| `--context NAME` | kubectl context (default: current). For another kubeconfig file, set `KUBECONFIG`. |
| `--platform eks\|gke\|aks\|other` | Skip detection. `aws`, `gcp` and `azure` are accepted for `eks`, `gke` and `aks`. |
| `--cluster-name NAME` | Cluster name in JellyCloud (set in the `ClusterConfig`) and, on EKS and GKE, the cloud cluster name. Default: the Operator's name; for the cloud calls, detected from the context name. |
| `--cluster-location`, `--project` | Cloud identity of the cluster, used for the EKS and GKE steps. Detected from the context name when possible. Required on GKE when the context was renamed. |
| `--namespaces A,B` | Selective mode. Always pass the **complete** list. |
| `--seamless` | Switch from selective mode back to cluster-wide access |
| `--rbac-version V` | Version of the `namespaced-rbac` chart (default: the Supervisor version) |
| `--scheduling-mode allowed\|forbidden` | Cluster-wide default mode of operation |
| `--ecr-role-arn ARN` | EKS, clearable: existing IAM role for ECR pulls through `jelly/jelly-node`, checked to exist (default: the existing roles) |
| `--gar-service-account SA` | GKE, clearable: GCP service account, name or email. Used as is if it exists, created with `roles/artifactregistry.reader` if not. |
| `--gar-project ID` | GKE: project a new service account gets read access to (default: the cluster project) |
| `--aks-client-id GUID` | AKS, clearable: dedicated managed identity for the whole cluster (default: the kubelet identity) |
| `--skip-cloud-setup` | Ask nothing about the platform and make no cloud calls |
| `--timeout S` | How long to wait for helm, then for the `ClusterConfig`, in seconds (default: 600) |
| `-y`, `--yes` | Non-interactive. Settings come from the options only; an existing values file is used as is. |
| `--dry-run` | Run the checks and write the values file (when needed), but change nothing in the cluster or the cloud: the helm and kubectl commands are only shown. |
| `--ignore-checks` | Continue even if a blocking pre-flight check fails |
| `-v`, `--verbose` | Run the helm commands (install, upgrade, uninstall) with `--debug`. The API key is hidden in their output. |
| `--uninstall` | `helm uninstall` the Operator and the `namespaced-rbac` release |

The EKS option (`--ecr-role-arn`), the GKE options (`--gar-*`, `--project`) and the AKS option
(`--aks-client-id`) are rejected on other platforms.

## Headless mode and exit codes

With `-y`, the installer asks nothing. Optional steps run only when the options have them, and a missing
required value stops it with exit code 2. All checks that need no change to the cluster
run before anything is changed.

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | Aborted, or an unexpected error |
| 2 | Invalid or missing input, including values that do not pass the chart's schema |
| 3 | Cannot access the cluster (context, credentials, network) |
| 4 | Prerequisites or pre-flight checks failed (tools, chart version, Kubernetes version, permissions, node taints, unsupported platform) |
| 5 | The Operator install or configuration failed (Helm, selective mode, `ClusterConfig` update) |
| 6 | The Operator did not create the `ClusterConfig` within `--timeout` |
| 7 | The platform setup failed (Artifact Registry) |

## Permissions

- **Kubernetes:** cluster-admin. The Operator installs CRDs and cluster-scoped RBAC.
- **EKS:** no AWS IAM changes. To check a dedicated ECR role, read access: `iam:GetRole`,
  `eks:DescribeCluster` (and `sts:GetCallerIdentity`). The role is created outside the installer, and the
  cluster needs an IAM OIDC provider for it (`eksctl utils associate-iam-oidc-provider --cluster <name> --approve`).
- **GKE Artifact Registry setup:** `roles/iam.serviceAccountAdmin` on the service account's project. For a new
  service account, also `roles/resourcemanager.projectIamAdmin` on the project it reads from (or Owner).
  Workload Identity must be enabled on the cluster.

## Uninstall

`--uninstall` runs `helm uninstall` for the Operator. A release installed in the `jelly` namespace also
removes that namespace. On disconnect, JellyCloud stops the workloads running on its nodes and purges its
metadata. Persistent volumes are kept. JellyCloud deletes them after 24 hours if the cluster is not
reconnected.

The GCP service account created for Artifact Registry stays in place, and so does the values file. Delete
them yourself if you no longer need them.
