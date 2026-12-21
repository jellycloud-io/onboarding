#!/usr/bin/env bash
# JellyCloud Operator installer
#
# Installs or upgrades the JellyCloud Operator (Supervisor Helm chart) on an
# existing Kubernetes cluster. The first run checks every input and the cluster, writes
# the Helm values file (jellycloud-values.yaml), runs the platform setup that needs
# cloud calls (GKE), and only then runs helm with that file. Later runs apply an existing
# values file as is; --force runs the checks again and updates the file. Safe to run again.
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
readonly DOCS="https://docs.jellycloud.io"

# GKE: Artifact Registry through Workload Identity
readonly GAR_DEFAULT_SA="jellycloud-gar-reader"

readonly GUID_RE='^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$'
readonly DNS_LABEL_RE='^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
readonly VERSION_RE='^v?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$'
readonly HELM_VALUE_RE='^[A-Za-z0-9._-]+$'
readonly API_KEY_RE='^[[:graph:]]{8,}$'
readonly NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'
readonly GCP_ID_RE='^[a-z0-9][a-z0-9.:-]*$'
readonly ROLE_ARN_RE='^arn:aws[a-z-]*:iam::[0-9]{12}:role/.+'
readonly GCP_SA_RE='^[a-z0-9][a-z0-9-]*(@[a-z0-9.:-]+)?$'
readonly GCP_SA_EMAIL_RE='^[^@[:space:]]+@[^@[:space:]]+\.gserviceaccount\.com$'
readonly TAINT_KEY_RE='^[A-Za-z0-9./_-]*$'
readonly VALUES_HASH_ANNOTATION="jellycloud\\.io/cluster-config-values-hash"
readonly VALUES_REJECTED_ANNOTATION="jellycloud\\.io/cluster-config-values-rejected-hash"
readonly VALUES_ERROR_ANNOTATION="jellycloud\\.io/cluster-config-values-error"

# Exit codes (see the header)
readonly E_ABORT=1 E_INPUT=2 E_ACCESS=3 E_PREREQ=4 E_INSTALL=5 E_TIMEOUT=6 E_CLOUD=7

# ---------- options ----------
ACTION="install"
CONTEXT=""
PLATFORM=""
API_KEY="${JELLY_API_KEY:-}"
unset JELLY_API_KEY   # keep the key out of the environment of kubectl, helm, aws, gcloud
VERSION=""
VALUES_FILE="jellycloud-values.yaml"
ENV_NAME=""
NAMESPACES=""
SEAMLESS=0
RBAC_VERSION=""
SCHED_MODE=""
CLUSTER_NAME=""
CLUSTER_NAME_OPT=0
CLUSTER_LOCATION=""
GCP_PROJECT=""
# Values that "" clears: *_SET=1 when given (option or answer). GAR_SRC: option | answer | file
ECR_ROLE_ARN="" ECR_SET=0
GAR_SA="" GAR_SET=0 GAR_SRC=""
GAR_PROJECT=""
AKS_CLIENT_ID="" AKS_SET=0
TOL_SPECS=()   # --toleration values
TOL_SET=0
SKIP_CLOUD=0
TIMEOUT=600
YES=0
DRY_RUN=0
FORCE=0          # existing values file: run the checks again and update it
IGNORE_CHECKS=0  # continue when a blocking pre-flight check fails
SETTING_OPTS=""  # options that change the values file or need the checks: --force only
# Platform-specific options given on the command line, to reject them on another platform
ECR_OPTS=""
GAR_OPTS=""
AKS_OPTS=""

# ---------- state ----------
readonly RELEASE="$DEFAULT_RELEASE"
readonly CHART="$SUPERVISOR_CHART"
HELM_NS=""
EXIT_CODE=$E_INPUT   # exit code of die(), set per phase in main()
K8S_VERSION=""
K8S_MINOR=0
SERVER_URL=""
AUTH_CMD=""
EXISTING_NS=""
EXISTING_CHART=""
PLATFORM_SOURCE=""
TMP_DIR=""
VCHART=""          # local chart that reads and merges values files (helm template, no cluster access)
OVR=()             # values set by this run: helm --set-json arguments
VALUES_HASH=""     # hash of the clusterConfig values, set by the controller once it applied them
AS_IS=0            # the values file exists and is applied as is (no --force)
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

The installer checks the inputs and the cluster, writes the Helm values file, then runs:
  helm upgrade --install $DEFAULT_RELEASE $SUPERVISOR_CHART --version <version> \\
    --namespace $JELLY_NS --create-namespace -f <values file> --set apiKey=<key>
The JellyCloud Console (Add > Add Cluster) shows the command with your API key and the
current version. The values file never holds the API key.

Values file:
  -f, --values FILE         Helm values file (default: $VALUES_FILE). Use the same file with
                            plain helm (CI, GitOps). A setting given as "" (or [] for a list) is
                            removed from the ClusterConfig.
                            No file yet: the installer runs all checks and writes it.
                            File exists: it is applied as is, without the checks; options that
                            change settings need --force.
  --force                   with an existing values file: run all checks again and update the file
                            (options override it; settings the file has are not asked again)

Operator (Helm chart):
  --version VERSION         Supervisor chart version, for example 0.43.1 (required)
  --api-key KEY             tenant API key (required). Prefer env JELLY_API_KEY: command-line
                            arguments end up in the shell history. Asked (hidden) if missing.
  --env NAME                JellyCloud environment (default: the values file, else prod)
  --toleration SPEC         let the JellyCloud pods run on nodes with this taint. Repeat it for
                            several taints; they replace the list in the values file ('' clears it).
                            SPEC: KEY[=VALUE][:EFFECT[:SECONDS]], for example
                              workload=database:NoSchedule    dedicated:NoExecute:3600

