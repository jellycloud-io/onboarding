#!/usr/bin/env bash
# JellyCloud GCP onboarding
#
# Default: grants the JellyCloud service account, which lives in JellyCloud's
# own GCP organization, the required roles on a GCP project. Nothing is
# created in the customer organization: no service accounts, no keys, no org
# policy changes.
#
# --offboard removes those roles.
#
# --legacy-key keeps the previous method for customers that have not moved
# yet: it creates a service account in the project, grants it the roles and
# hands its JSON key to the browser.
#
# Designed for Google Cloud Shell, but also runs locally on bash 3.2+
# (macOS default): avoid bash 4 features such as mapfile and ${var,,}.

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
umask 077

# JellyCloud's own service account. Not a secret. Override for testing only.
JELLY_SA="${JELLY_SA:-jellycloud@jellycloud-identity.iam.gserviceaccount.com}"
readonly DRS_DOCS="https://cloud.google.com/organization-policy/restrict-domains"

# Legacy mode (--legacy-key) only: service account created in the project.
readonly SA_NAME="jellycloud-manager"
readonly SA_DISPLAY="JellyCloud Manager"

ROLES=(
  roles/compute.instanceAdmin.v1
  roles/compute.networkAdmin            # VPC networks, subnets, routes
  roles/compute.securityAdmin           # firewall rules (networkAdmin can't create them)
  roles/storage.admin
  roles/resourcemanager.tagUser         # attach Resource Manager tags to resources
)

APIS=(
  compute.googleapis.com
  storage.googleapis.com
)

# Legacy mode only. Needed before the org-policy pre-flight check can read anything.
PREFLIGHT_APIS=(
  orgpolicy.googleapis.com
  cloudresourcemanager.googleapis.com
)

MANAGED_CONSTRAINT="iam.managed.disableServiceAccountKeyCreation"
LEGACY_CONSTRAINT="constraints/iam.disableServiceAccountKeyCreation"

log()  { echo -e "\n\033[1;34m==>\033[0m $*"; }
warn() { echo -e "\033[1;33m[warn]\033[0m $*" >&2; }
die()  { echo -e "\033[1;31m[err ]\033[0m $*" >&2; exit 1; }

confirm() {
  local ans
  read -r -p "$1 [y/N] " ans < /dev/tty
  [[ "${ans}" == [yY] ]] || die "Aborted"
}

usage() {
  cat <<EOF
Usage: onboard.sh [-p PROJECT_ID]
       onboard.sh --offboard [-p PROJECT_ID]
       onboard.sh --legacy-key [-p PROJECT_ID]

Connects a GCP project to JellyCloud: grants roles on the project to the
JellyCloud service account. No service accounts or keys are created in your
project.

  -p PROJECT_ID  target project (default: choose interactively)
  -a SA_EMAIL    JellyCloud service account, testing only (or env JELLY_SA)
                 default: ${JELLY_SA}
  --offboard     remove the roles of the JellyCloud service account
  --legacy-key   previous method: create a service account and a JSON key in the
                 project. Only for setups that still upload a key to JellyCloud.
  -h, --help     show this help
EOF
}

