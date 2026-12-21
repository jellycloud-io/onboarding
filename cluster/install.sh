#!/usr/bin/env bash
# JellyCloud Operator installer
#
# Installs or upgrades the JellyCloud Operator (Supervisor Helm chart) on an
# existing Kubernetes cluster, then applies the platform-specific setup for
# AKS, EKS or GKE. Safe to run again: every step is idempotent.
#
# Docs: https://docs.jellycloud.io/configuration/cluster-setup
#
# Every input is a parameter, so it runs headless (-y) from IaC or CI. Exit codes:
#   0 success                      4 prerequisites / pre-flight checks failed
#   1 aborted or unexpected error  5 Operator install or configuration failed
#   2 invalid or missing input     6 the Operator did not become ready in time
#   3 cannot access the cluster    7 platform (cloud) setup failed
#
# Compatible with bash 3.2+ (macOS default shell) and Linux.

# Re-run under bash when started as `sh script.sh`: dash, or bash in POSIX
# mode (macOS /bin/sh), cannot run this script. Keep this block POSIX sh.
case "${BASH_VERSION:-}:${SHELLOPTS:-}" in
  :* | *posix*)
    if [ -f "$0" ] && command -v bash >/dev/null 2>&1; then
      exec bash "$0" "$@"
    fi
    echo "This script needs bash. Run it with: bash <script>" >&2
    exit 1
    ;;
esac

set -euo pipefail

# ---------- constants ----------
readonly SCRIPT_NAME="jellycloud-install"
readonly CHART_PREFIX="oci://registry-1.docker.io/jellycloud/"
readonly SUPERVISOR_CHART="${CHART_PREFIX}supervisor"
readonly RBAC_CHART="${CHART_PREFIX}namespaced-rbac"
readonly RBAC_RELEASE="jelly-namespaced-rbac"
readonly DEFAULT_RELEASE="jellycloud"
readonly JELLY_NS="jelly"
readonly NODE_KSA="jelly-node"
readonly CC_KIND="clusterconfig.controller.jellycloud.io"
readonly CC_NAME="cluster-config"
readonly MIN_K8S_MINOR=33
readonly MANAGED_BY_KEY="app.kubernetes.io/managed-by"
readonly MANAGED_BY_VAL="jellycloud-installer"
readonly DOCS="https://docs.jellycloud.io"

# EKS: ECR pull-secret refresher (docs: configuration/cluster-setup#eks)
readonly ECR_REFRESHER_SA="registry-refresher"
readonly ECR_PULL_SECRET="ecr-pull"
readonly ECR_CREDS_SECRET="aws-ecr-creds"
readonly ECR_CRONJOB="ecr-token-refresh"
readonly AWS_CLI_IMAGE="amazon/aws-cli:2.17.0@sha256:643507c10ada7964ca6157b3d799f030b90577643da9955d319a77399ed80d73"
readonly KUBECTL_IMAGE="alpine/k8s:1.35.9@sha256:b9cb6db0091a2327c0a56ecda69d37fa830c7a96ea669e7382b3ee778aa07a24"

# GKE: Artifact Registry through Workload Identity
readonly GAR_DEFAULT_SA="jellycloud-gar-reader"

# AKS: managed identity selection label
readonly AKS_CLIENT_ID_LABEL="azure.jellycloud.io/client-id"   # deprecated, replaced by WorkloadConfig
readonly WC_KIND="workloadconfig.controller.jellycloud.io"
readonly WC_API="controller.jellycloud.io/v1alpha1"
readonly AKS_WC_NAME="jellycloud-azure-identity"

# Pod scheduling mode (replaces the deprecated label schedule.jellycloud.io/mode)
readonly SCHED_MODE_ANNOTATION="scheduling.jellycloud.io/mode"

readonly GUID_RE='^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$'
readonly DNS_LABEL_RE='^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
readonly VERSION_RE='^v?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$'
readonly HELM_VALUE_RE='^[A-Za-z0-9._-]+$'
readonly API_KEY_RE='^[[:graph:]]{8,}$'
readonly NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'
readonly GCP_ID_RE='^[a-z0-9][a-z0-9.:-]*$'
readonly GCP_SA_RE='^[a-z0-9][a-z0-9-]*(@[a-z0-9.:-]+)?$'

# Exit codes (see the header)
readonly E_ABORT=1 E_INPUT=2 E_ACCESS=3 E_PREREQ=4 E_INSTALL=5 E_TIMEOUT=6 E_CLOUD=7

# ---------- options ----------
ACTION="install"
CONTEXT=""
PLATFORM=""
API_KEY="${JELLY_API_KEY:-}"
unset JELLY_API_KEY   # keep the key out of the environment of kubectl, helm, aws, gcloud
VERSION=""
ENV_NAME=""
MINIDEV=""
NAMESPACES=""
SEAMLESS=0
RBAC_VERSION=""
SCHED_MODE=""
CLUSTER_NAME=""
CLUSTER_LOCATION=""
GCP_PROJECT=""
ECR_MODE=""
ECR_NAMESPACES=""
ECR_SERVICE_ACCOUNT="default"
ECR_REGION=""
ECR_ROLE_ARN=""
GAR_SA=""
GAR_PROJECT=""
AKS_CLIENT_ID=""
AKS_NAMESPACES=""
SKIP_CLOUD=0
TIMEOUT=600
YES=0
DRY_RUN=0
FORCE=0
# Platform-specific options given on the command line, to reject them on another platform
ECR_OPTS=""
GAR_OPTS=""
AKS_OPTS=""

# ---------- state ----------
readonly RELEASE="$DEFAULT_RELEASE"
readonly CHART="$SUPERVISOR_CHART"
HELM_NS=""
ENV_SOURCE=""
MINIDEV_SOURCE=""
EXIT_CODE=$E_INPUT   # exit code of die(), set per phase in main()
K8S_VERSION=""
K8S_MINOR=0
SERVER_URL=""
AUTH_CMD=""
NODE_CLOUD=""
EXISTING_NS=""
EXISTING_CHART=""
PLATFORM_SOURCE=""
TMP_DIR=""
SUMMARY=()

# ---------- output ----------
if [[ -t 2 ]]; then
  C_B=$'\033[1;34m' C_G=$'\033[1;32m' C_Y=$'\033[1;33m' C_R=$'\033[1;31m' C_D=$'\033[2m' C_0=$'\033[0m'
else
  C_B="" C_G="" C_Y="" C_R="" C_D="" C_0=""
fi
log()  { printf '%s[*]%s %s\n' "$C_B" "$C_0" "$(mask "$*")"; }
ok()   { printf '%s[+]%s %s\n' "$C_G" "$C_0" "$(mask "$*")"; }
warn() { printf '%s[!]%s %s\n' "$C_Y" "$C_0" "$(mask "$*")" >&2; }
die()  { printf '%s[x]%s %s\n' "$C_R" "$C_0" "$(mask "$*")" >&2; exit "$EXIT_CODE"; }
# die with a given exit code: fail CODE message
fail() { EXIT_CODE=$1; shift; die "$@"; }
step() { printf '\n%s==> %s%s\n' "$C_B" "$*" "$C_0"; }
done_step() {
  local m="$*"
  (( DRY_RUN )) && m="[dry-run] $m"
  SUMMARY+=("$m"); ok "$m"
}

