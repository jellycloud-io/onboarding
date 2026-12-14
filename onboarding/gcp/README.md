# JellyCloud GCP onboarding

`onboard.sh` connects a Google Cloud project to JellyCloud. It creates a service account, grants it the
required roles, and hands you its JSON key.

Run it in [Google Cloud Shell](https://shell.cloud.google.com), where `cloudshell download` hands the key
to your browser and no copy is left on disk. It also runs in a local terminal with an authenticated
`gcloud` and bash 3.2 or later (including the macOS default). There, the key is saved to
`jellycloud-manager-<PROJECT_ID>.json` in the directory you ran it from:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/jellycloud-io/onboarding/main/onboarding/gcp/onboard.sh)
```

When it finishes, upload the JSON key in the Console under **Providers > Google Cloud**. If you ran the
script locally, then store the key file securely or delete it: it grants access to your project.

## What it does

1. **Selects the project.** It lists your active projects and offers the Cloud Shell project as the default.
2. **Runs pre-flight checks.** The checks run in this order, so that problems surface before anything changes:
   - **Permissions:** it calls `testIamPermissions`.
   - **Billing:** a project without billing cannot enable Compute Engine.
   - **Key creation:** whether the organization policy blocks service account key creation. It checks
     `iam.managed.disableServiceAccountKeyCreation` and the legacy `iam.disableServiceAccountKeyCreation`.
3. **Enables the APIs** `compute.googleapis.com` and `storage.googleapis.com`.
4. **Allows key creation if it is blocked.** It adds a project-level exception to the key-creation policy.
   This needs `roles/orgpolicy.policyAdmin`. The previous policy is printed for your records.
5. **Creates the service account** and grants the roles.
6. **Creates a JSON key** and hands it over:
   - **Cloud Shell:** it pushes the key to the browser with `cloudshell download`, then wipes the copy on
     disk. If the download fails, it prints the key instead.
   - **Local terminal:** it saves the key as `jellycloud-manager-<PROJECT_ID>.json` with mode 600, in the
     current directory or, if that is not writable, in `$HOME`. An existing file is never overwritten: the
     new one gets a timestamp suffix. If neither directory is writable, it prints the key instead.

## Constants

| Constant | Purpose |
|---|---|
| `SA_NAME` | Service account ID (`jellycloud-manager`). The full email `<SA_NAME>@<PROJECT_ID>.iam.gserviceaccount.com` is derived from it and used for all IAM bindings and the key. It cannot be changed after creation. |
| `SA_DISPLAY` | Display name shown in the Cloud console. It is cosmetic, and tells the customer who owns the account. |
| `ROLES` | `roles/compute.instanceAdmin.v1`, `roles/compute.networkAdmin`, `roles/compute.securityAdmin`, `roles/storage.admin`, `roles/resourcemanager.tagUser` |
| `APIS` | `compute.googleapis.com`, `storage.googleapis.com` |

## Required permissions

- **Project:** `roles/owner`, or `roles/editor` together with `roles/resourcemanager.projectIamAdmin`.
  `roles/editor` alone cannot grant IAM roles.
- **Organization or folder:** `roles/orgpolicy.policyAdmin`. Needed only if the key-creation policy is
  enforced. `roles/owner` is not enough.
- **Billing:** a billing account must already be linked to the project.

See also [Google Cloud](https://docs.jellycloud.io/cloud-providers/gcp) in the docs, which also lists
the permissions for a least-privilege custom role.
