#!/usr/bin/env bash
# JellyCloud AWS onboarding
#
# Creates the IAM role JellyCloud assumes in your AWS account (cross-account
# role with an External ID) and attaches the minimum EC2 permissions.
# Docs: https://docs.jellycloud.io/cloud-providers/aws
#
# Compatible with bash 3.2+ (macOS default shell), Linux and AWS CloudShell.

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

JELLY_ACCOUNT_ID="${JELLY_AWS_ACCOUNT_ID:-306298468661}"
ROLE_NAME="JellyCloudAccess"
POLICY_NAME="JellyCloudEC2"
EXTERNAL_ID=""
ACTION="onboard"
SPOT=""
YES=0

ACCOUNT_ID=""
PARTITION="aws"
CALLER_ARN=""
ROLE_EXISTS=0
TMP_DIR=""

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

usage() {
  cat <<EOF
JellyCloud AWS onboarding

Usage: $0 [options]
  -e EXTERNAL_ID   External ID for the trust policy (default: generated; when the role
                   already exists, its current External ID is kept)
  -r ROLE_NAME     IAM role name (default: $ROLE_NAME)
  --spot           also create the EC2 Spot service-linked role (needed once per account
                   to use Spot capacity; asked interactively if omitted)
  --no-spot        do not create the EC2 Spot service-linked role
  -y               non-interactive, skip confirmation
  --offboard       revoke JellyCloud access (delete the role and its inline policy)
  -h, --help       show this help

AWS credentials are taken from the usual AWS CLI configuration
(AWS_PROFILE, AWS_REGION, SSO, environment variables, CloudShell).

Required permissions:
  iam:GetRole, iam:CreateRole, iam:UpdateAssumeRolePolicy, iam:PutRolePolicy, iam:TagRole
  (iam:DeleteRolePolicy, iam:DeleteRole for --offboard;
   iam:CreateServiceLinkedRole for --spot), for example the IAMFullAccess policy.
EOF
}

need_arg() { [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || die "Option $1 requires a value (see --help)"; }

tty_available() { [[ -r /dev/tty ]] && { : </dev/tty; } 2>/dev/null; }

ask() {
  local v
  read -rp "$1" v </dev/tty || die "Could not read the answer"
  printf '%s' "$v"
}

confirm() {
  (( YES )) && return 0
  tty_available || die "No interactive terminal available. Rerun with -y"
  [[ "$(ask "$1 [y/N] ")" =~ ^[Yy]$ ]]
}

# Run aws, keep stderr for a readable explanation on failure
aws_q() { aws "$@" 2>"$TMP_DIR/err"; }

explain() {
  local e
  e=$(tr '[:upper:]' '[:lower:]' <"$TMP_DIR/err" 2>/dev/null || true)
  case "$e" in
    *accessdenied*|*"not authorized"*)
      echo "Your identity ($CALLER_ARN) is not allowed to manage IAM roles."
      echo "Ask an administrator for IAMFullAccess (or the permissions listed in --help)." ;;
    *expiredtoken*|*"token has expired"*|*"sso session"*|*invalidclienttokenid*)
      echo "Your AWS credentials have expired. Run 'aws sso login' or 'aws configure', then rerun." ;;
    *"unable to locate credentials"*)
      echo "No AWS credentials found. Run 'aws configure' or 'aws sso login', or use AWS CloudShell." ;;
    *malformedpolicydocument*|*"invalid principal"*)
      echo "AWS rejected the trust policy. Please send this output to JellyCloud support." ;;
    *"could not connect"*|*"connect timeout"*|*"name resolution"*)
      echo "Network error while contacting AWS. Check your connection or use AWS CloudShell." ;;
    *) echo "Unexpected error. Please send the full output of this script to JellyCloud support." ;;
  esac
}

fail() {
  printf '%s[x]%s %s\n' "$C_R" "$C_0" "$1" >&2
  explain | sed 's/^/    /' >&2
  if [[ -s "$TMP_DIR/err" ]]; then
    printf '    AWS CLI output:\n' >&2
    head -n 5 "$TMP_DIR/err" | sed 's/^/      /' >&2
  fi
  exit 1
}

new_external_id() {
  if command -v uuidgen >/dev/null 2>&1; then uuidgen | tr '[:upper:]' '[:lower:]'
  elif [[ -r /proc/sys/kernel/random/uuid ]]; then cat /proc/sys/kernel/random/uuid
  else od -An -N16 -tx1 /dev/urandom | tr -d ' \n'
  fi
}