# Never print the tenant API key
mask() {
  local s=$1
  if (( ${#API_KEY} >= 8 )); then s=${s//"$API_KEY"/****}; fi
  printf '%s' "$s"
}

usage() {
  cat <<EOF
JellyCloud Operator installer

Installs or upgrades the JellyCloud Operator on an existing Kubernetes cluster
(the current kubectl context by default) and applies the platform-specific
setup for AKS, EKS and GKE.

Usage:
  JELLY_API_KEY=<key> $0 --version <version> [options]   install / upgrade the Operator
  $0 --uninstall [options]                               disconnect the cluster from JellyCloud

The installer runs:
  helm upgrade --install $DEFAULT_RELEASE $SUPERVISOR_CHART --set apiKey=<key> --version <version>
  with the values below. The JellyCloud Console (Add > Add Cluster) shows the command
  with your API key and the current version.

Operator (Helm chart):
  --version VERSION         Supervisor chart version, for example 0.43.1 (required)
  --api-key KEY             tenant API key (required). Prefer env JELLY_API_KEY: command-line
                            arguments end up in the shell history. Asked (hidden) if missing.
  --env NAME                JellyCloud environment (default: the chart's, or the installed value)
  --minidev NAME            JellyCloud mini dev environment (default: the installed value)

General options:
  --context NAME            kubectl context to use (default: current context). To use another
                            kubeconfig file, set KUBECONFIG.
  --platform NAME           aks | eks | gke | other (default: auto-detect)
  --cluster-name NAME       cluster name in JellyCloud (default: detected from the context)
  --cluster-location LOC    EKS region / GKE region or zone, for the cloud API calls (default: detected)
  --project ID              GKE: GCP project of the cluster (default: detected)
  --timeout SECONDS         how long to wait for the Operator to become ready (default: $TIMEOUT)
  --skip-cloud-setup        install the Operator only, skip the platform-specific steps
  -y, --yes                 non-interactive: no questions, optional steps run only when
                            their options are given
  --dry-run                 show what would be changed, change nothing
  --force                   continue even if a blocking pre-flight check fails
  -h, --help                show this help

Access and policies:
  --namespaces A,B,...      selective mode: JellyCloud may manage only these namespaces.
                            Always pass the COMPLETE list, omitted namespaces lose access.
  --seamless                switch a cluster in selective mode back to cluster-wide access
  --rbac-version VERSION    version of the namespaced-rbac chart (default: Supervisor version)
  --scheduling-mode MODE    cluster-wide default: allowed | forbidden

EKS: pull images from Amazon ECR
  --ecr-mode MODE           jelly-node (recommended): JellyCloud nodes get ECR credentials
                            through the jelly/jelly-node service account (IRSA), cluster-wide.
                            cronjob: a CronJob per namespace refreshes an 'ecr-pull' secret.
                            Default: jelly-node, or cronjob when --ecr-namespaces is given.
  --ecr-role-arn ARN        existing IAM role (default: the installer creates
                            jellycloud-ecr-<cluster> with AmazonEC2ContainerRegistryReadOnly,
                            trusted by the jelly-node or refresher service accounts)

  cronjob mode only:
  --ecr-namespaces A,B,...  workload namespaces that pull images from ECR
  --ecr-service-account SA  service account to attach the pull secret to (default: default)
  --ecr-region REGION       ECR region (default: cluster region)
                            Set AWS_ECR_ACCESS_KEY_ID / AWS_ECR_SECRET_ACCESS_KEY to use a
                            static access key instead of IRSA.

GKE: pull images from Google Artifact Registry
  --gar-service-account SA  GCP service account (email or name) used by JellyCloud nodes
                            (default: $GAR_DEFAULT_SA, created if missing)
  --gar-project ID          project that hosts the registries (default: cluster project)

AKS: clusters with several managed identities
  --aks-client-id GUID      client ID of the managed identity JellyCloud should use.
                            Without --aks-namespaces: for the whole cluster (ClusterConfig)
  --aks-namespaces A,B,...  use it only in these namespaces (a WorkloadConfig in each)

Exit codes:
  0 success                      4 prerequisites / pre-flight checks failed
  1 aborted or unexpected error  5 Operator install or configuration failed
  2 invalid or missing input     6 the Operator did not become ready in time
  3 cannot access the cluster    7 platform (cloud) setup failed

Docs: $DOCS/configuration/cluster-setup
EOF
}

# ---------- small helpers ----------
need_arg() { [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || die "Option $1 requires a value (see --help)"; }
have() { command -v "$1" >/dev/null 2>&1; }
k() { kubectl --context "$CONTEXT" "$@"; }
h() { helm --kube-context "$CONTEXT" "$@"; }
trim() { local s=$1; s=${s#"${s%%[![:space:]]*}"}; s=${s%"${s##*[![:space:]]}"}; printf '%s' "$s"; }
lc() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Split "a, b,c" into lines "a" "b" "c"
split_list() { printf '%s' "$1" | tr ',' '\n' | while IFS= read -r x || [[ -n $x ]]; do x=$(trim "$x"); [[ -n $x ]] && printf '%s\n' "$x"; done; }

# Join split_list output back into "a,b,c"
join_list() { split_list "$1" | paste -sd, -; }

tty_available() { [[ -r /dev/tty ]] && { : </dev/tty; } 2>/dev/null; }

no_tty() { fail "$E_INPUT" "No interactive terminal available. ${1:-Rerun with -y and the required options (see --help).}"; }

ask() {
  local v
  tty_available || no_tty
  read -rp "$1" v </dev/tty || fail "$E_INPUT" "Could not read the answer"
  printf '%s' "$v"
}

confirm() {
  (( YES )) && return 0
  tty_available || no_tty
  [[ "$(ask "$1 [y/N] ")" =~ ^[Yy]$ ]]
}

# Run a command that changes something; in dry-run mode only print it
run() {
  local shown="$*"
  case $1 in
    k) shown="kubectl ${shown#k }" ;;
    h) shown="helm ${shown#h }" ;;
  esac
  if (( DRY_RUN )); then
    printf '%s[dry-run]%s %s\n' "$C_Y" "$C_0" "$(mask "$shown")" >&2
    return 0
  fi
  printf '%s  + %s%s\n' "$C_D" "$(mask "$shown")" "$C_0" >&2
  "$@"
}

# Apply a manifest file; in dry-run mode only print it
apply_file() {
  if (( DRY_RUN )); then
    {
      printf '%s[dry-run]%s kubectl apply -f - <<EOF\n' "$C_Y" "$C_0"
      sed 's/^/    /' "$1"
      printf '    EOF\n'
    } >&2
    return 0
  fi
  k apply -f "$1"
}

# ---------- inputs ----------
# The tenant API key: --api-key, env JELLY_API_KEY, or a hidden prompt
read_api_key() {
  if [[ -z $API_KEY ]]; then
    (( YES )) && die "The API key is required: set JELLY_API_KEY (or pass --api-key)"
    tty_available || no_tty "Set JELLY_API_KEY (or pass --api-key)."
    {
      echo
      echo "Paste the tenant API key shown in the JellyCloud Console (Add > Add Cluster) and press Enter."
      echo "The input is hidden."
      printf '> '
    } >/dev/tty
    IFS= read -rs API_KEY </dev/tty || die "Could not read the API key"
    printf '\n' >/dev/tty
    API_KEY=$(trim "${API_KEY%$'\r'}")
  fi
  [[ -n $API_KEY ]] || die "The API key is required"
  [[ $API_KEY =~ $API_KEY_RE ]] || die "The API key is not valid (at least 8 characters, no spaces). Copy it from the JellyCloud Console again."
}

# Each name of a comma-separated list must be a valid namespace name
check_list_names() {
  local what=$1 list=$2 ns
  while IFS= read -r ns; do
    [[ $ns =~ $DNS_LABEL_RE ]] || die "Invalid namespace name '$ns' in $what"
  done < <(split_list "$list")
}

# Optional value: must match the pattern when given
check_value() {
  local flag=$1 value=$2 re=$3 hint=$4
  [[ -z $value || $value =~ $re ]] || die "Invalid $flag '$value' ($hint)"
}

# Every check that needs no cluster access, before anything is changed
validate_options() {
  case $PLATFORM in ""|aks|eks|gke|other) ;; *) die "Invalid --platform '$PLATFORM' (aks, eks, gke or other)" ;; esac
  case $SCHED_MODE in ""|allowed|forbidden) ;; *) die "Invalid --scheduling-mode '$SCHED_MODE' (allowed or forbidden)" ;; esac
  case $ECR_MODE in ""|jelly-node|cronjob) ;; *) die "Invalid --ecr-mode '$ECR_MODE' (jelly-node or cronjob)" ;; esac
  [[ $TIMEOUT =~ ^[0-9]+$ ]] && (( TIMEOUT > 0 )) || die "Invalid --timeout '$TIMEOUT' (seconds)"
  [[ $ACTION == uninstall ]] && return 0

  [[ -n $VERSION ]] || die "--version is required: the Supervisor chart version shown in the JellyCloud Console, for example 0.43.1"
  check_value --version "$VERSION" "$VERSION_RE" "expected a chart version such as 0.43.1"
  check_value --rbac-version "$RBAC_VERSION" "$VERSION_RE" "expected a chart version such as 0.43.1"
  check_value --env "$ENV_NAME" "$HELM_VALUE_RE" "letters, digits, '.', '_' and '-' only"
  check_value --minidev "$MINIDEV" "$HELM_VALUE_RE" "letters, digits, '.', '_' and '-' only"
  check_value --cluster-name "$CLUSTER_NAME" "$NAME_RE" "letters, digits, '.', '_' and '-' only"
  check_value --cluster-location "$CLUSTER_LOCATION" '^[a-z0-9-]+$' "a region or zone such as us-east-1 or europe-west1-b"
  check_value --project "$GCP_PROJECT" "$GCP_ID_RE" "a GCP project ID"
  check_value --gar-project "$GAR_PROJECT" "$GCP_ID_RE" "a GCP project ID"
  check_value --gar-service-account "$GAR_SA" "$GCP_SA_RE" "a service account name or email"
  check_value --ecr-region "$ECR_REGION" '^[a-z0-9-]+$' "a region such as us-east-1"
  check_value --ecr-service-account "$ECR_SERVICE_ACCOUNT" '^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$' "a service account name"
  check_value --ecr-role-arn "$ECR_ROLE_ARN" '^arn:aws[a-z-]*:iam::[0-9]{12}:role/.+' "expected arn:aws:iam::<account>:role/<name>"
  check_value --aks-client-id "$AKS_CLIENT_ID" "$GUID_RE" "expected the managed identity's client ID, a GUID"

  [[ -z $NAMESPACES ]] || NAMESPACES=$(join_list "$NAMESPACES")
  [[ -z $ECR_NAMESPACES ]] || ECR_NAMESPACES=$(join_list "$ECR_NAMESPACES")
  [[ -z $AKS_NAMESPACES ]] || AKS_NAMESPACES=$(join_list "$AKS_NAMESPACES")
  check_list_names --namespaces "$NAMESPACES"
  check_list_names --ecr-namespaces "$ECR_NAMESPACES"
  check_list_names --aks-namespaces "$AKS_NAMESPACES"
  if [[ -n $NAMESPACES && $SEAMLESS == 1 ]]; then die "--namespaces and --seamless cannot be used together"; fi

  if (( SKIP_CLOUD )) && [[ -n $ECR_OPTS$GAR_OPTS$AKS_OPTS ]]; then
    die "--skip-cloud-setup cannot be combined with${ECR_OPTS}${GAR_OPTS}${AKS_OPTS}"
  fi
  if [[ $ECR_MODE == jelly-node && -n $ECR_NAMESPACES ]]; then
    die "--ecr-namespaces is for --ecr-mode cronjob. The jelly-node mode covers all namespaces."
  fi
  if [[ $ECR_MODE == cronjob && -z $ECR_NAMESPACES ]] && (( YES )); then
    die "--ecr-mode cronjob needs --ecr-namespaces"
  fi
  if [[ -n ${AWS_ECR_ACCESS_KEY_ID:-} || -n ${AWS_ECR_SECRET_ACCESS_KEY:-} ]]; then
    [[ -n ${AWS_ECR_ACCESS_KEY_ID:-} && -n ${AWS_ECR_SECRET_ACCESS_KEY:-} ]] \
      || die "Set both AWS_ECR_ACCESS_KEY_ID and AWS_ECR_SECRET_ACCESS_KEY"
    [[ -z $ECR_ROLE_ARN ]] || die "Use either --ecr-role-arn or AWS_ECR_ACCESS_KEY_ID / AWS_ECR_SECRET_ACCESS_KEY, not both"
    [[ $ECR_MODE != jelly-node ]] || die "AWS_ECR_ACCESS_KEY_ID / AWS_ECR_SECRET_ACCESS_KEY work only with --ecr-mode cronjob.
    The jelly-node mode uses an IAM role: unset them, or pass --ecr-mode cronjob --ecr-namespaces ..."
  fi
  if [[ -n $AKS_NAMESPACES && -z $AKS_CLIENT_ID ]]; then die "--aks-namespaces needs --aks-client-id"; fi

  read_api_key
}

