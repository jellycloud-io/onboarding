#!/usr/bin/env bash
# JellyCloud Azure onboarding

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

APP_ID="${JELLY_APP_ID:-0eee1226-b7ce-41a5-8408-1feffeff9926}"
ROLES=("Virtual Machine Contributor" "Network Contributor")
PROVIDERS=("Microsoft.Compute" "Microsoft.Network")
TENANT_ID=""
SUBSCRIPTION_ID=""
ACTION="onboard"
YES=0

USER_NAME=""
USER_KIND=""
USER_TYPE=""
SUB_NAME=""
SCOPE=""
SP_ID=""
GUID_RE='^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$'

# ---------- output ----------
if [[ -t 2 ]]; then
  C_B=$'\033[1;34m' C_G=$'\033[1;32m' C_Y=$'\033[1;33m' C_R=$'\033[1;31m' C_0=$'\033[0m'
else
  C_B="" C_G="" C_Y="" C_R="" C_0=""
fi
log()  { printf '%s[*]%s %s\n' "$C_B" "$C_0" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }

ERR_FILE=$(mktemp "${TMPDIR:-/tmp}/jelly-onboard.XXXXXX") || die "Cannot create a temporary file"
trap 'rm -f "$ERR_FILE"' EXIT
trap 'echo >&2; die "Interrupted by user"' INT

# Run az, keep stderr in $ERR_FILE for later explanation
az_q() { az "$@" --only-show-errors 2>"$ERR_FILE"; }

lc() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# az -o tsv prints a flat list one value per line: join into \037-separated fields (keeps empty values)
fields() { printf '%s' "$1" | tr '\n\t' '\037\037'; }

consent_url() {
  printf 'https://login.microsoftonline.com/%s/adminconsent?client_id=%s' "${TENANT_ID:-organizations}" "$APP_ID"
}

# Translate Azure CLI errors into actionable messages
explain() {
  local e; e=$(lc "$1")
  case "$e" in
    *"insufficient privileges"*|*authorization_requestdenied*)
      cat <<EOF
Your account (${USER_NAME:-current user}) does not have enough permissions in Microsoft Entra ID (tenant $TENANT_ID).
Creating the JellyCloud service principal requires one of these Entra ID roles:
  Application Administrator, Cloud Application Administrator or Global Administrator.
Guest (external) accounts usually cannot do this - sign in with a member account of this tenant.
Alternatively, a Global Administrator can approve JellyCloud by opening this link:
  $(consent_url)
and then you can rerun this script with your current account.
EOF
      ;;
    *authorizationfailed*|*"does not have authorization"*)
      cat <<EOF
Your account (${USER_NAME:-current user}) does not have enough permissions on subscription '${SUB_NAME:-$SUBSCRIPTION_ID}'.
Required role on the subscription: Owner, User Access Administrator or Role Based Access Control Administrator.
Ask the subscription owner to grant it:
  Azure Portal > Subscriptions > ${SUB_NAME:-<subscription>} > Access control (IAM) > Add role assignment
EOF
      ;;
    *principalnotfound*|*"does not exist in the directory"*)
      cat <<EOF
The JellyCloud service principal is not yet visible to Azure (Entra ID replication delay).
Wait 2-5 minutes and rerun the script - it is safe to run it again.
EOF
      ;;
    *"does not reference a valid application"*|*request_resourcenotfound*)
      cat <<EOF
The JellyCloud application ($APP_ID) was not found or is not available for your tenant.
Please verify the application ID with JellyCloud support.
EOF
      ;;
    *"doesn't exist in cloud"*|*subscriptionnotfound*|*invalidsubscriptionid*)
      cat <<EOF
The subscription was not found or your account has no access to it.
Check the ID in Azure Portal > Subscriptions, or list available ones with: az account list -o table
EOF
      ;;
    *requestdisallowedbypolicy*)
      cat <<EOF
An Azure Policy in your organization blocked this operation.
Contact your Azure administrator to allow it, then rerun the script.
EOF
      ;;
    *aadsts*|*"az login"*|*"refresh token"*|*interaction_required*|*expired*)
      cat <<EOF
Your Azure CLI session has expired or requires re-authentication (e.g. MFA).
Run:  az login --tenant $TENANT_ID
then rerun this script.
EOF
      ;;
    *"max retries"*|*"timed out"*|*"connection"*|*"name or service not known"*|*proxy*)
      cat <<EOF
Network error while contacting Azure. Check your internet connection / proxy settings,
or run the script in Azure Cloud Shell: https://shell.azure.com
EOF
      ;;
    *)
      echo "Unexpected error. Please send the full output of this script to JellyCloud support."
      ;;
  esac
}

