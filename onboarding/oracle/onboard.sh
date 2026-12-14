#!/usr/bin/env bash
# JellyCloud – Oracle Cloud (OCI) onboarding
#
# Run in OCI Cloud Shell (Console → Developer tools → Cloud Shell) as a tenancy
# administrator. Automates https://docs.jellycloud.io/cloud-providers/oracle :
#   compartment → group → dedicated user → membership → policy → API key
#   → end-to-end validation as the new user → config preview for JellyCloud.
#
# One compartment = one JellyCloud environment. Identity resources are named
# after the compartment: <compartment>_group, <compartment>_user, <compartment>_policy.
# Re-running with the same compartment reuses everything that already exists.
# Identity domain: chosen by the user (Default recommended). Secondary domains are
# handled through the Identity Domains (SCIM) API; new domains must be created
# manually first.
#
# Also runs locally on bash 3.2+ (macOS default): avoid bash 4 features such
# as mapfile and ${var,,}.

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

set -Eeuo pipefail

PROPAGATION_TIMEOUT=300   # seconds to wait for new key + policy to take effect

# ---------- helpers ----------
c_red=$'\e[31m'; c_grn=$'\e[32m'; c_ylw=$'\e[33m'; c_bld=$'\e[1m'; c_off=$'\e[0m'
step() { printf '\n%s== %s ==%s\n' "$c_bld" "$*" "$c_off"; }
ok()   { printf '  %s✔%s %s\n' "$c_grn" "$c_off" "$*"; }
warn() { printf '  %s!%s %s\n' "$c_ylw" "$c_off" "$*"; }
die()  { printf '\n%s✖ %s%s\n' "$c_red" "$*" "$c_off" >&2; exit 1; }
ask()  { local a; read -r -p "  $1 " a; printf '%s' "${a:-${2:-}}"; }
confirm() { local a; a=$(ask "$1 [${2:-n}]" "${2:-n}"); [[ $a =~ ^[Yy] ]]; }
# Report the failing command once (command substitutions inherit the trap via set -E).
on_err() { local line=$1 cmd=$2; (( BASH_SUBSHELL == 0 )) || return 0; die "Failed at line $line: $cmd"; }
trap 'on_err $LINENO "$BASH_COMMAND"' ERR

# OCI CLI as the admin running Cloud Shell. Empty list results print nothing,
# so normalise to {"data":[]} to keep jq happy.
ocj() {
  local out err
  err=$(mktemp)
  if ! out=$(oci "$@" 2>"$err"); then
    printf '%s\n' "$(cat "$err")" >&2; rm -f "$err"; return 1
  fi
  rm -f "$err"
  [[ -n $out ]] && printf '%s' "$out" || printf '{"data":[]}'
}
# IAM writes must go to the home region.
iam() { ocj iam "$@" --region "$HOME_REGION"; }

# OCI CLI as the NEW user (API key), isolated from Cloud Shell's own auth.
as_jc() {
  env -u OCI_CLI_AUTH -u OCI_CLI_PROFILE -u OCI_CLI_CONFIG_FILE -u OCI_CONFIG_FILE \
    oci --config-file "$VALIDATION_CFG" --profile DEFAULT --auth api_key "$@"
}

