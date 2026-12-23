#!/usr/bin/env bash
# JellyCloud Operator installer
#
# Installs or upgrades the JellyCloud Operator (Supervisor Helm chart) on an
# existing Kubernetes cluster:
#   1. checks the inputs, asks for what is missing and determines the platform
#   2. checks the node taints and, when they keep the JellyCloud pods off, writes the
#      tolerations to the Helm values file (jellycloud-values.yaml, common.tolerations)
#   3. runs helm --wait; the Operator creates the default ClusterConfig
#   4. updates the ClusterConfig with the settings given (cluster name, scheduling mode,
#      ECR role, GCP service account, Azure client ID) and runs the GKE setup
# Safe to run again.
#
# Docs: https://docs.jellycloud.io/configuration/cluster-setup
#
# Every input is a parameter, so it runs headless (-y) from IaC or CI. Exit codes:
#   0 success                      4 prerequisites / pre-flight checks failed
#   1 aborted or unexpected error  5 Operator install or configuration failed
#   2 invalid or missing input     6 no ClusterConfig in time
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

readonly GUID_RE='^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$'
readonly DNS_LABEL_RE='^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
readonly VERSION_RE='^v?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$'
readonly HELM_VALUE_RE='^[A-Za-z0-9._-]+$'
readonly API_KEY_RE='^[[:graph:]]{8,}$'
readonly NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'
readonly GCP_ID_RE='^[a-z0-9][a-z0-9.:-]*$'
readonly ROLE_ARN_RE='^arn:aws[a-z-]*:iam::[0-9]{12}:role/.+'
readonly GCP_SA_RE='^[a-z0-9][a-z0-9-]*(@[a-z0-9.:-]+)?$'
readonly TAINT_KEY_RE='^[A-Za-z0-9./_-]*$'

# Exit codes (see the header)
readonly E_ABORT=1 E_INPUT=2 E_ACCESS=3 E_PREREQ=4 E_INSTALL=5 E_TIMEOUT=6 E_CLOUD=7

# ---------- options ----------
ACTION="install"
CONTEXT=""
PLATFORM=""
API_KEY=""
VERSION=""
VALUES_FILE="jellycloud-values.yaml"
ENV_NAME=""
MINIDEV=""         # internal: JellyCloud mini dev environment (helm value minidev)
NAMESPACES=""
SEAMLESS=0
RBAC_VERSION=""
SCHED_MODE=""
CLUSTER_NAME=""
CLUSTER_NAME_OPT=0
CLUSTER_LOCATION=""
GCP_PROJECT=""
# ClusterConfig settings that "" removes: *_SET=1 when given (option or answer). GAR_SRC: option | answer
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
VERBOSE=0        # helm commands that change the cluster run with --debug
IGNORE_CHECKS=0  # continue when a blocking pre-flight check fails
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
EXISTING_NS="" EXISTING_STATUS=""
EXISTING_CHART=""
PLATFORM_SOURCE=""
TMP_DIR=""
VCHART=""          # local chart that reads and merges values files (helm template, no cluster access)
OVR=()             # tolerations set by this run: helm --set-json arguments, written to the values file
WRITE_VALUES=0     # write the values file: tolerations given, accepted or generated again
NAMESPACED=""      # security.namespaced for helm: true | false | "" (the values file or the chart default)
# The credentials of the ClusterConfig before this run (upgrades): kept unless an option changes them
CUR_ROLE_ARN="" CUR_GAR_SA="" CUR_AKS_ID=""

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
  ok "$m"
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
  $0 [--api-key <key>] [--version <version>] [options]   install / upgrade the Operator
  $0 --uninstall [options]                               disconnect the cluster from JellyCloud

The installer checks the inputs and the cluster, then runs:
  helm upgrade --install $DEFAULT_RELEASE $SUPERVISOR_CHART --version <version> \\
    [-f <values file>] --set apiKey=<key> [--set env=<env>]
and, once the Operator has created the ClusterConfig, sets the given settings in it.
The JellyCloud Console (Add > Add Cluster) shows the command with your API key and the
current version.

Values file (Helm values, common.tolerations):
  -f, --values FILE         Helm values file (default: $VALUES_FILE). The installer writes it
                            when node taints keep the JellyCloud pods off and you accept the
                            tolerations it suggests (or pass --toleration). Use the same file with
                            plain helm (CI, GitOps). It never holds the API key.
                            File exists: interactive runs ask whether to use it as is or to check
                            the node taints and generate its tolerations again; -y uses it as is.
  --toleration SPEC         let the JellyCloud pods run on nodes with this taint. Repeat it for
                            several taints; they replace the tolerations of the values file
                            ('' clears them). SPEC: KEY[=VALUE][:EFFECT[:SECONDS]], for example
                              workload=database:NoSchedule    dedicated:NoExecute:3600

Operator (Helm chart):
  --version VERSION         Supervisor chart version, for example 0.43.1 (default: the latest)
  --api-key KEY             tenant API key (required). Asked (hidden) if missing: prefer that, as
                            command-line arguments end up in the shell history.