# Platform-specific options must match the platform, and what they need must be there before installing
validate_platform_options() {
  local p
  case $PLATFORM in eks) p=EKS ;; gke) p=GKE ;; aks) p=AKS ;; *) p="'$PLATFORM'" ;; esac
  [[ -z $ECR_OPTS || $PLATFORM == eks ]] || die "${ECR_OPTS# }: for EKS clusters only, but this cluster is $p"
  [[ -z $GAR_OPTS || $PLATFORM == gke ]] || die "${GAR_OPTS# }: for GKE clusters only, but this cluster is $p"
  [[ -z $AKS_OPTS || $PLATFORM == aks ]] || die "${AKS_OPTS# }: for AKS clusters only, but this cluster is $p"
  # Detection sets these only on EKS / GKE, so here they come from the command line
  [[ -z $CLUSTER_LOCATION || $PLATFORM == eks || $PLATFORM == gke ]] \
    || die "--cluster-location applies to EKS and GKE only, but the cluster is $p"
  [[ -z $GCP_PROJECT || $PLATFORM == gke ]] || die "--project applies to GKE only, but the cluster is $p"
  (( SKIP_CLOUD )) && return 0

  case $PLATFORM in
    eks)
      [[ -n $ECR_OPTS ]] || return 0
      if [[ -z $ECR_MODE ]]; then
        if [[ -n $ECR_NAMESPACES ]]; then ECR_MODE=cronjob; else ECR_MODE=jelly-node; fi
      fi
      if [[ $ECR_MODE == jelly-node && ( -n $ECR_REGION || $ECR_SERVICE_ACCOUNT != default ) ]]; then
        die "--ecr-region and --ecr-service-account are for --ecr-mode cronjob (with --ecr-namespaces)"
      fi
      [[ -z $ECR_NAMESPACES ]] || check_namespaces_exist "--ecr-namespaces" "$ECR_NAMESPACES"
      if [[ $ECR_MODE == cronjob ]]; then
        ECR_REGION=${ECR_REGION:-$CLUSTER_LOCATION}
        require_value ECR_REGION --ecr-region "ECR region"
      fi
      # Without a role or a static key, the installer creates the IAM role
      if [[ -z $ECR_ROLE_ARN && -z ${AWS_ECR_ACCESS_KEY_ID:-} ]]; then
        require_value CLUSTER_NAME --cluster-name "EKS cluster name"
        require_value CLUSTER_LOCATION --cluster-location "EKS cluster region"
        have aws || fail "$E_PREREQ" "The AWS CLI is needed to create the IAM role for ECR access.
    Install it (https://aws.amazon.com/cli/), or pass an existing role with --ecr-role-arn."
      fi
      ;;
    gke)
      [[ -n $GAR_SA ]] || return 0
      require_value GCP_PROJECT --project "GCP project ID of the cluster"
      have gcloud || fail "$E_PREREQ" "gcloud is needed for the Artifact Registry setup: https://cloud.google.com/sdk/docs/install"
      ;;
    aks)
      [[ -z $AKS_NAMESPACES ]] || check_namespaces_exist "--aks-namespaces" "$AKS_NAMESPACES"
      ;;
  esac
  return 0
}

# On upgrade, keep the environment of the installed release unless a new one is given:
# helm upgrade would otherwise reset it to the chart default.
keep_release_values() {
  local values v
  [[ -n $ENV_NAME ]] && ENV_SOURCE="--env"
  [[ -n $MINIDEV ]] && MINIDEV_SOURCE="--minidev"
  [[ -n $EXISTING_NS ]] || return 0
  values=$(h get values "$RELEASE" -n "$EXISTING_NS" -o json 2>/dev/null | tr -d '\n ' || true)
  if [[ -z $ENV_NAME ]]; then
    v=$(printf '%s' "$values" | sed -n 's/.*[{,]"env":"\([^"]*\)".*/\1/p' | head -n 1)
    if [[ -n $v && $v =~ $HELM_VALUE_RE ]]; then ENV_NAME=$v; ENV_SOURCE="kept from the installed release"; fi
  fi
  if [[ -z $MINIDEV ]]; then
    v=$(printf '%s' "$values" | sed -n 's/.*[{,]"minidev":"\([^"]*\)".*/\1/p' | head -n 1)
    if [[ -n $v && $v =~ $HELM_VALUE_RE ]]; then MINIDEV=$v; MINIDEV_SOURCE="kept from the installed release"; fi
  fi
  return 0
}

# ---------- cluster inspection ----------
check_tools() {
  have kubectl || die "kubectl is not installed: https://kubernetes.io/docs/tasks/tools/"
  have helm || die "helm is not installed: https://helm.sh/docs/intro/install/"
  local hv major minor
  hv=$(helm version --template '{{.Version}}' 2>/dev/null || true)
  if [[ $hv =~ ^v([0-9]+)\.([0-9]+) ]]; then
    major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]}
    if (( major < 3 || (major == 3 && minor < 8) )); then
      die "helm $hv is too old: OCI charts need helm 3.8 or newer"
    fi
  else
    warn "Could not determine the helm version, continuing"
  fi
}

connect_cluster() {
  if [[ -z $CONTEXT ]]; then
    CONTEXT=$(kubectl config current-context 2>/dev/null) \
      || die "No current kubectl context. Configure access to your cluster first, for example:
    EKS: aws eks update-kubeconfig --name <cluster> --region <region>
    AKS: az aks get-credentials --name <cluster> --resource-group <rg>
    GKE: gcloud container clusters get-credentials <cluster> --location <location>"
  fi
  if ! kubectl config get-contexts "$CONTEXT" >/dev/null 2>&1; then
    die "kubectl context '$CONTEXT' not found. Available contexts:
$(kubectl config get-contexts -o name 2>/dev/null | sed 's/^/      /')
    Pass one of them with --context <name>."
  fi

  SERVER_URL=$(kubectl config view --context "$CONTEXT" --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
  # kubeconfig exec credential plugin: aws, gke-gcloud-auth-plugin, kubelogin, oci, ...
  AUTH_CMD=$(kubectl config view --context "$CONTEXT" --minify -o jsonpath='{.users[0].user.exec.command}' 2>/dev/null || true)
  AUTH_CMD=${AUTH_CMD##*/}

  local raw
  if ! raw=$(k get --raw /version --request-timeout=30s 2>&1); then
    die "Cannot connect to the cluster (context '$CONTEXT').
    $(explain_connect_error "$raw")

    Details:
$(printf '%s\n' "$raw" | grep -v '^[[:space:]]*$' | head -n 3 | sed 's/^/      /')"
  fi
  K8S_VERSION=$(printf '%s' "$raw" | tr -d '\n ' | sed -n 's/.*"gitVersion":"\([^"]*\)".*/\1/p')
  if [[ $K8S_VERSION =~ ^v?1\.([0-9]+) ]]; then K8S_MINOR=${BASH_REMATCH[1]}; fi
}

# Turn a kubectl connection error into a cause and a next step the user can act on
explain_connect_error() {
  local err=$1 profile
  profile=$(kubectl config view --context "$CONTEXT" --minify \
    -o jsonpath='{.users[0].user.exec.env[?(@.name=="AWS_PROFILE")].value}' 2>/dev/null || true)
  profile=${profile:-${AWS_PROFILE:-}}

  case $err in
    *"config profile ("*") could not be found"*)
      profile=${err#*"config profile ("}; profile=${profile%%")"*}
      printf '%s' "The AWS profile '$profile' used by this context does not exist on this machine.
    Create it:  aws configure sso --profile $profile
    or point the context at a profile you have:
      aws eks update-kubeconfig --name <cluster> --region <region> --profile <your-profile>" ;;
    *"Token has expired"*|*"SSO session"*|*"Error loading SSO Token"*|*"ExpiredToken"*)
      printf '%s' "Your AWS login has expired. Log in again:  aws sso login${profile:+ --profile $profile}" ;;
    *"Unable to locate credentials"*|*NoCredentials*)
      printf '%s' "No AWS credentials found. Log in (aws sso login / aws configure) or set AWS_PROFILE." ;;
    *"executable file not found"*|*"executable "*" not found"*)
      case $AUTH_CMD in
        aws) printf '%s' "The AWS CLI is not installed: https://aws.amazon.com/cli/" ;;
        gke-gcloud-auth-plugin) printf '%s' "The GKE auth plugin is not installed:  gcloud components install gke-gcloud-auth-plugin" ;;
        kubelogin) printf '%s' "kubelogin is not installed:  az aks install-cli" ;;
        oci) printf '%s' "The OCI CLI is not installed: https://docs.oracle.com/iaas/Content/API/SDKDocs/cliinstall.htm" ;;
        *) printf '%s' "The credential plugin '${AUTH_CMD:-?}' of this context is not installed." ;;
      esac ;;
    *"gcloud auth login"*|*"Reauthentication"*|*invalid_grant*)
      printf '%s' "Your Google Cloud login has expired. Log in again:  gcloud auth login" ;;
    *AADSTS*|*"az login"*)
      printf '%s' "Your Azure login has expired or is missing. Log in again:  az login" ;;
    *NotAuthenticated*|*"oci session"*)
      printf '%s' "Your Oracle Cloud login has expired. Log in again:  oci session authenticate" ;;
    *Unauthorized*|*"must be logged in"*|*"provide credentials"*)
      printf '%s' "The cluster rejected your credentials: this identity has no access to the cluster.
    Ask the cluster administrator to grant you cluster-admin
    (EKS: an access entry; AKS: Azure Kubernetes Service RBAC Cluster Admin; GKE: Kubernetes Engine Admin)." ;;
    *"no such host"*|*"i/o timeout"*|*"connection refused"*|*"Client.Timeout"*|*"deadline exceeded"*|*"network is unreachable"*|*"dial tcp"*)
      printf '%s' "The API server ${SERVER_URL:-of this context} is not reachable from this machine.
    If the cluster has a private endpoint, connect through VPN or a bastion host,
    and check that your IP is allowed to reach the API server." ;;
    *x509*|*certificate*)
      printf '%s' "The API server certificate is not trusted. The kubeconfig entry may be outdated: regenerate it." ;;
    *)
      printf '%s' "Check that this works:  kubectl --context $CONTEXT get nodes" ;;
  esac
}