need_arg() { [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || die "Option $1 requires a value"; }

die_needs_policy_admin() {
  cat >&2 <<EOF

Key creation is blocked by org policy: $1
Lifting it needs orgpolicy.policy.set (roles/orgpolicy.policyAdmin),
granted at the organization or folder level - roles/owner is not enough.

Ask an organization admin either to grant that role to ${ACTIVE_ACCOUNT},
or to add the exception for this project themselves.
EOF
  die "Cannot change the key creation policy on ${PROJECT_ID}"
}

# Never let gcloud wait on a hidden prompt (e.g. "API not enabled, enable and
# retry? (y/N)"). Our own prompts read /dev/tty directly and are unaffected.
export CLOUDSDK_CORE_DISABLE_PROMPTS=1

# capture VAR cmd [args...]
# Puts the command's stdout in VAR. On failure, prints its stderr (indented)
# and returns its exit code - errors are shown, never silently swallowed.
capture() {
  local __var="$1"; shift
  local __err __out __rc
  __err="$(mktemp)"
  __out="$("$@" 2>"${__err}")" && __rc=0 || __rc=$?
  if ((__rc != 0)); then
    warn "Command failed (rc=${__rc}): $*"
    sed 's/^/      /' "${__err}" >&2
  fi
  rm -f "${__err}"
  printf -v "${__var}" '%s' "${__out}"
  return "${__rc}"
}

# Exit codes: 0 = enforced, 1 = not enforced, 2 = could not read.
# Callers must treat 2 as "unknown", never as "not enforced".
managed_enforced() {
  local out
  capture out gcloud org-policies describe "${MANAGED_CONSTRAINT}" \
    --project="${PROJECT_ID}" --effective --format=yaml || return 2
  grep -qE 'enforce: *true' <<<"${out}"
}

legacy_enforced() {
  local out
  capture out gcloud resource-manager org-policies describe "${LEGACY_CONSTRAINT}" \
    --project="${PROJECT_ID}" --effective --format=yaml || return 2
  grep -qE 'enforced: *(true|True)' <<<"${out}"
}

# api METHOD URL [JSON_BODY]
# Calls a Google API as the active gcloud account and prints the response.
# The token reaches curl on stdin, never on its command line (visible in ps).
api() {
  local method="$1" url="$2" body="${3:-}" token
  local args=(-sS -X "${method}" -H @- -H "Content-Type: application/json")
  command -v curl >/dev/null || { warn "curl not available"; return 1; }
  token="$(gcloud auth print-access-token 2>/dev/null)" \
    || { warn "Could not obtain an access token"; return 1; }
  [[ -n "${body}" ]] && args+=(-d "${body}")
  curl "${args[@]}" "${url}" 2>&1 <<<"Authorization: Bearer ${token}"
}

# Builds {"permissions":["a","b"]} from the arguments.
perms_json() {
  local out="" p
  for p in "$@"; do out+="\"${p}\","; done
  printf '{"permissions":[%s]}' "${out%,}"
}

test_perms() {
  local resp
  resp="$(api POST \
    "https://cloudresourcemanager.googleapis.com/v1/projects/${PROJECT_ID}:testIamPermissions" \
    "$(perms_json "$@")")" \
    || { warn "Permission check request failed, skipping it"; return 1; }

  if grep -q '"error"' <<<"${resp}"; then
    warn "Permission check rejected: $(tr -d '\n' <<<"${resp}" | cut -c1-200)"
    return 1
  fi
  printf '%s' "${resp}"
}

# check_perms HINT PERMISSION...
# Dies with HINT if the active account lacks any of the permissions on the
# project. If the check itself cannot run, warns and continues.
check_perms() {
  local hint="$1"; shift
  local granted perm missing=()
  if ! granted="$(test_perms "$@")"; then
    warn "Continuing without a permission check - a later step may fail"
    return 0
  fi
  for perm in "$@"; do
    grep -q "\"${perm}\"" <<<"${granted}" || missing+=("${perm}")
  done
  if ((${#missing[@]} > 0)); then
    {
      echo
      echo "The account ${ACTIVE_ACCOUNT} is missing these permissions on ${PROJECT_ID}:"
      echo
      printf '  - %s\n' "${missing[@]}"
      echo
      echo "${hint}"
    } >&2
    die "Insufficient permissions on project ${PROJECT_ID}"
  fi
  log "Permissions: OK"
}

# Checked before enabling Compute Engine: an unbilled project fails fast here
# with a clear message instead of an obscure "services enable" error later.
check_billing() {
  local state
  log "Enabling Cloud Billing API (needed to read billing status)"
  gcloud services enable cloudbilling.googleapis.com --project="${PROJECT_ID}" \
    || warn "Could not enable cloudbilling.googleapis.com - billing status may be unreadable"

  capture state gcloud billing projects describe "${PROJECT_ID}" \
    --format='value(billingEnabled)' || state="UNKNOWN"

  case "${state}" in
    True|true)
      log "Billing: enabled"
      ;;
    False|false)
      cat >&2 <<EOF

This project has no billing account linked, so the Compute Engine API cannot
be enabled. Link a billing account first, then re-run this script:

  gcloud billing accounts list
  gcloud billing projects link ${PROJECT_ID} --billing-account=<ACCOUNT_ID>

Or in the console: Billing > Link a billing account. Linking requires the
roles/billing.user role on the billing account itself.
EOF
      die "Billing is not enabled for project ${PROJECT_ID}"
      ;;
    *)
      warn "Could not verify billing status (see error above)"
      warn "If no billing account is linked, enabling compute.googleapis.com will fail"
      ;;
  esac
}