ClusterConfig (set after helm; a setting not given keeps its current value, '' removes it):
  --cluster-name NAME       cluster name in JellyCloud (default: the Operator's)
  --scheduling-mode MODE    cluster-wide default: allowed | forbidden

General options:
  --context NAME            kubectl context to use (default: current context). To use another
                            kubeconfig file, set KUBECONFIG.
  --platform NAME           eks (or aws) | gke (or gcp) | aks (or azure) | other
                            (default: detected from the nodes' providerID or labels)
  --cluster-location LOC    EKS region / GKE region or zone, for the cloud API calls (default: detected)
  --project ID              GKE: GCP project of the cluster (default: detected)
  --timeout SECONDS         how long to wait for helm, then for the ClusterConfig (default: $TIMEOUT)
  --skip-cloud-setup        ask nothing about the platform and make no cloud calls (EKS role check,
                            GKE setup)
  -y, --yes                 non-interactive: no questions, settings come from the options only
  --dry-run                 run the checks and write the values file (when needed), but change
                            nothing in the cluster or the cloud: the commands are only shown
  --ignore-checks           continue even if a blocking pre-flight check fails
  -v, --verbose             run the helm commands with --debug (the API key is hidden in the output)
  -h, --help                show this help

Access and policies:
  --namespaces A,B,...      selective mode: JellyCloud may manage only these namespaces.
                            Always pass the COMPLETE list, omitted namespaces lose access.
  --seamless                switch a cluster in selective mode back to cluster-wide access
  --rbac-version VERSION    version of the namespaced-rbac chart (default: Supervisor version)

EKS: pull images from Amazon ECR
  JellyCloud nodes pull from ECR in every namespace as the service account jelly/jelly-node.
  By default they use the cluster's existing IAM roles.
  --ecr-role-arn ARN        an existing IAM role instead (IRSA). It must trust jelly/jelly-node and
                            allow ECR reads; the installer checks that it exists. '' goes back to
                            the existing roles.
                            Interactive runs ask for it when the ClusterConfig has none.

GKE: pull images from Google Artifact Registry
  JellyCloud nodes pull as the service account jelly/jelly-node, through a GCP service account
  (Workload Identity). Without one they do not pull from Artifact Registry. Interactive runs ask
  for it when the ClusterConfig has none; an empty answer skips it.
  --gar-service-account SA  an existing GCP service account, name or email, with
                            roles/artifactregistry.reader (checked). If it is not bound to
                            jelly/jelly-node yet, the installer asks to bind it. '' removes it.
                            A replaced or removed service account keeps its roles; the installer
                            offers to remove its binding to jelly/jelly-node.
  --gar-project ID          project where it has roles/artifactregistry.reader (default: cluster project)

AKS: managed identity of the JellyCloud nodes
  By default they use the cluster's kubelet identity, from the node labels (the Operator sets it).
  When the nodes have none, interactive runs ask for one.
  --aks-client-id GUID      client ID of a managed identity, for the whole cluster.
                            '' removes the client ID from the ClusterConfig.

Exit codes:
  0 success                      4 prerequisites / pre-flight checks failed
  1 aborted or unexpected error  5 Operator install or configuration failed
  2 invalid or missing input     6 no ClusterConfig in time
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
# A JSON string, or null for "" (a merge patch removes the field)
json_or_null() {
  if [[ -z $1 ]]; then printf 'null'; return 0; fi
  printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"
}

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
  # --verbose: helm --debug. Its output has the values and the rendered Secret, so the key is hidden there.
  local debug=0
  if (( VERBOSE )) && [[ $1 == h ]]; then debug=1; set -- "$@" --debug; shown+=" --debug"; fi
  if (( DRY_RUN )); then
    printf '%s[dry-run]%s %s\n' "$C_Y" "$C_0" "$(mask "$shown")" >&2
    return 0
  fi
  printf '%s  + %s%s\n' "$C_D" "$(mask "$shown")" "$C_0" >&2
  if (( debug )); then
    "$@" 2>&1 | redact >&2
    return "${PIPESTATUS[0]}"
  fi
  "$@"
}

# Hide the API key in command output: the key as is and base64 encoded, and any apiKey / API_KEY value.
# awk reads the key from a private file, to keep it out of the process list and the environment.
redact() {
  local f="$TMP_DIR/redact.txt"
  if [[ ! -f $f ]]; then
    ( umask 077; { printf '%s\n' "$API_KEY"; printf '%s' "$API_KEY" | base64 | tr -d '\n'; echo; } >"$f" )
  fi
  awk -v f="$f" '
    BEGIN { getline k < f; getline b < f; close(f) }
    function hide(line, s,   i) {
      if (length(s) < 8) return line
      while ((i = index(line, s)) > 0) line = substr(line, 1, i - 1) "****" substr(line, i + length(s))
      return line
    }
    {
      line = $0
      if (match(line, /^[[:space:]]*"?(apiKey|API_KEY)"?:[[:space:]]*/) && RLENGTH < length(line)) {
        line = substr(line, 1, RLENGTH) "****"
      }
      print hide(hide(line, k), b)
    }'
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
# The tenant API key: --api-key, or a hidden prompt
read_api_key() {
  if [[ -z $API_KEY ]]; then
    (( YES )) && die "The API key is required: pass --api-key"
    tty_available || no_tty "Pass --api-key."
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

  [[ $VERSION == latest ]] && VERSION=""
  check_value --version "$VERSION" "$VERSION_RE" "expected a chart version such as 0.43.1, or latest"
  check_value --rbac-version "$RBAC_VERSION" "$VERSION_RE" "expected a chart version such as 0.43.1"
  check_value --env "$ENV_NAME" "$HELM_VALUE_RE" "letters, digits, '.', '_' and '-' only"
  check_value --minidev "$MINIDEV" "$HELM_VALUE_RE" "letters, digits, '.', '_' and '-' only"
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
    if confirm "Let the JellyCloud pods tolerate these taints (common.tolerations in $VALUES_FILE)?"; then
      OVR+=(--set-json "common.tolerations=$(taints_json)")
      TOL_SET=1 WRITE_VALUES=1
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

# On upgrade, keep the environment (env, minidev) of the installed release unless an option or the
# values file gives it: helm upgrade would otherwise reset it to the chart default.
keep_release_values() {
  local values v
  [[ -n $EXISTING_NS ]] || return 0
  values=$(h get values "$RELEASE" -n "$EXISTING_NS" -o json 2>/dev/null | tr -d '\n ' || true)
  if [[ -z $ENV_NAME ]] && ! rv_get "$TMP_DIR/file.txt" env >/dev/null; then
    v=$(printf '%s' "$values" | sed -n 's/.*[{,]"env":"\([^"]*\)".*/\1/p' | head -n 1)
    if [[ -n $v && $v =~ $HELM_VALUE_RE ]]; then ENV_NAME=$v; fi
  fi
  if [[ -z $MINIDEV ]]; then
    v=$(printf '%s' "$values" | sed -n 's/.*[{,]"minidev":"\([^"]*\)".*/\1/p' | head -n 1)
    if [[ -n $v && $v =~ $HELM_VALUE_RE ]]; then MINIDEV=$v; fi
  fi
  return 0
}

# --all: also a release in a pending state. Plain helm list hides it, for example while the Supervisor
# upgrades its own release, and the installer would take an upgrade for a new install.
find_existing_release() {
  local name=$1 out
  out=$(h list -A --all --filter "^${name}\$" -o json 2>/dev/null || true)
  EXISTING_NS=$(printf '%s' "$out" | sed -n 's/.*"namespace":"\([^"]*\)".*/\1/p' | head -n 1)
  EXISTING_CHART=$(printf '%s' "$out" | sed -n 's/.*"chart":"\([^"]*\)".*/\1/p' | head -n 1)
  EXISTING_STATUS=$(printf '%s' "$out" | sed -n 's/.*"status":"\([^"]*\)".*/\1/p' | head -n 1)
  # Uninstalled with --keep-history: not installed
  if [[ $EXISTING_STATUS == uninstalled ]]; then EXISTING_NS="" EXISTING_CHART="" EXISTING_STATUS=""; fi
  return 0
}

# The Supervisor upgrades its own release to the version of its environment: wait until that is done,
# or helm refuses the upgrade (another operation is in progress) and the values read now would be stale.
wait_release_settled() {
  [[ $EXISTING_STATUS == pending-* ]] || return 0
  log "The release $RELEASE is being changed ($EXISTING_STATUS), probably by the Supervisor: waiting (up to ${TIMEOUT}s)"
  local deadline=$((SECONDS + TIMEOUT))
  while [[ $EXISTING_STATUS == pending-* ]]; do
    (( SECONDS < deadline )) || fail "$E_TIMEOUT" "The release $RELEASE is still $EXISTING_STATUS after ${TIMEOUT}s.
    Check it with:  helm --kube-context $CONTEXT history $RELEASE -n $EXISTING_NS"
    sleep 5
    find_existing_release "$RELEASE"
  done
  ok "Release $RELEASE: $EXISTING_STATUS"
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
  # "# V <path> <json>" for each setting the values have, "# T key|operator|value|effect" for each toleration
  cat >"$VCHART/templates/read.yaml" <<'EOF'
# values
{{- range $p := list "apiKey" "env" "security.namespaced" "common.tolerations" }}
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

# Values file, then this run's tolerations on top
values_args() {
  [[ -f $VALUES_FILE ]] && printf '%s\n' -f "$VALUES_FILE"
  local a
  for a in ${OVR[@]+"${OVR[@]}"}; do printf '%s\n' "$a"; done
}

# Render the merged values (file + this run's tolerations) into merged.txt
merge_values() {
  local -a args=()
  local a
  while IFS= read -r a; do args+=("$a"); done < <(values_args)
  values_render read.yaml "$TMP_DIR/merged.txt" ${args[@]+"${args[@]}"}
}

# An existing values file: use it as is, or check the node taints and generate its tolerations again
read_values_file() {
  : >"$TMP_DIR/file.txt"
  if [[ -e $VALUES_FILE && ! -f $VALUES_FILE ]]; then fail "$E_INPUT" "$VALUES_FILE is not a file"; fi
  [[ -f $VALUES_FILE ]] || return 0
  values_render read.yaml "$TMP_DIR/file.txt" -f "$VALUES_FILE"
  if rv_get "$TMP_DIR/file.txt" apiKey >/dev/null; then
    warn "$VALUES_FILE contains apiKey. Keep the API key out of files (use --api-key or the prompt); the installer's key is used."
  fi
  local n
  n=$(grep -c '^# T ' "$TMP_DIR/file.txt" || true)
  if (( TOL_SET )); then
    log "Values file $VALUES_FILE found: --toleration replaces its tolerations"
    WRITE_VALUES=1
    return 0
  fi
  log "Values file $VALUES_FILE found ($n tolerations)"
  (( YES )) && { log "Using it as is (-y)"; return 0; }
  echo "  1) Use it as is"
  echo "  2) Check the node taints and generate its tolerations again"
  local choice
  ask_into choice "Number [1]: "
  case $choice in
    ""|1) log "Using $VALUES_FILE as is" ;;
    2) OVR+=(--set-json "common.tolerations=[]"); WRITE_VALUES=1
       log "The tolerations of $VALUES_FILE are generated again from the node taints" ;;
    *) fail "$E_INPUT" "Invalid choice" ;;
  esac
}

# The values (file, tolerations and the helm --set values) must pass the chart itself
# (its values.schema.json) before anything changes
check_values_with_chart() {
  local -a args=()
  local a err
  while IFS= read -r a; do args+=("$a"); done < <(values_args)
  if ! err=$(helm template "$RELEASE" "$CHART" --version "$VERSION" --namespace "$HELM_NS" \
      ${args[@]+"${args[@]}"} ${HELM_SETS[@]+"${HELM_SETS[@]}"} --set apiKey=placeholder 2>&1 >/dev/null); then
    fail "$E_INPUT" "The values do not pass the chart's checks:
$(printf '%s\n' "$err" | grep -v '^[[:space:]]*$' | head -n 8 | sed 's/^/      /')"
  fi
}

# The values file: what it had, with the tolerations of this run
write_values_file() {
  (( WRITE_VALUES )) || return 0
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
  (( DRY_RUN )) && sed 's/^/    /' "$out" >&2
  return 0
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
# The chart version must exist. Without --version: the latest (stable) chart, whose version is then
# used for every helm call of this run.
check_chart() {
  local out
  local -a pin=()
  [[ -n $VERSION ]] && pin=(--version "$VERSION")
  if ! out=$(helm show chart "$CHART" ${pin[@]+"${pin[@]}"} 2>&1); then
    fail "$E_PREREQ" "Cannot get the chart $CHART ${VERSION:-(latest)}. Check the version (JellyCloud Console)
    and that this machine reaches registry-1.docker.io.
$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | head -n 3 | sed 's/^/      /')"
  fi
  if [[ -z $VERSION ]]; then
    VERSION=$(printf '%s\n' "$out" | sed -n 's/^version:[[:space:]]*//p' | head -n 1)
    [[ $VERSION =~ $VERSION_RE ]] || fail "$E_PREREQ" "Cannot read the version of the latest chart $CHART"
    log "Supervisor chart: latest version $VERSION"
  fi
}

# Helm values that do not go to the values file: the environment and the access mode
HELM_SETS=()
helm_sets() {
  HELM_SETS=()
  [[ -n $ENV_NAME ]] && HELM_SETS+=(--set "env=$ENV_NAME")
  [[ -n $MINIDEV ]] && HELM_SETS+=(--set "minidev=$MINIDEV")
  [[ -n $NAMESPACED ]] && HELM_SETS+=(--set-json "security.namespaced=$NAMESPACED")
  return 0
}

# After a helm failure: the last lines of the newest Supervisor pod's log (its install job runs in the
# jelly namespace), or, when it never started (no node with room for it, for example), its state and
# its last event.
show_supervisor_pod() {
  local pod logs state event
  pod=$(k -n "$JELLY_NS" get pods -l app.kubernetes.io/name=jelly-supervisor \
    --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -n 1 || true)
  [[ -n $pod ]] || { warn "No Supervisor pod in namespace '$JELLY_NS'"; return 0; }
  logs=$(k -n "$JELLY_NS" logs "$pod" --tail=5 2>/dev/null | redact || true)
  if [[ -n $logs ]]; then
    warn "Last lines of the Supervisor log ($JELLY_NS/${pod#pod/}):"
    printf '%s\n' "$logs" | sed 's/^/    /' >&2
    return 0
  fi
  state=$(k -n "$JELLY_NS" get "$pod" -o jsonpath='{.status.phase}{" "}{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)
  state=${state% }
  event=$(k -n "$JELLY_NS" get events --field-selector "involvedObject.name=${pod#pod/}" \
    --sort-by=.lastTimestamp -o jsonpath='{range .items[-1:]}{.reason}{": "}{.message}{end}' 2>/dev/null || true)
  warn "The Supervisor pod $JELLY_NS/${pod#pod/} has no log yet. State: ${state:-unknown}${event:+
    Last event: $event}"
}

install_supervisor() {
  step "Installing the JellyCloud Operator"
  # The API key goes in a private values file to keep it out of the process list and the values file
  local key_file="$TMP_DIR/api-key.yaml"
  ( umask 077; printf 'apiKey: "%s"\n' "$(printf '%s' "$API_KEY" | sed 's/\\/\\\\/g; s/"/\\"/g')" >"$key_file" )
  local -a args=(upgrade --install "$RELEASE" "$CHART" --version "$VERSION" --namespace "$HELM_NS")
  [[ -f $VALUES_FILE ]] && args+=(--values "$VALUES_FILE")
  args+=(--values "$key_file" ${HELM_SETS[@]+"${HELM_SETS[@]}"} --wait --timeout "${TIMEOUT}s")

  if ! run h "${args[@]}"; then
    show_supervisor_pod
    die "helm install failed. Check the output above; you can safely rerun the installer."
  fi
  rm -f "$key_file"
  done_step "Operator release '$RELEASE' installed in namespace '$HELM_NS' (version $VERSION)"
}

# helm --wait has returned: wait only for the ClusterConfig to patch. On a new install the controller
# creates it once it starts.
wait_cluster_config() {
  (( DRY_RUN )) && return 0
  [[ -n $CC_PATCH ]] || return 0
  k get "$CC_KIND" "$CC_NAME" >/dev/null 2>&1 && return 0
  step "Waiting for the Operator to create the ClusterConfig (up to ${TIMEOUT}s)"
  local deadline=$((SECONDS + TIMEOUT))
  until k get "$CC_KIND" "$CC_NAME" >/dev/null 2>&1; do
    if (( SECONDS >= deadline )); then
      warn "No ClusterConfig after ${TIMEOUT}s. Pods in namespace '$JELLY_NS':"
      k -n "$JELLY_NS" get pods >&2 2>&1 || true
      fail "$E_TIMEOUT" "The Operator is installed, but the ClusterConfig settings were not set.
    Check the controller with:  kubectl -n $JELLY_NS logs deploy/jelly-controller
    Then rerun the installer (or rerun with a larger --timeout)."
    fi
    sleep 5
  done
  done_step "ClusterConfig created"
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

# ---------- ClusterConfig ----------
# The ClusterConfig before this run. A new install has none yet: the Operator creates it with its defaults.
read_cluster_config() {
  local out
  out=$(k get "$CC_KIND" "$CC_NAME" -o jsonpath='{.spec.credentials.aws.roleARN}{"|"}{.spec.credentials.gcp.serviceAccount}{"|"}{.spec.credentials.azure.clientID}' 2>/dev/null) || return 0
  IFS='|' read -r CUR_ROLE_ARN CUR_GAR_SA CUR_AKS_ID <<<"$out"
}

# One merge patch with the settings given (option or answer); "" removes a field. Nothing else is
# set: the Operator's defaults stay unless a setting was asked for.
CC_PATCH=""
CC_CHANGES=()
cluster_config_patch() {
  local global="" sched="" creds="" c=""
  CC_CHANGES=()
  if (( CLUSTER_NAME_OPT )); then
    global="\"clusterName\":$(json_or_null "$CLUSTER_NAME")"; CC_CHANGES+=("cluster name: $CLUSTER_NAME")
  fi
  if [[ -n $SCHED_MODE ]]; then
    sched="\"mode\":$(json_or_null "$SCHED_MODE")"; CC_CHANGES+=("scheduling mode: $SCHED_MODE")
  fi
  if (( ECR_SET )); then
    creds+="${creds:+,}\"aws\":{\"roleARN\":$(json_or_null "$ECR_ROLE_ARN")}"
    CC_CHANGES+=("ECR role: ${ECR_ROLE_ARN:-removed (the existing IAM roles)}")
  fi
  if (( GAR_SET )); then
    creds+="${creds:+,}\"gcp\":{\"serviceAccount\":$(json_or_null "$GAR_SA")}"
    CC_CHANGES+=("GCP service account: ${GAR_SA:-removed}")
  fi
  if (( AKS_SET )); then
    creds+="${creds:+,}\"azure\":{\"clientID\":$(json_or_null "$AKS_CLIENT_ID")}"
    CC_CHANGES+=("Azure client ID: ${AKS_CLIENT_ID:-removed}")
  fi
  [[ -n $global ]] && c+="${c:+,}\"global\":{$global}"
  [[ -n $sched ]] && c+="${c:+,}\"scheduling\":{$sched}"
  [[ -n $creds ]] && c+="${c:+,}\"credentials\":{$creds}"
  CC_PATCH=""
  [[ -n $c ]] && CC_PATCH="{\"spec\":{$c}}"
  return 0
}

configure_cluster_config() {
  [[ -n $CC_PATCH ]] || return 0
  step "Updating the ClusterConfig"
  run k patch "$CC_KIND" "$CC_NAME" --type merge -p "$CC_PATCH" >/dev/null \
    || fail "$E_INSTALL" "The ClusterConfig was not updated (see the error above). The Operator is installed:
    fix the setting and rerun the installer."
  local c
  for c in "${CC_CHANGES[@]}"; do done_step "ClusterConfig $c"; done
}

# ---------- settings ----------
# Asked in interactive runs when neither an option nor the ClusterConfig has them
resolve_settings() {
  case $PLATFORM in
    eks) resolve_eks ;;
    gke) resolve_gke ;;
    aks) resolve_aks ;;
  esac
  if (( TOL_SET )); then OVR+=(--set-json "common.tolerations=$(tolerations_json)"); WRITE_VALUES=1; fi
  if [[ -n $NAMESPACES ]]; then NAMESPACED=true
  elif (( SEAMLESS )); then NAMESPACED=false; fi
  helm_sets
  cluster_config_patch
  merge_values
}

