#!/usr/bin/env bash
# End-to-end test of install.sh on a real EKS or AKS cluster.
#
# Runs the installer with different option sets and checks the values file, the Helm release and the
# ClusterConfig after each run: the values the installer writes, and the defaults the controller fills in.
# Each run uses its own values file in a temporary folder; jellycloud-values.yaml in the current
# folder is not touched. At the end the ClusterConfig fields it changed are set back to what they were.
#
# Usage:
#   JELLY_API_KEY=<key> test/e2e-install.sh --version <version> [options]
#
# Options:
#   --version V            Supervisor chart version (required)
#   --context NAME         kubectl context (default: current)
#   --env NAME             JellyCloud environment for the first run (default: the release's, else prod)
#   --installer PATH       installer to test (default: ../install.sh next to this script)
#   --ecr-role-arn ARN     EKS: role set during the test (default: a role that does not exist)
#   --aks-client-id GUID   AKS: client ID set during the test (default: an identity that does not exist)
#   --expect-cluster-name N  cluster name the controller should detect (default: only checks it is set)
#   --recreate             also delete the ClusterConfig so the controller creates it again, to test its
#                          defaults (values with missing keys, with "" keys, and no values at all).
#                          This clears the cluster name for a while (the gateway restarts).
#   --timeout S            installer timeout (default: 600)
#   -y                     do not ask for confirmation
#
# Exit code: 0 when every check passed, 1 otherwise. Logs stay in the folder printed at the end.
# Needs: bash, kubectl, helm.

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
INSTALLER="$HERE/../install.sh"
VERSION="" CTX="" ENV_NAME="" ROLE_ARN="" CLIENT_ID="" EXPECT_NAME="" RECREATE=0 TIMEOUT=600 YES=0
CC="clusterconfig.controller.jellycloud.io/cluster-config"
HASH_PATH='{.metadata.annotations.jellycloud\.io/cluster-config-values-hash}'
TOL_KEY="jellycloud-e2e"

while [[ $# -gt 0 ]]; do
  case $1 in
    --version) VERSION=$2; shift 2 ;;
    --context) CTX=$2; shift 2 ;;
    --env) ENV_NAME=$2; shift 2 ;;
    --installer) INSTALLER=$2; shift 2 ;;
    --ecr-role-arn) ROLE_ARN=$2; shift 2 ;;
    --aks-client-id) CLIENT_ID=$2; shift 2 ;;
    --expect-cluster-name) EXPECT_NAME=$2; shift 2 ;;
    --recreate) RECREATE=1; shift ;;
    --timeout) TIMEOUT=$2; shift 2 ;;
    -y) YES=1; shift ;;
    -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ -n $VERSION ]] || { echo "--version is required" >&2; exit 2; }
[[ -n ${JELLY_API_KEY:-} ]] || { echo "Set JELLY_API_KEY" >&2; exit 2; }
[[ -f $INSTALLER ]] || { echo "Installer not found: $INSTALLER" >&2; exit 2; }
CTX=${CTX:-$(kubectl config current-context)}

k() { kubectl --context "$CTX" "$@"; }
h() { helm --kube-context "$CTX" "$@"; }

# ---------- output and checks ----------
PASSED=0 FAILED=0 FAILURES=()
if [[ -t 1 ]]; then G=$'\033[32m' R=$'\033[31m' B=$'\033[1;34m' Z=$'\033[0m'; else G="" R="" B="" Z=""; fi
section() { printf '\n%s## %s%s\n' "$B" "$*" "$Z"; }
pass() { PASSED=$((PASSED + 1)); printf '  %sPASS%s %s\n' "$G" "$Z" "$1"; }
fail() { FAILED=$((FAILED + 1)); FAILURES+=("$CASE: $1"); printf '  %sFAIL%s %s\n' "$R" "$Z" "$1"; }
# expect DESCRIPTION ACTUAL EXPECTED
expect() { if [[ $2 == "$3" ]]; then pass "$1 = '${3}'"; else fail "$1: got '$2', expected '$3'"; fi; }
expect_set() { if [[ -n $2 ]]; then pass "$1 is set ('$2')"; else fail "$1 is empty"; fi; }
expect_rc() {
  if [[ $RC == "$1" ]]; then pass "installer exit code $1"
  else fail "installer exit code $RC, expected $1 (log: $LOG)"; tail -n 5 "$LOG" | sed 's/^/        /'; fi
}
expect_log() { if grep -qF -- "$1" "$LOG"; then pass "output has: $1"; else fail "output lacks: $1 (log: $LOG)"; fi; }
expect_no_log() { if grep -qF -- "$1" "$LOG"; then fail "output has: $1 (log: $LOG)"; else pass "output lacks: $1"; fi; }