die_domain_restricted() {
  cat >&2 <<EOF

Your organization policy does not allow granting roles to principals outside
your organization (domain restricted sharing: iam.allowedPolicyMemberDomains
or iam.managed.allowedPolicyMembers).

Ask an organization policy administrator to allow this principal on project
${PROJECT_ID}, or on its folder or organization:

  serviceAccount:${JELLY_SA}

iam.managed.allowedPolicyMembers can allow this single principal without
trusting the whole JellyCloud organization. See ${DRS_DOCS}
Then re-run this script.
EOF
  die "Domain restricted sharing blocks ${JELLY_SA} on ${PROJECT_ID}"
}

grant_role() {
  local role="$1" err
  err="$(mktemp)"
  if gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
      --member="serviceAccount:${JELLY_SA}" \
      --role="${role}" \
      --condition=None \
      --quiet >/dev/null 2>"${err}"; then
    rm -f "${err}"
    return 0
  fi
  if grep -qiE 'permitted customer|allowedPolicyMember' "${err}"; then
    rm -f "${err}"
    die_domain_restricted
  fi
  sed 's/^/      /' "${err}" >&2
  rm -f "${err}"
  die "Could not grant ${role}. The account needs roles/owner or roles/resourcemanager.projectIamAdmin on ${PROJECT_ID} (roles/editor is not enough)."
}

show_jelly_roles() {
  gcloud projects get-iam-policy "${PROJECT_ID}" \
    --flatten="bindings[].members" \
    --filter="bindings.members:serviceAccount:${JELLY_SA}" \
    --format="value(bindings.role)"
}

# ========================= default: onboard =============================
onboard() {
  echo "  JellyCloud SA  : ${JELLY_SA}"
  echo "  Roles          :"
  printf '    %s\n' "${ROLES[@]}"
  confirm "Grant these roles to JellyCloud on ${PROJECT_ID}?"

  check_perms "Ask a project owner for roles/owner, or for roles/editor together with
roles/resourcemanager.projectIamAdmin, then re-run this script." \
    serviceusage.services.enable \
    resourcemanager.projects.setIamPolicy
  check_billing

  log "Enabling APIs: ${APIS[*]}"
  gcloud services enable "${APIS[@]}" --project="${PROJECT_ID}"

  local role
  for role in "${ROLES[@]}"; do
    log "Granting ${role} to ${JELLY_SA}"
    grant_role "${role}"
  done

  log "Verifying granted roles"
  show_jelly_roles | sed 's/^/  /'

  cat <<EOF

============================================================
 Done
------------------------------------------------------------
 Project ID     : ${PROJECT_ID}
 Project number : ${PROJECT_NUMBER}
 JellyCloud SA  : ${JELLY_SA}
------------------------------------------------------------
 Enter the Project ID in the JellyCloud Console under
 Providers > Google Cloud.
============================================================
EOF
}