# Print error with explanation and raw az output, then exit
fail() {
  local err; err=$(cat "$ERR_FILE" 2>/dev/null || true)
  printf '%s[x]%s %s\n' "$C_R" "$C_0" "$1" >&2
  explain "$err" | sed 's/^/    /' >&2
  if [[ -n "$err" ]]; then
    printf '    Azure CLI output:\n' >&2
    head -n 5 "$ERR_FILE" | sed 's/^/      /' >&2
  fi
  exit 1
}

usage() {
  cat <<EOF
JellyCloud Azure onboarding

Usage: $0 [options]
  -a APP_ID           JellyCloud Enterprise application (client) ID (default: built-in; or env JELLY_APP_ID)
  -t TENANT_ID        your Entra ID tenant ID (default: tenant of the current 'az login')
  -s SUBSCRIPTION_ID  subscription to grant access to (interactive choice if omitted)
  -y                  non-interactive, skip confirmation (requires -s if you have several subscriptions)
  --offboard          revoke JellyCloud access (remove role assignments, and the service principal
                      if it has no access left)
  -h, --help          show this help

Required permissions:
  Entra ID:      Application Administrator, Cloud Application Administrator or Global Administrator
                 (only when the JellyCloud service principal does not exist in your tenant yet)
  Subscription:  Owner, User Access Administrator or Role Based Access Control Administrator
EOF
}

need_arg() { [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || die "Option $1 requires a value (see --help)"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -a) need_arg "$@"; APP_ID="$2"; shift 2 ;;
    -t) need_arg "$@"; TENANT_ID="$2"; shift 2 ;;
    -s) need_arg "$@"; SUBSCRIPTION_ID="$2"; shift 2 ;;
    -y) YES=1; shift ;;
    --offboard) ACTION="offboard"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done

ask() {
  local v
  read -rp "$1" v </dev/tty || die "No interactive terminal available. Rerun with: -s SUBSCRIPTION_ID -y"
  printf '%s' "$v"
}

# Check that the signed-in account can create/delete role assignments on $SCOPE.
# Evaluated per role (actions minus notActions), so Owner + Contributor is handled correctly.
check_rbac() {
  local need="$1" rows a n x allowed
  local url="https://management.azure.com${SCOPE}/providers/Microsoft.Authorization/permissions?api-version=2022-04-01"
  local perm_re="^(\*|microsoft\.authorization/\*|microsoft\.authorization/\*/$need|microsoft\.authorization/roleassignments/\*|microsoft\.authorization/roleassignments/$need)$"
  local deny_re="^(microsoft\.authorization/\*|microsoft\.authorization/\*/$need|microsoft\.authorization/roleassignments/\*|microsoft\.authorization/roleassignments/$need)$"

  rows=$(az_q rest --method get --url "$url" \
    --query "value[].[join(' ', actions), join(' ', notActions)]" -o tsv) || {
    warn "Could not verify your permissions on the subscription in advance, continuing"
    return 0
  }
  rows=$(lc "$rows")

  set -f
  while IFS=$'\t' read -r a n; do
    allowed=0
    for x in $a; do [[ "$x" =~ $perm_re ]] && allowed=1; done
    for x in $n; do [[ "$x" =~ $deny_re ]] && allowed=0; done
    if (( allowed )); then set +f; return 0; fi
  done <<<"$rows"
  set +f

  die "Your account (${USER_NAME}) cannot manage access on subscription '$SUB_NAME'.
    Required role on the subscription: Owner, User Access Administrator or Role Based Access Control Administrator.
    Ask the subscription owner to grant it:
      Azure Portal > Subscriptions > $SUB_NAME > Access control (IAM) > Add role assignment"
}

get_sp_id() { az_q ad sp list --filter "appId eq '$APP_ID'" --query "[0].id" -o tsv; }

# ---------- preflight ----------
command -v az >/dev/null 2>&1 || die "Azure CLI (az) is not installed.
    Install it: https://aka.ms/installazurecli
    or run this script in Azure Cloud Shell: https://shell.azure.com"
[[ "$APP_ID" =~ $GUID_RE ]] || die "Invalid JellyCloud application ID '$APP_ID' (expected a GUID)"
[[ -z "$TENANT_ID" || "$TENANT_ID" =~ $GUID_RE ]] \
  || die "Invalid tenant ID '$TENANT_ID' (expected a GUID, see Azure Portal > Microsoft Entra ID > Overview)"
[[ -z "$SUBSCRIPTION_ID" || "$SUBSCRIPTION_ID" =~ $GUID_RE ]] \
  || die "Invalid subscription ID '$SUBSCRIPTION_ID' (expected a GUID, see Azure Portal > Subscriptions)"
TENANT_ID=$(lc "$TENANT_ID")
SUBSCRIPTION_ID=$(lc "$SUBSCRIPTION_ID")