# ---------- state readers ----------
cc() { k get "$CC" -o "jsonpath={$1}" 2>/dev/null; }
cc_hash() { k get "$CC" -o "jsonpath=$HASH_PATH" 2>/dev/null; }
revision() { h list -A --filter '^jellycloud$' -o json 2>/dev/null | sed -n 's/.*"revision":"\{0,1\}\([0-9]*\).*/\1/p' | head -n 1; }
release_ns() { h list -A --filter '^jellycloud$' -o json 2>/dev/null | sed -n 's/.*"namespace":"\([^"]*\)".*/\1/p' | head -n 1; }
checksum() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# fv FILE PATH: a value of a values file, read by helm ("<missing>" when the key is not there)
fv() {
  helm template e2e "$W/reader" -f "$1" --set-string "__path=$2" --show-only templates/get.yaml 2>/dev/null \
    | sed -n 's/^# = //p'
}

# Run the installer: inst NAME [options]. Sets RC and LOG.
STEP=0
inst() {
  local name=$1; shift
  STEP=$((STEP + 1))
  LOG="$W/$(printf '%02d' "$STEP")-$name.log"
  printf '  > install.sh %s\n' "$*"
  bash "$INSTALLER" --version "$VERSION" --context "$CTX" -y --timeout "$TIMEOUT" "$@" >"$LOG" 2>&1
  RC=$?
}

# Wait for the controller to create the ClusterConfig again after a delete.
# wait_cc nohash: the values are empty, so no hash annotation is expected.
wait_cc() {
  for _ in $(seq 1 60); do
    if k get "$CC" >/dev/null 2>&1 && [[ ${1:-} == nohash || -n $(cc_hash) ]]; then sleep 5; return 0; fi
    sleep 2
  done
  return 1
}

# ---------- setup ----------
W=$(mktemp -d "${TMPDIR:-/tmp}/jellycloud-e2e.XXXXXX")
mkdir -p "$W/reader/templates"
printf 'apiVersion: v2\nname: reader\nversion: 0.0.0\n' >"$W/reader/Chart.yaml"
cat >"$W/reader/templates/get.yaml" <<'EOF'
{{- $cur := .Values }}{{ $found := true }}
{{- range $k := splitList "." .Values.__path }}
{{- if and $found (kindIs "map" $cur) (hasKey $cur $k) }}{{ $cur = index $cur $k }}{{ else }}{{ $found = false }}{{ end }}
{{- end }}
# = {{ if not $found }}<missing>{{ else if kindIs "string" $cur }}{{ $cur }}{{ else }}{{ toJson $cur }}{{ end }}
EOF

PROVIDER=$(k get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null)
case $PROVIDER in
  aws://*) PLATFORM=eks ;;
  azure://*) PLATFORM=aks ;;
  *) echo "Cannot tell EKS or AKS from the nodes' providerID '$PROVIDER' (context $CTX)" >&2; exit 2 ;;
esac
if [[ $PLATFORM == eks ]]; then
  CRED_OPT=--ecr-role-arn CRED_PATH=clusterConfig.credentials.aws.roleARN CRED_JSON=.spec.credentials.aws.roleARN
  CRED_VALUE=${ROLE_ARN:-arn:aws:iam::000000000000:role/jellycloud-e2e-test}