General options:
  --context NAME            kubectl context to use (default: current context). To use another
                            kubeconfig file, set KUBECONFIG.
  --platform NAME           eks (or aws) | gke (or gcp) | aks (or azure) | other
                            (default: detected from the nodes' providerID or labels)
  --cluster-name NAME       cluster name in JellyCloud (default: the values file, else detected
                            from the context)
  --cluster-location LOC    EKS region / GKE region or zone, for the cloud API calls (default: detected)
  --project ID              GKE: GCP project of the cluster (default: detected)
  --timeout SECONDS         how long to wait for the Operator to become ready (default: $TIMEOUT)
  --skip-cloud-setup        ask nothing about the platform and make no cloud calls (GKE)
  -y, --yes                 non-interactive: no questions, settings come from the options
                            and the values file only
  --dry-run                 run the checks and write the values file, but change nothing in the
                            cluster or the cloud (no helm, no gcloud). A later run applies the file.
  --ignore-checks           continue even if a blocking pre-flight check fails
  -h, --help                show this help

Access and policies:
  --namespaces A,B,...      selective mode: JellyCloud may manage only these namespaces.
                            Always pass the COMPLETE list, omitted namespaces lose access.
  --seamless                switch a cluster in selective mode back to cluster-wide access
  --rbac-version VERSION    version of the namespaced-rbac chart (default: Supervisor version)
  --scheduling-mode MODE    cluster-wide default: allowed | forbidden

EKS: pull images from Amazon ECR
  JellyCloud nodes pull from ECR in every namespace as the service account jelly/jelly-node.
  By default they use the cluster's existing IAM roles.
  --ecr-role-arn ARN        a dedicated IAM role instead (IRSA). It must trust jelly/jelly-node and
                            allow ECR reads. '' goes back to the existing roles.
                            Interactive runs ask for it when neither this nor the values file has it.

GKE: pull images from Google Artifact Registry
  JellyCloud nodes pull as the service account jelly/jelly-node, through a GCP service account
  (Workload Identity). Interactive runs ask for it when neither this nor the values file has it;
  an empty answer skips the setup.
  --gar-service-account SA  GCP service account, name or email. An existing one is bound to
                            jelly/jelly-node as is. A new name is created in the cluster's project
                            with roles/artifactregistry.reader (for example $GAR_DEFAULT_SA).
                            '' removes it. A replaced or removed service account keeps its roles;
                            the installer offers to remove its binding to jelly/jelly-node.
  --gar-project ID          project the new service account may read from (default: cluster project)

AKS: clusters with several managed identities
  By default JellyCloud nodes use the cluster's kubelet identity.
  --aks-client-id GUID      client ID of a dedicated managed identity instead, for the whole cluster.
                            '' removes the client ID from the ClusterConfig (the Operator fills in
                            the kubelet identity only when it creates the ClusterConfig).
                            Interactive runs ask for it when neither this nor the values file has it.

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
# Like need_arg, but '' is a value: it clears the setting
need_value() { [[ $# -ge 2 && "$2" != -* ]] || die "Option $1 requires a value, or '' to clear it (see --help)"; }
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

# ask_into VAR PROMPT: the trimmed answer in VAR. Runs in the current shell, so a missing
# terminal stops the installer (inside $(...) only the subshell would exit).
ask_into() {
  local v
  tty_available || no_tty
  read -rp "$2" v </dev/tty || fail "$E_INPUT" "Could not read the answer"
  printf -v "$1" '%s' "$(trim "$v")"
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
  case $PLATFORM in
    "") ;;
    eks|aws) PLATFORM=eks ;;
    gke|gcp) PLATFORM=gke ;;
    aks|azure) PLATFORM=aks ;;
    other) ;;
    *) die "Invalid --platform '$PLATFORM' (eks or aws, gke or gcp, aks or azure, other)" ;;
  esac
  case $SCHED_MODE in ""|allowed|forbidden) ;; *) die "Invalid --scheduling-mode '$SCHED_MODE' (allowed or forbidden)" ;; esac
  [[ $TIMEOUT =~ ^[0-9]+$ ]] && (( TIMEOUT > 0 )) || die "Invalid --timeout '$TIMEOUT' (seconds)"
  [[ $ACTION == uninstall ]] && return 0

  [[ -n $VERSION ]] || die "--version is required: the Supervisor chart version shown in the JellyCloud Console, for example 0.43.1"
  check_value --version "$VERSION" "$VERSION_RE" "expected a chart version such as 0.43.1"
  check_value --rbac-version "$RBAC_VERSION" "$VERSION_RE" "expected a chart version such as 0.43.1"
  check_value --env "$ENV_NAME" "$HELM_VALUE_RE" "letters, digits, '.', '_' and '-' only"
  check_value --cluster-name "$CLUSTER_NAME" "$NAME_RE" "letters, digits, '.', '_' and '-' only"
  check_value --cluster-location "$CLUSTER_LOCATION" '^[a-z0-9-]+$' "a region or zone such as us-east-1 or europe-west1-b"
  check_value --project "$GCP_PROJECT" "$GCP_ID_RE" "a GCP project ID"
  check_value --gar-project "$GAR_PROJECT" "$GCP_ID_RE" "a GCP project ID"
  check_value --gar-service-account "$GAR_SA" "$GCP_SA_RE" "a service account name or email"
  check_value --ecr-role-arn "$ECR_ROLE_ARN" "$ROLE_ARN_RE" "expected arn:aws:iam::<account>:role/<name>"
  check_value --aks-client-id "$AKS_CLIENT_ID" "$GUID_RE" "expected the managed identity's client ID, a GUID"

  [[ -z $NAMESPACES ]] || NAMESPACES=$(join_list "$NAMESPACES")
  check_list_names --namespaces "$NAMESPACES"
  if [[ -n $NAMESPACES && $SEAMLESS == 1 ]]; then die "--namespaces and --seamless cannot be used together"; fi

  [[ -n $VALUES_FILE ]] || die "--values needs a file name"
  # An existing values file is applied as is unless --force
  if [[ -f $VALUES_FILE ]] && (( ! FORCE )); then
    AS_IS=1
    [[ -z $SETTING_OPTS ]] || die "$VALUES_FILE exists and is applied as is, so${SETTING_OPTS} cannot be used.
    Rerun with --force to run all checks again and update $VALUES_FILE with these options."
  fi
  (( TOL_SET )) && tolerations_json >/dev/null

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
      || die "No current kubectl context. Configure access to your cluster first."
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