# ---------- EKS: Amazon ECR ----------
# vnode creates the image pull secrets for ECR images itself, in every namespace: it calls
# ecr:GetAuthorizationToken with the AWS credentials of the jelly/jelly-node service account.
# With a dedicated IAM role (ClusterConfig spec.credentials.aws.roleARN), the controller annotates
# jelly-node with it (IRSA) and restarts the JellyCloud node pods. The role must already exist: the
# installer only reads it (aws iam get-role), it creates and changes nothing in IAM.
resolve_eks() {
  if (( ECR_SET )); then
    [[ -z $ECR_ROLE_ARN ]] && return 0
    check_ecr_role || fail "$E_INPUT" "IAM role $ECR_ROLE_ARN not found. Create it first, or pass another role (--ecr-role-arn)."
    return 0
  fi
  if [[ -n $CUR_ROLE_ARN ]]; then
    log "Amazon ECR: keeping the dedicated IAM role $CUR_ROLE_ARN (--ecr-role-arn changes it)"
    return 0
  fi
  if (( YES || SKIP_CLOUD )); then
    log "Amazon ECR: JellyCloud nodes use the existing IAM roles (pass --ecr-role-arn for a dedicated role)"
    return 0
  fi
  echo
  echo "JellyCloud nodes pull private images from Amazon ECR as the service account $JELLY_NS/$NODE_KSA."
  echo "They use the cluster's existing IAM roles, or a dedicated IAM role that trusts"
  echo "system:serviceaccount:$JELLY_NS:$NODE_KSA and allows ECR reads (AmazonEC2ContainerRegistryReadOnly)."
  while :; do
    ask_into ECR_ROLE_ARN "Dedicated IAM role ARN (empty: use the existing roles): "
    [[ -n $ECR_ROLE_ARN ]] || { log "Amazon ECR: JellyCloud nodes use the existing IAM roles"; return 0; }
    if [[ ! $ECR_ROLE_ARN =~ $ROLE_ARN_RE ]]; then
      warn "Invalid IAM role ARN '$ECR_ROLE_ARN' (expected arn:aws:iam::<account>:role/<name>)"
      continue
    fi
    check_ecr_role && break
    warn "IAM role $ECR_ROLE_ARN not found. Enter an existing role, or leave it empty."
  done
  ECR_SET=1
}