else
  CRED_OPT=--aks-client-id CRED_PATH=clusterConfig.credentials.azure.clientID CRED_JSON=.spec.credentials.azure.clientID
  CRED_VALUE=${CLIENT_ID:-00000000-0000-0000-0000-00000000e2e0}
  KUBELET_ID=$(k get nodes -o jsonpath='{.items[*].metadata.labels.kubernetes\.azure\.com/kubelet-identity-client-id}' | awk '{print $1}')
fi

# What the test changes, to set it back at the end
ORIG_NAME=$(cc .spec.global.clusterName)
ORIG_MODE=$(cc .spec.scheduling.mode)
ORIG_CRED=$(cc "$CRED_JSON")
ORIG_NS=$(release_ns)
if [[ -z $ENV_NAME && -n $ORIG_NS ]]; then
  ENV_NAME=$(h get values jellycloud -n "$ORIG_NS" -o json 2>/dev/null | sed -n 's/.*"env":"\([^"]*\)".*/\1/p')
fi
ENV_NAME=${ENV_NAME:-prod}
NAMESPACED=false
if [[ -n $ORIG_NS ]] && h get values jellycloud -n "$ORIG_NS" -o json 2>/dev/null | tr -d '\n ' | grep -q '"namespaced":true'; then
  NAMESPACED=true
fi
# Start of the values files the test writes itself: env and the access mode of the release
base_values() { printf 'env: %s\nsecurity:\n  namespaced: %s\n' "$ENV_NAME" "$NAMESPACED"; }

