#!/usr/bin/env bash
# End-to-end test of install.sh on a real EKS, GKE or AKS cluster.
#
# Helm changes the cluster only three times:
#   1. Input checks: options the installer refuses (exit code 2). Nothing changes.
#   2. Clean install: install.sh --uninstall (helm uninstall jellycloud), the ClusterConfig is deleted
#      when it is left behind, then one installer run with a values file and the ClusterConfig options.
#      Checks the release, the pods, the Operator's ClusterConfig and the settings set after helm.
#   3. Upgrade: one installer run without options, with an edited values file. Checks that the values
#      file is applied as is and the ClusterConfig settings are kept, also a change made with kubectl.
#   4. Dry runs (--dry-run): the options, the platform (detected, --platform, its alias, other), ''
#      to clear a setting, and the values file the installer writes. Nothing changes in the cluster.
# At the end the ClusterConfig is set back to what it was before the test.
#
# The clean install keeps the environment, the selective-mode namespaces and the tolerations of the
# installed release. Its other values are not carried over (the test lists them). A new install goes to
# the namespace of the context (default: default), so the release may move from another namespace.
# Each run uses values files in a temporary folder; jellycloud-values.yaml in the current folder is not touched.
#
# Usage:
#   test/e2e-install.sh [--version <version>] [options]
#
# The test asks for the tenant API key at the start (hidden input), unless --api-key gives it. It passes the
# key to every installer run with --api-key, and never prints it.
#
# Options:
#   --api-key KEY          tenant API key (default: asked). Command-line arguments end up in the shell history.
#   --version V            Supervisor Helm chart version (default: the latest)
#   --context NAME         kubectl context (default: current)
#   --env NAME             JellyCloud environment (default: the release's, else prod)
#   --minidev NAME         JellyCloud mini dev environment (default: the release's, else none)
#   --installer PATH       installer to test (default: ../install.sh next to this script)
#   --ecr-role-arn ARN     EKS: role set during the test (default: a role that does not exist)
#   --gar-service-account EMAIL
#                          GKE: service account set during the test (default: one that does not exist,
#                          jellycloud-e2e-test@<project>.iam.gserviceaccount.com)
#   --gke-cloud-setup      GKE: let the installer make its gcloud calls: check the service account
#                          (it must exist and have roles/artifactregistry.reader: pass
#                          --gar-service-account) and bind it to jelly/jelly-node when it is not.
#                          Default: the runs pass --skip-cloud-setup, so nothing is read or changed in GCP.
#   --project ID           GKE: project of the cluster, when the context is not gke_<project>_<location>_<name>
#   --cluster-location LOC GKE: region or zone of the cluster, same case
#   --aks-client-id GUID   AKS: client ID set during the test (default: an identity that does not exist)
#   --expect-cluster-name N  cluster name the Operator should detect (default: only checks it is set)
#   --timeout S            installer timeout (default: 600)
#   -y                     do not ask for confirmation
#
# Exit code: 0 when every check passed, 1 otherwise. Logs stay in the folder printed at the end.
# Needs: bash, kubectl, helm (and gcloud with --gke-cloud-setup).

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
INSTALLER="$HERE/../install.sh"
VERSION="" API_KEY="" CTX="" ENV_NAME="" MINIDEV="" ROLE_ARN="" CLIENT_ID="" GAR_SA="" EXPECT_NAME="" TIMEOUT=600 YES=0
GKE_CLOUD=0 GCP_PROJECT="" LOCATION=""
CC="clusterconfig.controller.jellycloud.io/cluster-config"
TOL_KEY="jellycloud-e2e"

while [[ $# -gt 0 ]]; do
  case $1 in
    --version) VERSION=$2; shift 2 ;;
    --api-key) API_KEY=$2; shift 2 ;;
    --context) CTX=$2; shift 2 ;;
    --env) ENV_NAME=$2; shift 2 ;;
    --minidev) MINIDEV=$2; shift 2 ;;
    --installer) INSTALLER=$2; shift 2 ;;
    --ecr-role-arn) ROLE_ARN=$2; shift 2 ;;
    --aks-client-id) CLIENT_ID=$2; shift 2 ;;
    --gar-service-account) GAR_SA=$2; shift 2 ;;
    --gke-cloud-setup) GKE_CLOUD=1; shift ;;
    --project) GCP_PROJECT=$2; shift 2 ;;
    --cluster-location) LOCATION=$2; shift 2 ;;
    --expect-cluster-name) EXPECT_NAME=$2; shift 2 ;;
    --timeout) TIMEOUT=$2; shift 2 ;;
    -y) YES=1; shift ;;
    -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
VERSION_OPTS=()
[[ -n $VERSION ]] && VERSION_OPTS=(--version "$VERSION")
if [[ -z $API_KEY ]]; then
  [[ -t 0 ]] || { echo "Pass --api-key (no terminal to ask for it)" >&2; exit 2; }
  read -rs -p "Tenant API key (hidden): " API_KEY; echo
  [[ -n $API_KEY ]] || { echo "The API key is required" >&2; exit 2; }