# ============================ --offboard ================================
offboard() {
  confirm "Remove all roles of ${JELLY_SA} from ${PROJECT_ID}?"

  check_perms "Ask a project owner for roles/owner, then re-run this script." \
    resourcemanager.projects.setIamPolicy

  local roles role
  capture roles show_jelly_roles || die "Could not read the IAM policy of ${PROJECT_ID}"
  if [[ -z "${roles}" ]]; then
    log "No roles granted to ${JELLY_SA}"
  else
    while IFS= read -r role; do
      [[ -n "${role}" ]] || continue
      log "Removing ${role}"
      gcloud projects remove-iam-policy-binding "${PROJECT_ID}" \
        --member="serviceAccount:${JELLY_SA}" \
        --role="${role}" \
        --all \
        --quiet >/dev/null \
        || die "Could not remove ${role} from ${JELLY_SA}"
    done <<<"${roles}"
  fi

  cat <<EOF

============================================================
 Done: JellyCloud has no access to ${PROJECT_ID}.
 The APIs stay enabled, because your own workloads may use them.
============================================================
EOF
}

# ============================== arguments ===============================
MODE="onboard"     # onboard | offboard | legacy-key
PROJECT_ID=""

set_mode() {
  [[ "${MODE}" == "onboard" || "${MODE}" == "$1" ]] \
    || die "--offboard and --legacy-key cannot be combined"
  MODE="$1"
}

while (($# > 0)); do
  case "$1" in
    -p) need_arg "$@"; PROJECT_ID="$2"; shift 2 ;;
    -a) need_arg "$@"; JELLY_SA="$2"; shift 2 ;;
    --offboard) set_mode offboard; shift ;;
    --legacy-key) set_mode legacy-key; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done

[[ "${JELLY_SA}" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]@[a-z][a-z0-9-]{4,28}[a-z0-9]\.iam\.gserviceaccount\.com$ ]] \
  || die "Invalid JellyCloud service account '${JELLY_SA}'"

# ====================== 0. select the target project ====================
command -v gcloud >/dev/null || die "gcloud not found"

[[ -e /dev/tty ]] || die "No terminal available. Run this script interactively."

ACTIVE_ACCOUNT="$(gcloud config get-value account 2>/dev/null || echo '?')"

# Project pre-selected in this Cloud Shell session, offered as the default.
DEFAULT_PROJECT="${DEVSHELL_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
[[ "${DEFAULT_PROJECT}" == "(unset)" ]] && DEFAULT_PROJECT=""

