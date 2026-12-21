# JellyCloud Operator installer

`install.sh` installs or upgrades the JellyCloud Operator on an **existing** Kubernetes cluster. It also
applies the setup specific to AKS, EKS or GKE.

```bash
JELLY_API_KEY='<api-key>' bash <(curl -fsSL https://get.jellycloud.io/cluster/install.sh) --version <version>
```

The JellyCloud Console (**Add > Add Cluster**) shows the command with your API key and the current version.

The first run writes every setting to a Helm values file, `jellycloud-values.yaml` in the current
directory. Later runs apply that file as is; `--force` runs all checks again and updates it. The same file
works with plain `helm`, for example in CI or GitOps. See [Values file](#values-file).

## What it does

**If the values file already exists** and `--force` is not given, the installer applies it as is. It says so,
connects to the cluster, checks the chart version and the file against the chart's schema, shows a summary,
and runs steps 9 and 10 below. It does not detect the platform, ask questions, run the pre-flight checks or
make cloud calls, and it does not change the file. Options that change settings (`--env`, `--namespaces`,
`--ecr-role-arn` and the like) are refused without `--force`.

**Otherwise** (no values file yet, or `--force`) it runs every step:

1. **Connects to the cluster.** It uses the current `kubectl` context, or the one given with `--context`.
2. **Checks every input before changing anything.** It reads the values file (`--values`, default
   `jellycloud-values.yaml`) if it exists. Then it checks the API key (`JELLY_API_KEY`, `--api-key` or a hidden
   prompt), `--version` (required) and the other options. It also checks that the chart version exists and
   accepts the installer's values.
3. **Detects the platform** from the nodes, unless `--platform` is given:
   - first their `providerID`: `aws://` is EKS, `gce://` is GKE, `azure://` is AKS, Oracle (`ocid1.…`) is `other`;
   - then their labels: `eks.amazonaws.com/…`, `cloud.google.com/gke-…`, `kubernetes.azure.com/…`.

   If neither matches, the installer asks. In non-interactive mode it stops: pass `--platform`.
   On GKE it needs the project, location and cluster name. They are read from a `gke_<project>_<location>_<name>`
   context. If the context was renamed, the installer asks for them, or in non-interactive mode stops:
   pass `--project`, `--cluster-location` and `--cluster-name`.
4. **Resolves each setting** in this order: its option, then the values file, then a question (interactive
   runs only). A setting the values file already has is not asked again.
5. **Runs pre-flight checks:**
   - Kubernetes 1.33 or newer.
   - Cluster-admin permissions.
   - A node with 2 vCPUs and 4 GB of memory that the Operator pods can run on. A node is skipped if it has a
     `NoSchedule` or `NoExecute` taint they do not tolerate. If every node has such a taint, an interactive run
     offers to tolerate it (see [Taints](#taints)).
   - The cluster is not **GKE Autopilot** or **EKS Auto Mode**. Neither is supported, because they do not
     allow external node providers.
   - The merged values pass the chart's own schema (`helm template`, no cluster changes).
6. **Shows a summary** and asks for confirmation.
7. **Makes the GKE cloud calls** for Artifact Registry, if any (see [GKE: Artifact Registry](#gke-artifact-registry)).
8. **Writes the values file.**
9. **Installs the Operator** with `helm upgrade --install … -f <values file> --wait`:
   - New installs go to the `jelly` namespace (`--namespace jelly --create-namespace`).
   - If the release already exists, the installer upgrades it **in its current namespace**.
   - A cluster that runs in selective mode **stays in selective mode**.

   Then it waits until all pods in the `jelly` namespace are ready. If the values have `clusterConfig`
   settings, it also waits until the Operator has applied them to the `ClusterConfig`.
10. **Configures selective mode** with `--namespaces`: `security.namespaced: true` plus the `namespaced-rbac`
    chart. If the new list drops a namespace, the installer warns and asks for confirmation first.

The steps follow [Cluster Setup](https://docs.jellycloud.io/configuration/cluster-setup).

## Values file

The installer never stores the API key in the file. It passes the key to `helm` through a temporary private
file. A run updates only the settings it was given and keeps everything else in the file. Comments are not
kept.

```yaml
env: stage
common:
  tolerations:
  - key: dedicated
    operator: Equal
    value: db
    effect: NoSchedule
clusterConfig:              # applied by the Operator to the ClusterConfig resource
  global:
    clusterName: prod-1
  scheduling:
    mode: forbidden
  credentials:
    aws:
      roleARN: arn:aws:iam::123456789012:role/jelly-ecr
```

`clusterConfig` follows the `spec` of the `ClusterConfig` resource
(`kubectl get clusterconfig cluster-config -o yaml`). The Operator applies it whenever it changes:

| In `clusterConfig` | Effect on the `ClusterConfig` |
|---|---|
| Key missing | The field is left as it is (Console or `kubectl` changes stay). |
| A value | The field is set. |
| `""` or `[]` | The field is removed. |

When the Operator creates the `ClusterConfig`, it fills in the cluster name and, on AKS, the kubelet
identity, but only for keys that `clusterConfig` leaves out. A key in the values file, even `""`, wins.

The Operator applies the values only when they change. If you change a field in the Console later, your
change stays until the values change again.

To use the file without the installer:

```bash
helm upgrade --install jellycloud oci://registry-1.docker.io/jellycloud/supervisor --version <version> \
  --namespace jelly --create-namespace -f jellycloud-values.yaml --set apiKey=<key>
```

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
back to the existing roles. The installer makes no AWS IAM calls: create the role yourself, for example in
Terraform. It needs:

- a trust policy for `system:serviceaccount:jelly:jelly-node` through the cluster's IAM OIDC provider;
- the `AmazonEC2ContainerRegistryReadOnly` policy, or equivalent ECR read access.

The role goes in the values file. The Operator annotates `jelly/jelly-node` with it and restarts the
JellyCloud node pods:

```yaml
clusterConfig:
  credentials:
    aws:
      roleARN: arn:aws:iam::<account>:role/<role>
```

### GKE: Artifact Registry

JellyCloud nodes pull from Artifact Registry as the Kubernetes service account `jelly/jelly-node`, through a
GCP service account (Workload Identity). Pass it with `--gar-service-account` (name or email), put it in the
values file, or enter it when the installer asks. An empty answer, or `-y` without it, skips this setup.

The installer checks whether the service account exists:

| Service account | What the installer does |
|---|---|
| **Exists** | Uses it as is: it must already read your registries (`roles/artifactregistry.reader`). |
| **New name** | Creates it in the cluster's project and grants it `roles/artifactregistry.reader` on the project (or on `--gar-project`). |

In both cases it then binds the service account to `jelly/jelly-node` (`roles/iam.workloadIdentityUser`
for `<project>.svc.id.goog[jelly/jelly-node]`), and writes it to the values file:

```yaml
clusterConfig:
  credentials:
    gcp:
      serviceAccount: <name>@<project>.iam.gserviceaccount.com
```

The installer makes these calls before `helm`. A service account from another project must already exist.
Workload Identity must be enabled on the cluster. If the service account comes from the values file and
`gcloud` is not installed, the installer skips the binding check.

**Changing or removing it.** Pass another service account, or `--gar-service-account ''` to remove it. The
previous service account keeps its roles, because it may be used elsewhere. Its binding to `jelly/jelly-node`
is no longer needed: an interactive run offers to remove it, and `-y` prints the `gcloud` command to remove it.

### AKS: managed identities

By default JellyCloud nodes use the cluster's kubelet identity: the Operator sets it in the `ClusterConfig`
when it creates it, unless the values file has `clusterConfig.credentials.azure.clientID`. To use a dedicated
managed identity for the whole cluster, pass `--aks-client-id <guid>`, or enter it when the installer asks.
An empty answer leaves the key out of the values file. `--aks-client-id ''` removes the client ID from the
`ClusterConfig`; the Operator does not fill in the kubelet identity again.

```yaml
clusterConfig:
  credentials:
    azure:
      clientID: "<client-id>"
```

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

`--toleration` options replace the whole list in the values file. For other forms, edit the file. If every
node has a `NoSchedule` or `NoExecute` taint that the pods do not tolerate, an interactive run lists the
taints and offers to tolerate them. A `-y` run stops (exit code 4) unless `--ignore-checks` is given.

## Examples

The examples below assume `export JELLY_API_KEY='<api-key>'`.

Interactive. The installer asks for the API key if it is not set, and for the optional steps:

```bash
./install.sh --version 0.44.0
```

Headless (IaC or CI): no questions, the settings come from the options and the values file:

```bash
./install.sh -y --version 0.44.0 --context my-cluster --values clusters/my-cluster.yaml
```

Upgrade with the existing values file, as is:

```bash
./install.sh -y --version 0.45.0
```

Change a setting in an existing values file (runs all checks again and updates the file):

```bash
./install.sh --version 0.44.0 --force --scheduling-mode allowed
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

Write the values file without changing the cluster, review it, then apply it:

```bash
./install.sh --version 0.44.0 --dry-run
./install.sh --version 0.44.0
```

Disconnect the cluster:

```bash
./install.sh --uninstall
```

## Options

Options that take a value marked *clearable* accept `''`: it removes the setting from the `ClusterConfig`.

| Option | Description |
|---|---|
| `--version V` | **Required.** Supervisor chart version, as shown in the Console |
| `--api-key KEY` | Tenant API key. Prefer `JELLY_API_KEY` or the prompt, because arguments end up in the shell history. |
| `-f`, `--values FILE` | Values file (default: `jellycloud-values.yaml`). Written by the first run, then applied as is. |
| `--force` | With an existing values file: run all checks again and update the file with the options given |
| `--env NAME` | JellyCloud environment (default: the values file, else `prod`) |
| `--toleration SPEC` | Toleration for the Operator pods, repeatable. See [Taints](#taints). |
| `--context NAME` | kubectl context (default: current). For another kubeconfig file, set `KUBECONFIG`. |
| `--platform eks\|gke\|aks\|other` | Skip detection. `aws`, `gcp` and `azure` are accepted for `eks`, `gke` and `aks`. |
| `--cluster-name NAME` | Cluster name in JellyCloud and, on EKS and GKE, the cloud cluster name. Default: the values file, else detected from the context name. |
| `--cluster-location`, `--project` | Cloud identity of the cluster, used for the EKS and GKE steps. Detected from the context name when possible. Required on GKE when the context was renamed. |
| `--namespaces A,B` | Selective mode. Always pass the **complete** list. |
| `--seamless` | Switch from selective mode back to cluster-wide access |
| `--rbac-version V` | Version of the `namespaced-rbac` chart (default: the Supervisor version) |
| `--scheduling-mode allowed\|forbidden` | Cluster-wide default mode of operation |
| `--ecr-role-arn ARN` | EKS, clearable: dedicated IAM role for ECR pulls through `jelly/jelly-node` (default: the existing roles) |
| `--gar-service-account SA` | GKE, clearable: GCP service account, name or email. Used as is if it exists, created with `roles/artifactregistry.reader` if not. |
| `--gar-project ID` | GKE: project a new service account gets read access to (default: the cluster project) |
| `--aks-client-id GUID` | AKS, clearable: dedicated managed identity for the whole cluster (default: the kubelet identity) |
| `--skip-cloud-setup` | Ask nothing about the platform and make no cloud calls |
| `--timeout S` | Readiness timeout in seconds (default: 600) |
| `-y`, `--yes` | Non-interactive. Settings come from the options and the values file only. |
| `--dry-run` | Run the checks and write the values file, but change nothing in the cluster or the cloud. A later run without `--dry-run` applies the file as is. |
| `--ignore-checks` | Continue even if a blocking pre-flight check fails |
| `--uninstall` | `helm uninstall` the Operator and the `namespaced-rbac` release |

The EKS option (`--ecr-role-arn`), the GKE options (`--gar-*`, `--project`) and the AKS option
(`--aks-client-id`) are rejected on other platforms.

## Headless mode and exit codes

With `-y`, the installer asks nothing. Optional steps run only when the options or the values file have
them, and a missing required value stops it with exit code 2. All checks that need no change to the cluster
run before anything is changed.

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | Aborted, or an unexpected error |
| 2 | Invalid or missing input, including values that do not pass the chart's schema |
| 3 | Cannot access the cluster (context, credentials, network) |
| 4 | Prerequisites or pre-flight checks failed (tools, chart version, Kubernetes version, permissions, node taints, unsupported platform) |
| 5 | The Operator install or configuration failed (Helm, selective mode) |
| 6 | The Operator did not become ready, or did not apply the `clusterConfig` values, within `--timeout` |
| 7 | The platform setup failed (Artifact Registry) |

## Permissions

- **Kubernetes:** cluster-admin. The Operator installs CRDs and cluster-scoped RBAC.
- **EKS:** no AWS IAM permissions. A dedicated ECR role is created outside the installer, and the cluster
  needs an IAM OIDC provider for it (`eksctl utils associate-iam-oidc-provider --cluster <name> --approve`).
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