# Read-only checks of the role (aws iam get-role). Returns 1 only when the role does not exist.
# Skipped without the aws CLI, with --skip-cloud-setup, or when the AWS login is for another account.
# The trust policy must allow system:serviceaccount:jelly:jelly-node through this cluster's OIDC provider.
check_ecr_role() {
  local account=${ECR_ROLE_ARN#*:iam::} name=${ECR_ROLE_ARN##*/} me out issuer
  account=${account%%:*}
  if (( SKIP_CLOUD )); then log "Amazon ECR: the role is not checked (--skip-cloud-setup)"; return 0; fi
  if ! have aws; then warn "aws CLI not found: the role $ECR_ROLE_ARN is not checked"; return 0; fi
  me=$(aws sts get-caller-identity --query Account --output text 2>/dev/null || true)
  if [[ $me != "$account" ]]; then
    warn "The role $ECR_ROLE_ARN is not checked: your AWS login is ${me:+for account $me, }not for account $account"
    return 0
  fi
  if ! out=$(aws iam get-role --role-name "$name" --query Role.AssumeRolePolicyDocument --output json 2>&1); then
    [[ $out == *NoSuchEntity* ]] && return 1
    warn "Could not check the role $ECR_ROLE_ARN: $(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | head -n 1)"
    return 0
  fi
  case $out in
    *"system:serviceaccount:$JELLY_NS:$NODE_KSA"*|*"system:serviceaccount:$JELLY_NS:*"*|*"system:serviceaccount:*"*) ;;
    *) warn "The trust policy of $name does not allow system:serviceaccount:$JELLY_NS:$NODE_KSA:
    JellyCloud nodes cannot use the role until it does. See $DOCS/supported-platforms" ;;
  esac
  if [[ -n $CLUSTER_NAME && -n $CLUSTER_LOCATION ]]; then
    issuer=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$CLUSTER_LOCATION" \
      --query cluster.identity.oidc.issuer --output text 2>/dev/null || true)
    issuer=${issuer#https://}
    if [[ $issuer == oidc.* && $out != *"$issuer"* ]]; then
      warn "The trust policy of $name does not trust this cluster's OIDC provider ($issuer)"
    fi
  fi
  ok "Amazon ECR: role $name found"
  return 0
}