PROJECT_ROWS=()
if [[ -z "${PROJECT_ID}" ]]; then
  log "Projects available to ${ACTIVE_ACCOUNT}"
  # while-read instead of mapfile: mapfile is bash 4+, macOS ships bash 3.2.
  while IFS= read -r row; do
    [[ -n "${row}" ]] || continue
    PROJECT_ROWS+=("${row}")
  done < <(gcloud projects list \
    --filter='lifecycleState:ACTIVE' \
    --format='value[separator="|"](projectId,name,projectNumber)' \
    --sort-by=projectId 2>/dev/null || true)

  if ((${#PROJECT_ROWS[@]} == 0)); then
    warn "Could not list projects (no resourcemanager.projects.list permission, or none available)"
    [[ -n "${DEFAULT_PROJECT}" ]] || \
      die "No project to work with. Run: gcloud config set project <PROJECT_ID>"
    PROJECT_ID="${DEFAULT_PROJECT}"
    log "Falling back to the session project: ${PROJECT_ID}"
  else
    printf '\n    %-4s %-32s %-30s %s\n' "#" "PROJECT ID" "NAME" "NUMBER"
    idx=0
    for row in "${PROJECT_ROWS[@]}"; do
      idx=$((idx + 1))
      row_id="${row%%|*}"
      row_name="$(cut -d'|' -f2 <<<"${row}")"
      row_num="${row##*|}"
      mark="  "
      [[ "${row_id}" == "${DEFAULT_PROJECT}" ]] && mark=" *"
      printf '%s  %-4s %-32s %-30s %s\n' "${mark}" "${idx}" "${row_id}" "${row_name}" "${row_num}"
    done
    echo
    echo "  * = project selected in this Cloud Shell session"

    while :; do
      hint="1-${idx}"
      [[ -n "${DEFAULT_PROJECT}" ]] && hint="${hint}, Enter = ${DEFAULT_PROJECT}"
      read -r -p "Select project [${hint}, m = type an ID]: " choice < /dev/tty

      if [[ -z "${choice}" && -n "${DEFAULT_PROJECT}" ]]; then
        PROJECT_ID="${DEFAULT_PROJECT}"
        break
      elif [[ "${choice}" == [mM] ]]; then
        read -r -p "Project ID: " PROJECT_ID < /dev/tty
        [[ -n "${PROJECT_ID}" ]] && break
      elif [[ "${choice}" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= idx)); then
        PROJECT_ID="${PROJECT_ROWS[choice - 1]%%|*}"
        break
      fi
      warn "Invalid selection"
    done
  fi
fi

capture PROJECT_INFO gcloud projects describe "${PROJECT_ID}" \
  --format='value[separator="|"](name,projectNumber,lifecycleState)' \
  || die "No access to project ${PROJECT_ID}"
PROJECT_NAME="${PROJECT_INFO%%|*}"
PROJECT_NUMBER="$(cut -d'|' -f2 <<<"${PROJECT_INFO}")"
PROJECT_STATE="${PROJECT_INFO##*|}"

[[ "${PROJECT_STATE}" == "ACTIVE" ]] || die "Project state is ${PROJECT_STATE}, expected ACTIVE"

log "Target project"
echo "  Name           : ${PROJECT_NAME}"
echo "  Project ID     : ${PROJECT_ID}"
echo "  Project number : ${PROJECT_NUMBER}"
echo "  Account        : ${ACTIVE_ACCOUNT}"

case "${MODE}" in
  onboard)  onboard;  exit 0 ;;
  offboard) offboard; exit 0 ;;
esac

# ===================== legacy mode (--legacy-key) =======================
# Everything below runs only with --legacy-key.
warn "--legacy-key creates a service account and a long-lived JSON key in your project.
       Use it only if JellyCloud asked you to. The default method needs neither."
confirm "Onboard this project with a service account key?"

# ================= temporary location for the key file =================
KEY_DIR="$(mktemp -d "${HOME}/.jc-key.XXXXXX")"
KEY_FILE="${KEY_DIR}/${SA_NAME}-${PROJECT_ID}.json"

cleanup() {
  if [[ -f "${KEY_FILE}" ]]; then
    shred -uz "${KEY_FILE}" 2>/dev/null || rm -f "${KEY_FILE}"
    echo -e "\n\033[1;34m==>\033[0m Local key copy wiped"
  fi
  rm -rf "${KEY_DIR}"
}
trap cleanup EXIT INT TERM

# ==================== permissions pre-flight check =====================
check_perms "The roles/editor role is not sufficient: it can enable APIs and create
service accounts, but it cannot grant IAM roles. Ask a project owner for
roles/owner, or for roles/resourcemanager.projectIamAdmin in addition to
the current role, then re-run this script." \
  serviceusage.services.enable \
  iam.serviceAccounts.create \
  iam.serviceAccountKeys.create \
  resourcemanager.projects.setIamPolicy

HAS_ORGPOLICY_PERM=false
if ORGPOLICY_PERM="$(test_perms orgpolicy.policy.set)"; then
  grep -q '"orgpolicy.policy.set"' <<<"${ORGPOLICY_PERM}" && HAS_ORGPOLICY_PERM=true
fi

# ======================= billing pre-flight check ======================
check_billing

# ================== key-creation policy pre-flight =====================
log "Enabling preflight APIs: ${PREFLIGHT_APIS[*]}"
gcloud services enable "${PREFLIGHT_APIS[@]}" --project="${PROJECT_ID}" \
  || die "Could not enable the APIs needed to read org policy"

MANAGED_BLOCKED=false
LEGACY_BLOCKED=false
UNREADABLE=()

# rc pattern on purpose: under set -e a bare call returning 1/2 would exit,
# and "if managed_enforced" would treat 2 (unreadable) as "not enforced".
rc=0; managed_enforced || rc=$?
case "${rc}" in
  0) MANAGED_BLOCKED=true ;;
  2) UNREADABLE+=("${MANAGED_CONSTRAINT}") ;;