cat <<EOF
Context:     $CTX ($PLATFORM)
Installer:   $INSTALLER, Supervisor $VERSION, env $ENV_NAME
Release:     ${ORIG_NS:+installed in namespace $ORIG_NS, selective mode $NAMESPACED}${ORIG_NS:-not installed, the test installs it}
ClusterConfig now: clusterName='$ORIG_NAME' scheduling.mode='$ORIG_MODE' ${CRED_PATH#clusterConfig.}='$ORIG_CRED'
Logs:        $W

The test upgrades the JellyCloud release several times. During the test:
  - ${CRED_PATH#clusterConfig.} is set to $CRED_VALUE (JellyCloud node pods restart;
    with the default value, registry pulls on JellyCloud nodes fail until the end of the test)
  - the JellyCloud pods get a toleration for the taint '$TOL_KEY' (removed again)
EOF
(( RECREATE )) && echo "  - the ClusterConfig is deleted and created again three times; once without a cluster name"
echo "At the end the ClusterConfig fields above are set back."
if (( ! YES )); then
  read -r -p "Run the test on context $CTX? [y/N] " a
  [[ $a == [yY]* ]] || exit 1
fi

VF="$W/values.yaml"

# ---------- cases ----------
CASE="dry-run"
section "1. --dry-run writes the values file and changes nothing in the cluster"
rev0=$(revision) mode0=$(cc .spec.scheduling.mode) cred0=$(cc "$CRED_JSON")
name_opt=()
[[ -n $ORIG_NAME ]] && name_opt=(--cluster-name "$ORIG_NAME")
inst dry-run -f "$VF" --dry-run --env "$ENV_NAME" ${name_opt[@]+"${name_opt[@]}"} --scheduling-mode allowed "$CRED_OPT" "$CRED_VALUE"
expect_rc 0
if [[ -f $VF ]]; then pass "values file written"; else fail "values file not written"; fi
expect "file env" "$(fv "$VF" env)" "$ENV_NAME"
expect "file scheduling.mode" "$(fv "$VF" clusterConfig.scheduling.mode)" allowed
expect "file $CRED_PATH" "$(fv "$VF" "$CRED_PATH")" "$CRED_VALUE"
[[ -n $ORIG_NAME ]] && expect "file clusterName" "$(fv "$VF" clusterConfig.global.clusterName)" "$ORIG_NAME"
expect "file apiKey" "$(fv "$VF" apiKey)" "<missing>"
if grep -qF -- "$JELLY_API_KEY" "$VF"; then fail "API key found in the values file"; else pass "API key not in the values file"; fi
expect "release revision (unchanged)" "$(revision)" "$rev0"
expect "ClusterConfig scheduling.mode (unchanged)" "$(cc .spec.scheduling.mode)" "$mode0"
expect "ClusterConfig credential (unchanged)" "$(cc "$CRED_JSON")" "$cred0"
expect_no_log "+ helm upgrade"

CASE="apply-as-is"
section "2. A run with the existing values file applies it as is"
sum=$(checksum "$VF") rev0=$(revision)
inst apply-as-is -f "$VF"
expect_rc 0
expect_log "applied as is"
expect_no_log "Pre-flight checks"
expect "values file (unchanged)" "$(checksum "$VF")" "$sum"
if [[ -n $rev0 ]]; then expect "release revision" "$(revision)" "$((rev0 + 1))"; else expect_set "release revision" "$(revision)"; fi
expect "ClusterConfig scheduling.mode" "$(cc .spec.scheduling.mode)" allowed
expect "ClusterConfig ${CRED_PATH#clusterConfig.}" "$(cc "$CRED_JSON")" "$CRED_VALUE"
file_name=$(fv "$VF" clusterConfig.global.clusterName)
if [[ $file_name != "<missing>" ]]; then expect "ClusterConfig clusterName (from the file)" "$(cc .spec.global.clusterName)" "$file_name"
else expect_set "ClusterConfig clusterName (controller default)" "$(cc .spec.global.clusterName)"; fi
expect_set "ClusterConfig values hash annotation" "$(cc_hash)"
if [[ $PLATFORM == eks ]]; then
  expect "jelly-node service account role annotation" \
    "$(k -n jelly get sa jelly-node -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' 2>/dev/null)" "$CRED_VALUE"
fi

CASE="refuse-options"
section "3. Setting options without --force are refused"
rev0=$(revision) sum=$(checksum "$VF")
inst refuse-options -f "$VF" --scheduling-mode forbidden
expect_rc 2
expect_log "Rerun with --force"
expect "release revision (unchanged)" "$(revision)" "$rev0"
expect "values file (unchanged)" "$(checksum "$VF")" "$sum"

CASE="manual-change-kept"
section "4. A change made outside the values file stays while the values do not change"
k patch "$CC" --type merge -p '{"spec":{"scheduling":{"mode":"required"}}}' >/dev/null
inst manual-change-kept -f "$VF"
expect_rc 0
expect "ClusterConfig scheduling.mode (kept)" "$(cc .spec.scheduling.mode)" required

CASE="force-update"
section "5. --force runs the checks again and updates the file; changed values are applied"
inst force-update -f "$VF" --force --scheduling-mode forbidden
expect_rc 0
expect_log "Pre-flight checks"
expect "file scheduling.mode" "$(fv "$VF" clusterConfig.scheduling.mode)" forbidden
expect "file $CRED_PATH (kept)" "$(fv "$VF" "$CRED_PATH")" "$CRED_VALUE"
expect "ClusterConfig scheduling.mode" "$(cc .spec.scheduling.mode)" forbidden
expect "ClusterConfig ${CRED_PATH#clusterConfig.} (kept)" "$(cc "$CRED_JSON")" "$CRED_VALUE"

CASE="clear-credential"
section "6. '' removes the credential (no default comes back)"
inst clear-credential -f "$VF" --force "$CRED_OPT" ''
expect_rc 0
expect "file $CRED_PATH" "$(fv "$VF" "$CRED_PATH")" ""
expect "ClusterConfig ${CRED_PATH#clusterConfig.}" "$(cc "$CRED_JSON")" ""
if [[ $PLATFORM == eks ]]; then
  expect "jelly-node service account role annotation (removed)" \
    "$(k -n jelly get sa jelly-node -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' 2>/dev/null)" ""
fi

CASE="tolerations"
section "7. --toleration adds a toleration to the JellyCloud pods; '' removes it"
inst toleration-add -f "$VF" --force --toleration "$TOL_KEY=test:NoSchedule"
expect_rc 0
expect "file common.tolerations" "$(fv "$VF" common.tolerations)" "[{\"effect\":\"NoSchedule\",\"key\":\"$TOL_KEY\",\"operator\":\"Equal\",\"value\":\"test\"}]"
pods=$(k -n jelly get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.tolerations[*].key}{"\n"}{end}' 2>/dev/null)
with=$(printf '%s\n' "$pods" | grep -c " .*$TOL_KEY" || true)
if (( with > 0 )); then pass "$with JellyCloud pods tolerate $TOL_KEY"; else fail "no JellyCloud pod tolerates $TOL_KEY"; fi
inst toleration-clear -f "$VF" --force --toleration ''
expect_rc 0
expect "file common.tolerations" "$(fv "$VF" common.tolerations)" "[]"

CASE="ignore-checks"
section "8. A blocking pre-flight check stops a run; --ignore-checks continues"
# Only checked through the output: a cluster without a blocking problem passes either way.
inst ignore-checks -f "$VF" --force --ignore-checks
expect_rc 0

if (( RECREATE )); then
  CASE="defaults-missing-keys"
  section "9. New ClusterConfig, keys missing from the values: the controller fills in its defaults"
  { base_values; printf 'clusterConfig:\n  scheduling:\n    mode: allowed\n'; } >"$W/defaults.yaml"
  inst defaults-apply -f "$W/defaults.yaml"
  expect_rc 0
  k delete "$CC" --wait=true --timeout=60s >/dev/null
  if wait_cc; then pass "ClusterConfig created again"; else fail "ClusterConfig not created again in 120s"; fi
  expect "ClusterConfig scheduling.mode (from the values)" "$(cc .spec.scheduling.mode)" allowed
  if [[ -n $EXPECT_NAME ]]; then expect "ClusterConfig clusterName (detected)" "$(cc .spec.global.clusterName)" "$EXPECT_NAME"
  else expect_set "ClusterConfig clusterName (detected)" "$(cc .spec.global.clusterName)"; fi
  if [[ $PLATFORM == aks ]]; then
    expect "ClusterConfig azure.clientID (kubelet identity)" "$(cc .spec.credentials.azure.clientID)" "$KUBELET_ID"
  else
    expect "ClusterConfig aws.roleARN (no default)" "$(cc .spec.credentials.aws.roleARN)" ""
  fi

  CASE="defaults-empty-keys"
  section "10. New ClusterConfig, keys given as \"\": no defaults"
  { base_values; printf 'clusterConfig:\n  global:\n    clusterName: ""\n  credentials:\n'; } >"$W/empty.yaml"
  if [[ $PLATFORM == aks ]]; then printf '    azure:\n      clientID: ""\n' >>"$W/empty.yaml"
  else printf '    aws:\n      roleARN: ""\n' >>"$W/empty.yaml"; fi
  inst empty-apply -f "$W/empty.yaml"
  expect_rc 0
  k delete "$CC" --wait=true --timeout=60s >/dev/null
  if wait_cc; then pass "ClusterConfig created again"; else fail "ClusterConfig not created again in 120s"; fi
  expect "ClusterConfig clusterName" "$(cc .spec.global.clusterName)" ""
  expect "ClusterConfig ${CRED_PATH#clusterConfig.}" "$(cc "$CRED_JSON")" ""
fi

CASE="plain-helm"
section "11. Plain helm without a values file works as before: no clusterConfig values"
# The API key goes in a private temporary file, to keep it out of the process list
( umask 077; printf 'apiKey: "%s"\n' "$(printf '%s' "$JELLY_API_KEY" | sed 's/\\/\\\\/g; s/"/\\"/g')" >"$W/api-key.yaml" )
ns=$(release_ns)
name0=$(cc .spec.global.clusterName) mode0=$(cc .spec.scheduling.mode) cred0=$(cc "$CRED_JSON") hash0=$(cc_hash)
LOG="$W/plain-helm.log"
printf '  > helm upgrade --install jellycloud ... --set env=%s --set security.namespaced=%s (no values file)\n' "$ENV_NAME" "$NAMESPACED"
h upgrade --install jellycloud oci://registry-1.docker.io/jellycloud/supervisor --version "$VERSION" \
  --namespace "${ns:-jelly}" --create-namespace -f "$W/api-key.yaml" \
  --set env="$ENV_NAME" --set security.namespaced="$NAMESPACED" --wait --timeout "${TIMEOUT}s" >"$LOG" 2>&1
RC=$?
rm -f "$W/api-key.yaml"
expect_rc 0
# The Supervisor upgrades the controller after its own upgrade: wait for the empty values to arrive
cm=""
for _ in $(seq 1 60); do
  cm=$(k -n jelly get configmap jelly-cluster-config-values -o 'jsonpath={.data.values\.yaml}' 2>/dev/null | tr -d '[:space:]')
  [[ $cm == "{}" ]] && break
  sleep 5
done
expect "controller values ConfigMap" "$cm" "{}"
sleep 10
expect "ClusterConfig clusterName (unchanged)" "$(cc .spec.global.clusterName)" "$name0"
expect "ClusterConfig scheduling.mode (unchanged)" "$(cc .spec.scheduling.mode)" "$mode0"
expect "ClusterConfig ${CRED_PATH#clusterConfig.} (unchanged)" "$(cc "$CRED_JSON")" "$cred0"
expect "ClusterConfig values hash (unchanged)" "$(cc_hash)" "$hash0"
not_ready=$(k -n jelly get pods --no-headers 2>/dev/null | awk '$3 != "Running" && $3 != "Completed"' | wc -l | tr -d ' ')
expect "JellyCloud pods not running" "$not_ready" 0

if (( RECREATE )); then
  CASE="defaults-only"
  section "12. New ClusterConfig without any values: the controller defaults only"
  k delete "$CC" --wait=true --timeout=60s >/dev/null
  if wait_cc nohash; then pass "ClusterConfig created again"; else fail "ClusterConfig not created again in 120s"; fi
  if [[ -n $EXPECT_NAME ]]; then expect "ClusterConfig clusterName (detected)" "$(cc .spec.global.clusterName)" "$EXPECT_NAME"
  else expect_set "ClusterConfig clusterName (detected)" "$(cc .spec.global.clusterName)"; fi
  expect "ClusterConfig scheduling.mode (CRD default)" "$(cc .spec.scheduling.mode)" forbidden
  if [[ $PLATFORM == aks ]]; then
    expect "ClusterConfig azure.clientID (kubelet identity)" "$(cc .spec.credentials.azure.clientID)" "$KUBELET_ID"
  else
    expect "ClusterConfig aws.roleARN (no default)" "$(cc .spec.credentials.aws.roleARN)" ""
  fi
  expect "ClusterConfig values hash annotation (none)" "$(cc_hash)" ""
fi

# ---------- restore ----------
CASE="restore"
section "Restore the ClusterConfig fields"
{
  base_values
  printf 'clusterConfig:\n'
  printf '  global:\n    clusterName: "%s"\n' "$ORIG_NAME"
  printf '  scheduling:\n    mode: "%s"\n' "$ORIG_MODE"
  if [[ $PLATFORM == aks ]]; then printf '  credentials:\n    azure:\n      clientID: "%s"\n' "$ORIG_CRED"
  else printf '  credentials:\n    aws:\n      roleARN: "%s"\n' "$ORIG_CRED"; fi
} >"$W/restore.yaml"
inst restore -f "$W/restore.yaml"
expect_rc 0
expect "ClusterConfig clusterName" "$(cc .spec.global.clusterName)" "$ORIG_NAME"
# An empty mode falls back to the CRD default
[[ -n $ORIG_MODE ]] && expect "ClusterConfig scheduling.mode" "$(cc .spec.scheduling.mode)" "$ORIG_MODE"
expect "ClusterConfig ${CRED_PATH#clusterConfig.}" "$(cc "$CRED_JSON")" "$ORIG_CRED"

# ---------- result ----------
section "Result: $PASSED passed, $FAILED failed"
for f in ${FAILURES[@]+"${FAILURES[@]}"}; do printf '  %sFAIL%s %s\n' "$R" "$Z" "$f"; done
echo "Logs and values files: $W"
echo "To manage the cluster with a values file from now on, start from $W/restore.yaml."
(( FAILED == 0 ))