# Platform from the nodes: their providerID first, then their labels.
# No match: ask, or in non-interactive mode stop and ask for --platform.
detect_platform() {
  local pids labels
  pids=$(k get nodes -o jsonpath='{.items[*].spec.providerID}' 2>/dev/null || true)
  case $pids in
    *aws://*) PLATFORM=eks ;;
    *gce://*) PLATFORM=gke ;;
    *azure://*) PLATFORM=aks ;;
    *ocid1.*|*oci://*) PLATFORM=other ;;   # Oracle OKE: no platform-specific setup
  esac
  if [[ -n $PLATFORM ]]; then PLATFORM_SOURCE="detected from the nodes' providerID"; return 0; fi

  labels=$(k get nodes -o jsonpath='{range .items[*]}{.metadata.labels}{"\n"}{end}' 2>/dev/null || true)
  case $labels in
    *eks.amazonaws.com/*) PLATFORM=eks ;;
    *cloud.google.com/gke-*) PLATFORM=gke ;;
    *kubernetes.azure.com/*) PLATFORM=aks ;;
    *oci.oraclecloud.com/*) PLATFORM=other ;;
  esac
  if [[ -n $PLATFORM ]]; then PLATFORM_SOURCE="detected from the node labels"; return 0; fi

  warn "Could not determine the platform from the nodes${pids:+ (providerID: ${pids%% *})}"
  (( YES )) && die "Pass the platform with --platform eks|gke|aks|other (or aws|gcp|azure)"
  tty_available || no_tty "Pass the platform with --platform eks|gke|aks|other (or aws|gcp|azure)"
  echo "Which platform is this cluster running on?"
  echo "  1) EKS (Amazon Elastic Kubernetes Service)"
  echo "  2) GKE (Google Kubernetes Engine)"
  echo "  3) AKS (Azure Kubernetes Service)"
  echo "  4) Other Kubernetes distribution"
  case $(trim "$(ask "Number: ")") in
    1) PLATFORM=eks ;; 2) PLATFORM=gke ;; 3) PLATFORM=aks ;; 4) PLATFORM=other ;;
    *) die "Invalid choice" ;;
  esac
  PLATFORM_SOURCE="provided"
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

# GKE: the project, location and name come from a gke_<project>_<location>_<name> context.
# A renamed context does not have them: ask, or in non-interactive mode stop.
require_gke_identity() {
  [[ $PLATFORM == gke ]] || return 0
  require_value GCP_PROJECT --project "GCP project ID of the cluster"
  require_value CLUSTER_LOCATION --cluster-location "GKE cluster location (region or zone)"
  require_value CLUSTER_NAME --cluster-name "GKE cluster name"
  check_value --project "$GCP_PROJECT" "$GCP_ID_RE" "a GCP project ID"
  check_value --cluster-location "$CLUSTER_LOCATION" '^[a-z0-9-]+$' "a region or zone such as europe-west1-b"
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
  (( IGNORE_CHECKS )) && { warn "$msg"; return 0; }
  fail "$E_PREREQ" "$msg"
}

# Convert Kubernetes quantities to millicores / MiB
# Node allocatable comes in canonical form: CPU in cores ("4") or millicores ("3920m"),
# memory in Ki (sometimes Mi/Gi when exact, or plain bytes)
cpu_m() { local v=$1; if [[ $v == *m ]]; then echo "${v%m}"; else echo $(( v * 1000 )); fi; }
mem_mi() {
  local v=$1
  case $v in
    *Ki) echo $(( ${v%Ki} / 1024 )) ;;
    *Mi) echo "${v%Mi}" ;;
    *Gi) echo $(( ${v%Gi} * 1024 )) ;;
    *) echo $(( v / 1048576 )) ;;
  esac
}

# Does a toleration of the merged values tolerate this taint? tolerated KEY VALUE EFFECT
tolerated() {
  local key=$1 value=$2 effect=$3 tk to tv te
  while IFS='|' read -r tk to tv te; do
    [[ -z $te || $te == "$effect" ]] || continue
    if [[ $to == Exists ]]; then
      [[ -z $tk || $tk == "$key" ]] && return 0
    else
      [[ $tk == "$key" && $tv == "$value" ]] && return 0
    fi
  done < <(sed -n 's/^# T //p' "$TMP_DIR/merged.txt")
  return 1
}

# Nodes the Operator pods can run on: no NoSchedule / NoExecute taint they do not tolerate,
# and ~2 vCPU / 4 GB allocatable. Sets NODES_FIT (count), NODES_TOTAL and BLOCKING_TAINTS.
NODES_FIT=0 NODES_TOTAL=0 BLOCKING_TAINTS=""
check_nodes() {
  local rows name cpu mem managed taints taint key rest value effect usable
  NODES_FIT=0 NODES_TOTAL=0 BLOCKING_TAINTS=""
  # "|" separates the columns: empty ones would collapse with a whitespace separator
  rows=$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.status.allocatable.cpu}{"|"}{.status.allocatable.memory}{"|"}{.metadata.labels.node\.jellycloud\.io/managed}{"|"}{range .spec.taints[*]}{.key}{"="}{.value}{":"}{.effect}{" "}{end}{"\n"}{end}' 2>/dev/null || true)
  while IFS='|' read -r name cpu mem managed taints; do
    [[ -n $name && $managed != true ]] || continue   # JellyCloud nodes do not run the Operator
    NODES_TOTAL=$((NODES_TOTAL + 1))
    usable=1
    for taint in $taints; do
      key=${taint%%=*} rest=${taint#*=}
      value=${rest%:*} effect=${rest##*:}
      [[ $effect == NoSchedule || $effect == NoExecute ]] || continue
      tolerated "$key" "$value" "$effect" && continue
      usable=0
      [[ " $BLOCKING_TAINTS " == *" $taint "* ]] || BLOCKING_TAINTS+="${BLOCKING_TAINTS:+ }$taint"
    done
    (( usable )) || continue
    if (( $(cpu_m "$cpu") >= 1900 && $(mem_mi "$mem") >= 3300 )); then NODES_FIT=$((NODES_FIT + 1)); fi
  done <<<"$rows"
}

# Taints as --toleration specs / JSON list, to offer them when no node is free of them
taints_json() {
  local taint key rest value effect list=""
  for taint in $BLOCKING_TAINTS; do
    key=${taint%%=*} rest=${taint#*=}
    value=${rest%:*} effect=${rest##*:}
    if [[ -n $value ]]; then
      list+="${list:+,}{\"key\":\"$key\",\"operator\":\"Equal\",\"value\":\"$value\",\"effect\":\"$effect\"}"
    else
      list+="${list:+,}{\"key\":\"$key\",\"operator\":\"Exists\",\"effect\":\"$effect\"}"
    fi
  done
  printf '[%s]' "$list"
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

  check_nodes
  # Every node has a taint the pods do not tolerate: offer to tolerate them (interactive, none configured)
  if (( NODES_TOTAL > 0 )) && [[ -n $BLOCKING_TAINTS ]] && (( NODES_FIT == 0 && ! YES && ! TOL_SET )) \
      && ! grep -q '^# T ' "$TMP_DIR/merged.txt"; then
    warn "Node taints keep the JellyCloud pods off: $BLOCKING_TAINTS"
    if confirm "Let the JellyCloud pods tolerate these taints (common.tolerations)?"; then
      OVR+=(--set-json "common.tolerations=$(taints_json)")
      TOL_SET=1
      merge_values
      check_nodes
    fi
  fi
  if (( NODES_FIT )); then
    ok "Nodes for the Operator: $NODES_FIT"
  elif (( NODES_TOTAL == 0 )); then
    warn "No nodes visible yet (autoscaled cluster?). The Operator needs a node with 2 vCPUs and 4 GB memory."
  elif [[ -n $BLOCKING_TAINTS ]]; then
    warn "No node the JellyCloud pods can run on: taints $BLOCKING_TAINTS are not tolerated
    (or the other nodes are smaller than 2 vCPUs and 4 GB). Tolerate them with --toleration, for example:
      --toleration ${BLOCKING_TAINTS%% *}"
    problems=$((problems + 1))
  else
    warn "No node has 2 vCPUs and 4 GB of allocatable memory. The Operator pods may stay Pending."
  fi

  if (( problems )); then
    (( IGNORE_CHECKS )) || fail "$E_PREREQ" "Pre-flight checks failed (see above). Fix the problems or rerun with --ignore-checks."
    warn "Continuing because of --ignore-checks"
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

# ---------- values file ----------
# The values file is read and merged by helm itself (helm template on a small local chart, no
# cluster access): no YAML tool is needed, and the merge is the one helm upgrade does.
values_chart_init() {
  VCHART="$TMP_DIR/values-chart"
  mkdir -p "$VCHART/templates"
  printf 'apiVersion: v2\nname: jellycloud-values\nversion: 0.0.0\n' >"$VCHART/Chart.yaml"
  # "# V <path> <json>" for each setting the values have, "# T key|operator|value|effect" for
  # each toleration, "# H <json>" for the clusterConfig values the controller applies
  cat >"$VCHART/templates/read.yaml" <<'EOF'
# values
{{- range $p := list "apiKey" "env" "security.namespaced" "clusterConfig.global.clusterName" "clusterConfig.scheduling.mode" "clusterConfig.credentials.aws.roleARN" "clusterConfig.credentials.gcp.serviceAccount" "clusterConfig.credentials.azure.clientID" "common.tolerations" }}
{{- $cur := $.Values }}{{ $found := true }}
{{- range $k := splitList "." $p }}
{{- if and $found (kindIs "map" $cur) (hasKey $cur $k) }}{{ $cur = index $cur $k }}{{ else }}{{ $found = false }}{{ end }}
{{- end }}
{{- if $found }}
# V {{ $p }} {{ toJson $cur }}
{{- end }}
{{- end }}
{{- $common := $.Values.common }}
{{- if kindIs "map" $common }}{{ range (get $common "tolerations" | default list) }}
# T {{ get . "key" }}|{{ get . "operator" }}|{{ get . "value" }}|{{ get . "effect" }}
{{- end }}{{ end }}
{{- with $.Values.clusterConfig }}
# H {{ toJson . }}
{{- end }}
EOF
  printf '{{ toYaml .Values }}\n' >"$VCHART/templates/dump.yaml"
}

# values_render TEMPLATE OUTFILE [helm values arguments]
values_render() {
  local tpl=$1 out=$2
  shift 2
  if ! helm template jellycloud-values "$VCHART" --show-only "templates/$tpl" "$@" >"$out" 2>"$TMP_DIR/values.err"; then
    fail "$E_INPUT" "Could not read the values (${VALUES_FILE}):
$(head -n 3 "$TMP_DIR/values.err" | sed 's/^/      /')"
  fi
}

# rv_get RENDER PATH: print the value of PATH (strings unquoted), fail when the key is missing
rv_get() {
  local line json
  line=$(grep -F -m 1 "# V $2 " "$1") || return 1
  json=${line#"# V $2 "}
  case $json in
    \"*\")
      json=${json#\"}; json=${json%\"}
      [[ $json != *\\* ]] || fail "$E_INPUT" "Unsupported characters in $2 of $VALUES_FILE" ;;
  esac
  printf '%s' "$json"
}

# A value this run sets: helm --set-json PATH=JSON. Callers pass validated values only.
ovr_str() { OVR+=(--set-json "$1=\"$2\""); }

# Values file, then this run's values on top
values_args() {
  [[ -f $VALUES_FILE ]] && printf '%s\n' -f "$VALUES_FILE"
  local a
  for a in ${OVR[@]+"${OVR[@]}"}; do printf '%s\n' "$a"; done
}

# Render the merged values (file + this run) into merged.txt and hash the clusterConfig values
merge_values() {
  local -a args=()
  local a json
  while IFS= read -r a; do args+=("$a"); done < <(values_args)
  values_render read.yaml "$TMP_DIR/merged.txt" ${args[@]+"${args[@]}"}
  VALUES_HASH=""
  json=$(sed -n 's/^# H //p' "$TMP_DIR/merged.txt")
  if [[ -n $json ]]; then
    if have sha256sum; then VALUES_HASH=$(printf '%s' "$json" | sha256sum | cut -d' ' -f1)
    else VALUES_HASH=$(printf '%s' "$json" | shasum -a 256 | cut -d' ' -f1); fi
  fi
}

read_values_file() {
  : >"$TMP_DIR/file.txt"
  if [[ -e $VALUES_FILE && ! -f $VALUES_FILE ]]; then fail "$E_INPUT" "$VALUES_FILE is not a file"; fi
  [[ -f $VALUES_FILE ]] || return 0
  values_render read.yaml "$TMP_DIR/file.txt" -f "$VALUES_FILE"
  if (( AS_IS )); then
    log "Values file $VALUES_FILE found: it is applied as is, without the checks."
    log "To change settings or run the checks again, rerun with --force (and the options to change)."
  else
    log "Values file: $VALUES_FILE (options override it, then it is updated)"
  fi
  if rv_get "$TMP_DIR/file.txt" apiKey >/dev/null; then
    warn "$VALUES_FILE contains apiKey. Keep the API key out of files (use JELLY_API_KEY); the installer's key is used."
  fi
}

# The merged values must pass the chart itself (its values.schema.json) before anything changes
check_values_with_chart() {
  local -a args=()
  local a err
  while IFS= read -r a; do args+=("$a"); done < <(values_args)
  if ! err=$(helm template "$RELEASE" "$CHART" --version "$VERSION" --namespace "$JELLY_NS" \
      ${args[@]+"${args[@]}"} --set apiKey=placeholder 2>&1 >/dev/null); then
    fail "$E_INPUT" "The values do not pass the chart's checks:
$(printf '%s\n' "$err" | grep -v '^[[:space:]]*$' | head -n 8 | sed 's/^/      /')"
  fi
}

write_values_file() {
  local -a args=()
  local a out="$TMP_DIR/values-out.yaml"
  while IFS= read -r a; do args+=("$a"); done < <(values_args)
  values_render dump.yaml "$TMP_DIR/dump.yaml" ${args[@]+"${args[@]}"}
  {
    echo "# JellyCloud Operator Helm values, written by the JellyCloud installer (comments are not kept)."
    echo "# Rerun the installer with --values <this file>, or use it with helm (the API key is not stored here):"
    echo "#   helm upgrade --install $RELEASE $CHART --version <version> \\"
    echo "#     --namespace $HELM_NS -f <this file> --set apiKey=<key>"
    sed '/^---$/d; /^# Source: /d' "$TMP_DIR/dump.yaml"
  } >"$out"
  # A dry run writes the file too (review it, then apply it with a run without --dry-run)
  cp "$out" "$VALUES_FILE" || fail "$E_INPUT" "Cannot write $VALUES_FILE"
  ok "Values file written: $VALUES_FILE"
  if (( DRY_RUN )); then
    sed 's/^/    /' "$out" >&2
    if [[ $PLATFORM == gke && -n $GAR_SRC ]]; then
      warn "The GKE Artifact Registry setup was not run. Apply this file with --force to run it."
    fi
  fi
}

# KEY[=VALUE][:EFFECT[:SECONDS]] -> toleration as JSON
toleration_json() {
  local spec=$1 kv=$1 effect="" secs="" key value="" op=Exists json
  if [[ $spec == *:* ]]; then
    kv=${spec%%:*} effect=${spec#*:}
    if [[ $effect == *:* ]]; then secs=${effect#*:} effect=${effect%%:*}; fi
  fi
  if [[ $kv == *=* ]]; then key=${kv%%=*} value=${kv#*=} op=Equal; else key=$kv; fi
  [[ $key =~ $TAINT_KEY_RE && $value =~ ^[A-Za-z0-9._-]*$ ]] || die "Invalid --toleration '$spec' (KEY[=VALUE][:EFFECT[:SECONDS]])"
  [[ -n $key || $op == Exists ]] || die "Invalid --toleration '$spec': a value needs a key"
  case $effect in ""|NoSchedule|PreferNoSchedule|NoExecute) ;;
    *) die "Invalid --toleration '$spec': effect is NoSchedule, PreferNoSchedule or NoExecute" ;; esac
  [[ -z $secs || ( $secs =~ ^[0-9]+$ && $effect == NoExecute ) ]] \
    || die "Invalid --toleration '$spec': SECONDS is a number, for NoExecute only"
  json="{\"operator\":\"$op\""
  [[ -n $key ]] && json+=",\"key\":\"$key\""
  [[ $op == Equal ]] && json+=",\"value\":\"$value\""
  [[ -n $effect ]] && json+=",\"effect\":\"$effect\""
  [[ -n $secs ]] && json+=",\"tolerationSeconds\":$secs"
  printf '%s}' "$json"
}

# --toleration options -> JSON list ('' alone: empty list)
tolerations_json() {
  local spec list=""
  if (( ${#TOL_SPECS[@]} == 1 )) && [[ -z ${TOL_SPECS[0]} ]]; then printf '[]'; return 0; fi
  for spec in "${TOL_SPECS[@]}"; do
    [[ -n $spec ]] || die "--toleration '' clears the list and cannot be combined with other --toleration options"
    list+="${list:+,}$(toleration_json "$spec")"
  done
  printf '[%s]' "$list"
}

# ---------- install ----------
# The chart must take the values this installer writes (clusterConfig): newer than 0.43
check_chart() {
  local out
  if ! out=$(helm show values "$CHART" --version "$VERSION" 2>&1); then
    fail "$E_PREREQ" "Cannot get the chart $CHART version $VERSION. Check the version (JellyCloud Console)
    and that this machine reaches registry-1.docker.io.
$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | head -n 3 | sed 's/^/      /')"
  fi
  [[ $out == *$'\n'clusterConfig:* || $out == clusterConfig:* ]] \
    || fail "$E_PREREQ" "Supervisor $VERSION is too old for this installer (it does not take clusterConfig values).
    Use the version shown in the JellyCloud Console."
}

install_supervisor() {
  step "Installing the JellyCloud Operator"
  # The API key goes in a private values file to keep it out of the process list and the values file
  local key_file="$TMP_DIR/api-key.yaml" values=$VALUES_FILE
  ( umask 077; printf 'apiKey: "%s"\n' "$(printf '%s' "$API_KEY" | sed 's/\\/\\\\/g; s/"/\\"/g')" >"$key_file" )
  local -a args=(upgrade --install "$RELEASE" "$CHART" --version "$VERSION" --namespace "$HELM_NS"
    --values "$values" --values "$key_file" --wait --timeout "${TIMEOUT}s")
  [[ -n $EXISTING_NS ]] || args+=(--create-namespace)

  run h "${args[@]}" || die "helm install failed. Check the output above; you can safely rerun the installer."
  rm -f "$key_file"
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
      break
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

  # The controller applies the clusterConfig values and records their hash on the ClusterConfig,
  # or the hash and the reason when the API server rejects them
  [[ -n $VALUES_HASH ]] || return 0
  local applied rejected
  while :; do
    applied=$(k get "$CC_KIND" "$CC_NAME" -o jsonpath="{.metadata.annotations.$VALUES_HASH_ANNOTATION}" 2>/dev/null || true)
    if [[ $applied == "$VALUES_HASH" ]]; then
      done_step "ClusterConfig updated from the values file"
      return 0
    fi
    rejected=$(k get "$CC_KIND" "$CC_NAME" -o jsonpath="{.metadata.annotations.$VALUES_REJECTED_ANNOTATION}" 2>/dev/null || true)
    if [[ $rejected == "$VALUES_HASH" ]]; then
      fail "$E_INSTALL" "The ClusterConfig rejected the clusterConfig values in $VALUES_FILE:
      $(k get "$CC_KIND" "$CC_NAME" -o jsonpath="{.metadata.annotations.$VALUES_ERROR_ANNOTATION}" 2>/dev/null || true)
    Fix the values file and rerun the installer. The ClusterConfig was not changed."
    fi
    if (( SECONDS >= deadline )); then
      fail "$E_TIMEOUT" "The controller did not apply the clusterConfig values in ${TIMEOUT}s. Check its log:
      kubectl -n $JELLY_NS logs deploy/jelly-controller | grep -i 'cluster config values'"
    fi
    sleep 3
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

# ---------- settings ----------
# Each setting comes from its option, else the values file, else an answer (interactive runs).
# Only the settings of this run go into OVR; the values file keeps the others.
resolve_settings() {
  local f="$TMP_DIR/file.txt"
  # JellyCloud cluster name: option, values file, detected from the context
  if (( CLUSTER_NAME_OPT )) || ! rv_get "$f" clusterConfig.global.clusterName >/dev/null; then
    [[ -z $CLUSTER_NAME ]] || ovr_str clusterConfig.global.clusterName "$CLUSTER_NAME"
  fi
  [[ -z $ENV_NAME ]] || ovr_str env "$ENV_NAME"
  [[ -z $SCHED_MODE ]] || ovr_str clusterConfig.scheduling.mode "$SCHED_MODE"
  (( TOL_SET )) && OVR+=(--set-json "common.tolerations=$(tolerations_json)")
  if [[ -n $NAMESPACES ]]; then OVR+=(--set-json security.namespaced=true)
  elif (( SEAMLESS )); then OVR+=(--set-json security.namespaced=false); fi

  case $PLATFORM in
    eks) resolve_eks ;;
    gke) resolve_gke ;;
    aks) resolve_aks ;;
  esac
  (( ECR_SET )) && ovr_str clusterConfig.credentials.aws.roleARN "$ECR_ROLE_ARN"
  (( GAR_SET )) && ovr_str clusterConfig.credentials.gcp.serviceAccount "$GAR_SA"
  (( AKS_SET )) && ovr_str clusterConfig.credentials.azure.clientID "$AKS_CLIENT_ID"
  merge_values
}

# ---------- EKS: Amazon ECR ----------
# vnode creates the image pull secrets for ECR images itself, in every namespace: it calls
# ecr:GetAuthorizationToken with the AWS credentials of the jelly/jelly-node service account.
# With a dedicated IAM role (clusterConfig.credentials.aws.roleARN), the controller annotates
# jelly-node with it (IRSA) and restarts the JellyCloud node pods. The installer makes no IAM calls.
resolve_eks() {
  (( ECR_SET )) && return 0
  rv_get "$TMP_DIR/file.txt" clusterConfig.credentials.aws.roleARN >/dev/null && return 0
  if (( YES || SKIP_CLOUD )); then
    log "Amazon ECR: JellyCloud nodes use the existing IAM roles (pass --ecr-role-arn for a dedicated role)"
    return 0
  fi
  echo
  echo "JellyCloud nodes pull private images from Amazon ECR as the service account $JELLY_NS/$NODE_KSA."
  echo "They use the cluster's existing IAM roles, or a dedicated IAM role that trusts"
  echo "system:serviceaccount:$JELLY_NS:$NODE_KSA and allows ECR reads (AmazonEC2ContainerRegistryReadOnly)."
  ask_into ECR_ROLE_ARN "Dedicated IAM role ARN (empty: use the existing roles): "
  check_value "IAM role ARN" "$ECR_ROLE_ARN" "$ROLE_ARN_RE" "expected arn:aws:iam::<account>:role/<name>"
  ECR_SET=1
}

# ---------- AKS: managed identities ----------
# The controller sets clusterConfig.credentials.azure.clientID to the kubelet identity when it
# creates the ClusterConfig, unless the values have the key. A dedicated managed identity
# replaces it for the whole cluster; '' removes it.
resolve_aks() {
  (( AKS_SET )) && return 0
  rv_get "$TMP_DIR/file.txt" clusterConfig.credentials.azure.clientID >/dev/null && return 0
  if (( YES || SKIP_CLOUD )); then
    log "Azure: JellyCloud nodes use the kubelet identity (pass --aks-client-id for a dedicated identity)"
    return 0
  fi
  echo
  echo "JellyCloud nodes use the cluster's kubelet identity, or a dedicated managed identity."
  echo "Its client ID is in the Azure Portal under Managed Identities > (identity) > Overview."
  ask_into AKS_CLIENT_ID "Managed identity client ID (empty: use the kubelet identity): "
  [[ -n $AKS_CLIENT_ID ]] || { log "Azure: JellyCloud nodes use the kubelet identity"; return 0; }
  check_value "client ID" "$AKS_CLIENT_ID" "$GUID_RE" "expected the managed identity's client ID, a GUID"
  AKS_SET=1
}

# ---------- GKE: Artifact Registry ----------
# The service account comes from the option, the values file or an answer (empty: skip).
# GAR_OLD is the one the cluster uses now, whose binding may need removing.
GAR_OLD=""
resolve_gke() {
  local v
  if (( GAR_SET )); then
    :
  elif v=$(rv_get "$TMP_DIR/file.txt" clusterConfig.credentials.gcp.serviceAccount); then
    GAR_SA=$v GAR_SRC=file
    [[ -z $GAR_SA || $GAR_SA =~ $GCP_SA_EMAIL_RE ]] \
      || fail "$E_INPUT" "Invalid clusterConfig.credentials.gcp.serviceAccount '$GAR_SA' in $VALUES_FILE (a service account email)"
  elif (( YES || SKIP_CLOUD )); then
    log "Artifact Registry: skipped (pass --gar-service-account to configure it)"
    return 0
  else
    echo
    echo "JellyCloud nodes pull from Artifact Registry as the service account $JELLY_NS/$NODE_KSA,"
    echo "through a GCP service account (Workload Identity). An existing one is used as is; a new name"
    echo "is created with roles/artifactregistry.reader (for example $GAR_DEFAULT_SA)."
    ask_into GAR_SA "GCP service account, name or email (empty: skip): "
    if [[ -z $GAR_SA ]]; then log "Artifact Registry: skipped"; return 0; fi
    check_value "service account" "$GAR_SA" "$GCP_SA_RE" "a service account name or email"
    GAR_SET=1 GAR_SRC=answer
  fi
  if [[ -n $GAR_SA && $GAR_SA != *@* ]]; then GAR_SA="${GAR_SA}@${GCP_PROJECT}.iam.gserviceaccount.com"; fi
  GAR_OLD=$(k get "$CC_KIND" "$CC_NAME" -o jsonpath='{.spec.credentials.gcp.serviceAccount}' 2>/dev/null || true)
  # A service account given now needs gcloud; one from the values file is only checked when gcloud is there
  if (( ! SKIP_CLOUD )) && [[ $GAR_SRC != file ]] && [[ -n $GAR_SA || -n $GAR_OLD ]] && ! have gcloud; then
    fail "$E_PREREQ" "gcloud is needed for the Artifact Registry setup: https://cloud.google.com/sdk/docs/install"
  fi
  return 0
}

# Same steps as the manual setup in the docs, run before helm:
#   1. create the GCP service account        (new service account only)
#   2. grant roles/artifactregistry.reader   (new service account only)
#   3. bind it to jelly/jelly-node with roles/iam.workloadIdentityUser
#   4. register it in the ClusterConfig: the values file (clusterConfig.credentials.gcp.serviceAccount)
# A replaced or removed service account keeps its roles; its binding to jelly/jelly-node is removed on request.
setup_gke_gar() {
  [[ -n $GAR_SRC ]] || return 0
  local changed=0
  [[ -n $GAR_OLD && $GAR_OLD != "$GAR_SA" ]] && changed=1
  [[ -n $GAR_SA || $changed == 1 ]] || return 0
  if (( SKIP_CLOUD )); then
    log "Artifact Registry: no cloud calls (--skip-cloud-setup), the Workload Identity binding is not checked"
    return 0
  fi
  if ! have gcloud; then
    warn "gcloud not found: the Workload Identity binding of ${GAR_SA:-$GAR_OLD} is not checked"
    return 0
  fi
  step "GKE: Artifact Registry access for JellyCloud nodes"
  export CLOUDSDK_CORE_DISABLE_PROMPTS=1

  local pool email sa_project member
  pool=$(gcloud container clusters describe "$CLUSTER_NAME" --location "$CLUSTER_LOCATION" \
    --project "$GCP_PROJECT" --format='value(workloadIdentityConfig.workloadPool)' 2>/dev/null || true)
  if [[ -z $pool && -n $GAR_SA ]]; then
    warn "Workload Identity does not appear to be enabled on cluster $CLUSTER_NAME. Enable it with:
    gcloud container clusters update $CLUSTER_NAME --location $CLUSTER_LOCATION --project $GCP_PROJECT --workload-pool=$GCP_PROJECT.svc.id.goog"
    confirm "Continue anyway?" || fail "$E_ABORT" "Aborted"
  fi
  pool=${pool:-$GCP_PROJECT.svc.id.goog}
  member="serviceAccount:${pool}[${JELLY_NS}/${NODE_KSA}]"

  (( changed )) && remove_old_gar_binding "$member"
  if [[ -z $GAR_SA ]]; then
    done_step "Artifact Registry: service account removed from the ClusterConfig"
    return 0
  fi

  email=$GAR_SA
  sa_project=${email#*@}; sa_project=${sa_project%%.*}
  GAR_PROJECT=${GAR_PROJECT:-$GCP_PROJECT}
  if gcloud iam service-accounts describe "$email" --project "$sa_project" >/dev/null 2>&1; then
    # Existing service account: steps 3 and 4 only. Its registry access is the user's to manage.
    ok "Using the existing service account $email (it needs read access to your registries)"
  else
    [[ $sa_project == "$GCP_PROJECT" ]] || die "Service account $email not found"
    run gcloud iam service-accounts create "${email%%@*}" --project "$GCP_PROJECT" \
      --display-name "JellyCloud image pulls" --description "Managed by JellyCloud" >/dev/null \
      || die "Could not create service account $email"
    done_step "Service account created: $email"
    if run gcloud projects add-iam-policy-binding "$GAR_PROJECT" --member "serviceAccount:$email" \
        --role roles/artifactregistry.reader --condition=None --quiet >/dev/null; then
      ok "roles/artifactregistry.reader granted on project $GAR_PROJECT"
    else
      warn "Could not grant roles/artifactregistry.reader on $GAR_PROJECT. Make sure $email can read your registries."
    fi
  fi

  run gcloud iam service-accounts add-iam-policy-binding "$email" --project "$sa_project" \
    --role roles/iam.workloadIdentityUser --member "$member" --condition=None --quiet >/dev/null \
    || die "Could not bind $email to the Kubernetes service account $JELLY_NS/$NODE_KSA"
  done_step "Artifact Registry pulls via Workload Identity: $email"
}

# The previous service account keeps its roles (it may serve others): only its binding to jelly/jelly-node goes
remove_old_gar_binding() {
  local member=$1 project=${GAR_OLD#*@}
  project=${project%%.*}
  local -a cmd=(gcloud iam service-accounts remove-iam-policy-binding "$GAR_OLD" --project "$project"
    --role roles/iam.workloadIdentityUser --member "$member" --condition=None --quiet)
  if (( YES )); then
    warn "The previous service account $GAR_OLD keeps its binding to $JELLY_NS/$NODE_KSA. Remove it with:
    ${cmd[*]}"
    return 0
  fi
  if confirm "JellyCloud no longer uses $GAR_OLD. Remove its binding to $JELLY_NS/$NODE_KSA?"; then
    if run "${cmd[@]}" >/dev/null; then
      done_step "Binding of $GAR_OLD to $JELLY_NS/$NODE_KSA removed"
    else
      warn "Could not remove the binding. Remove it with:  ${cmd[*]}"
    fi
  else
    log "Keeping the binding of $GAR_OLD to $JELLY_NS/$NODE_KSA"
  fi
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
  # A release installed into the jelly namespace does not own it (helm --create-namespace)
  if [[ $EXISTING_NS == "$JELLY_NS" ]] && k get namespace "$JELLY_NS" >/dev/null 2>&1; then
    run k delete namespace "$JELLY_NS" --wait=false >/dev/null || warn "Could not delete the namespace $JELLY_NS"
  fi
  ok "Cluster disconnected from JellyCloud"
}

# ---------- main ----------
# An option that changes the values file or feeds the checks (needs --force with an existing file)
setting_opt() { [[ " $SETTING_OPTS " == *" $1 "* ]] || SETTING_OPTS+=" $1"; }

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --api-key) need_arg "$@"; API_KEY=$2; shift 2 ;;
      --version) need_arg "$@"; VERSION=$2; shift 2 ;;
      -f|--values) need_arg "$@"; VALUES_FILE=$2; shift 2 ;;
      --toleration) need_value "$@"; TOL_SPECS+=("$2"); TOL_SET=1; setting_opt "$1"; shift 2 ;;
      --env) need_arg "$@"; ENV_NAME=$2; setting_opt "$1"; shift 2 ;;
      --context) need_arg "$@"; CONTEXT=$2; shift 2 ;;
      --platform) need_arg "$@"; PLATFORM=$(lc "$2"); PLATFORM_SOURCE="--platform"; setting_opt "$1"; shift 2 ;;
      --cluster-name) need_arg "$@"; CLUSTER_NAME=$2; CLUSTER_NAME_OPT=1; setting_opt "$1"; shift 2 ;;
      --cluster-location) need_arg "$@"; CLUSTER_LOCATION=$2; setting_opt "$1"; shift 2 ;;
      --project) need_arg "$@"; GCP_PROJECT=$2; setting_opt "$1"; shift 2 ;;
      --namespaces) need_arg "$@"; NAMESPACES=$2; setting_opt "$1"; shift 2 ;;
      --seamless) SEAMLESS=1; setting_opt "$1"; shift ;;
      --rbac-version) need_arg "$@"; RBAC_VERSION=$2; shift 2 ;;
      --scheduling-mode) need_arg "$@"; SCHED_MODE=$2; setting_opt "$1"; shift 2 ;;
      --ecr-role-arn) need_value "$@"; ECR_ROLE_ARN=$2; ECR_SET=1; ECR_OPTS+=" $1"; setting_opt "$1"; shift 2 ;;
      --gar-service-account) need_value "$@"; GAR_SA=$2; GAR_SET=1; GAR_SRC=option; GAR_OPTS+=" $1"; setting_opt "$1"; shift 2 ;;
      --gar-project) need_arg "$@"; GAR_PROJECT=$2; GAR_OPTS+=" $1"; setting_opt "$1"; shift 2 ;;
      --aks-client-id) need_value "$@"; AKS_CLIENT_ID=$2; AKS_SET=1; AKS_OPTS+=" $1"; setting_opt "$1"; shift 2 ;;
      --skip-cloud-setup) SKIP_CLOUD=1; setting_opt "$1"; shift ;;
      --timeout) need_arg "$@"; TIMEOUT=$2; shift 2 ;;
      --uninstall) ACTION=uninstall; shift ;;
      -y|--yes) YES=1; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      --force) FORCE=1; shift ;;
      --ignore-checks) IGNORE_CHECKS=1; shift ;;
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

  EXIT_CODE=$E_PREREQ
  check_chart
  EXIT_CODE=$E_INPUT
  values_chart_init
  read_values_file

  # Platform, and the options that depend on it (not needed for a values file applied as is)
  if (( ! AS_IS )); then
    [[ -n $PLATFORM ]] || detect_platform
    detect_cluster_identity
    require_gke_identity
    check_value "cluster name" "$CLUSTER_NAME" "$NAME_RE" "pass a valid --cluster-name"
    check_unsupported_modes
    validate_platform_options
  fi

  # Existing installation: reuse its namespace and selective mode. New installs go to the jelly namespace.
  find_existing_release "$RELEASE"
  HELM_NS=${EXISTING_NS:-$JELLY_NS}
  if [[ -z $NAMESPACES && $SEAMLESS == 0 ]]; then
    local namespaced
    namespaced=$(rv_get "$TMP_DIR/file.txt" security.namespaced || true)
    if [[ -z $namespaced && -n $EXISTING_NS ]] && h get values "$RELEASE" -n "$EXISTING_NS" -o json 2>/dev/null \
        | tr -d '\n ' | grep -q '"namespaced":true'; then
      namespaced=true
    fi
    if [[ $namespaced == true ]] && (( AS_IS )) && [[ $(rv_get "$TMP_DIR/file.txt" security.namespaced || true) != true ]]; then
      fail "$E_INPUT" "The cluster runs in selective mode, but $VALUES_FILE does not have security.namespaced: true.
    Applying it would switch the cluster to cluster-wide access. Add security.namespaced: true to the file,
    or rerun with --force (and --namespaces or --seamless)."
    fi
    if [[ $namespaced == true ]]; then
      NAMESPACES=$(h get values "$RBAC_RELEASE" -n "$JELLY_NS" -o json 2>/dev/null \
        | tr -d '\n ' | sed -n 's/.*"namespaces":\[\([^]]*\)\].*/\1/p' | tr -d '"' || true)
      local opt="--namespaces"
      (( AS_IS )) && opt="--force --namespaces"
      [[ -n $NAMESPACES ]] || die "The cluster runs in selective mode. Pass the namespaces with $opt (or --seamless)."
      log "The cluster runs in selective mode, keeping access to: $NAMESPACES"
    fi
  fi
  [[ -z $NAMESPACES ]] || check_namespaces_exist "--namespaces" "$NAMESPACES"

  # Every setting: option, values file, answer, then the pre-flight checks. A values file applied
  # as is skips both. The values must pass the chart's checks either way.
  if (( AS_IS )); then
    merge_values
  else
    resolve_settings
    EXIT_CODE=$E_PREREQ
    preflight_checks
  fi
  EXIT_CODE=$E_INPUT
  check_values_with_chart

  local m="$TMP_DIR/merged.txt" v
  step "Summary"
  log "Context:       $CONTEXT"
  (( AS_IS )) || log "Platform:      $PLATFORM ($PLATFORM_SOURCE)${CLUSTER_NAME:+, cluster $CLUSTER_NAME}${CLUSTER_LOCATION:+, $CLUSTER_LOCATION}${GCP_PROJECT:+, project $GCP_PROJECT}"
  log "Kubernetes:    $K8S_VERSION"
  log "Release:       $RELEASE in namespace $HELM_NS ($CHART $VERSION)"
  if [[ -n $EXISTING_NS ]]; then
    log "Action:        upgrade (installed: $EXISTING_CHART)"
  else
    log "Action:        install"
  fi
  if (( AS_IS )); then log "Values file:   $VALUES_FILE (as is)"
  elif [[ -f $VALUES_FILE ]]; then log "Values file:   $VALUES_FILE (updated)"
  else log "Values file:   $VALUES_FILE (new)"; fi
  v=$(rv_get "$m" env || true); log "Environment:   ${v:-prod}"
  if [[ -n $NAMESPACES ]]; then log "Access mode:   selective ($NAMESPACES)"; else log "Access mode:   seamless (all namespaces)"; fi
  v=$(grep -c '^# T ' "$m" || true); (( v == 0 )) || log "Tolerations:   $v"
  summary_setting "Cluster name:  " clusterConfig.global.clusterName "removed"
  summary_setting "Scheduling:    " clusterConfig.scheduling.mode "removed (default)"
  case $PLATFORM in
    "") # values file applied as is: every credential it has
      summary_setting "ECR role:      " clusterConfig.credentials.aws.roleARN "removed"
      summary_setting "GAR account:   " clusterConfig.credentials.gcp.serviceAccount "removed"
      summary_setting "AKS identity:  " clusterConfig.credentials.azure.clientID "removed" ;;
    eks) summary_setting "ECR role:      " clusterConfig.credentials.aws.roleARN "none, the existing IAM roles" ;;
    gke) summary_setting "GAR account:   " clusterConfig.credentials.gcp.serviceAccount "none"
         [[ -n $GAR_OLD && $GAR_OLD != "$GAR_SA" && -n $GAR_SRC ]] && log "               (replaces $GAR_OLD)" ;;
    aks) summary_setting "AKS identity:  " clusterConfig.credentials.azure.clientID "removed" ;;
  esac
  if (( DRY_RUN && AS_IS )); then warn "Dry run: nothing will be changed"
  elif (( DRY_RUN )); then warn "Dry run: only the values file is written, the cluster is not changed"; fi
  confirm "Continue?" || fail "$E_ABORT" "Aborted"

  # Cloud calls first (GKE), then the values file, then helm
  if (( ! AS_IS )); then
    EXIT_CODE=$E_CLOUD
    [[ $PLATFORM == gke ]] && setup_gke_gar
    EXIT_CODE=$E_INPUT
    write_values_file
  fi

  EXIT_CODE=$E_INSTALL
  install_supervisor
  wait_operator_ready
  configure_selective_mode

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
  Next runs:            rerun with --values $VALUES_FILE to apply it as is (or use it with helm);
                        add --force to run the checks again and change settings
  Policies:             $DOCS/configuration/workload-policies
  Disconnect:           rerun this installer with --uninstall
EOF
}

# summary_setting LABEL PATH TEXT-FOR-EMPTY: show a clusterConfig value of the merged values
summary_setting() {
  local v
  v=$(rv_get "$TMP_DIR/merged.txt" "$2") || return 0
  log "$1${v:-$3}"
}

main "$@"