fi
[[ -f $INSTALLER ]] || { echo "Installer not found: $INSTALLER" >&2; exit 2; }
CTX=${CTX:-$(kubectl config current-context)}

k() { kubectl --context "$CTX" "$@"; }
h() { helm --kube-context "$CTX" "$@"; }

# ---------- output and checks ----------
PASSED=0 FAILED=0 FAILURES=() CASE=""
if [[ -t 1 ]]; then G=$'\033[32m' R=$'\033[31m' B=$'\033[1;34m' Z=$'\033[0m'; else G="" R="" B="" Z=""; fi
part() { printf '\n%s# %s%s\n' "$B" "$*" "$Z"; }
section() { printf '\n%s## %s%s\n' "$B" "$*" "$Z"; }
pass() { PASSED=$((PASSED + 1)); printf '  %sPASS%s %s\n' "$G" "$Z" "$1"; }
fail() { FAILED=$((FAILED + 1)); FAILURES+=("$CASE: $1"); printf '  %sFAIL%s %s\n' "$R" "$Z" "$1"; }
# expect DESCRIPTION ACTUAL EXPECTED
expect() { if [[ $2 == "$3" ]]; then pass "$1 = '${3}'"; else fail "$1: got '$2', expected '$3'"; fi; }
expect_set() { if [[ -n $2 ]]; then pass "$1 is set ('$2')"; else fail "$1 is empty"; fi; }
expect_rc() {
  if [[ $RC == "$1" ]]; then pass "exit code $1"
  else fail "exit code $RC, expected $1 (log: $LOG)"; tail -n 5 "$LOG" | sed 's/^/        /'; fi
}
expect_log() { if grep -qF -- "$1" "$LOG"; then pass "output has: $1"; else fail "output lacks: $1 (log: $LOG)"; fi; }
expect_no_log() { if grep -qF -- "$1" "$LOG"; then fail "output has: $1 (log: $LOG)"; else pass "output lacks: $1"; fi; }
expect_file() { if [[ -f $1 ]]; then pass "values file written"; else fail "values file not written ($1)"; fi; }
expect_no_file() { if [[ -f $1 ]]; then fail "values file written ($1)"; else pass "no values file written"; fi; }

# eventually DESCRIPTION EXPECTED COMMAND...: the controller reconciles in the background, so retry for 60s
eventually() {
  local what=$1 want=$2 got
  shift 2
  for _ in $(seq 1 12); do
    got=$("$@")
    [[ $got == "$want" ]] && break
    sleep 5
  done
  expect "$what" "$got" "$want"
}