# ---------- AKS: managed identities ----------
# The Operator sets spec.credentials.azure.clientID to the kubelet identity, from the node label
# kubernetes.azure.com/kubelet-identity-client-id, when it creates the ClusterConfig. When no node has
# that label, the installer asks for a client ID; with az logged in, it can list the managed identities
# of the nodes' resource group to choose from. '' removes it.
readonly AKS_KUBELET_LABEL='kubernetes\.azure\.com/kubelet-identity-client-id'
resolve_aks() {
  (( AKS_SET )) && return 0
  if [[ -n $CUR_AKS_ID ]]; then
    log "Azure: keeping the managed identity $CUR_AKS_ID (--aks-client-id changes it)"
    return 0
  fi
  local kubelet
  kubelet=$(k get nodes -o jsonpath="{.items[*].metadata.labels.$AKS_KUBELET_LABEL}" 2>/dev/null | awk '{print $1}' || true)
  if [[ -n $kubelet ]]; then
    log "Azure: JellyCloud nodes use the kubelet identity $kubelet (from the node labels)"
    return 0
  fi
  if (( YES || SKIP_CLOUD )); then
    warn "Azure: no node has a kubelet identity label. Pass --aks-client-id to set the managed identity of the JellyCloud nodes."
    return 0
  fi
  echo
  echo "No node has a kubelet identity label (kubernetes.azure.com/kubelet-identity-client-id)."
  echo "Enter the client ID of the managed identity the JellyCloud nodes should use. It is in the Azure"
  echo "Portal under Managed Identities > (identity) > Overview (not the Object ID)."
  aks_list_identities
  while :; do
    ask_into AKS_CLIENT_ID "Managed identity client ID${AKS_IDS:+ or number} (empty: skip): "
    [[ -n $AKS_CLIENT_ID ]] || { log "Azure: no managed identity set"; return 0; }
    if [[ -n $AKS_IDS && $AKS_CLIENT_ID =~ ^[0-9]+$ ]]; then
      AKS_CLIENT_ID=$(printf '%s\n' "$AKS_IDS" | sed -n "${AKS_CLIENT_ID}p" | cut -f2)
    fi
    [[ $AKS_CLIENT_ID =~ $GUID_RE ]] && break
    warn "Not a client ID (a GUID)${AKS_IDS:+ or a number from the list}"
  done
  AKS_SET=1
}