# Cloud the nodes run on, from their providerID: aws | gce | azure | oci | ""
detect_node_cloud() {
  local pids
  pids=$(k get nodes -o jsonpath='{.items[*].spec.providerID}' 2>/dev/null || true)
  case $pids in
    *aws://*) NODE_CLOUD=aws ;;
    *gce://*) NODE_CLOUD=gce ;;
    *azure://*) NODE_CLOUD=azure ;;
    *ocid1.*|*oci://*) NODE_CLOUD=oci ;;
  esac
  if [[ -z $NODE_CLOUD && $AUTH_CMD == oci ]]; then NODE_CLOUD=oci; fi
  return 0
}

cloud_name() {
  case $1 in
    aws) echo "AWS" ;; gce) echo "Google Cloud" ;; azure) echo "Azure" ;; oci) echo "Oracle Cloud" ;; *) echo "$1" ;;
  esac
}

detect_platform() {
  local labels
  labels=$(k get nodes -o jsonpath='{range .items[*]}{.metadata.labels}{"\n"}{end}' 2>/dev/null || true)

  if [[ $K8S_VERSION == *-eks-* || $SERVER_URL == *.eks.amazonaws.com* || $SERVER_URL == *.eks-cluster.*.api.aws* \
     || $labels == *eks.amazonaws.com/* ]]; then
    PLATFORM=eks
  elif [[ $K8S_VERSION == *-gke.* || $CONTEXT == gke_* || $labels == *cloud.google.com/gke-* ]]; then
    PLATFORM=gke
  elif [[ $SERVER_URL == *.azmk8s.io* || $labels == *kubernetes.azure.com/cluster* ]]; then
    PLATFORM=aks
  elif [[ $NODE_CLOUD == oci || $labels == *oci.oraclecloud.com/* ]]; then
    # Oracle OKE: no platform-specific setup, handled as a generic distribution
    PLATFORM=other
    PLATFORM_SOURCE="detected: Oracle OKE"
    return 0
  fi
  if [[ -n $PLATFORM ]]; then PLATFORM_SOURCE="detected"; return 0; fi

  local hint=""
  case $NODE_CLOUD in
    aws) hint="the nodes run on AWS, but this does not look like EKS" ;;
    gce) hint="the nodes run on Google Cloud, but this does not look like GKE" ;;
    azure) hint="the nodes run on Azure, but this does not look like AKS" ;;
  esac
  warn "Could not determine the Kubernetes platform${hint:+ ($hint)}"
  (( YES )) && die "Specify the platform with --platform aks|eks|gke|other"
  tty_available || die "No interactive terminal available. Specify the platform with --platform aks|eks|gke|other"
  echo "Which platform is this cluster running on?"
  echo "  1) AKS (Azure Kubernetes Service)"
  echo "  2) EKS (Amazon Elastic Kubernetes Service)"
  echo "  3) GKE (Google Kubernetes Engine)"
  echo "  4) Other Kubernetes distribution"
  case $(ask "Number: ") in
    1) PLATFORM=aks ;; 2) PLATFORM=eks ;; 3) PLATFORM=gke ;; 4) PLATFORM=other ;;
    *) die "Invalid choice" ;;
  esac
  PLATFORM_SOURCE="provided"
}

# A platform chosen by hand (or with --platform) must match the cloud the nodes run on,
# otherwise the platform-specific setup would configure the wrong cloud.
check_platform_matches() {
  local expected suggest
  case $PLATFORM in
    eks) expected=aws ;; gke) expected=gce ;; aks) expected=azure ;; *) return 0 ;;
  esac
  [[ -z $NODE_CLOUD || $NODE_CLOUD == "$expected" ]] && return 0
  case $NODE_CLOUD in
    aws) suggest=eks ;; gce) suggest=gke ;; azure) suggest=aks ;; *) suggest=other ;;
  esac
  local msg
  msg="Platform '$PLATFORM' does not match the cluster: its nodes run on $(cloud_name "$NODE_CLOUD")."
  if (( FORCE )); then warn "$msg Continuing because of --force"; return 0; fi
  die "$msg
    Choose '$suggest' for this cluster (--platform $suggest)."
}

# Fill CLUSTER_NAME / CLUSTER_LOCATION / GCP_PROJECT from the context when possible
detect_cluster_identity() {
  case $PLATFORM in
    eks)
      # arn:aws:eks:<region>:<account>:cluster/<name>
      if [[ $CONTEXT =~ ^arn:aws[a-z-]*:eks:([a-z0-9-]+):[0-9]+:cluster/(.+)$ ]]; then
        CLUSTER_LOCATION=${CLUSTER_LOCATION:-${BASH_REMATCH[1]}}
        CLUSTER_NAME=${CLUSTER_NAME:-${BASH_REMATCH[2]}}
      fi
      # aws eks get-token --region <region> --cluster-name <name> (kubeconfig from 'aws eks update-kubeconfig')
      # or aws-iam-authenticator token -i <name>. Other plugins (oci, ...) have similar flags: ignore them.
      if [[ $AUTH_CMD == aws || $AUTH_CMD == aws-iam-authenticator ]]; then
        local args
        args=" $(kubectl config view --context "$CONTEXT" --minify -o jsonpath='{.users[0].user.exec.args[*]}' 2>/dev/null || true) "
        if [[ -z $CLUSTER_NAME && $args =~ \ (--cluster-name|--cluster-id|-i)\ ([^ ]+) ]]; then CLUSTER_NAME=${BASH_REMATCH[2]}; fi
        if [[ -z $CLUSTER_LOCATION && $args =~ \ --region\ ([a-z0-9-]+) ]]; then CLUSTER_LOCATION=${BASH_REMATCH[1]}; fi
      fi
      if [[ -z $CLUSTER_LOCATION && $SERVER_URL =~ \.([a-z]{2}(-[a-z]+)+-[0-9])\.(eks\.amazonaws\.com|api\.aws) ]]; then
        CLUSTER_LOCATION=${BASH_REMATCH[1]}
      fi
      ;;
    gke)
      # gke_<project>_<location>_<name>
      if [[ $CONTEXT =~ ^gke_([^_]+)_([^_]+)_(.+)$ ]]; then
        GCP_PROJECT=${GCP_PROJECT:-${BASH_REMATCH[1]}}
        CLUSTER_LOCATION=${CLUSTER_LOCATION:-${BASH_REMATCH[2]}}
        CLUSTER_NAME=${CLUSTER_NAME:-${BASH_REMATCH[3]}}
      fi
      ;;
  esac
  return 0
}

# Ask for a missing value interactively, or fail in non-interactive mode
require_value() {
  local var=$1 flag=$2 prompt=$3 v
  [[ -n ${!var} ]] && return 0
  (( YES )) && fail "$E_INPUT" "$prompt: could not detect it automatically, pass $flag"
  tty_available || no_tty "Pass $flag"
  v=$(trim "$(ask "$prompt: ")")
  [[ -n $v ]] || fail "$E_INPUT" "$prompt is required"
  printf -v "$var" '%s' "$v"
}

check_unsupported_modes() {
  local labels names auto=""
  labels=$(k get nodes -o jsonpath='{range .items[*]}{.metadata.labels}{"\n"}{end}' 2>/dev/null || true)
  names=$(k get nodes -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
  case $PLATFORM in
    eks)
      [[ $labels == *'"eks.amazonaws.com/compute-type":"auto"'* ]] && auto="EKS Auto Mode"
      if [[ -z $auto && -n $CLUSTER_NAME && -n $CLUSTER_LOCATION ]] && have aws; then
        [[ $(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$CLUSTER_LOCATION" \
          --query 'cluster.computeConfig.enabled' --output text 2>/dev/null || true) == True ]] && auto="EKS Auto Mode"
      fi
      ;;
    gke)
      [[ " $names" == *" gk3-"* ]] && auto="GKE Autopilot"
      if [[ -z $auto && -n $CLUSTER_NAME && -n $CLUSTER_LOCATION && -n $GCP_PROJECT ]] && have gcloud; then
        [[ $(gcloud container clusters describe "$CLUSTER_NAME" --location "$CLUSTER_LOCATION" \
          --project "$GCP_PROJECT" --format='value(autopilot.enabled)' 2>/dev/null || true) == True ]] && auto="GKE Autopilot"
      fi
      ;;
  esac
  [[ -z $auto ]] && return 0
  local msg="$auto is not supported: it does not allow external node providers.
    Use a cluster with regular (self-managed or managed) node groups. See $DOCS/supported-platforms"
  (( FORCE )) && { warn "$msg"; return 0; }
  fail "$E_PREREQ" "$msg"
}

# Convert Kubernetes quantities to millicores / MiB
cpu_m() { local v=$1; if [[ $v == *m ]]; then echo "${v%m}"; else awk -v c="$v" 'BEGIN{printf "%d", c*1000}'; fi; }
mem_mi() {
  local v=$1
  case $v in
    *Ki) echo $(( ${v%Ki} / 1024 )) ;;
    *Mi) echo "${v%Mi}" ;;
    *Gi) echo $(( ${v%Gi} * 1024 )) ;;
    *Ti) echo $(( ${v%Ti} * 1024 * 1024 )) ;;
    *k) echo $(( ${v%k} * 1000 / 1048576 )) ;;
    *M) echo $(( ${v%M} * 1000000 / 1048576 )) ;;
    *G) echo $(( ${v%G} * 1000000000 / 1048576 )) ;;
    *[0-9]) echo $(( v / 1048576 )) ;;
    *) echo 0 ;;
  esac
}

preflight_checks() {
  step "Pre-flight checks"
  local problems=0

  if (( K8S_MINOR == 0 )); then
    warn "Could not determine the Kubernetes version ($K8S_VERSION)"
  elif (( K8S_MINOR < MIN_K8S_MINOR )); then
    warn "Kubernetes $K8S_VERSION is not supported, JellyCloud needs 1.$MIN_K8S_MINOR or newer"
    problems=$((problems + 1))
  else
    ok "Kubernetes version: $K8S_VERSION"
  fi

  local missing=()
  for r in customresourcedefinitions clusterroles clusterrolebindings namespaces; do
    [[ $(k auth can-i create "$r" 2>/dev/null || true) == yes ]] || missing+=("create $r")
  done
  if (( ${#missing[@]} )); then
    warn "Your Kubernetes user cannot: ${missing[*]}.
    Installing the Operator needs cluster-admin permissions."
    problems=$((problems + 1))
  else
    ok "Permissions: cluster-admin level access"
  fi

  # At least one node with ~2 vCPU / 4 GB allocatable for the Operator
  local rows name cpu mem fit=0
  rows=$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.allocatable.cpu}{"\t"}{.status.allocatable.memory}{"\n"}{end}' 2>/dev/null || true)
  while IFS=$'\t' read -r name cpu mem; do
    [[ -n $name ]] || continue
    if (( $(cpu_m "$cpu") >= 1900 && $(mem_mi "$mem") >= 3300 )); then fit=1; fi
  done <<<"$rows"
  if (( fit )); then
    ok "Node capacity: OK"
  elif [[ -z $rows ]]; then
    warn "No nodes visible yet (autoscaled cluster?). The Operator needs a node with 2 vCPUs and 4 GB memory."
  else
    warn "No node has 2 vCPUs and 4 GB of allocatable memory. The Operator pods may stay Pending."
  fi

  if (( problems )); then
    (( FORCE )) || fail "$E_PREREQ" "Pre-flight checks failed (see above). Fix the problems or rerun with --force."
    warn "Continuing because of --force"
  fi
}

find_existing_release() {
  local name=$1 out
  out=$(h list -A --filter "^${name}\$" -o json 2>/dev/null || true)
  EXISTING_NS=$(printf '%s' "$out" | sed -n 's/.*"namespace":"\([^"]*\)".*/\1/p' | head -n 1)
  EXISTING_CHART=$(printf '%s' "$out" | sed -n 's/.*"chart":"\([^"]*\)".*/\1/p' | head -n 1)
}

# Namespaces that need to exist before we touch them
check_namespaces_exist() {
  local what=$1 list=$2 ns missing=()
  while IFS= read -r ns; do
    [[ -n $ns ]] || continue
    [[ $ns =~ $DNS_LABEL_RE ]] || die "Invalid namespace name '$ns' in $what"
    k get namespace "$ns" >/dev/null 2>&1 || missing+=("$ns")
  done < <(split_list "$list")
  (( ${#missing[@]} == 0 )) && return 0
  die "These namespaces from $what do not exist: ${missing[*]}
    Create them first:  kubectl create namespace <name>"
}

# ---------- install ----------
install_supervisor() {
  step "Installing the JellyCloud Operator"
  # The JellyCloud Helm command:
  #   helm upgrade --install jellycloud <chart> --set apiKey=<key> --version <version> [--set env=...]
  # The API key goes in a private values file to keep it out of the process list.
  local values_file="$TMP_DIR/values.yaml"
  ( umask 077; printf 'apiKey: "%s"\n' "$(printf '%s' "$API_KEY" | sed 's/\\/\\\\/g; s/"/\\"/g')" >"$values_file" )
  local -a args=(upgrade --install "$RELEASE" "$CHART" --version "$VERSION" --values "$values_file"
    --namespace "$HELM_NS" --wait --timeout "${TIMEOUT}s")
  [[ -n $ENV_NAME ]] && args+=(--set "env=$ENV_NAME")
  [[ -n $MINIDEV ]] && args+=(--set "minidev=$MINIDEV")
  [[ -n $NAMESPACES ]] && args+=(--set security.namespaced=true)

  run h "${args[@]}" || die "helm install failed. Check the output above; you can safely rerun the installer."
  rm -f "$values_file"
  done_step "Operator release '$RELEASE' installed in namespace '$HELM_NS' (version $VERSION)"
}

# Wait until the jelly namespace pods are ready and the ClusterConfig exists
wait_operator_ready() {
  (( DRY_RUN )) && return 0
  step "Waiting for the Operator to initialize (up to ${TIMEOUT}s)"
  local deadline=$((SECONDS + TIMEOUT)) pods not_ready total last=""
  while :; do
    pods=$(k -n "$JELLY_NS" get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.phase}{" "}{.status.containerStatuses[*].ready}{"\n"}{end}' 2>/dev/null || true)
    total=$(printf '%s\n' "$pods" | awk 'NF && $2 != "Succeeded"' | wc -l | tr -d ' ')
    not_ready=$(printf '%s\n' "$pods" | awk 'NF && $2 != "Succeeded" && ($2 != "Running" || / false/ || NF < 3)' | wc -l | tr -d ' ')
    if (( total > 0 && not_ready == 0 )) && k get "$CC_KIND" "$CC_NAME" >/dev/null 2>&1; then
      done_step "Operator is running ($total pods ready in namespace '$JELLY_NS')"
      return 0
    fi
    if (( SECONDS >= deadline )); then
      warn "The Operator did not become ready in ${TIMEOUT}s. Current state:"
      k -n "$JELLY_NS" get pods >&2 2>&1 || true
      fail "$E_TIMEOUT" "Check the pods with:  kubectl -n $JELLY_NS describe pods
    The installer is safe to rerun once the problem is fixed (or rerun with a larger --timeout)."
    fi
    local now="pods ready: $((total - not_ready))/$total"
    [[ $now != "$last" ]] && log "$now" && last=$now
    sleep 5
  done
}

configure_selective_mode() {
  if (( SEAMLESS )); then
    find_existing_release "$RBAC_RELEASE"
    if [[ -n $EXISTING_NS ]]; then
      run h uninstall "$RBAC_RELEASE" -n "$EXISTING_NS" --wait || die "Could not remove $RBAC_RELEASE"
      done_step "Seamless mode: JellyCloud manages all namespaces"
    fi
    return 0
  fi
  [[ -n $NAMESPACES ]] || return 0
  step "Selective mode: granting access to namespaces"
  local version=${RBAC_VERSION:-$VERSION} current removed="" ns
  current=$(h get values "$RBAC_RELEASE" -n "$JELLY_NS" -o json 2>/dev/null \
    | tr -d '\n ' | sed -n 's/.*"namespaces":\[\([^]]*\)\].*/\1/p' | tr -d '"' || true)
  if [[ -n $current ]]; then
    while IFS= read -r ns; do
      [[ ",$NAMESPACES," == *",$ns,"* ]] || removed+="${removed:+, }$ns"
    done < <(split_list "$current")
  fi
  if [[ -n $removed ]]; then
    warn "JellyCloud will LOSE access to: $removed
    Pods of these namespaces that run on JellyCloud nodes will get stuck. Move them off JellyCloud nodes first."
    confirm "Remove access to these namespaces?" || fail "$E_ABORT" "Aborted"
  fi

  local -a args=(upgrade --install "$RBAC_RELEASE" "$RBAC_CHART" -n "$JELLY_NS" --wait --timeout "${TIMEOUT}s"
    --set "namespaces={$NAMESPACES}")
  [[ -n $version ]] && args+=(--version "$version")
  run h "${args[@]}" || die "Could not install the $RBAC_RELEASE chart"
  done_step "Selective mode: JellyCloud manages only namespaces $NAMESPACES"
}

configure_scheduling_mode() {
  [[ -n $SCHED_MODE ]] || return 0
  run k patch "$CC_KIND" "$CC_NAME" --type merge \
    -p "{\"spec\":{\"scheduling\":{\"mode\":\"$SCHED_MODE\"}}}" >/dev/null \
    || die "Could not update the ClusterConfig"
  done_step "Cluster-wide scheduling mode: $SCHED_MODE"
}

configure_cluster_name() {
  [[ -n $CLUSTER_NAME ]] || return 0
  run k patch "$CC_KIND" "$CC_NAME" --type merge \
    -p "{\"spec\":{\"global\":{\"clusterName\":\"$CLUSTER_NAME\"}}}" >/dev/null \
    || die "Could not update the ClusterConfig"
  done_step "Cluster name: $CLUSTER_NAME"
}

# ---------- EKS: Amazon ECR ----------
write_ecr_manifests() {
  local ns=$1 mode=$2 region=$3 role=$4 f=$5 sa_meta="" env_block
  if [[ $mode == irsa ]]; then
    sa_meta="  annotations:
    eks.amazonaws.com/role-arn: \"$role\""
    env_block="              env:
                - name: AWS_REGION
                  value: \"$region\""
  else
    env_block="              envFrom:
                - secretRef:
                    name: $ECR_CREDS_SECRET"
  fi
  cat >"$f" <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: $ECR_REFRESHER_SA
  namespace: $ns
  labels:
    $MANAGED_BY_KEY: $MANAGED_BY_VAL
$sa_meta
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: ecr-secret-writer
  namespace: $ns
  labels:
    $MANAGED_BY_KEY: $MANAGED_BY_VAL
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get", "create", "update", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: $ECR_REFRESHER_SA
  namespace: $ns
  labels:
    $MANAGED_BY_KEY: $MANAGED_BY_VAL
subjects:
  - kind: ServiceAccount
    name: $ECR_REFRESHER_SA
    namespace: $ns
roleRef:
  kind: Role
  name: ecr-secret-writer
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: batch/v1
kind: CronJob
metadata:
  name: $ECR_CRONJOB
  namespace: $ns
  labels:
    $MANAGED_BY_KEY: $MANAGED_BY_VAL
spec:
  schedule: "0 */6 * * *"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 1
  failedJobsHistoryLimit: 2
  jobTemplate:
    spec:
      template:
        metadata:
          labels:
            app.kubernetes.io/name: $ECR_CRONJOB
          annotations:
            # keep the refresher on the regular EKS nodes
            $SCHED_MODE_ANNOTATION: forbidden
        spec:
          serviceAccountName: $ECR_REFRESHER_SA
          restartPolicy: OnFailure
          volumes:
            - name: token
              emptyDir: {}
          initContainers:
            # Fetch a fresh ECR token and registry address
            - name: get-token
              image: $AWS_CLI_IMAGE
$env_block
              volumeMounts:
                - name: token
                  mountPath: /token
              command:
                - /bin/sh
                - -c
                - |
                  set -e
                  ACCOUNT_ID=\$(aws sts get-caller-identity --query Account --output text)
                  echo "\${ACCOUNT_ID}.dkr.ecr.\${AWS_REGION}.amazonaws.com" > /token/registry
                  aws ecr get-login-password --region "\${AWS_REGION}" > /token/password
          containers:
            # Write the token into the $ECR_PULL_SECRET secret
            - name: update-secret
              image: $KUBECTL_IMAGE
              volumeMounts:
                - name: token
                  mountPath: /token
              command:
                - /bin/sh
                - -c
                - |
                  set -e
                  kubectl create secret docker-registry $ECR_PULL_SECRET \\
                    --docker-server="\$(cat /token/registry)" \\
                    --docker-username=AWS \\
                    --docker-password="\$(cat /token/password)" \\
                    --namespace=$ns \\
                    --dry-run=client -o yaml | kubectl apply -f -
EOF
}

# Create or update the IRSA role for ECR reads, trusted by the given service accounts
# ("system:serviceaccount:<ns>:<sa>" ...); sets ECR_ROLE_ARN
ensure_ecr_irsa_role() {
  local subs_new=$1
  have aws || die "The AWS CLI is needed to create the IAM role for ECR access.
    Install it (https://aws.amazon.com/cli/), or pass an existing role with --ecr-role-arn."
  local info arn issuer partition account host provider role_name existing subs sub json f

  info=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$CLUSTER_LOCATION" \
    --query '[cluster.arn, cluster.identity.oidc.issuer]' --output text 2>&1) \
    || die "Could not describe EKS cluster '$CLUSTER_NAME' in $CLUSTER_LOCATION:
    $info"
  arn=$(printf '%s' "$info" | cut -f1)
  issuer=$(printf '%s' "$info" | cut -f2)
  partition=$(printf '%s' "$arn" | cut -d: -f2)
  account=$(printf '%s' "$arn" | cut -d: -f5)
  host=${issuer#https://}
  provider="arn:${partition}:iam::${account}:oidc-provider/${host}"

  aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$provider" >/dev/null 2>&1 \
    || die "The cluster has no IAM OIDC provider, so IRSA cannot be used. Create it once with:
      eksctl utils associate-iam-oidc-provider --cluster $CLUSTER_NAME --region $CLUSTER_LOCATION --approve
    then rerun the installer. Or pass an existing role with --ecr-role-arn."

  role_name="jellycloud-ecr-${CLUSTER_NAME}"
  role_name=${role_name:0:64}

  # Keep the service accounts already trusted by the role (other namespaces, the other mode)
  subs=$subs_new
  existing=$(aws iam get-role --role-name "$role_name" \
    --query "Role.AssumeRolePolicyDocument.Statement[0].Condition.StringEquals.\"${host}:sub\"" \
    --output text 2>/dev/null || true)
  for sub in $existing; do
    [[ $sub == system:serviceaccount:* && " $subs " != *" $sub "* ]] && subs+=" $sub"
  done

  json=""
  for sub in $subs; do json+="${json:+,}\"$sub\""; done
  f="$TMP_DIR/ecr-trust.json"
  cat >"$f" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "Federated": "$provider" },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "${host}:aud": "sts.amazonaws.com",
          "${host}:sub": [$json]
        }
      }
    }
  ]
}
EOF
  if (( DRY_RUN )); then
    { printf '%s[dry-run]%s trust policy of IAM role %s:\n' "$C_Y" "$C_0" "$role_name"; sed 's/^/    /' "$f"; } >&2
  fi
  if aws iam get-role --role-name "$role_name" >/dev/null 2>&1; then
    run aws iam update-assume-role-policy --role-name "$role_name" --policy-document "file://$f" \
      || die "Could not update the trust policy of IAM role $role_name"
  else
    run aws iam create-role --role-name "$role_name" \
      --description "JellyCloud: ECR image pulls for EKS cluster $CLUSTER_NAME" \
      --assume-role-policy-document "file://$f" \
      --tags Key=ManagedBy,Value=JellyCloud >/dev/null \
      || die "Could not create IAM role $role_name (needs iam:CreateRole)"
  fi
  run aws iam attach-role-policy --role-name "$role_name" \
    --policy-arn "arn:${partition}:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly" \
    || die "Could not attach AmazonEC2ContainerRegistryReadOnly to $role_name"
  ECR_ROLE_ARN="arn:${partition}:iam::${account}:role/${role_name}"
  done_step "IAM role for ECR access: $ECR_ROLE_ARN"
}

attach_pull_secret() {
  local ns=$1 sa=$2 cur patch
  if ! k -n "$ns" get serviceaccount "$sa" >/dev/null 2>&1; then
    warn "Service account $ns/$sa not found, attach the '$ECR_PULL_SECRET' pull secret to your workloads yourself"
    return 0
  fi
  cur=$(k -n "$ns" get serviceaccount "$sa" -o jsonpath='{.imagePullSecrets[*].name}')
  if [[ " $cur " == *" $ECR_PULL_SECRET "* ]]; then
    ok "Pull secret already attached to $ns/$sa"
    return 0
  fi
  if [[ -z $cur ]]; then
    patch="[{\"op\":\"add\",\"path\":\"/imagePullSecrets\",\"value\":[{\"name\":\"$ECR_PULL_SECRET\"}]}]"
  else
    patch="[{\"op\":\"add\",\"path\":\"/imagePullSecrets/-\",\"value\":{\"name\":\"$ECR_PULL_SECRET\"}}]"
  fi
  run k -n "$ns" patch serviceaccount "$sa" --type json -p "$patch" >/dev/null
}

setup_eks_ecr() {
  if [[ -z $ECR_MODE && -z $ECR_NAMESPACES && -z $ECR_ROLE_ARN ]]; then
    (( YES )) && { log "Amazon ECR setup skipped (use --ecr-mode jelly-node to enable it)"; return 0; }
    confirm "Do your workloads pull images from a private Amazon ECR registry?" || return 0
    echo "How should JellyCloud nodes get ECR credentials?"
    echo "  1) Through the jelly-node service account, for all namespaces (recommended)"
    echo "  2) A CronJob in each namespace that refreshes an image pull secret"
    case $(trim "$(ask "Number [1]: ")") in
      ""|1) ECR_MODE=jelly-node ;;
      2) ECR_MODE=cronjob ;;
      *) die "Invalid choice" ;;
    esac
  fi
  if [[ -z $ECR_MODE ]]; then
    if [[ -n $ECR_NAMESPACES ]]; then ECR_MODE=cronjob; else ECR_MODE=jelly-node; fi
  fi
  step "EKS: Amazon ECR access for JellyCloud nodes ($ECR_MODE)"
  case $ECR_MODE in
    jelly-node) setup_ecr_jelly_node ;;
    cronjob) setup_ecr_cronjob ;;
  esac
}