# ---------- state readers ----------
cc() { k get "$CC" -o "jsonpath={$1}" 2>/dev/null; }
# The controller's Ready condition, for the current generation of the spec
cc_ready() {
  local gen obs st
  IFS='|' read -r gen obs st < <(k get "$CC" -o 'jsonpath={.metadata.generation}{"|"}{.status.conditions[?(@.type=="Ready")].observedGeneration}{"|"}{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  if [[ -n $gen && $gen == "$obs" ]]; then printf '%s' "$st"; else printf 'not observed'; fi
}
release_field() { h list -A --all --filter '^jellycloud$' -o json 2>/dev/null | sed -n "s/.*\"$1\":\"\\{0,1\\}\\([^\",]*\\).*/\\1/p" | head -n 1; }
release_ns() { release_field namespace; }
checksum() {
  [[ -f $1 ]] || return 0
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
pods_tolerating() {
  k -n jelly get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.tolerations[*].key}{"\n"}{end}' 2>/dev/null \
    | grep -c " .*$TOL_KEY" || true
}
# Pods of Deployments and DaemonSets that are not running and ready. Job pods (the Supervisor's CronJob)
# are left out: a failed run of it does not stop the modules.
pods_not_running() {
  k -n jelly get pods -o jsonpath='{range .items[*]}{.metadata.ownerReferences[0].kind}{" "}{.status.phase}{" "}{.status.containerStatuses[*].ready}{"\n"}{end}' 2>/dev/null \
    | awk '$1 != "Job" && ($2 != "Running" || / false/)' | wc -l | tr -d ' '
}

# A values file read by helm, with a small local chart (no yq / jq needed). From a file, or - for stdin:
#   fv FILE PATH   one value ("<missing>" when the key is not there; lists and maps as JSON)
#   fv_dump FILE   all values but apiKey, as YAML
#   fv_extra FILE  the keys the clean install does not carry over
reader() { helm template e2e "$W/reader" -f "$1" "${@:2}" 2>/dev/null; }
fv() { reader "$1" --set-string "__path=$2" --show-only templates/get.yaml | sed -n 's/^# = //p'; }
fv_dump() { reader "$1" --set __dump=true --show-only templates/dump.yaml | sed '/^---$/d; /^# Source:/d'; }
fv_extra() { reader "$1" --set __extra=true --show-only templates/extra.yaml | sed -n 's/^# extra = //p'; }

# Run a command with its output in a log: run_logged NAME COMMAND... Sets RC and LOG.
STEP=0
run_logged() {
  local name=$1; shift
  STEP=$((STEP + 1))
  LOG="$W/$(printf '%02d' "$STEP")-$name.log"
  "$@" >"$LOG" 2>&1 </dev/null
  RC=$?
  LOGS+=("$LOG")
}
# expect_no_changes DESCRIPTION FIRST: no installer run since log number FIRST ran a command that changes
# something (helm, kubectl or gcloud: the installer prints them as "+ <command>")
LOGS=()
expect_no_changes() {
  local f found=""
  for f in "${LOGS[@]:$2}"; do grep -qE '\+ (helm|kubectl|gcloud) ' "$f" && found+=" ${f##*/}"; done
  if [[ -z $found ]]; then pass "$1"; else fail "$1: commands run in$found"; fi
}
# Run the installer: inst NAME [options]
inst() {
  local name=$1; shift
  printf '  > install.sh %s\n' "$*"
  run_logged "$name" bash "$INSTALLER" --api-key "$API_KEY" ${VERSION_OPTS[@]+"${VERSION_OPTS[@]}"} --context "$CTX" -y --timeout "$TIMEOUT" "$@"
}
# refused NAME MESSAGE [options]: the installer stops with exit code 2 and MESSAGE, and writes no values file
refused() {
  local name=$1 msg=$2; shift 2
  inst "$name" -f "$W/never.yaml" "$@"
  expect_rc 2
  expect_log "$msg"
}

# ---------- setup ----------
W=$(mktemp -d "${TMPDIR:-/tmp}/jellycloud-e2e.XXXXXX")
chmod 700 "$W"
mkdir -p "$W/reader/templates"
printf 'apiVersion: v2\nname: reader\nversion: 0.0.0\n' >"$W/reader/Chart.yaml"
cat >"$W/reader/templates/get.yaml" <<'EOF'
{{- if .Values.__path }}
{{- $cur := .Values }}{{ $found := true }}
{{- range $k := splitList "." .Values.__path }}
{{- if and $found (kindIs "map" $cur) (hasKey $cur $k) }}{{ $cur = index $cur $k }}{{ else }}{{ $found = false }}{{ end }}
{{- end }}
# = {{ if not $found }}<missing>{{ else if kindIs "string" $cur }}{{ $cur }}{{ else }}{{ toJson $cur }}{{ end }}
{{- end }}
EOF
cat >"$W/reader/templates/dump.yaml" <<'EOF'
{{- if .Values.__dump }}
{{- toYaml (omit .Values "apiKey" "__dump") }}
{{- end }}
EOF
cat >"$W/reader/templates/extra.yaml" <<'EOF'
{{- if .Values.__extra }}
{{- $out := list }}
{{- range $k, $v := omit .Values "apiKey" "env" "security" "common" "__extra" }}{{ $out = append $out $k }}{{ end }}
{{- if kindIs "map" .Values.common }}{{ range $k, $v := omit .Values.common "tolerations" }}{{ $out = append $out (printf "common.%s" $k) }}{{ end }}{{ end }}
{{- if kindIs "map" .Values.security }}{{ range $k, $v := omit .Values.security "namespaced" }}{{ $out = append $out (printf "security.%s" $k) }}{{ end }}{{ end }}
# extra = {{ join " " $out }}
{{- end }}
EOF

PROVIDER=$(k get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null)
case $PROVIDER in
  aws://*) PLATFORM=eks ;;
  gce://*) PLATFORM=gke ;;
  azure://*) PLATFORM=aks ;;
  *) echo "Cannot tell EKS, GKE or AKS from the nodes' providerID '$PROVIDER' (context $CTX)" >&2; exit 2 ;;