esac

rc=0; legacy_enforced || rc=$?
case "${rc}" in
  0) LEGACY_BLOCKED=true ;;
  2) UNREADABLE+=("${LEGACY_CONSTRAINT}") ;;
esac

if ((${#UNREADABLE[@]} > 0)); then
  die "Could not read key-creation policy (${UNREADABLE[*]}) - refusing to assume it is not enforced"
fi

BLOCKED_BY=()
[[ "${MANAGED_BLOCKED}" == "true" ]] && BLOCKED_BY+=("${MANAGED_CONSTRAINT}")
[[ "${LEGACY_BLOCKED}"  == "true" ]] && BLOCKED_BY+=("${LEGACY_CONSTRAINT}")

if ((${#BLOCKED_BY[@]} > 0)); then
  log "Key creation is blocked by: ${BLOCKED_BY[*]}"
  [[ "${HAS_ORGPOLICY_PERM}" == "true" ]] || die_needs_policy_admin "${BLOCKED_BY[*]}"
else
  log "Key creation policy: not enforced"
fi

# ========================== 1. enable APIs =============================
log "Enabling APIs: ${APIS[*]}"
gcloud services enable "${APIS[@]}" --project="${PROJECT_ID}"

# ============= 2. allow service account key creation ===================
POLICY_CHANGED=false

allow_key_creation() {
  local f

  # --- managed constraint (the one named in the onboarding task) ---
  if [[ "${MANAGED_BLOCKED}" == "true" ]]; then
    echo "Project-level policy before the change (keep for your records):"
    # stderr hidden on purpose: NOT_FOUND here just means the policy is inherited
    gcloud org-policies describe "${MANAGED_CONSTRAINT}" \
      --project="${PROJECT_ID}" --format=yaml 2>/dev/null \
      || echo "  none - this project inherits the policy from its folder/organization"

    f="$(mktemp)"
    cat >"${f}" <<EOF
name: projects/${PROJECT_ID}/policies/${MANAGED_CONSTRAINT}
spec:
  rules:
  - enforce: false
EOF
    gcloud org-policies set-policy "${f}" --project="${PROJECT_ID}" \
      || { rm -f "${f}"; die_needs_policy_admin "${MANAGED_CONSTRAINT}"; }
    rm -f "${f}"
    log "Added a project-level exception: enforce=false"
    POLICY_CHANGED=true
  else
    log "${MANAGED_CONSTRAINT}: not enforced, nothing to change"
  fi

  # --- legacy constraint (older projects may still carry this form) ---
  if [[ "${LEGACY_BLOCKED}" == "true" ]]; then
    log "Lifting the legacy ${LEGACY_CONSTRAINT}"
    gcloud resource-manager org-policies disable-enforce "${LEGACY_CONSTRAINT}" \
      --project="${PROJECT_ID}" \
      || die_needs_policy_admin "${LEGACY_CONSTRAINT}"
    POLICY_CHANGED=true
  fi
}

allow_key_creation

if [[ "${POLICY_CHANGED}" == "true" ]]; then
  log "Waiting 60s for the policy change to propagate"
  sleep 60
fi

# ======================= 3. service account ============================
SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

if gcloud iam service-accounts describe "${SA_EMAIL}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  log "Service account already exists: ${SA_EMAIL}"
else
  log "Creating service account: ${SA_EMAIL}"
  gcloud iam service-accounts create "${SA_NAME}" \
    --display-name="${SA_DISPLAY}" \
    --description="Managed by JellyCloud" \
    --project="${PROJECT_ID}"
  sleep 10
fi

# =========================== 4. IAM roles ==============================
for role in "${ROLES[@]}"; do
  log "Granting ${role}"
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="${role}" \
    --condition=None \
    --quiet >/dev/null \
    || die "Could not grant ${role}. The account needs roles/owner or roles/resourcemanager.projectIamAdmin on ${PROJECT_ID} (roles/editor is not enough)."
done

# ============================ 5. JSON key ==============================
log "Creating JSON key (temporary, in ${KEY_DIR})"
for attempt in 1 2 3 4 5; do
  if gcloud iam service-accounts keys create "${KEY_FILE}" \
        --iam-account="${SA_EMAIL}" \
        --key-file-type=json \
        --project="${PROJECT_ID}"; then
    break
  fi
  [[ "${attempt}" == "5" ]] && die "Key creation failed. Check org policy ${MANAGED_CONSTRAINT}."
  warn "Attempt ${attempt} failed, retrying in 30s"
  sleep 30
done

# ========================= 6. hand the key over ========================
# Cloud Shell: push the key to the browser, keep no copy.
# Local run:   save the key next to where the script was started (it is
#              needed later), falling back to $HOME, then to printing it.
KEY_SUMMARY="handed over, no copy left on disk"

print_key() {
  echo "Copy everything between the markers into a file named"
  echo "${SA_NAME}-${PROJECT_ID}.json:"
  echo "----- BEGIN KEY -----"
  cat "${KEY_FILE}"
  echo "----- END KEY -----"
  read -r -p "Copied? Press Enter to wipe the temporary copy: " _ < /dev/tty
}

# Copies the key to the first writable of $PWD and $HOME, never overwriting
# an existing file. Prints the destination path on success.
save_key_locally() {
  local dir dest
  for dir in "${PWD}" "${HOME}"; do
    [[ -d "${dir}" && -w "${dir}" ]] || continue
    dest="${dir}/${SA_NAME}-${PROJECT_ID}.json"
    if [[ -e "${dest}" ]]; then
      dest="${dir}/${SA_NAME}-${PROJECT_ID}-$(date +%Y%m%d-%H%M%S).json"
    fi
    [[ -e "${dest}" ]] && continue
    if cp "${KEY_FILE}" "${dest}" && chmod 600 "${dest}"; then
      printf '%s' "${dest}"
      return 0
    fi
    rm -f "${dest}"
  done
  return 1
}

if command -v cloudshell >/dev/null 2>&1; then
  log "Pushing the key to your browser"
  if cloudshell download "${KEY_FILE}"; then
    echo
    echo "Confirm the download in the browser dialog."
    read -r -p "Downloaded? Press Enter to wipe the local copy: " _ < /dev/tty
  else
    warn "Browser download failed - printing the key instead"
    print_key
  fi
else
  log "Saving the key to a local file"
  if KEY_PATH="$(save_key_locally)"; then
    KEY_SUMMARY="${KEY_PATH}"
    cat <<EOF
  Key saved to: ${KEY_PATH}
  Readable only by you (mode 600). It grants access to ${PROJECT_ID}:
  upload it to JellyCloud, then store it securely or delete it.
EOF
  else
    warn "Could not write the key to ${PWD} or ${HOME} - printing it instead"
    print_key
  fi
fi

# ============================= 8. summary ==============================
log "Verifying granted roles"
gcloud projects get-iam-policy "${PROJECT_ID}" \
  --flatten="bindings[].members" \
  --filter="bindings.members:serviceAccount:${SA_EMAIL}" \
  --format="table(bindings.role)"

cat <<EOF

============================================================
 Done
------------------------------------------------------------
 Project name   : ${PROJECT_NAME}
 Project ID     : ${PROJECT_ID}
 Project number : ${PROJECT_NUMBER}
 Service account: ${SA_EMAIL}
 Key            : ${KEY_SUMMARY}
============================================================
EOF
