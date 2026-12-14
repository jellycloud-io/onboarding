# JellyCloud Azure onboarding

`onboard.sh` connects an Azure subscription to JellyCloud. It creates a service principal for the
JellyCloud multi-tenant application in your Entra ID tenant, then assigns roles to it on the
subscription.

Run it in [Azure Cloud Shell](https://shell.azure.com) (Bash) or on any machine with the Azure CLI:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/jellycloud-io/onboarding/main/onboarding/azure/onboard.sh)
```

When it finishes, enter the printed **Tenant ID** and **Subscription ID** in the Console under
**Providers > Microsoft Azure > Connect**.

## What it does

1. Signs in with `az login` if needed, and selects the tenant and subscription. If you have several
   subscriptions, it lets you choose one.
2. Checks that your account can create role assignments on the subscription.
3. Creates the service principal for the JellyCloud application, unless it already exists.
4. Registers the required resource providers.
5. Assigns the roles on the subscription. If Entra ID replication is slow, it retries.

Rerunning the script is safe. `--offboard` removes the role assignments, and also deletes the service
principal if it has no access left in the tenant.

## Constants

| Constant | Purpose |
|---|---|
| `APP_ID` | Client ID of the JellyCloud multi-tenant app (`0eee1226-b7ce-41a5-8408-1feffeff9926`). The script creates a service principal for it in the customer tenant. It is not a secret. For testing, override it with `-a` or `JELLY_APP_ID`. |
| `ROLES` | Roles granted to the service principal on the selected subscription: Virtual Machine Contributor and Network Contributor. |
| `PROVIDERS` | Resource providers registered in the subscription (`Microsoft.Compute`, `Microsoft.Network`). The service principal's roles cannot register them. |

## Options

| Flag | Purpose |
|---|---|
| `-s SUBSCRIPTION_ID` | Target subscription. Selected automatically if there is only one. Required with `-y` if there are several. |
| `-t TENANT_ID` | Customer tenant. Defaults to the tenant of the current `az login`. |
| `-a APP_ID` | JellyCloud application ID (testing only) |
| `-y` | Non-interactive, skip confirmation. |
| `--offboard` | Remove the role assignments. Delete the service principal if no assignments remain. |

## Required permissions

- **Entra ID:** Application Administrator, Cloud Application Administrator or Global Administrator.
  This is needed only when the JellyCloud service principal does not exist in the tenant yet.
  Alternatively, a Global Administrator can grant admin consent with
  `https://login.microsoftonline.com/<tenant-id>/adminconsent?client_id=0eee1226-b7ce-41a5-8408-1feffeff9926`.
- **Subscription:** Owner, User Access Administrator or Role Based Access Control Administrator.

See also [Microsoft Azure](https://docs.jellycloud.io/cloud-providers/azure) in the docs, which also
lists the permissions for a least-privilege custom role.