esac
# Per platform: the credential option, its ClusterConfig field and patch key, the --platform alias, another
# platform for the mismatch case, the credential option of another platform, and the jelly-node service
# account annotation the controller sets from the credential (none on AKS).
# PLATFORM_OPTS go with every installer run that gets past the input checks.
PLATFORM_OPTS=() SA_ANN=""
case $PLATFORM in
  eks)
    CRED_OPT=--ecr-role-arn CRED_PATH=credentials.aws.roleARN CRED_JSON=.spec.credentials.aws.roleARN CRED_KEY=roleARN
    CRED_VALUE=${ROLE_ARN:-arn:aws:iam::000000000000:role/jellycloud-e2e-test}
    CRED_VALUE2=arn:aws:iam::000000000000:role/jellycloud-e2e-test-2
    ALIAS=aws NAME_UC=EKS OTHER_PLATFORM=aks OTHER_NAME=AKS
    FOREIGN_OPT=--aks-client-id FOREIGN_VALUE=00000000-0000-0000-0000-00000000e2e0 FOREIGN_NAME=AKS
    SA_ANN='eks\.amazonaws\.com/role-arn' ;;
  gke)
    if [[ -z $GCP_PROJECT && $CTX =~ ^gke_([^_]+)_([^_]+)_.+$ ]]; then GCP_PROJECT=${BASH_REMATCH[1]}; fi
    if [[ -z $GAR_SA && -z $GCP_PROJECT ]]; then
      echo "GKE: pass --project (the context is not gke_<project>_<location>_<name>) or --gar-service-account" >&2
      exit 2
    fi
    CRED_OPT=--gar-service-account CRED_PATH=credentials.gcp.serviceAccount CRED_KEY=serviceAccount
    CRED_JSON=.spec.credentials.gcp.serviceAccount
    CRED_VALUE=${GAR_SA:-jellycloud-e2e-test@$GCP_PROJECT.iam.gserviceaccount.com}
    CRED_VALUE2=jellycloud-e2e-test-2@${GCP_PROJECT:-${CRED_VALUE#*@}}
    CRED_VALUE2=${CRED_VALUE2%.iam.gserviceaccount.com}.iam.gserviceaccount.com
    ALIAS=gcp NAME_UC=GKE OTHER_PLATFORM=eks OTHER_NAME=EKS
    FOREIGN_OPT=--ecr-role-arn FOREIGN_VALUE=arn:aws:iam::000000000000:role/jellycloud-e2e-test FOREIGN_NAME=EKS
    SA_ANN='iam\.gke\.io/gcp-service-account'
    if (( GKE_CLOUD )); then
      [[ -n $GAR_SA ]] || { echo "--gke-cloud-setup needs --gar-service-account: an existing service account with roles/artifactregistry.reader" >&2; exit 2; }
      CRED_VALUE2=$CRED_VALUE
    else
      PLATFORM_OPTS+=(--skip-cloud-setup)
    fi
    [[ -n $GCP_PROJECT ]] && PLATFORM_OPTS+=(--project "$GCP_PROJECT")
    [[ -n $LOCATION ]] && PLATFORM_OPTS+=(--cluster-location "$LOCATION") ;;
  aks)
    CRED_OPT=--aks-client-id CRED_PATH=credentials.azure.clientID CRED_JSON=.spec.credentials.azure.clientID CRED_KEY=clientID
    CRED_VALUE=${CLIENT_ID:-00000000-0000-0000-0000-00000000e2e0}
    CRED_VALUE2=00000000-0000-0000-0000-00000000e2e1
    ALIAS=azure NAME_UC=AKS OTHER_PLATFORM=eks OTHER_NAME=EKS
    FOREIGN_OPT=--ecr-role-arn FOREIGN_VALUE=arn:aws:iam::000000000000:role/jellycloud-e2e-test FOREIGN_NAME=EKS ;;
esac
sa_ann() { k -n jelly get sa jelly-node -o "jsonpath={.metadata.annotations.$SA_ANN}" 2>/dev/null; }


# What the test changes, to set it back or carry it over. The release values are kept without the API key.
ORIG_SPEC=$(cc .spec)
[[ -n $ORIG_SPEC ]] && ( umask 077; k get "$CC" -o yaml >"$W/cluster-config.orig.yaml" 2>/dev/null )
ORIG_NAME=$(cc .spec.global.clusterName)
ORIG_MODE=$(cc .spec.scheduling.mode)
ORIG_CRED=$(cc "$CRED_JSON")
ORIG_NS=$(release_ns)
ORIG_VALUES="$W/release-values.orig.yaml"
ORIG_TOLS="" ORIG_EXTRA="" NAMESPACES=""
if [[ -n $ORIG_NS ]]; then
  ( umask 077; h get values jellycloud -n "$ORIG_NS" -o yaml 2>/dev/null | { fv_dump - >"$ORIG_VALUES"; } )
  [[ -z $ENV_NAME ]] && ENV_NAME=$(fv "$ORIG_VALUES" env)
  [[ $ENV_NAME == "<missing>" ]] && ENV_NAME=""
  [[ -z $MINIDEV ]] && MINIDEV=$(fv "$ORIG_VALUES" minidev)
  [[ $MINIDEV == "<missing>" ]] && MINIDEV=""
  ORIG_TOLS=$(fv "$ORIG_VALUES" common.tolerations)
  case $ORIG_TOLS in "<missing>"|"[]"|null) ORIG_TOLS="" ;; esac
  ORIG_EXTRA=$(fv_extra "$ORIG_VALUES")
  if [[ $(fv "$ORIG_VALUES" security.namespaced) == true ]]; then
    NAMESPACES=$(h get values jelly-namespaced-rbac -n jelly -o json 2>/dev/null \
      | tr -d '\n ' | sed -n 's/.*"namespaces":\[\([^]]*\)\].*/\1/p' | tr -d '"')
    [[ -n $NAMESPACES ]] || { echo "The release runs in selective mode, but its namespaces were not found (jelly-namespaced-rbac)" >&2; exit 2; }
  fi