# Recommended: the jelly-node service account assumes an IAM role (IRSA) and fetches
# ECR credentials itself, for every namespace. The role is registered in the ClusterConfig.
setup_ecr_jelly_node() {
  local sub="system:serviceaccount:$JELLY_NS:$NODE_KSA"
  if [[ -n ${AWS_ECR_ACCESS_KEY_ID:-} || -n ${AWS_ECR_SECRET_ACCESS_KEY:-} ]]; then
    die "AWS_ECR_ACCESS_KEY_ID / AWS_ECR_SECRET_ACCESS_KEY work only with --ecr-mode cronjob.
    The jelly-node mode uses an IAM role: unset them, or pass --ecr-mode cronjob --ecr-namespaces ..."
  fi
  if [[ -z $ECR_ROLE_ARN ]]; then
    require_value CLUSTER_NAME --cluster-name "EKS cluster name"
    require_value CLUSTER_LOCATION --cluster-location "EKS cluster region"
    ensure_ecr_irsa_role " $sub"
  else
    log "Using the existing IAM role $ECR_ROLE_ARN. It must trust $sub
    through the cluster's IAM OIDC provider and allow ECR reads (AmazonEC2ContainerRegistryReadOnly)."
  fi
  run k patch "$CC_KIND" "$CC_NAME" --type merge \
    -p "{\"spec\":{\"credentials\":{\"aws\":{\"roleARN\":\"$ECR_ROLE_ARN\"}}}}" >/dev/null \
    || die "Could not register the IAM role in the ClusterConfig"
  done_step "ECR pulls through $JELLY_NS/$NODE_KSA for all namespaces (role $ECR_ROLE_ARN)"
}