# With az logged in, offer the managed identities of the nodes' resource group (MC_..., from the
# nodes' providerID azure:///subscriptions/<id>/resourceGroups/<group>/...). AKS_IDS: "name<TAB>clientId" lines.
AKS_IDS=""
aks_list_identities() {
  local pid sub group list i=0 name id
  have az || return 0
  pid=$(k get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null || true)
  [[ $pid =~ /subscriptions/([^/]+)/[Rr]esource[Gg]roups/([^/]+)/ ]] || return 0
  sub=${BASH_REMATCH[1]} group=${BASH_REMATCH[2]}
  az account show --subscription "$sub" >/dev/null 2>&1 || return 0
  confirm "List the managed identities of resource group $group to choose from?" || return 0
  list=$(az identity list --subscription "$sub" --resource-group "$group" \
    --query '[].[name, clientId]' --output tsv 2>/dev/null || true)
  if [[ -z $list ]]; then warn "No managed identities found in resource group $group"; return 0; fi
  AKS_IDS=$list
  while IFS=$'\t' read -r name id; do
    i=$((i + 1))
    printf '  %d) %s  %s\n' "$i" "$id" "$name"
  done <<<"$list"
}

# ---------- GKE: Artifact Registry ----------
# The user creates the GCP service account and grants it roles/artifactregistry.reader; the installer
# only checks that. Its binding to jelly/jelly-node (Workload Identity) is checked too, and made when it
# is missing and the user agrees. Then the service account is set in the ClusterConfig. Without a service
# account nothing is set up: JellyCloud nodes do not pull from Artifact Registry.
# GAR_OLD is the one the cluster uses now, whose binding may need removing.
GAR_OLD=""
resolve_gke() {
  GAR_OLD=$CUR_GAR_SA
  if (( GAR_SET )); then
    :
  elif [[ -n $CUR_GAR_SA ]]; then
    log "Artifact Registry: keeping the service account $CUR_GAR_SA (--gar-service-account changes it)"
    return 0
  elif (( YES || SKIP_CLOUD )); then
    log "Artifact Registry: not set up (pass --gar-service-account to pull images from it)"
    return 0
  else
    echo
    echo "JellyCloud nodes pull from Artifact Registry as the service account $JELLY_NS/$NODE_KSA, through a GCP"
    echo "service account (Workload Identity). Create one and grant it read access first:"
    echo "  gcloud projects add-iam-policy-binding ${GAR_PROJECT:-$GCP_PROJECT} \\"
    echo "    --member=\"serviceAccount:<gcp-service-account-email>\" --role=\"roles/artifactregistry.reader\""
    ask_into GAR_SA "GCP service account, name or email (empty: no Artifact Registry pulls): "
    if [[ -z $GAR_SA ]]; then log "Artifact Registry: not set up"; return 0; fi
    check_value "service account" "$GAR_SA" "$GCP_SA_RE" "a service account name or email"
    GAR_SET=1 GAR_SRC=answer
  fi
  if [[ -n $GAR_SA && $GAR_SA != *@* ]]; then GAR_SA="${GAR_SA}@${GCP_PROJECT}.iam.gserviceaccount.com"; fi
  return 0
}

# The commands the user runs, or the installer runs for them (the binding), for the messages
gar_reader_cmd() {
  printf 'gcloud projects add-iam-policy-binding %s \\\n      --member="serviceAccount:%s" --role="roles/artifactregistry.reader"' \
    "$GAR_PROJECT" "$GAR_SA"
}
gar_bind_cmd() {
  printf 'gcloud iam service-accounts add-iam-policy-binding %s --project=%s \\\n      --role=roles/iam.workloadIdentityUser --member="%s"' \
    "$GAR_SA" "$GAR_SA_PROJECT" "$GAR_MEMBER"
}

# The IAM policy of a project or a service account as "role,member" lines
iam_bindings() {
  gcloud "$@" --flatten='bindings[].members' --format='csv[no-heading](bindings.role,bindings.members)' 2>&1
}