# ---------- sign-in ----------
cur_tenant=$(lc "$(az account show --query tenantId -o tsv 2>/dev/null || true)")
if [[ -z "$cur_tenant" || ( -n "$TENANT_ID" && "$cur_tenant" != "$TENANT_ID" ) ]]; then
  log "Signing in to Azure${TENANT_ID:+ (tenant $TENANT_ID)}"
  az login ${TENANT_ID:+--tenant "$TENANT_ID"} -o none \
    || die "Azure sign-in failed. Run 'az login${TENANT_ID:+ --tenant $TENANT_ID}' manually, then rerun this script.
    If sign-in reports that no subscriptions were found, your account has no access to any subscription in this tenant yet."
fi

acct=$(az_q account show --query "[tenantId, user.name, user.type]" -o tsv) || fail "Could not read the signed-in Azure account"
IFS=$'\037' read -r TENANT_ID USER_NAME USER_KIND <<<"$(fields "$acct")"
TENANT_ID=$(lc "$TENANT_ID")

if [[ "$USER_KIND" == "user" ]]; then
  USER_TYPE=$(az ad signed-in-user show --query userType -o tsv --only-show-errors 2>/dev/null || true)
fi

# ---------- subscription ----------
if [[ -z "$SUBSCRIPTION_ID" ]]; then
  list=$(az_q account list --query "[?tenantId=='$TENANT_ID' && state=='Enabled'].[id,name]" -o tsv) \
    || fail "Could not list your subscriptions"
  SUBS=()
  while IFS= read -r l; do [[ -n "$l" ]] && SUBS+=("$l"); done <<<"$list"
  (( ${#SUBS[@]} )) || die "Your account ($USER_NAME) has no access to any enabled subscription in tenant $TENANT_ID.
    Ask the subscription owner to grant you Owner or User Access Administrator on the subscription."
  if (( ${#SUBS[@]} == 1 )); then
    SUBSCRIPTION_ID=$(cut -f1 <<<"${SUBS[0]}")
  else
    (( YES )) && die "Several subscriptions found, specify one with -s SUBSCRIPTION_ID"
    echo "Select the subscription to connect to JellyCloud:"
    for i in "${!SUBS[@]}"; do printf '  %d) %s\n' "$((i + 1))" "${SUBS[$i]//$'\t'/  }"; done
    n=$(ask "Number: ")
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#SUBS[@]} )) || die "Invalid choice: '$n'"
    SUBSCRIPTION_ID=$(cut -f1 <<<"${SUBS[$((n - 1))]}")
  fi
fi

az_q account set --subscription "$SUBSCRIPTION_ID" || fail "Could not select subscription $SUBSCRIPTION_ID"
sub=$(az_q account show --query "[name, tenantId, state]" -o tsv) || fail "Could not read subscription details"
IFS=$'\037' read -r SUB_NAME sub_tenant sub_state <<<"$(fields "$sub")"
sub_tenant=$(lc "$sub_tenant")
[[ "$sub_tenant" == "$TENANT_ID" ]] || die "Subscription '$SUB_NAME' belongs to tenant $sub_tenant, not $TENANT_ID.
    Rerun with: -t $sub_tenant -s $SUBSCRIPTION_ID"
[[ "$sub_state" == "Enabled" ]] || die "Subscription '$SUB_NAME' is in state '$sub_state'. Only enabled subscriptions can be connected."
SCOPE="/subscriptions/$SUBSCRIPTION_ID"

# ---------- summary ----------
log "Action:       $ACTION"
log "Account:      $USER_NAME${USER_TYPE:+ ($USER_TYPE)}"
log "Tenant:       $TENANT_ID"
log "Subscription: $SUB_NAME ($SUBSCRIPTION_ID)"
log "App ID:       $APP_ID"
log "Roles:        $(IFS=,; echo "${ROLES[*]}" | sed 's/,/, /g')"
[[ "$USER_TYPE" == "Guest" ]] && warn "You are signed in as a Guest (external) user. Creating the service principal will most likely fail - use a member account of this tenant."
if (( ! YES )); then
  [[ "$(ask 'Continue? [y/N] ')" =~ ^[Yy]$ ]] || die "Aborted"
fi

# ---------- offboard ----------
if [[ "$ACTION" == "offboard" ]]; then
  check_rbac delete
  SP_ID=$(get_sp_id) || fail "Could not look up the JellyCloud service principal in Entra ID"
  [[ -n "$SP_ID" ]] || { ok "JellyCloud service principal not found in this tenant, nothing to do"; exit 0; }

  for role in "${ROLES[@]}"; do
    ids=$(az_q role assignment list --scope "$SCOPE" --role "$role" --fill-principal-name false \
      --query "[?principalId=='$SP_ID' && scope=='$SCOPE'].id" -o tsv) \
      || fail "Could not read role assignments on subscription '$SUB_NAME'"
    if [[ -z "$ids" ]]; then ok "Role not assigned: $role"; continue; fi
    # shellcheck disable=SC2086
    az_q role assignment delete --ids $ids -o none || fail "Could not remove role '$role'"
    ok "Removed: $role"
  done

  owner_tenant=$(lc "$(az_q ad sp show --id "$SP_ID" --query appOwnerOrganizationId -o tsv || true)")
  if [[ "$owner_tenant" == "$TENANT_ID" ]]; then
    warn "This is the application's home tenant, keeping the service principal"
    exit 0
  fi

  left=0; unknown=0
  subs=$(az account list --query "[?tenantId=='$TENANT_ID' && state=='Enabled'].id" -o tsv --only-show-errors 2>/dev/null || true)
  while IFS= read -r s; do
    [[ -n "$s" ]] || continue
    cnt=$(az_q role assignment list --subscription "$s" --all --fill-principal-name false \
      --query "length([?principalId=='$SP_ID'])" -o tsv) || { unknown=1; continue; }
    left=$((left + ${cnt:-0}))
  done <<<"$subs"

  if (( left > 0 )); then
    warn "JellyCloud still has $left role assignment(s) in other subscriptions, keeping the service principal"
  elif (( unknown )); then
    warn "Could not check all subscriptions for remaining access, keeping the service principal"
  elif az_q ad sp delete --id "$SP_ID"; then
    ok "Service principal deleted"
  else
    warn "Access was revoked, but the service principal could not be deleted: $(head -n1 "$ERR_FILE")
    JellyCloud has no access anymore. To remove it completely, an Entra ID administrator can delete it in:
      Azure Portal > Microsoft Entra ID > Enterprise applications > (JellyCloud) > Properties > Delete"
  fi
  ok "Offboarding complete"
  exit 0
fi

# ---------- onboard ----------
check_rbac write

SP_ID=$(get_sp_id) || fail "Could not look up the JellyCloud service principal in Entra ID"
if [[ -z "$SP_ID" ]]; then
  log "Creating service principal for JellyCloud application $APP_ID"
  if ! SP_ID=$(az_q ad sp create --id "$APP_ID" --query id -o tsv); then
    if grep -qiE 'already exist|conflicting object' "$ERR_FILE"; then
      SP_ID=$(get_sp_id) || fail "Could not look up the JellyCloud service principal in Entra ID"
    else
      fail "Could not create the JellyCloud service principal"
    fi
  fi
  [[ -n "$SP_ID" ]] || die "Service principal was not created. Please send this output to JellyCloud support."
  ok "Service principal created: $SP_ID"
else
  ok "Service principal already exists: $SP_ID"
fi

for p in "${PROVIDERS[@]}"; do
  if ! state=$(az_q provider show -n "$p" --query registrationState -o tsv); then
    warn "Could not check resource provider $p, skipping"
    continue
  fi
  if [[ "$state" == "Registered" ]]; then
    ok "Resource provider registered: $p"
  elif az_q provider register -n "$p" -o none; then
    ok "Resource provider registration started: $p"
  else
    warn "Could not register resource provider $p (requires Owner or Contributor on the subscription).
    JellyCloud will not be able to create resources until it is registered. Ask your administrator to run:
      az provider register -n $p --subscription $SUBSCRIPTION_ID"
  fi
done

assign_role() {
  local role="$1" i existing
  existing=$(az_q role assignment list --scope "$SCOPE" --role "$role" --fill-principal-name false \
    --query "[?principalId=='$SP_ID' && scope=='$SCOPE'] | [0].id" -o tsv) \
    || fail "Could not read role assignments on subscription '$SUB_NAME'"
  if [[ -n "$existing" ]]; then ok "Role already assigned: $role"; return 0; fi

  for i in 1 2 3 4 5 6; do
    if az_q role assignment create \
        --assignee-object-id "$SP_ID" --assignee-principal-type ServicePrincipal \
        --role "$role" --scope "$SCOPE" -o none; then
      ok "Role assigned: $role"; return 0
    fi
    if grep -qiE 'roleassignmentexists|already exists' "$ERR_FILE"; then
      ok "Role already assigned: $role"; return 0
    fi
    if grep -qiE 'principalnotfound|does not exist in the directory' "$ERR_FILE" && (( i < 6 )); then
      warn "Service principal not yet visible to Azure (replication), retrying in 10s ($i/6)"
      sleep 10
      continue
    fi
    fail "Could not assign role '$role' on subscription '$SUB_NAME'"
  done
}
for role in "${ROLES[@]}"; do assign_role "$role"; done

echo
ok "Onboarding complete. Please send the following to JellyCloud:"
cat <<EOF
  Tenant ID:        $TENANT_ID
  Subscription ID:  $SUBSCRIPTION_ID
EOF