# Alternative: a CronJob per namespace refreshes an image pull secret
setup_ecr_cronjob() {
  if [[ -z $ECR_NAMESPACES ]]; then
    (( YES )) && die "--ecr-mode cronjob needs --ecr-namespaces"
    ECR_NAMESPACES=$(ask "Workload namespaces that pull from ECR (comma-separated): ")
    [[ -n $(trim "$ECR_NAMESPACES") ]] || { log "No namespaces given, Amazon ECR setup skipped"; return 0; }
  fi
  ECR_NAMESPACES=$(join_list "$ECR_NAMESPACES")
  check_namespaces_exist "--ecr-namespaces" "$ECR_NAMESPACES"
  ECR_REGION=${ECR_REGION:-$CLUSTER_LOCATION}
  require_value ECR_REGION --ecr-region "ECR region"

  local mode=irsa ns subs="" f
  if [[ -n ${AWS_ECR_ACCESS_KEY_ID:-} || -n ${AWS_ECR_SECRET_ACCESS_KEY:-} ]]; then
    [[ -n ${AWS_ECR_ACCESS_KEY_ID:-} && -n ${AWS_ECR_SECRET_ACCESS_KEY:-} ]] \
      || die "Set both AWS_ECR_ACCESS_KEY_ID and AWS_ECR_SECRET_ACCESS_KEY"
    [[ -z $ECR_ROLE_ARN ]] || die "Use either --ecr-role-arn or an access key, not both"
    mode=keys
    log "Using a static access key (refresher secret '$ECR_CREDS_SECRET')"
  elif [[ -z $ECR_ROLE_ARN ]]; then
    require_value CLUSTER_NAME --cluster-name "EKS cluster name"
    require_value CLUSTER_LOCATION --cluster-location "EKS cluster region"
    while IFS= read -r ns; do subs+=" system:serviceaccount:$ns:$ECR_REFRESHER_SA"; done < <(split_list "$ECR_NAMESPACES")
    ensure_ecr_irsa_role "$subs"
  fi

  while IFS= read -r ns; do
    if [[ $mode == keys ]]; then
      f="$TMP_DIR/ecr-creds.env"
      ( umask 077; printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\nAWS_REGION=%s\n' \
        "$AWS_ECR_ACCESS_KEY_ID" "$AWS_ECR_SECRET_ACCESS_KEY" "$ECR_REGION" >"$f" )
      if (( DRY_RUN )); then
        run kubectl -n "$ns" create secret generic "$ECR_CREDS_SECRET" --from-env-file=...
      else
        k -n "$ns" create secret generic "$ECR_CREDS_SECRET" --from-env-file="$f" --dry-run=client -o yaml \
          | k label --local -f - "$MANAGED_BY_KEY=$MANAGED_BY_VAL" -o yaml \
          | k apply -f - >/dev/null || die "Could not create secret $ns/$ECR_CREDS_SECRET"
      fi
      rm -f "$f"
    fi
    f="$TMP_DIR/ecr-$ns.yaml"
    write_ecr_manifests "$ns" "$mode" "$ECR_REGION" "$ECR_ROLE_ARN" "$f"
    apply_file "$f" >/dev/null || die "Could not apply the ECR refresher in namespace $ns"

    # Create the first token now instead of waiting for the schedule
    local job
    job="ecr-token-init-$(date +%s)"
    run k -n "$ns" create job --from="cronjob/$ECR_CRONJOB" "$job" >/dev/null || die "Could not start $ns/$job"
    if (( ! DRY_RUN )); then
      if k -n "$ns" wait --for=condition=complete "job/$job" --timeout=180s >/dev/null 2>&1; then
        ok "Pull secret $ns/$ECR_PULL_SECRET created"
      else
        warn "The first token refresh in $ns has not completed yet. Check it with:
    kubectl -n $ns logs job/$job --all-containers"
      fi
    fi
    attach_pull_secret "$ns" "$ECR_SERVICE_ACCOUNT"
    done_step "ECR pull secret refreshed every 6h in namespace '$ns' (service account '$ECR_SERVICE_ACCOUNT')"
  done < <(split_list "$ECR_NAMESPACES")
}

# ---------- GKE: Artifact Registry ----------
setup_gke_gar() {
  if [[ -z $GAR_SA ]]; then
    (( YES )) && { log "Artifact Registry setup skipped (use --gar-service-account to enable it)"; return 0; }
    confirm "Do your workloads pull images from Google Artifact Registry?" || return 0
    GAR_SA=$(trim "$(ask "GCP service account for image pulls [${GAR_DEFAULT_SA}]: ")")
    GAR_SA=${GAR_SA:-$GAR_DEFAULT_SA}
  fi
  step "GKE: Artifact Registry access for JellyCloud nodes"
  have gcloud || die "gcloud is needed for the Artifact Registry setup: https://cloud.google.com/sdk/docs/install"
  export CLOUDSDK_CORE_DISABLE_PROMPTS=1
  require_value GCP_PROJECT --project "GCP project ID of the cluster"

  local email sa_project pool=""
  if [[ $GAR_SA == *@* ]]; then email=$GAR_SA; else email="${GAR_SA}@${GCP_PROJECT}.iam.gserviceaccount.com"; fi
  sa_project=${email#*@}; sa_project=${sa_project%%.*}
  GAR_PROJECT=${GAR_PROJECT:-$GCP_PROJECT}

  if [[ -n $CLUSTER_NAME && -n $CLUSTER_LOCATION ]]; then
    pool=$(gcloud container clusters describe "$CLUSTER_NAME" --location "$CLUSTER_LOCATION" \
      --project "$GCP_PROJECT" --format='value(workloadIdentityConfig.workloadPool)' 2>/dev/null || true)
    if [[ -z $pool ]]; then
      warn "Workload Identity does not appear to be enabled on cluster $CLUSTER_NAME. Enable it with:
    gcloud container clusters update $CLUSTER_NAME --location $CLUSTER_LOCATION --project $GCP_PROJECT --workload-pool=$GCP_PROJECT.svc.id.goog"
      confirm "Continue anyway?" || fail "$E_ABORT" "Aborted"
    fi
  fi
  pool=${pool:-$GCP_PROJECT.svc.id.goog}

  if gcloud iam service-accounts describe "$email" --project "$sa_project" >/dev/null 2>&1; then
    ok "Service account exists: $email"
  else
    [[ $sa_project == "$GCP_PROJECT" ]] || die "Service account $email not found in project $sa_project.
    The installer creates service accounts only in the cluster project ($GCP_PROJECT).
    Create it in $sa_project first, or check the email passed to --gar-service-account."
    run gcloud iam service-accounts create "${email%%@*}" --project "$GCP_PROJECT" \
      --display-name "JellyCloud image pulls" --description "Managed by JellyCloud" >/dev/null \
      || die "Could not create service account $email (see the gcloud error above).
    Creating it needs roles/iam.serviceAccountAdmin on $GCP_PROJECT, and your organization may block
    service account creation (iam.disableServiceAccountCreation). In that case, have your platform team
    create a service account, then rerun with:  --gar-service-account <email>
    The installer only grants it roles/artifactregistry.reader and binds it to $JELLY_NS/$NODE_KSA. No key is created."
    done_step "Service account created: $email"
  fi

  if run gcloud projects add-iam-policy-binding "$GAR_PROJECT" --member "serviceAccount:$email" \
      --role roles/artifactregistry.reader --condition=None --quiet >/dev/null; then
    ok "roles/artifactregistry.reader granted on project $GAR_PROJECT"
  else
    warn "Could not grant roles/artifactregistry.reader on $GAR_PROJECT. Make sure $email can read your registries."
  fi

  run gcloud iam service-accounts add-iam-policy-binding "$email" --project "$sa_project" \
    --role roles/iam.workloadIdentityUser \
    --member "serviceAccount:${pool}[${JELLY_NS}/${NODE_KSA}]" --condition=None --quiet >/dev/null \
    || die "Could not bind $email to the Kubernetes service account $JELLY_NS/$NODE_KSA"

  run k patch "$CC_KIND" "$CC_NAME" --type merge \
    -p "{\"spec\":{\"credentials\":{\"gcp\":{\"serviceAccount\":\"$email\"}}}}" >/dev/null \
    || die "Could not register the service account in the ClusterConfig"
  done_step "Artifact Registry pulls via Workload Identity: $email"
}

# ---------- AKS: managed identities ----------
setup_aks_identity() {
  if [[ -z $AKS_CLIENT_ID ]]; then
    (( YES )) && { log "Managed identity setup skipped (use --aks-client-id to enable it)"; return 0; }
    echo "If your AKS cluster uses several managed identities, JellyCloud needs to know"
    echo "which one to use. Single-identity clusters need nothing."
    confirm "Does your cluster use several managed identities?" || return 0
    AKS_CLIENT_ID=$(trim "$(ask "Client ID of the managed identity (Azure Portal > Managed Identities > Overview): ")")
    AKS_NAMESPACES=$(ask "Namespaces that should use it, comma-separated (empty: the whole cluster): ")
  fi
  step "AKS: managed identity for JellyCloud workloads"
  [[ $AKS_CLIENT_ID =~ $GUID_RE ]] || die "Invalid client ID '$AKS_CLIENT_ID' (expected a GUID)"
  AKS_NAMESPACES=$(join_list "$AKS_NAMESPACES")

  # Whole cluster: the ClusterConfig default
  if [[ -z $AKS_NAMESPACES ]]; then
    run k patch "$CC_KIND" "$CC_NAME" --type merge \
      -p "{\"spec\":{\"credentials\":{\"azure\":{\"clientID\":\"$AKS_CLIENT_ID\"}}}}" >/dev/null \
      || die "Could not register the managed identity in the ClusterConfig"
    done_step "All namespaces use managed identity $AKS_CLIENT_ID (ClusterConfig)"
    return 0
  fi

  # Per namespace: a WorkloadConfig without a target in each namespace
  check_namespaces_exist "--aks-namespaces" "$AKS_NAMESPACES"
  local ns f old
  while IFS= read -r ns; do
    f="$TMP_DIR/wc-$ns.yaml"
    cat >"$f" <<EOF
apiVersion: $WC_API
kind: WorkloadConfig
metadata:
  name: $AKS_WC_NAME
  namespace: $ns
  labels:
    $MANAGED_BY_KEY: $MANAGED_BY_VAL
spec:
  credentials:
    azure:
      clientID: "$AKS_CLIENT_ID"
EOF
    apply_file "$f" >/dev/null || die "Could not create the WorkloadConfig in namespace $ns"

    # The deprecated namespace label takes precedence over a namespace WorkloadConfig: remove it
    old=$(k get namespace "$ns" -o jsonpath="{.metadata.labels['${AKS_CLIENT_ID_LABEL//./\\.}']}" 2>/dev/null || true)
    if [[ -n $old ]]; then
      warn "Namespace '$ns' has the deprecated label $AKS_CLIENT_ID_LABEL=$old, removing it"
      run k label namespace "$ns" "${AKS_CLIENT_ID_LABEL}-" >/dev/null || die "Could not remove the label from namespace $ns"
    fi
    done_step "Namespace '$ns' uses managed identity $AKS_CLIENT_ID (WorkloadConfig $AKS_WC_NAME)"
  done < <(split_list "$AKS_NAMESPACES")
}

# ---------- uninstall ----------
uninstall() {
  find_existing_release "$RELEASE"
  [[ -n $EXISTING_NS ]] || fail "$E_INPUT" "JellyCloud release '$RELEASE' not found in context '$CONTEXT'"
  log "Context:  $CONTEXT"
  log "Release:  $RELEASE ($EXISTING_CHART) in namespace $EXISTING_NS"
  warn "Disconnecting stops all workloads running on JellyCloud nodes and purges JellyCloud metadata.
    JellyCloud-managed persistent volumes are kept (and removed after 24h if the cluster is not reconnected)."
  confirm "Disconnect this cluster from JellyCloud?" || fail "$E_ABORT" "Aborted"
  EXIT_CODE=$E_INSTALL

  find_existing_release "$RBAC_RELEASE"
  if [[ -n $EXISTING_NS ]]; then run h uninstall "$RBAC_RELEASE" -n "$EXISTING_NS" --wait; fi
  find_existing_release "$RELEASE"
  run h uninstall "$RELEASE" -n "$EXISTING_NS" --wait --timeout "${TIMEOUT}s" || die "helm uninstall failed"
  ok "Cluster disconnected from JellyCloud"

  local left
  left=$(k get serviceaccounts,roles,rolebindings,cronjobs,secrets -A -l "$MANAGED_BY_KEY=$MANAGED_BY_VAL" \
    -o custom-columns=NAMESPACE:.metadata.namespace,KIND:.kind,NAME:.metadata.name --no-headers 2>/dev/null || true)
  if [[ -n $left ]]; then
    log "Resources created by this installer for registry access are kept (your workloads may still use them):"
    printf '%s\n' "$left" | sed 's/^/    /'
    log "Remove them with:  kubectl delete serviceaccounts,roles,rolebindings,cronjobs,secrets -A -l $MANAGED_BY_KEY=$MANAGED_BY_VAL"
  fi
  # WorkloadConfigs exist only while the JellyCloud CRDs are installed
  left=$(k get "$WC_KIND" -A -l "$MANAGED_BY_KEY=$MANAGED_BY_VAL" \
    -o custom-columns=NAMESPACE:.metadata.namespace,NAME:.metadata.name --no-headers 2>/dev/null || true)
  if [[ -n $left ]]; then
    log "WorkloadConfigs created by this installer are kept:"
    printf '%s\n' "$left" | sed 's/^/    /'
    log "Remove them with:  kubectl delete $WC_KIND -A -l $MANAGED_BY_KEY=$MANAGED_BY_VAL"
  fi
}

# ---------- main ----------
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --api-key) need_arg "$@"; API_KEY=$2; shift 2 ;;
      --version) need_arg "$@"; VERSION=$2; shift 2 ;;
      --env) need_arg "$@"; ENV_NAME=$2; shift 2 ;;
      --minidev) need_arg "$@"; MINIDEV=$2; shift 2 ;;
      --context) need_arg "$@"; CONTEXT=$2; shift 2 ;;
      --platform) need_arg "$@"; PLATFORM=$(lc "$2"); PLATFORM_SOURCE="--platform"; shift 2 ;;
      --cluster-name) need_arg "$@"; CLUSTER_NAME=$2; shift 2 ;;
      --cluster-location) need_arg "$@"; CLUSTER_LOCATION=$2; shift 2 ;;
      --project) need_arg "$@"; GCP_PROJECT=$2; shift 2 ;;
      --namespaces) need_arg "$@"; NAMESPACES=$2; shift 2 ;;
      --seamless) SEAMLESS=1; shift ;;
      --rbac-version) need_arg "$@"; RBAC_VERSION=$2; shift 2 ;;
      --scheduling-mode) need_arg "$@"; SCHED_MODE=$2; shift 2 ;;
      --ecr-mode) need_arg "$@"; ECR_MODE=$(lc "$2"); ECR_OPTS+=" $1"; shift 2 ;;
      --ecr-namespaces) need_arg "$@"; ECR_NAMESPACES=$2; ECR_OPTS+=" $1"; shift 2 ;;
      --ecr-service-account) need_arg "$@"; ECR_SERVICE_ACCOUNT=$2; ECR_OPTS+=" $1"; shift 2 ;;
      --ecr-region) need_arg "$@"; ECR_REGION=$2; ECR_OPTS+=" $1"; shift 2 ;;
      --ecr-role-arn) need_arg "$@"; ECR_ROLE_ARN=$2; ECR_OPTS+=" $1"; shift 2 ;;
      --gar-service-account) need_arg "$@"; GAR_SA=$2; GAR_OPTS+=" $1"; shift 2 ;;
      --gar-project) need_arg "$@"; GAR_PROJECT=$2; GAR_OPTS+=" $1"; shift 2 ;;
      --aks-client-id) need_arg "$@"; AKS_CLIENT_ID=$2; AKS_OPTS+=" $1"; shift 2 ;;
      --aks-namespaces) need_arg "$@"; AKS_NAMESPACES=$2; AKS_OPTS+=" $1"; shift 2 ;;
      --skip-cloud-setup) SKIP_CLOUD=1; shift ;;
      --timeout) need_arg "$@"; TIMEOUT=$2; shift 2 ;;
      --uninstall) ACTION=uninstall; shift ;;
      -y|--yes) YES=1; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      --force) FORCE=1; shift ;;
      -h|--help) usage; exit 0 ;;
      --helm-command) die "--helm-command was removed. Pass the values instead:
    JELLY_API_KEY=<key> $0 --version <version> [--env <env>]" ;;
      *) usage >&2; die "Unknown argument: $1" ;;
    esac
  done
  if [[ -n ${JELLY_HELM_COMMAND:-} ]]; then
    die "JELLY_HELM_COMMAND is no longer supported. Set JELLY_API_KEY and pass --version (see --help)."
  fi
  return 0
}