fi
ENV_NAME=${ENV_NAME:-prod}
ENV_OPTS=(--env "$ENV_NAME")
[[ -n $MINIDEV ]] && ENV_OPTS+=(--minidev "$MINIDEV")
SELECTIVE_OPTS=()
[[ -n $NAMESPACES ]] && SELECTIVE_OPTS=(--namespaces "$NAMESPACES")

TOL_ONE="{\"effect\":\"NoSchedule\",\"key\":\"$TOL_KEY\",\"operator\":\"Equal\",\"value\":\"test\"}"
TOL_JSON="[$TOL_ONE]"
# The clean install's tolerations: the release's and the test one
if [[ -n $ORIG_TOLS ]]; then TOLS_INSTALL="${ORIG_TOLS%]},$TOL_ONE]"; else TOLS_INSTALL=$TOL_JSON; fi

if [[ -n $ORIG_NS ]]; then
  RELEASE_TEXT="installed in namespace $ORIG_NS"
  [[ -n $NAMESPACES ]] && RELEASE_TEXT+=", selective mode: $NAMESPACES"
else
  RELEASE_TEXT="not installed, the test installs it"
fi
NEW_NS=$(kubectl config view --context "$CTX" --minify -o jsonpath='{..namespace}' 2>/dev/null)
NEW_NS=${NEW_NS:-default}

cat <<EOF
Context:     $CTX ($PLATFORM)
Installer:   $INSTALLER, Supervisor ${VERSION:-latest}, env $ENV_NAME${MINIDEV:+, minidev $MINIDEV}
Release:     $RELEASE_TEXT
ClusterConfig now: clusterName='$ORIG_NAME' scheduling.mode='$ORIG_MODE' $CRED_PATH='$ORIG_CRED'
Logs:        $W

The test:
EOF
if [[ -n $ORIG_NS ]]; then
  cat <<EOF
  - DISCONNECTS the cluster: install.sh --uninstall runs helm uninstall jellycloud. Workloads on
    JellyCloud nodes stop. Then it deletes the ClusterConfig if the uninstall leaves it.
  - installs JellyCloud again in namespace $NEW_NS, env $ENV_NAME${NAMESPACES:+, selective mode ($NAMESPACES)}
EOF
  [[ -n $ORIG_TOLS ]] && echo "    with the release's tolerations $ORIG_TOLS"
  [[ -n $ORIG_EXTRA ]] && echo "    The other values of the release are NOT carried over: $ORIG_EXTRA (saved in $ORIG_VALUES)"
else
  echo "  - installs JellyCloud in namespace $NEW_NS, env $ENV_NAME (it stays installed after the test)"
fi
cat <<EOF
  - sets $CRED_PATH to $CRED_VALUE (with the default value,
    registry pulls on JellyCloud nodes fail until the end of the test), and scheduling.mode
  - gives the JellyCloud pods a toleration for the taint '$TOL_KEY' (removed by the upgrade)
EOF
if [[ $PLATFORM == gke ]]; then
  if (( GKE_CLOUD )); then echo "  - gcloud: $CRED_VALUE is checked, and bound to jelly/jelly-node when it is not (the binding stays)"
  else echo "  - no gcloud calls (--skip-cloud-setup): no Workload Identity binding is set up"; fi
fi
echo "At the end, or when the test stops early (error, Ctrl-C), the ClusterConfig is set back."
if (( ! YES )); then
  read -r -p "Run the test on context $CTX? [y/N] " a
  [[ $a == [yY]* ]] || exit 1
fi

# ---------- restore ----------
# Sets the ClusterConfig back with kubectl: the whole spec, then removes the fields that were not set.
# Runs once: at the end or when the test stops early.
RESTORED=0
restore_cluster_config() {
  (( RESTORED )) && return 0
  RESTORED=1
  if [[ -z $ORIG_SPEC ]]; then echo "There was no ClusterConfig before the test: nothing to set back"; return 0; fi
  if ! k get "$CC" >/dev/null 2>&1; then
    echo "No ClusterConfig to set back. The one from before the test: $W/cluster-config.orig.yaml" >&2
    return 1
  fi
  local cred
  case $PLATFORM in
    aks) cred="\"azure\":{\"clientID\":$(json_or_null "$ORIG_CRED")}" ;;
    gke) cred="\"gcp\":{\"serviceAccount\":$(json_or_null "$ORIG_CRED")}" ;;
    *) cred="\"aws\":{\"roleARN\":$(json_or_null "$ORIG_CRED")}" ;;
  esac
  if k patch "$CC" --type merge -p "{\"spec\":$ORIG_SPEC}" >/dev/null 2>&1 \
      && k patch "$CC" --type merge -p "{\"spec\":{\"global\":{\"clusterName\":$(json_or_null "$ORIG_NAME")},\"scheduling\":{\"mode\":$(json_or_null "$ORIG_MODE")},\"credentials\":{$cred}}}" >/dev/null 2>&1; then
    echo "ClusterConfig set back: clusterName='$ORIG_NAME' scheduling.mode='$ORIG_MODE' $CRED_PATH='$ORIG_CRED'"
  else
    echo "Could not set the ClusterConfig back. The one from before the test: $W/cluster-config.orig.yaml" >&2
  fi
}
# "" -> null (removes the field), else a JSON string. The values are names, modes, ARNs and IDs: no quotes.
json_or_null() { if [[ -z $1 ]]; then printf 'null'; else printf '"%s"' "$1"; fi; }