# Read-only checks before the summary, so that nothing is installed when the setup cannot be right:
#   1. the service account exists                       (missing: stop)
#   2. it has roles/artifactregistry.reader on the project (missing: stop, with the command to run)
#   3. it is bound to jelly/jelly-node                   (missing: ask to bind it after the confirmation)
# Without a working gcloud (not installed, not logged in, no access) the checks are skipped with a message.
GAR_POOL="" GAR_MEMBER="" GAR_SA_PROJECT="" GAR_BIND=0 GAR_CHECKED=0
check_gke_gar() {
  [[ -n $GAR_SRC ]] || return 0
  [[ -n $GAR_SA || ( -n $GAR_OLD && $GAR_OLD != "$GAR_SA" ) ]] || return 0
  GAR_PROJECT=${GAR_PROJECT:-$GCP_PROJECT}
  GAR_SA_PROJECT=${GAR_SA#*@}; GAR_SA_PROJECT=${GAR_SA_PROJECT%%.*}
  GAR_POOL=$GCP_PROJECT.svc.id.goog
  GAR_MEMBER="serviceAccount:${GAR_POOL}[${JELLY_NS}/${NODE_KSA}]"
  local out
  if (( SKIP_CLOUD )); then
    log "Artifact Registry: ${GAR_SA:-$GAR_OLD} is not checked (--skip-cloud-setup)"
    return 0
  fi
  if ! have gcloud || ! gcloud auth print-access-token >/dev/null 2>&1; then
    gar_not_checked "gcloud is not installed or not logged in"
    return 0
  fi
  export CLOUDSDK_CORE_DISABLE_PROMPTS=1
  out=$(gcloud container clusters describe "$CLUSTER_NAME" --location "$CLUSTER_LOCATION" \
    --project "$GCP_PROJECT" --format='value(workloadIdentityConfig.workloadPool)' 2>/dev/null || true)
  if [[ -n $out ]]; then
    GAR_POOL=$out GAR_MEMBER="serviceAccount:${out}[${JELLY_NS}/${NODE_KSA}]"
  elif [[ -n $GAR_SA ]]; then
    warn "Workload Identity does not appear to be enabled on cluster $CLUSTER_NAME. Enable it with:
    gcloud container clusters update $CLUSTER_NAME --location $CLUSTER_LOCATION --project $GCP_PROJECT --workload-pool=$GCP_PROJECT.svc.id.goog"
    confirm "Continue anyway?" || fail "$E_ABORT" "Aborted"
  fi
  GAR_CHECKED=1
  [[ -n $GAR_SA ]] || return 0

  # 1. exists
  if ! out=$(gcloud iam service-accounts describe "$GAR_SA" --project "$GAR_SA_PROJECT" --format='value(email)' 2>&1); then
    [[ $out == *NOT_FOUND* ]] && fail "$E_INPUT" "Service account $GAR_SA not found. Create it first, or pass another one."
    gar_not_checked "$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | head -n 1)"
    return 0
  fi
  # 2. roles/artifactregistry.reader on the project
  if ! out=$(iam_bindings projects get-iam-policy "$GAR_PROJECT"); then
    gar_not_checked "$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | head -n 1)"
    return 0
  fi
  if ! printf '%s\n' "$out" | grep -qFx "roles/artifactregistry.reader,serviceAccount:$GAR_SA"; then
    fail "$E_INPUT" "$GAR_SA does not have roles/artifactregistry.reader on project $GAR_PROJECT. Grant it:
      $(gar_reader_cmd)
    Registries in another project: pass --gar-project <project>."
  fi
  ok "Artifact Registry: $GAR_SA has roles/artifactregistry.reader on project $GAR_PROJECT"
  # 3. bound to jelly/jelly-node
  out=$(iam_bindings iam service-accounts get-iam-policy "$GAR_SA" --project "$GAR_SA_PROJECT" || true)
  if printf '%s\n' "$out" | grep -qFx "roles/iam.workloadIdentityUser,$GAR_MEMBER"; then
    ok "Artifact Registry: $GAR_SA is bound to $JELLY_NS/$NODE_KSA"
    return 0
  fi
  echo
  echo "$GAR_SA is not bound to $JELLY_NS/$NODE_KSA yet. The installer can run:"
  echo "    $(gar_bind_cmd)"
  if confirm "Run it (after the summary)?"; then
    GAR_BIND=1
  else
    warn "JellyCloud nodes cannot pull from Artifact Registry until $GAR_SA is bound to $JELLY_NS/$NODE_KSA. Run:
      $(gar_bind_cmd)"
  fi
}

gar_not_checked() {
  warn "The service account ${GAR_SA:-$GAR_OLD} cannot be checked ($1).
    Make sure it has roles/artifactregistry.reader and is bound to $JELLY_NS/$NODE_KSA:
      $(gar_reader_cmd)
      $(gar_bind_cmd)"
}

# After the confirmation, before helm: the binding the user agreed to, and the removal of the previous
# service account's binding (it keeps its roles: it may serve others).
setup_gke_gar() {
  (( GAR_CHECKED )) || return 0
  [[ -n $GAR_OLD && $GAR_OLD != "$GAR_SA" ]] && remove_old_gar_binding "$GAR_MEMBER"
  (( GAR_BIND )) || return 0
  step "GKE: Artifact Registry access for JellyCloud nodes"
  run gcloud iam service-accounts add-iam-policy-binding "$GAR_SA" --project "$GAR_SA_PROJECT" \
    --role roles/iam.workloadIdentityUser --member "$GAR_MEMBER" --condition=None --quiet >/dev/null \
    || die "Could not bind $GAR_SA to the Kubernetes service account $JELLY_NS/$NODE_KSA"
  done_step "Artifact Registry pulls via Workload Identity: $GAR_SA bound to $JELLY_NS/$NODE_KSA"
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
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --api-key) need_arg "$@"; API_KEY=$2; shift 2 ;;
      --version) need_arg "$@"; VERSION=$2; shift 2 ;;
      -f|--values) need_arg "$@"; VALUES_FILE=$2; shift 2 ;;
      --toleration) need_value "$@"; TOL_SPECS+=("$2"); TOL_SET=1; shift 2 ;;
      --env) need_arg "$@"; ENV_NAME=$2; shift 2 ;;
      --minidev) need_arg "$@"; MINIDEV=$2; shift 2 ;;
      --context) need_arg "$@"; CONTEXT=$2; shift 2 ;;
      --platform) need_arg "$@"; PLATFORM=$(lc "$2"); PLATFORM_SOURCE="--platform"; shift 2 ;;
      --cluster-name) need_arg "$@"; CLUSTER_NAME=$2; CLUSTER_NAME_OPT=1; shift 2 ;;
      --cluster-location) need_arg "$@"; CLUSTER_LOCATION=$2; shift 2 ;;
      --project) need_arg "$@"; GCP_PROJECT=$2; shift 2 ;;
      --namespaces) need_arg "$@"; NAMESPACES=$2; shift 2 ;;
      --seamless) SEAMLESS=1; shift ;;
      --rbac-version) need_arg "$@"; RBAC_VERSION=$2; shift 2 ;;
      --scheduling-mode) need_arg "$@"; SCHED_MODE=$2; shift 2 ;;
      --ecr-role-arn) need_value "$@"; ECR_ROLE_ARN=$2; ECR_SET=1; ECR_OPTS+=" $1"; shift 2 ;;
      --gar-service-account) need_value "$@"; GAR_SA=$2; GAR_SET=1; GAR_SRC=option; GAR_OPTS+=" $1"; shift 2 ;;
      --gar-project) need_arg "$@"; GAR_PROJECT=$2; GAR_OPTS+=" $1"; shift 2 ;;
      --aks-client-id) need_value "$@"; AKS_CLIENT_ID=$2; AKS_SET=1; AKS_OPTS+=" $1"; shift 2 ;;
      --skip-cloud-setup) SKIP_CLOUD=1; shift ;;
      --timeout) need_arg "$@"; TIMEOUT=$2; shift 2 ;;
      --uninstall) ACTION=uninstall; shift ;;
      -y|--yes) YES=1; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      -v|--verbose) VERBOSE=1; shift ;;
      --ignore-checks) IGNORE_CHECKS=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "Unknown argument: $1" ;;
    esac
  done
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

  # 1. Platform, the options that depend on it, and the settings still missing
  EXIT_CODE=$E_INPUT
  [[ -n $PLATFORM ]] || detect_platform
  detect_cluster_identity
  require_gke_identity
  check_value "cluster name" "$CLUSTER_NAME" "$NAME_RE" "pass a valid --cluster-name"
  check_unsupported_modes
  validate_platform_options

  # Existing installation: reuse its namespace, environment and selective mode.
  # A new install goes to the namespace of the context (default: default).
  find_existing_release "$RELEASE"
  wait_release_settled
  if [[ -n $EXISTING_NS ]]; then
    HELM_NS=$EXISTING_NS
  else
    HELM_NS=$(kubectl config view --context "$CONTEXT" --minify -o jsonpath='{..namespace}' 2>/dev/null || true)
    HELM_NS=${HELM_NS:-default}
  fi
  values_chart_init
  read_values_file
  keep_release_values
  if [[ -z $NAMESPACES && $SEAMLESS == 0 && -n $EXISTING_NS ]] \
      && [[ $(rv_get "$TMP_DIR/file.txt" security.namespaced || true) != false ]] \
      && h get values "$RELEASE" -n "$EXISTING_NS" -o json 2>/dev/null | tr -d '\n ' | grep -q '"namespaced":true'; then
    NAMESPACES=$(h get values "$RBAC_RELEASE" -n "$JELLY_NS" -o json 2>/dev/null \
      | tr -d '\n ' | sed -n 's/.*"namespaces":\[\([^]]*\)\].*/\1/p' | tr -d '"' || true)
    [[ -n $NAMESPACES ]] || die "The cluster runs in selective mode. Pass the namespaces with --namespaces (or --seamless)."
    log "The cluster runs in selective mode, keeping access to: $NAMESPACES"
  fi
  [[ -z $NAMESPACES ]] || check_namespaces_exist "--namespaces" "$NAMESPACES"
  read_cluster_config
  resolve_settings
  EXIT_CODE=$E_CLOUD
  [[ $PLATFORM == gke ]] && check_gke_gar

  # 2. Pre-flight checks, with the tolerations for the node taints
  EXIT_CODE=$E_PREREQ
  preflight_checks
  EXIT_CODE=$E_INPUT
  check_values_with_chart

  local v c
  step "Summary"
  log "Context:       $CONTEXT"
  log "Platform:      $PLATFORM ($PLATFORM_SOURCE)${CLUSTER_NAME:+, cluster $CLUSTER_NAME}${CLUSTER_LOCATION:+, $CLUSTER_LOCATION}${GCP_PROJECT:+, project $GCP_PROJECT}"
  log "Kubernetes:    $K8S_VERSION"
  log "Release:       $RELEASE in namespace $HELM_NS ($CHART $VERSION)"
  if [[ -n $EXISTING_NS ]]; then
    log "Action:        upgrade (installed: $EXISTING_CHART)"
  else
    log "Action:        install"
  fi
  if [[ -n $NAMESPACES ]]; then log "Access mode:   selective ($NAMESPACES)"; else log "Access mode:   seamless (all namespaces)"; fi
  v=$(grep -c '^# T ' "$TMP_DIR/merged.txt" || true)
  if (( WRITE_VALUES )); then log "Values file:   $VALUES_FILE (written: $v tolerations)"
  elif [[ -f $VALUES_FILE ]]; then log "Values file:   $VALUES_FILE (as is: $v tolerations)"
  else log "Values file:   none (no tolerations needed)"; fi
  [[ $PLATFORM == gke && -n $GAR_OLD && $GAR_OLD != "$GAR_SA" && -n $GAR_SRC ]] && log "               (replaces $GAR_OLD)"
  (( DRY_RUN )) && warn "Dry run: only the values file is written (when needed), the cluster and the cloud are not changed"
  confirm "Continue?" || fail "$E_ABORT" "Aborted"

  write_values_file

  # 3. Platform setup (GKE), before helm: a failure leaves no Operator half configured
  EXIT_CODE=$E_CLOUD
  [[ $PLATFORM == gke ]] && setup_gke_gar

  # 4. helm --wait, then the ClusterConfig settings
  EXIT_CODE=$E_INSTALL
  install_supervisor
  wait_cluster_config
  configure_selective_mode
  configure_cluster_config

  step "Done"
  if (( DRY_RUN )); then
    ok "Dry run complete: nothing was changed in the cluster or the cloud"
    return 0
  fi
  cat <<EOF
The cluster is connected to JellyCloud. Next, connect instances or Node Pools in the JellyCloud
Console, then deploy your workloads as usual.

  Docs: $DOCS/configuration/cluster-setup
EOF
}

main "$@"