main() {
  # Inputs first: fail before touching the cluster
  EXIT_CODE=$E_INPUT
  parse_args "$@"
  validate_options
  TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/${SCRIPT_NAME}.XXXXXX") || fail "$E_ABORT" "Cannot create a temporary directory"
  trap 'rm -rf "$TMP_DIR"' EXIT
  trap 'echo >&2; fail 130 "Interrupted by user"' INT

  EXIT_CODE=$E_PREREQ
  check_tools
  EXIT_CODE=$E_ACCESS
  connect_cluster

  if [[ $ACTION == uninstall ]]; then EXIT_CODE=$E_INSTALL; uninstall; exit 0; fi

  # Platform, and the options that depend on it
  EXIT_CODE=$E_INPUT
  detect_node_cloud
  [[ -n $PLATFORM ]] || detect_platform
  check_platform_matches
  detect_cluster_identity
  check_value "cluster name" "$CLUSTER_NAME" "$NAME_RE" "pass a valid --cluster-name"
  check_unsupported_modes
  validate_platform_options

  # Existing installation: reuse its namespace, environment and selective mode
  find_existing_release "$RELEASE"
  keep_release_values
  if [[ -n $EXISTING_NS ]]; then
    HELM_NS=$EXISTING_NS
    if [[ -z $NAMESPACES && $SEAMLESS == 0 ]] && h get values "$RELEASE" -n "$EXISTING_NS" -o json 2>/dev/null \
        | tr -d '\n ' | grep -q '"namespaced":true'; then
      NAMESPACES=$(h get values "$RBAC_RELEASE" -n "$JELLY_NS" -o json 2>/dev/null \
        | tr -d '\n ' | sed -n 's/.*"namespaces":\[\([^]]*\)\].*/\1/p' | tr -d '"' || true)
      [[ -n $NAMESPACES ]] || die "The cluster runs in selective mode. Pass the namespaces with --namespaces (or --seamless)."
      log "The cluster runs in selective mode, keeping access to: $NAMESPACES"
    fi
  fi
  if [[ -z $HELM_NS ]]; then
    HELM_NS=$(kubectl config view --context "$CONTEXT" --minify -o jsonpath='{..namespace}' 2>/dev/null || true)
    HELM_NS=${HELM_NS:-default}
  fi
  [[ -z $NAMESPACES ]] || check_namespaces_exist "--namespaces" "$NAMESPACES"

  EXIT_CODE=$E_PREREQ
  preflight_checks

  step "Summary"
  log "Context:       $CONTEXT"
  log "Platform:      $PLATFORM ($PLATFORM_SOURCE)${CLUSTER_NAME:+, cluster $CLUSTER_NAME}${CLUSTER_LOCATION:+, $CLUSTER_LOCATION}${GCP_PROJECT:+, project $GCP_PROJECT}"
  log "Kubernetes:    $K8S_VERSION"
  log "Release:       $RELEASE in namespace $HELM_NS ($CHART $VERSION)"
  [[ -n $ENV_NAME ]] && log "Environment:   $ENV_NAME${ENV_SOURCE:+ ($ENV_SOURCE)}"
  [[ -n $MINIDEV ]] && log "Mini dev:      $MINIDEV${MINIDEV_SOURCE:+ ($MINIDEV_SOURCE)}"
  if [[ -n $EXISTING_NS ]]; then
    log "Action:        upgrade (installed: $EXISTING_CHART)"
  else
    log "Action:        install"
  fi
  if [[ -n $NAMESPACES ]]; then log "Access mode:   selective ($NAMESPACES)"; else log "Access mode:   seamless (all namespaces)"; fi
  [[ -n $SCHED_MODE ]] && log "Scheduling:    $SCHED_MODE"
  (( DRY_RUN )) && warn "Dry run: nothing will be changed"
  confirm "Continue?" || fail "$E_ABORT" "Aborted"

  EXIT_CODE=$E_INSTALL
  install_supervisor
  wait_operator_ready
  configure_cluster_name
  configure_selective_mode
  configure_scheduling_mode

  EXIT_CODE=$E_CLOUD
  if (( SKIP_CLOUD )); then
    log "Skipping the platform-specific setup (--skip-cloud-setup)"
  else
    case $PLATFORM in
      eks) setup_eks_ecr ;;
      gke) setup_gke_gar ;;
      aks) setup_aks_identity ;;
      other) log "No platform-specific setup needed" ;;
    esac
  fi

  step "Done"
  local s
  for s in ${SUMMARY[@]+"${SUMMARY[@]}"}; do ok "$s"; done
  if (( ! DRY_RUN )); then
    echo
    k get nodes 2>/dev/null || true
  fi
  cat <<EOF

JellyCloud virtual nodes appear in 'kubectl get nodes' once instances or Node Pools
are connected in the Console. Deploy your workloads as usual.

  Watch the Operator:   kubectl --context $CONTEXT -n $JELLY_NS get pods
  Policies:             $DOCS/configuration/workload-policies
  Disconnect:           rerun this installer with --uninstall
EOF
}

main "$@"