retry_as_jc() {  # retry_as_jc <label> <oci args...>
  local label=$1; shift
  local deadline=$((SECONDS + PROPAGATION_TIMEOUT)) err
  while :; do
    if err=$(as_jc "$@" 2>&1 >/dev/null); then ok "$label"; return 0; fi
    if (( SECONDS >= deadline )); then
      warn "$label FAILED: $(grep -m1 -oE '"(code|message)": "[^"]*"' <<<"$err" | head -1)"
      return 1
    fi
    sleep 15
  done
}

# ---------- 0. preflight ----------
step "Preflight"
for b in oci jq openssl; do command -v "$b" >/dev/null || die "'$b' not found. Run this in OCI Cloud Shell."; done
ok "oci $(oci --version), jq, openssl present"

TENANCY="${OCI_TENANCY:-}"
if [[ -z $TENANCY ]]; then
  TENANCY=$(ask "Tenancy OCID (Profile → Tenancy):")
fi
[[ $TENANCY =~ ^ocid1\.tenancy\. ]] || die "Not a tenancy OCID: $TENANCY"

regions=$(ocj iam region-subscription list --tenancy-id "$TENANCY") \
  || die "Cannot call OCI as the current user. Is Cloud Shell authenticated?"
HOME_REGION=$(jq -r '.data[] | select(."is-home-region") | ."region-name"' <<<"$regions")
[[ -n $HOME_REGION ]] || die "Could not determine home region."
TENANCY_NAME=$(ocj iam tenancy get --tenancy-id "$TENANCY" --region "$HOME_REGION" | jq -r '.data.name')
ok "Tenancy: $TENANCY_NAME  (home region: $HOME_REGION)"

# Who is running this? Cloud Shell exposes it via env or the delegation token (JWT 'sub').
CALLER_ID="${OCI_CS_USER_OCID:-}"
if [[ -z $CALLER_ID && -r /etc/oci/delegation_token ]]; then
  CALLER_ID=$(cut -d. -f2 /etc/oci/delegation_token | tr '_-' '/+' \
    | { p=$(cat); while (( ${#p} % 4 )); do p+="="; done; printf '%s' "$p"; } \
    | base64 -d 2>/dev/null | jq -r '.sub // empty' 2>/dev/null) || true
fi
[[ $CALLER_ID =~ ^ocid1\.user\. ]] || CALLER_ID=""
if [[ -n $CALLER_ID ]]; then
  caller_name=$(iam user get --user-id "$CALLER_ID" 2>/dev/null | jq -r '.data.name // "?"') || caller_name="?"
  ok "Running as: $caller_name"
fi

# Admin check: these reads in the root compartment need tenancy-level IAM rights.
iam policy list -c "$TENANCY" --limit 1 >/dev/null \
  || die "You cannot read policies in the root compartment. Run as a tenancy administrator."
iam group list -c "$TENANCY" --limit 1 >/dev/null \
  || die "You cannot read groups. Run as a tenancy administrator."
ok "Caller can manage IAM in the root compartment"

# ---------- 1. compartment ----------
step "1. Compartment (root tenancy is not allowed)"
comps=$(iam compartment list -c "$TENANCY" --compartment-id-in-subtree true \
          --access-level ACCESSIBLE --lifecycle-state ACTIVE --all)
comp_list=$(jq -r --arg root "$TENANCY" '
  .data as $c | ($c | map({key: .id, value: .}) | from_entries) as $m
  | def p($id): if ($id == $root) or ($m[$id] == null) then ""
                else p($m[$id]["compartment-id"]) + "/" + $m[$id].name end;
  $c | map({id, path: p(.id)}) | sort_by(.path) | .[] | "\(.id)\t\(.path)"' <<<"$comps")
# while-read instead of mapfile: mapfile is bash 4+, macOS ships bash 3.2.
rows=()
while IFS= read -r row; do
  [[ -n $row ]] || continue
  rows+=("$row")
done <<<"$comp_list"

COMPARTMENT=""
if (( ${#rows[@]} )); then
  for i in "${!rows[@]}"; do printf '  %3d) %s\n' "$((i+1))" "${rows[$i]#*$'\t'}"; done
  printf '    n) Create a new compartment\n'
  choice=$(ask "Select a compartment [n]:" n)
else
  warn "No compartments found besides root."
  choice=n
fi

if [[ $choice =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#rows[@]} )); then
  COMPARTMENT=${rows[$((choice-1))]%%$'\t'*}
elif [[ $choice =~ ^ocid1\.compartment\. ]]; then
  COMPARTMENT=$choice
elif [[ $choice =~ ^[Nn]$ ]]; then
  name=$(ask "New compartment name [jellycloud]:" jellycloud)
  [[ $name =~ ^[A-Za-z0-9._-]{1,100}$ ]] || die "Invalid name (letters, digits, . _ - ; max 100)."
  parent=$(ask "Parent compartment OCID [root]:" "$TENANCY")
  dup=$(iam compartment list -c "$parent" --name "$name" --all | jq -r '.data[0].id // empty')
  if [[ -n $dup ]]; then
    warn "A compartment named '$name' already exists under that parent – reusing it."
    COMPARTMENT=$dup
  else
    COMPARTMENT=$(iam compartment create -c "$parent" --name "$name" \
      --description "JellyCloud managed capacity" --wait-for-state ACTIVE | jq -r '.data.id')
    ok "Created compartment $name"
  fi
else
  die "Invalid selection: $choice"
fi

[[ $COMPARTMENT != "$TENANCY" ]] || die "The root compartment is not allowed. Pick or create a child compartment."
cinfo=$(iam compartment get -c "$COMPARTMENT")
[[ $(jq -r '.data."lifecycle-state"' <<<"$cinfo") == ACTIVE ]] || die "Compartment is not ACTIVE."
COMPARTMENT_NAME=$(jq -r '.data.name' <<<"$cinfo")
ok "Compartment: $COMPARTMENT_NAME ($COMPARTMENT)"

# Names derived from the compartment (one compartment = one environment).
BASE=${COMPARTMENT_NAME//[^A-Za-z0-9_.-]/_}
JC_GROUP="${BASE}_group"
JC_USER="${BASE}_user"
JC_POLICY="${BASE}_policy"
# Output files go straight into $HOME (Cloud Shell download works best without folders).
KEY="$HOME/$BASE-jellycloud-key.pem"
PREVIEW="$HOME/$BASE-jellycloud-configuration.txt"
printf '    group: %s   user: %s   policy: %s\n' "$JC_GROUP" "$JC_USER" "$JC_POLICY"

# Collision guard: two compartments with the same name (different parents)
# would map to the same identity resources.
EXISTING_POLICY=$(iam policy list -c "$TENANCY" --name "$JC_POLICY" --all | jq -c '.data[0] // empty')
if [[ -n $EXISTING_POLICY ]] && ! jq -e --arg c "$COMPARTMENT" 'any(.statements[]; contains($c))' <<<"$EXISTING_POLICY" >/dev/null; then
  die "Policy '$JC_POLICY' exists but grants a different compartment (same name elsewhere?). Rename one of the compartments and re-run."
fi


# ---------- 2. identity domain ----------
step "2. Identity domain"
# Domains can live in any compartment; search root + all compartments listed above.
ncomp=$(jq '.data | length' <<<"$comps")
printf '    searching root + %s compartments…\n' "$ncomp"
domains='[]'
for cid in "$TENANCY" $(jq -r '.data[].id' <<<"$comps"); do
  d=$(iam domain list -c "$cid" --lifecycle-state ACTIVE --all 2>/dev/null) || continue
  domains=$(jq -c --argjson add "$(jq -c '.data' <<<"$d")" '. + $add' <<<"$domains")
done
# Default first, then by name.
domains=$(jq -c 'sort_by((if .type == "DEFAULT" then 0 else 1 end), ."display-name")' <<<"$domains")
ndom=$(jq 'length' <<<"$domains")

DOMAIN_MODE=iam   # iam = Default domain / legacy IAM API; scim = secondary domain
DOMAIN_NAME=""; DOMAIN_URL=""
if (( ndom == 0 )); then
  ok "Tenancy has no identity domains (legacy IAM) – using IAM directly"
else
  jq -r 'to_entries[] | "  \(.key + 1 | tostring | (" " * (3 - length)) + .)) \(.value."display-name")  [\(.value.type), \(.value."license-type" // "-")]\(if .value.type == "DEFAULT" then "  ← recommended" else "" end)"' <<<"$domains"
  printf '    n) Create a new domain\n'
  dchoice=$(ask "Select an identity domain [1]:" 1)
  if [[ $dchoice =~ ^[Nn]$ ]]; then
    cat <<EOF

  Create the domain manually, then re-run this script:
    Console → Identity & Security → Domains → Create domain
  To keep this environment self-contained, create it in compartment:
    $COMPARTMENT_NAME  ($COMPARTMENT)
  On re-run, select compartment '$COMPARTMENT_NAME' again; the new domain will be listed.
EOF
    exit 0
  fi
  [[ $dchoice =~ ^[0-9]+$ ]] && (( dchoice >= 1 && dchoice <= ndom )) || die "Invalid selection: $dchoice"
  dsel=$(jq -c ".[$((dchoice-1))]" <<<"$domains")
  DOMAIN_NAME=$(jq -r '."display-name"' <<<"$dsel")
  if [[ $(jq -r .type <<<"$dsel") != DEFAULT ]]; then
    DOMAIN_MODE=scim
    DOMAIN_URL=$(jq -r .url <<<"$dsel")
    [[ -n $DOMAIN_URL && $DOMAIN_URL != null ]] || die "Could not read the URL of domain $DOMAIN_NAME."
  fi
  ok "Domain: $DOMAIN_NAME"
fi

# Identity Domains (SCIM) API for secondary domains.
idd() { ocj identity-domains "$@" --endpoint "$DOMAIN_URL"; }
# Groups outside the Default domain must be domain-qualified in policies.
if [[ $DOMAIN_MODE == scim ]]; then GROUP_REF="'$DOMAIN_NAME'/'$JC_GROUP'"; else GROUP_REF=$JC_GROUP; fi

# ---------- 3. group ----------
step "3. Group '$JC_GROUP'"
if [[ $DOMAIN_MODE == iam ]]; then
  GROUP_ID=$(iam group list -c "$TENANCY" --name "$JC_GROUP" --all | jq -r '.data[0].id // empty')
else
  GROUP_ID=$(idd groups list --filter "displayName eq \"$JC_GROUP\"" | jq -r '.data.resources[0].id // empty')
fi
if [[ -n $GROUP_ID ]]; then
  ok "Reusing existing group"
elif [[ $DOMAIN_MODE == iam ]]; then
  GROUP_ID=$(iam group create -c "$TENANCY" --name "$JC_GROUP" \
    --description "JellyCloud service group for compartment $COMPARTMENT_NAME" --wait-for-state ACTIVE | jq -r '.data.id')
  ok "Created group"
else
  GROUP_ID=$(idd group create --schemas '["urn:ietf:params:scim:schemas:core:2.0:Group"]' \
    --display-name "$JC_GROUP" | jq -r '.data.id')
  ok "Created group in domain $DOMAIN_NAME"
fi

# ---------- 4. user ----------
step "4. User '$JC_USER'"
SCIM_USER_ID=""   # domain-internal id (scim mode); USER_ID is always the OCID
if [[ $DOMAIN_MODE == iam ]]; then
  USER_ID=$(iam user list -c "$TENANCY" --name "$JC_USER" --all | jq -r '.data[0].id // empty')
else
  u=$(idd users list --filter "userName eq \"$JC_USER\"" --attributes "ocid,active" | jq -c '.data.resources[0] // empty')
  u=${u:-'{}'}
  USER_ID=$(jq -r '.ocid // empty' <<<"$u")
  SCIM_USER_ID=$(jq -r '.id // empty' <<<"$u")
fi

if [[ -n $USER_ID ]]; then
  ok "Reusing existing user"
else
  # Default the email to the invoking user's (Cloud Shell knows who you are).
  caller_email=""
  if [[ -n $CALLER_ID ]]; then
    caller_email=$(iam user get --user-id "$CALLER_ID" 2>/dev/null | jq -r '.data.email // empty') || true
  fi
  desc="JellyCloud service user for compartment $COMPARTMENT_NAME (API key only)"
  while :; do
    if [[ -n $caller_email ]]; then
      email=$(ask "Email for the service user [$caller_email]:" "$caller_email")
    else
      email=$(ask "Email for the service user (required in identity-domain tenancies):")
    fi
    if [[ $DOMAIN_MODE == iam ]]; then
      args=(-c "$TENANCY" --name "$JC_USER" --description "$desc" --wait-for-state ACTIVE)
      [[ -n $email ]] && args+=(--email "$email")
      if created=$(iam user create "${args[@]}"); then
        USER_ID=$(jq -r '.data.id' <<<"$created"); break
      fi
    else
      emails=$(jq -nc --arg e "$email" 'if $e == "" then [] else [{value: $e, type: "work", primary: true}] end')
      if created=$(idd user create --schemas '["urn:ietf:params:scim:schemas:core:2.0:User"]' \
            --user-name "$JC_USER" --name '{"familyName":"JellyCloud"}' \
            --description "$desc" --emails "$emails"); then
        USER_ID=$(jq -r '.data.ocid' <<<"$created")
        SCIM_USER_ID=$(jq -r '.data.id' <<<"$created"); break
      fi
    fi
    warn "User creation failed (see error above). If the email is rejected or must be unique, enter another one."
    caller_email=""
  done
  ok "Created user (no console password, API-key access only)"
fi

if [[ $DOMAIN_MODE == iam ]]; then
  ustate=$(iam user get --user-id "$USER_ID" | jq -r '.data."lifecycle-state"')
  [[ $ustate == ACTIVE ]] || die "User is $ustate, expected ACTIVE."
else
  active=$(idd user get --user-id "$SCIM_USER_ID" --attributes active | jq -r '.data.active')
  [[ $active == true ]] || die "User is not active in domain $DOMAIN_NAME."
fi

# ---------- 5. membership ----------
step "5. Group membership"
if [[ $DOMAIN_MODE == iam ]]; then
  if iam group list-users --group-id "$GROUP_ID" --all | jq -e --arg u "$USER_ID" '.data[] | select(.id == $u)' >/dev/null; then
    ok "User already in group"
  else
    iam group add-user --group-id "$GROUP_ID" --user-id "$USER_ID" >/dev/null
    ok "Added user to group"
  fi
else
  if idd user get --user-id "$SCIM_USER_ID" --attributes groups \
       | jq -e --arg g "$GROUP_ID" '.data.groups // [] | any(.value == $g)' >/dev/null; then
    ok "User already in group"
  else
    idd group patch --group-id "$GROUP_ID" --schemas '["urn:ietf:params:scim:api:messages:2.0:PatchOp"]' \
      --operations "$(jq -nc --arg u "$SCIM_USER_ID" '[{op: "add", path: "members", value: [{value: $u, type: "User"}]}]')" >/dev/null
    ok "Added user to group"
  fi
fi

# ---------- 6. policy ----------
step "6. Policy '$JC_POLICY' (root compartment)"
# 'compartment id <ocid>' instead of the name: works for nested compartments
# and survives renames.
scope="compartment id $COMPARTMENT"
statements=$(jq -nc --arg g "$GROUP_REF" --arg s "$scope" '
  [ "Allow group \($g) to manage instance-family in \($s)",
    "Allow group \($g) to manage virtual-network-family in \($s)",
    "Allow group \($g) to manage volume-family in \($s)",
    "Allow group \($g) to manage app-catalog-listing in \($s)",
    "Allow group \($g) to manage object-family in \($s)",
    "Allow group \($g) to read instances in \($s)",
    "Allow group \($g) to inspect tenancies in tenancy" ]')
printf '%s\n' "$(jq -r '.[] | "    " + .' <<<"$statements")"

if [[ -z $EXISTING_POLICY ]]; then
  iam policy create -c "$TENANCY" --name "$JC_POLICY" --description "Permissions for JellyCloud in compartment $COMPARTMENT_NAME" \
    --statements "$statements" --wait-for-state ACTIVE >/dev/null
  ok "Created policy"
else
  # Reuse as is; only add statements that are missing (e.g. from an older version).
  missing=$(jq -c --argjson want "$statements" '[ $want[] as $w | select(any(.statements[]; ascii_downcase == ($w | ascii_downcase)) | not) | $w ]' <<<"$EXISTING_POLICY")
  if [[ $missing == "[]" ]]; then
    ok "Reusing existing policy"
  else
    if [[ $(jq length <<<"$missing") == $(jq length <<<"$statements") ]]; then
      warn "Existing policy grants a different group (e.g. one from another identity domain):"
      jq -r '.statements[] | "    " + .' <<<"$EXISTING_POLICY"
      warn "Statements for $GROUP_REF will be added. The old ones are kept – remove them in the Console if that group is no longer used."
    else
      warn "Existing policy is missing:"
      jq -r '.[] | "    " + .' <<<"$missing"
    fi
    confirm "Add the missing statements (existing ones are kept)? (y/n)" y || die "Aborted; policy left unchanged."
    iam policy update --policy-id "$(jq -r .id <<<"$EXISTING_POLICY")" \
      --statements "$(jq -c --argjson add "$missing" '.statements + $add' <<<"$EXISTING_POLICY")" \
      --version-date "" --force >/dev/null
    ok "Added missing statements"
  fi
fi

# ---------- 7. API key ----------
step "7. API signing key"
if [[ $DOMAIN_MODE == iam ]]; then
  nkeys=$(iam user api-key list --user-id "$USER_ID" | jq '[.data[] | select(."lifecycle-state" == "ACTIVE")] | length')
else
  nkeys=$(idd api-keys list --filter "user.value eq \"$SCIM_USER_ID\"" | jq '.data.resources // [] | length')
fi
(( nkeys < 3 )) || die "User already has $nkeys API keys (OCI max is 3). Delete one in the Console and re-run."

umask 077
PUB=$(mktemp)
[[ -e $KEY ]] && mv "$KEY" "$KEY.$(date +%s).bak" && warn "Backed up previous key file"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$KEY" 2>/dev/null
openssl pkey -in "$KEY" -pubout -out "$PUB"
# OCI fingerprints are MD5 of the DER public key. Cloud Shell's OpenSSL runs in
# FIPS mode where MD5 is disabled, so try non-OpenSSL implementations first.
DER=$(mktemp)
openssl pkey -in "$KEY" -pubout -outform DER -out "$DER"
md5_hex() {
  local h=""
  h=$(md5sum "$1" 2>/dev/null | awk '{print $1}') || h=""
  [[ $h =~ ^[0-9a-f]{32}$ ]] || h=$(python3 -c 'import hashlib,sys; print(hashlib.md5(open(sys.argv[1],"rb").read(), usedforsecurity=False).hexdigest())' "$1" 2>/dev/null) || h=""
  [[ $h =~ ^[0-9a-f]{32}$ ]] || h=$(openssl md5 -r "$1" 2>/dev/null | awk '{print $1}') || h=""
  [[ $h =~ ^[0-9a-f]{32}$ ]] && sed 's/../&:/g; s/:$//' <<<"$h"
  return 0
}
local_fp=$(md5_hex "$DER")
rm -f "$DER"

if [[ $DOMAIN_MODE == iam ]]; then
  FINGERPRINT=$(iam user api-key upload --user-id "$USER_ID" --key-file "$PUB" | jq -r '.data.fingerprint')
else
  # The Identity Domains CLI requires the fingerprint as input.
  [[ -n $local_fp ]] || die "Cannot compute the key fingerprint locally (MD5 unavailable); required for domain $DOMAIN_NAME."
  FINGERPRINT=$(idd api-key create --schemas '["urn:ietf:params:scim:schemas:oracle:idcs:apikey"]' \
    --key "$(cat "$PUB")" --fingerprint "$local_fp" \
    --user "$(jq -nc --arg u "$SCIM_USER_ID" '{value: $u}')" | jq -r '.data.fingerprint')
fi
[[ $FINGERPRINT =~ ^([0-9a-f]{2}:){15}[0-9a-f]{2}$ ]] || die "OCI returned an unexpected fingerprint: $FINGERPRINT"
if [[ -z $local_fp ]]; then
  warn "Could not compute the fingerprint locally (MD5 unavailable); using the one OCI returned."
elif [[ $FINGERPRINT != "$local_fp" ]]; then
  die "Fingerprint mismatch (OCI: $FINGERPRINT, local: $local_fp)."
fi
ok "Uploaded key, fingerprint $FINGERPRINT"

# JellyCloud creates a customer secret key (S3-compatible credentials) for this
# user to access the Object Storage it manages. OCI allows at most 2 per user.
if [[ $DOMAIN_MODE == iam ]]; then
  nsk=$(iam customer-secret-key list --user-id "$USER_ID" | jq '.data | length')
else
  nsk=$(idd customer-secret-keys list --filter "user.value eq \"$SCIM_USER_ID\"" | jq '.data.resources // [] | length')
fi
(( nsk < 2 )) || die "User already has $nsk customer secret keys (OCI max is 2); JellyCloud needs a free slot. Delete one and re-run."
ok "Customer secret key slots available: $((2 - nsk))"

# ---------- 8. validate as the new user ----------
step "8. Validating as '$JC_USER' (new keys/policies can take a few minutes)"
VALIDATION_CFG=$(mktemp)
trap 'rm -f "$VALIDATION_CFG"' EXIT
cat >"$VALIDATION_CFG" <<EOF
[DEFAULT]
user=$USER_ID
fingerprint=$FINGERPRINT
tenancy=$TENANCY
region=$HOME_REGION
key_file=$KEY
EOF

fail=0
retry_as_jc "Authenticate + inspect tenancies"      iam tenancy get --tenancy-id "$TENANCY"           || fail=1
retry_as_jc "List region subscriptions"             iam region-subscription list --tenancy-id "$TENANCY" || fail=1
retry_as_jc "instance-family in compartment"        compute instance list -c "$COMPARTMENT" --limit 1 || fail=1
retry_as_jc "virtual-network-family in compartment" network vcn list -c "$COMPARTMENT" --limit 1      || fail=1
retry_as_jc "volume-family in compartment"          bv volume list -c "$COMPARTMENT" --limit 1        || fail=1
retry_as_jc "app-catalog-listing in compartment"    compute pic subscription list -c "$COMPARTMENT" --limit 1 || fail=1
ns=$(as_jc os ns get 2>/dev/null | jq -r '.data // empty') || true
if [[ -n $ns ]]; then
  retry_as_jc "object-family in compartment"        os bucket list -c "$COMPARTMENT" -ns "$ns" --limit 1 || fail=1
else
  warn "Could not read Object Storage namespace as $JC_USER"; fail=1
fi

(( !fail )) || die "Validation failed. If you just created the policy, wait a few minutes and re-run (the script is idempotent)."

# ---------- 9. output ----------
step "9. Done [$COMPARTMENT_NAME] – paste into JellyCloud (Providers → Oracle → Connect)"
cat >"$PREVIEW" <<EOF
[DEFAULT]
user=$USER_ID
fingerprint=$FINGERPRINT
tenancy=$TENANCY
region=$HOME_REGION
key_file=<path to your private keyfile> # TODO
EOF
rm -f "$PUB"

printf '\n%sOracle configuration%s (paste into "Paste Oracle configuration"):\n\n' "$c_bld" "$c_off"
cat "$PREVIEW"
printf '\n%sCompartment OCID:%s %s\n' "$c_bld" "$c_off" "$COMPARTMENT"
printf '%sPrivate key file:%s %s\n' "$c_bld" "$c_off" "$KEY"
cat <<EOF

  Download the key: Cloud Shell menu (gear/⚙) → Download → $KEY
  After uploading it to JellyCloud, delete the files here:
    rm -f ~/"$BASE"-jellycloud-key.pem* ~/"$BASE"-jellycloud-configuration.txt
EOF