write_trust_policy() {
  cat >"$1" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "AWS": "arn:${PARTITION}:iam::${JELLY_ACCOUNT_ID}:root" },
      "Action": "sts:AssumeRole",
      "Condition": {
        "StringEquals": { "sts:ExternalId": "${EXTERNAL_ID}" }
      }
    }
  ]
}
EOF
}

write_permissions_policy() {
  cat >"$1" <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "Instances",
      "Effect": "Allow",
      "Action": [
        "ec2:RunInstances",
        "ec2:StartInstances",
        "ec2:StopInstances",
        "ec2:TerminateInstances",
        "ec2:DescribeInstances",
        "ec2:CreateTags"
      ],
      "Resource": "*"
    },
    {
      "Sid": "Volumes",
      "Effect": "Allow",
      "Action": [
        "ec2:CreateVolume",
        "ec2:AttachVolume",
        "ec2:DetachVolume",
        "ec2:DeleteVolume",
        "ec2:DescribeVolumes"
      ],
      "Resource": "*"
    },
    {
      "Sid": "Networking",
      "Effect": "Allow",
      "Action": [
        "ec2:CreateVpc",
        "ec2:DescribeVpcs",
        "ec2:ModifyVpcAttribute",
        "ec2:CreateSubnet",
        "ec2:DescribeSubnets",
        "ec2:CreateInternetGateway",
        "ec2:AttachInternetGateway",
        "ec2:DescribeInternetGateways",
        "ec2:CreateRoute",
        "ec2:DescribeRouteTables",
        "ec2:CreateSecurityGroup",
        "ec2:DescribeSecurityGroups",
        "ec2:AuthorizeSecurityGroupIngress",
        "ec2:RevokeSecurityGroupIngress"
      ],
      "Resource": "*"
    }
  ]
}
EOF
}

offboard() {
  if (( ! ROLE_EXISTS )); then ok "Role $ROLE_NAME not found, nothing to do"; return 0; fi
  local p inline attached
  inline=$(aws_q iam list-role-policies --role-name "$ROLE_NAME" --query 'PolicyNames' --output text) \
    || fail "Could not list the policies of $ROLE_NAME"
  attached=$(aws_q iam list-attached-role-policies --role-name "$ROLE_NAME" --query 'AttachedPolicies[].PolicyArn' --output text) \
    || fail "Could not list the attached policies of $ROLE_NAME"
  for p in $inline; do
    [[ $p == None ]] && continue
    aws_q iam delete-role-policy --role-name "$ROLE_NAME" --policy-name "$p" || fail "Could not delete policy $p"
    ok "Removed inline policy: $p"
  done
  for p in $attached; do
    [[ $p == None ]] && continue
    aws_q iam detach-role-policy --role-name "$ROLE_NAME" --policy-arn "$p" || fail "Could not detach policy $p"
    ok "Detached policy: $p"
  done
  aws_q iam delete-role --role-name "$ROLE_NAME" || fail "Could not delete role $ROLE_NAME"
  ok "Role deleted: $ROLE_NAME"
  ok "Offboarding complete. Also remove the AWS provider in the JellyCloud Console (Providers > AWS)."
}

onboard() {
  local trust="$TMP_DIR/trust-policy.json" perms="$TMP_DIR/permissions-policy.json"
  write_trust_policy "$trust"
  write_permissions_policy "$perms"

  if (( ROLE_EXISTS )); then
    aws_q iam update-assume-role-policy --role-name "$ROLE_NAME" --policy-document "file://$trust" \
      || fail "Could not update the trust policy of $ROLE_NAME"
    ok "Trust policy updated: $ROLE_NAME"
  else
    aws_q iam create-role --role-name "$ROLE_NAME" \
      --description "JellyCloud access (assumed by JellyCloud with an External ID)" \
      --assume-role-policy-document "file://$trust" \
      --tags Key=ManagedBy,Value=JellyCloud --output text >/dev/null \
      || fail "Could not create role $ROLE_NAME"
    ok "Role created: $ROLE_NAME"
  fi

  aws_q iam put-role-policy --role-name "$ROLE_NAME" --policy-name "$POLICY_NAME" \
    --policy-document "file://$perms" || fail "Could not attach the permissions policy"
  ok "Permissions policy attached: $POLICY_NAME"

  if aws iam get-role --role-name AWSServiceRoleForEC2Spot >/dev/null 2>&1; then
    ok "Spot service-linked role exists"
  else
    if [[ -z $SPOT ]]; then
      if (( YES )); then SPOT=0
      elif confirm "Will you use Spot capacity? Create the EC2 Spot service-linked role (once per account)?"; then SPOT=1
      else SPOT=0
      fi
    fi
    if (( SPOT )); then
      if aws_q iam create-service-linked-role --aws-service-name spot.amazonaws.com --output text >/dev/null; then
        ok "Spot service-linked role created"
      elif grep -qi 'has been taken' "$TMP_DIR/err"; then
        ok "Spot service-linked role exists"
      else
        warn "Could not create the Spot service-linked role: $(head -n1 "$TMP_DIR/err")
    Spot Node Pools will fail until it exists. Create it later with:
      aws iam create-service-linked-role --aws-service-name spot.amazonaws.com"
      fi
    fi
  fi

  local arn
  arn=$(aws_q iam get-role --role-name "$ROLE_NAME" --query Role.Arn --output text) || fail "Could not read the role ARN"
  echo
  ok "Onboarding complete. In the JellyCloud Console open Providers > AWS > Connect and enter:"
  cat <<EOF
  Role ARN:     $arn
  External ID:  $EXTERNAL_ID
EOF
}

main() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -e) need_arg "$@"; EXTERNAL_ID="$2"; shift 2 ;;
      -r) need_arg "$@"; ROLE_NAME="$2"; shift 2 ;;
      --spot) SPOT=1; shift ;;
      --no-spot) SPOT=0; shift ;;
      -y) YES=1; shift ;;
      --offboard) ACTION="offboard"; shift ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "Unknown argument: $1" ;;
    esac
  done

  [[ $ROLE_NAME =~ ^[A-Za-z0-9+=,.@_-]{1,64}$ ]] || die "Invalid role name '$ROLE_NAME'"
  [[ -z $EXTERNAL_ID || $EXTERNAL_ID =~ ^[A-Za-z0-9+=,.@:/_-]{2,1224}$ ]] \
    || die "Invalid External ID (2-1224 characters: letters, digits and +=,.@:/-_)"
  [[ $JELLY_ACCOUNT_ID =~ ^[0-9]{12}$ ]] || die "Invalid JellyCloud account ID '$JELLY_ACCOUNT_ID'"

  command -v aws >/dev/null 2>&1 || die "AWS CLI (aws) is not installed.
    Install it: https://aws.amazon.com/cli/
    or run this script in AWS CloudShell: https://console.aws.amazon.com/cloudshell"

  TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/jelly-onboard.XXXXXX") || die "Cannot create a temporary directory"
  trap 'rm -rf "$TMP_DIR"' EXIT
  trap 'echo >&2; die "Interrupted by user"' INT

  local ident
  ident=$(aws_q sts get-caller-identity --query '[Account, Arn]' --output text) || fail "Could not read your AWS identity"
  ACCOUNT_ID=$(printf '%s' "$ident" | cut -f1)
  CALLER_ARN=$(printf '%s' "$ident" | cut -f2)
  PARTITION=$(printf '%s' "$CALLER_ARN" | cut -d: -f2)
  [[ $ACCOUNT_ID != "$JELLY_ACCOUNT_ID" ]] || die "You are signed in to the JellyCloud account itself. Sign in to your own AWS account."

  local current_ext=""
  if aws_q iam get-role --role-name "$ROLE_NAME" >/dev/null; then
    ROLE_EXISTS=1
    current_ext=$(aws iam get-role --role-name "$ROLE_NAME" \
      --query 'Role.AssumeRolePolicyDocument.Statement[0].Condition.StringEquals."sts:ExternalId"' \
      --output text 2>/dev/null || true)
    [[ $current_ext == None ]] && current_ext=""
  elif ! grep -qi 'nosuchentity' "$TMP_DIR/err"; then
    fail "Could not check whether role $ROLE_NAME exists"
  fi

  if [[ $ACTION == onboard ]]; then
    if [[ -z $EXTERNAL_ID ]]; then EXTERNAL_ID=${current_ext:-$(new_external_id)}; fi
    if [[ -n $current_ext && $current_ext != "$EXTERNAL_ID" ]]; then
      warn "Role $ROLE_NAME already uses a different External ID. Changing it breaks the current
    JellyCloud connection until you update the External ID in the Console."
    fi
  fi

  log "Action:      $ACTION"
  log "Account:     $ACCOUNT_ID"
  log "Identity:    $CALLER_ARN"
  log "Role:        $ROLE_NAME ($( (( ROLE_EXISTS )) && echo exists || echo new))"
  if [[ $ACTION == onboard ]]; then
    log "Trusted by:  JellyCloud account $JELLY_ACCOUNT_ID"
    log "External ID: $EXTERNAL_ID"
  fi
  confirm "Continue?" || die "Aborted"

  if [[ $ACTION == offboard ]]; then offboard; else onboard; fi
}

main "$@"
