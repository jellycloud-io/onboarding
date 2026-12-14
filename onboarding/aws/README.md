# JellyCloud AWS onboarding

`onboard.sh` connects an AWS account to JellyCloud. It creates an IAM role that JellyCloud assumes
through STS, protected by an **External ID**. JellyCloud never stores long-lived access keys for your account.

Run it in [AWS CloudShell](https://console.aws.amazon.com/cloudshell) or on any machine with the AWS CLI:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/jellycloud-io/onboarding/main/onboarding/aws/onboard.sh)
```

When it finishes, enter the printed **Role ARN** and **External ID** in the Console under
**Providers > AWS > Connect**.

## What it does

1. Shows the account and identity in use, as reported by `aws sts get-caller-identity`.
2. Generates an External ID. If the role already exists, it keeps the role's current External ID, so
   the existing connection keeps working.
3. Creates the role `JellyCloudAccess`, or updates its trust policy. The trust policy allows only the
   JellyCloud AWS account (`306298468661`), and only with that External ID.
4. Attaches the inline policy `JellyCloudEC2` with the minimum EC2 permissions for instances, volumes and
   networking.
5. Optionally creates the `AWSServiceRoleForEC2Spot` service-linked role. It is needed once per account
   to use Spot capacity.

Rerunning the script is safe. `--offboard` deletes the role and its policies.

## Options

| Flag | Purpose |
|---|---|
| `-e EXTERNAL_ID` | Use this External ID instead of generating one |
| `-r ROLE_NAME` | Role name (default: `JellyCloudAccess`) |
| `--spot` / `--no-spot` | Create, or skip, the Spot service-linked role without asking |
| `-y` | Non-interactive, skip confirmation |
| `--offboard` | Delete the role |

Credentials come from the standard AWS CLI chain (`AWS_PROFILE`, SSO, environment variables, CloudShell).

## Required permissions

`iam:GetRole`, `iam:CreateRole`, `iam:UpdateAssumeRolePolicy`, `iam:PutRolePolicy` and `iam:TagRole`
(for example, the `IAMFullAccess` policy). Some options need more:

- `--spot`: `iam:CreateServiceLinkedRole`
- `--offboard`: `iam:DeleteRolePolicy` and `iam:DeleteRole`

See also [AWS](https://docs.jellycloud.io/cloud-providers/aws) in the docs.