UNINSTALLED=0
stop_early() {
  trap - INT TERM
  printf '\n%sTest stopped: %s%s\n' "$R" "$1" "$Z"
  if (( UNINSTALLED )) && [[ -z $(release_ns) ]]; then
    echo "JellyCloud is not installed now. Install it again with:"
    echo "  $INSTALLER --context '$CTX' ${VERSION_OPTS[*]} ${ENV_OPTS[*]}${NAMESPACES:+ --namespaces $NAMESPACES}"
  fi
  restore_cluster_config
  echo "Logs: $W"
  exit "${2:-1}"
}
trap 'stop_early "interrupted" 130' INT TERM

# ======================================================================================
part "Part 1. Input checks: the installer stops with exit code 2 and changes nothing"
CASE="input"
first=${#LOGS[@]}

section "1.1 Missing API key, invalid --version"
printf '  > install.sh (no --api-key) -y\n'
run_logged no-api-key bash "$INSTALLER" ${VERSION_OPTS[@]+"${VERSION_OPTS[@]}"} --context "$CTX" -y -f "$W/never.yaml"
expect_rc 2
expect_log "The API key is required: pass --api-key"
refused bad-version "Invalid --version 'not-a-version'" --version not-a-version

section "1.2 Invalid option values"
refused unknown-option "Unknown argument: --force" --force
refused bad-mode "Invalid --scheduling-mode 'required'" --scheduling-mode required
refused bad-toleration "Invalid --toleration 'bad key'" --toleration 'bad key'
refused bad-toleration-effect "effect is NoSchedule, PreferNoSchedule or NoExecute" --toleration "$TOL_KEY:Sometimes"
refused toleration-clear-and-set "--toleration '' clears the list" --toleration '' --toleration "$TOL_KEY=test:NoSchedule"
refused selective-and-seamless "--namespaces and --seamless cannot be used together" --namespaces default --seamless

section "1.3 Platform: unknown, not matching the credential option, credential of another platform"
refused platform-unknown "Invalid --platform 'openshift'" --platform openshift
refused platform-mismatch "$CRED_OPT: for $NAME_UC clusters only, but this cluster is $OTHER_NAME" \
  --platform "$OTHER_PLATFORM" "$CRED_OPT" "$CRED_VALUE"
refused foreign-credential "$FOREIGN_OPT: for $FOREIGN_NAME clusters only, but this cluster is $NAME_UC" \
  "$FOREIGN_OPT" "$FOREIGN_VALUE"
expect_no_file "$W/never.yaml"
expect_no_changes "no helm, kubectl or gcloud command run" "$first"

# ======================================================================================
part "Part 2. Clean install"
CASE="uninstall"
if [[ -n $ORIG_NS ]]; then
  section "2.1 install.sh --uninstall (helm uninstall jellycloud)"
  UNINSTALLED=1
  printf '  > install.sh --uninstall\n'
  run_logged uninstall bash "$INSTALLER" --uninstall --context "$CTX" -y --timeout "$TIMEOUT"
  expect_rc 0
  expect_log "helm uninstall jellycloud -n $ORIG_NS"
  expect "release (removed)" "$(release_ns)" ""
  [[ -z $(release_ns) ]] || stop_early "the release is still installed (see $LOG)"
  # The Supervisor's uninstall job removes the modules: wait for their pods and the jelly namespace
  end=$((SECONDS + TIMEOUT))
  while (( SECONDS < end )); do
    phase=$(k get namespace jelly -o jsonpath='{.status.phase}' 2>/dev/null)
    [[ $phase != Terminating && $(k -n jelly get pods --no-headers 2>/dev/null | wc -l | tr -d ' ') == 0 ]] && break
    sleep 5
  done
  expect "JellyCloud pods left in namespace jelly" "$(k -n jelly get pods --no-headers 2>/dev/null | wc -l | tr -d ' ')" 0
  if k get "$CC" >/dev/null 2>&1; then
    echo "  > kubectl delete $CC (left by the uninstall)"
    k delete "$CC" --wait=false >/dev/null 2>&1
    for _ in $(seq 1 12); do k get "$CC" >/dev/null 2>&1 || break; sleep 5; done
  fi
  if k get "$CC" >/dev/null 2>&1; then fail "ClusterConfig still there after delete (finalizer?): the install reuses it"
  else pass "no ClusterConfig before the install"; fi
fi

CASE="install"
section "2.2 Install: the values file as is (-y), the ClusterConfig options after helm"
VF="$W/values.yaml"
printf 'common:\n  tolerations: %s\n' "$TOLS_INSTALL" >"$VF"
sum=$(checksum "$VF")
inst install -f "$VF" "${ENV_OPTS[@]}" --scheduling-mode allowed "$CRED_OPT" "$CRED_VALUE" \
  ${SELECTIVE_OPTS[@]+"${SELECTIVE_OPTS[@]}"} ${PLATFORM_OPTS[@]+"${PLATFORM_OPTS[@]}"}
expect_rc 0
(( RC == 0 )) || stop_early "the install failed (see $LOG)"
expect_log "Action:        install"
expect_log "Platform:      $PLATFORM (detected from the nodes' providerID"
expect_log "Using it as is (-y)"
expect_log "--values $VF"
expect_log "+ kubectl patch"
expect "values file (unchanged)" "$(checksum "$VF")" "$sum"
expect "release namespace" "$(release_ns)" "$NEW_NS"
expect_log "Operator release 'jellycloud' installed in namespace '$NEW_NS'"
eventually "JellyCloud pods not running" 0 pods_not_running
with=$(pods_tolerating)
if (( with > 0 )); then pass "$with JellyCloud pods tolerate $TOL_KEY"; else fail "no JellyCloud pod tolerates $TOL_KEY"; fi
# The Operator does not always fill the cluster name (it is empty on some EKS clusters): check it only when given
[[ -n $EXPECT_NAME ]] && expect "ClusterConfig clusterName (the Operator's)" "$(cc .spec.global.clusterName)" "$EXPECT_NAME"
eventually "ClusterConfig Ready" True cc_ready
expect "ClusterConfig scheduling.mode" "$(cc .spec.scheduling.mode)" allowed
expect "ClusterConfig $CRED_PATH" "$(cc "$CRED_JSON")" "$CRED_VALUE"
[[ -n $SA_ANN ]] && eventually "jelly-node service account annotation" "$CRED_VALUE" sa_ann
UNINSTALLED=0

# ======================================================================================
part "Part 3. Upgrade"
CASE="upgrade"
section "3.1 Edited values file (test toleration removed), no options: the ClusterConfig settings are kept"
if [[ -n $ORIG_TOLS ]]; then TOLS_UPGRADE=$ORIG_TOLS; else TOLS_UPGRADE="[]"; fi
printf 'common:\n  tolerations: %s\n' "$TOLS_UPGRADE" >"$VF"
sum=$(checksum "$VF")
echo "  > kubectl patch $CC: scheduling.mode=required"
k patch "$CC" --type merge -p '{"spec":{"scheduling":{"mode":"required"}}}' >/dev/null
name1=$(cc .spec.global.clusterName)
inst upgrade -f "$VF" ${PLATFORM_OPTS[@]+"${PLATFORM_OPTS[@]}"}
expect_rc 0
expect_log "Action:        upgrade"
expect_log "Using it as is (-y)"
expect_log "keeping"
expect_no_log "Updating the ClusterConfig"
expect "values file (unchanged)" "$(checksum "$VF")" "$sum"
expect_log "Operator release 'jellycloud' installed in namespace '$NEW_NS'"
expect "release env (kept)" "$(h get values jellycloud -n "$NEW_NS" -o yaml 2>/dev/null | { fv - env; })" "$ENV_NAME"
[[ -n $MINIDEV ]] && expect "release minidev (kept)" "$(h get values jellycloud -n "$NEW_NS" -o yaml 2>/dev/null | { fv - minidev; })" "$MINIDEV"
eventually "JellyCloud pods not running" 0 pods_not_running
eventually "JellyCloud pods that tolerate $TOL_KEY" 0 pods_tolerating
expect "ClusterConfig clusterName (kept)" "$(cc .spec.global.clusterName)" "$name1"
expect "ClusterConfig scheduling.mode (kept, set with kubectl)" "$(cc .spec.scheduling.mode)" required
expect "ClusterConfig $CRED_PATH (kept)" "$(cc "$CRED_JSON")" "$CRED_VALUE"

# ======================================================================================
part "Part 4. Dry runs: nothing changes in the cluster"
first=${#LOGS[@]} spec0=$(cc .spec)

CASE="dry-options"
section "4.1 Options, platform detected: the helm command and the ClusterConfig patch are shown"
inst dry-options -f "$VF" --dry-run --cluster-name jellycloud-e2e --scheduling-mode forbidden "$CRED_OPT" "$CRED_VALUE2" \
  ${PLATFORM_OPTS[@]+"${PLATFORM_OPTS[@]}"}
expect_rc 0
expect_log "Platform:      $PLATFORM (detected from the nodes' providerID"
expect_log "[dry-run] helm upgrade --install jellycloud"
expect_log "[dry-run] kubectl patch"
expect_log "\"clusterName\":\"jellycloud-e2e\""
expect_log "\"mode\":\"forbidden\""
expect_log "\"$CRED_KEY\":\"$CRED_VALUE2\""
expect_no_log "+ helm"
expect_no_log "+ kubectl patch"
expect_no_log "+ gcloud"

CASE="dry-kept"
section "4.2 No options: the ClusterConfig settings are kept, no patch"
inst dry-kept -f "$VF" --dry-run ${PLATFORM_OPTS[@]+"${PLATFORM_OPTS[@]}"}
expect_rc 0
expect_log "keeping"
expect_no_log "kubectl patch"

CASE="dry-platform"
section "4.3 --platform $PLATFORM, the alias $ALIAS with $CRED_OPT '' (removes it), --platform other"
inst dry-platform -f "$VF" --dry-run --platform "$PLATFORM" --scheduling-mode forbidden ${PLATFORM_OPTS[@]+"${PLATFORM_OPTS[@]}"}
expect_rc 0
expect_log "Platform:      $PLATFORM (--platform)"
expect_log "\"mode\":\"forbidden\""
inst dry-clear -f "$VF" --dry-run --platform "$ALIAS" "$CRED_OPT" '' ${PLATFORM_OPTS[@]+"${PLATFORM_OPTS[@]}"}
expect_rc 0
expect_log "Platform:      $PLATFORM (--platform)"
expect_log "\"$CRED_KEY\":null"
inst dry-other -f "$VF" --dry-run --platform other
expect_rc 0
expect_log "Platform:      other (--platform)"
expect_no_log "gcloud"
expect_no_log "kubectl patch"

CASE="dry-values-file"
section "4.4 Values file: --toleration writes it (tolerations only), '' clears it, none when not needed"
NEW_VF="$W/dry-new.yaml"
inst dry-write -f "$NEW_VF" --dry-run --toleration "$TOL_KEY=test:NoSchedule" ${PLATFORM_OPTS[@]+"${PLATFORM_OPTS[@]}"}
expect_rc 0
expect_file "$NEW_VF"
expect "file common.tolerations" "$(fv "$NEW_VF" common.tolerations)" "$TOL_JSON"
expect "file env (not in the file)" "$(fv "$NEW_VF" env)" "<missing>"
expect "file clusterConfig (not in the file)" "$(fv "$NEW_VF" clusterConfig)" "<missing>"
expect "file apiKey (not in the file)" "$(fv "$NEW_VF" apiKey)" "<missing>"
inst dry-clear-tolerations -f "$NEW_VF" --dry-run --toleration '' ${PLATFORM_OPTS[@]+"${PLATFORM_OPTS[@]}"}
expect_rc 0
expect_log "--toleration replaces its tolerations"
expect "file common.tolerations" "$(fv "$NEW_VF" common.tolerations)" "[]"
inst dry-no-file -f "$W/none.yaml" --dry-run ${PLATFORM_OPTS[@]+"${PLATFORM_OPTS[@]}"}
expect_rc 0
expect_log "Values file:   none (no tolerations needed)"
expect_no_file "$W/none.yaml"

CASE="dry-unchanged"
section "4.5 The dry runs changed nothing"
expect_no_changes "no helm, kubectl or gcloud command run" "$first"
expect "ClusterConfig spec (unchanged)" "$(cc .spec)" "$spec0"

# ======================================================================================
CASE="restore"
part "Restore the ClusterConfig"
trap - INT TERM
restore_cluster_config
expect "ClusterConfig clusterName" "$(cc .spec.global.clusterName)" "$ORIG_NAME"
[[ -n $ORIG_MODE ]] && expect "ClusterConfig scheduling.mode" "$(cc .spec.scheduling.mode)" "$ORIG_MODE"
expect "ClusterConfig $CRED_PATH" "$(cc "$CRED_JSON")" "$ORIG_CRED"
[[ -n $SA_ANN ]] && eventually "jelly-node service account annotation" "$ORIG_CRED" sa_ann

CASE="secrets"
if grep -rqF -- "$API_KEY" "$W"; then fail "the API key is in a log or values file in $W"
else pass "the API key is in no log or values file"; fi

# ---------- result ----------
section "Result: $PASSED passed, $FAILED failed"
for f in ${FAILURES[@]+"${FAILURES[@]}"}; do printf '  %sFAIL%s %s\n' "$R" "$Z" "$f"; done
echo "Logs and values files: $W"
(( FAILED == 0 ))
