# JellyCloud GCP onboarding

`onboard.sh` connects a Google Cloud project to JellyCloud. It grants IAM roles on the project to the
JellyCloud service account, which lives in JellyCloud's own GCP organization. Nothing is created in your organization: no service accounts, no keys, and no
organization policy changes. JellyCloud works with short-lived (1 hour) access tokens for its own
service account.

Run it in [Google Cloud Shell](https://shell.cloud.google.com), or in a local terminal with an authenticated `gcloud`
and bash 3.2 or later (including the macOS default):

```bash
bash <(curl -fsSL https://github.com/jellycloud-io/onboarding/raw/main/onboarding/gcp/onboard.sh)
```

When it finishes, enter the **Project ID** in the Console under **Providers > Google Cloud**.

## What it does

1. **Selects the project.** It lists your active projects and offers the Cloud Shell project as the
   default. Pass `-p PROJECT_ID` to skip the list.
2. **Runs pre-flight checks:**
   - **Permissions:** it calls `testIamPermissions`.
   - **Billing:** a project without billing cannot enable Compute Engine.
3. **Enables the APIs** `compute.googleapis.com` and `storage.googleapis.com`.
4. **Grants the roles** to `serviceAccount:jellycloud@jellycloud-identity.iam.gserviceaccount.com`.

Rerunning the script is safe. `--offboard` removes every role of the JellyCloud service account. The APIs stay enabled, because your own workloads may use them.

## Domain restricted sharing

If your organization enforces domain restricted sharing (`iam.allowedPolicyMemberDomains` or
`iam.managed.allowedPolicyMembers`), roles cannot be granted to principals outside your organization,
and the script stops with an explanation. Ask an organization policy administrator to allow
`serviceAccount:jellycloud@jellycloud-identity.iam.gserviceaccount.com`, then rerun the script.
`iam.managed.allowedPolicyMembers` can allow this single principal without trusting the whole JellyCloud
organization. See [Restricting identities by domain](https://cloud.google.com/organization-policy/restrict-domains).

## Constants

| Constant | Purpose |
|---|---|
| `JELLY_SA` | JellyCloud service account (`jellycloud@jellycloud-identity.iam.gserviceaccount.com`). It is not a secret. For testing, override it with `-a` or `JELLY_SA`. |
| `ROLES` | `roles/compute.instanceAdmin.v1`, `roles/compute.networkAdmin`, `roles/compute.securityAdmin`, `roles/storage.admin`, `roles/resourcemanager.tagUser` |
| `APIS` | `compute.googleapis.com`, `storage.googleapis.com` |

## Options

| Flag | Purpose |
|---|---|
| `-p PROJECT_ID` | Target project. Chosen interactively if omitted. |
| `-a SA_EMAIL` | JellyCloud service account (testing only). |
| `--offboard` | Remove the roles of the JellyCloud service account. |
| `--legacy-key` | The previous method with a service account key. See below. |

## Required permissions

- **Project:** `roles/owner`, or `roles/editor` together with `roles/resourcemanager.projectIamAdmin`.
  `roles/editor` alone cannot grant IAM roles.
- **Billing:** a billing account must already be linked to the project.

No organization-level role is needed, unless domain restricted sharing has to be adjusted.

## Legacy method: service account key (`--legacy-key`)

Before the JellyCloud service account, onboarding created a service account in your project and handed
its JSON key to JellyCloud. That method still works for tenants that have not moved yet:

```bash
bash <(curl -fsSL https://github.com/jellycloud-io/onboarding/raw/main/onboarding/gcp/onboard.sh) --legacy-key
```

Use it only if JellyCloud asks you to. It creates a long-lived key, and it may lift your organization's
key-creation policy for the project. With `--legacy-key` the script:

1. Runs the same pre-flight checks, plus a check of the key-creation policy
   (`iam.managed.disableServiceAccountKeyCreation` and the legacy `iam.disableServiceAccountKeyCreation`).
2. Enables the APIs.
3. If key creation is blocked, adds a project-level exception to that policy. This needs
   `roles/orgpolicy.policyAdmin` at the organization or folder level; `roles/owner` is not enough. The
   previous policy is printed for your records.
4. Creates the service account `jellycloud-manager` and grants it the same roles.
5. Creates a JSON key and hands it over:
   - **Cloud Shell:** it pushes the key to the browser with `cloudshell download`, then wipes the copy on
     disk. If the download fails, it prints the key instead.
   - **Local terminal:** it saves the key as `jellycloud-manager-<PROJECT_ID>.json` with mode 600, in the
     current directory or, if that is not writable, in `$HOME`. An existing file is never overwritten: the
     new one gets a timestamp suffix. If neither directory is writable, it prints the key instead.

Upload the key in the Console under **Providers > Google Cloud**. If you ran the script locally, store
the key file securely or delete it: it grants access to your project.

Required permissions for `--legacy-key`: `roles/owner` (or `roles/editor` with
`roles/resourcemanager.projectIamAdmin`) on the project, and `roles/orgpolicy.policyAdmin` if the
key-creation policy is enforced.

### Moving from the legacy method

1. Run the script without `--legacy-key`. The JellyCloud service account gets the roles next to the
   existing `jellycloud-manager` account.
2. Switch the provider to the new method in the Console.
3. Remove the old service account's roles, then delete it. Deleting it also deletes its keys:
   ```bash
   P=<PROJECT_ID>; SA=jellycloud-manager@$P.iam.gserviceaccount.com
   for role in $(gcloud projects get-iam-policy "$P" --flatten='bindings[].members' \
       --filter="bindings.members:serviceAccount:$SA" --format='value(bindings.role)'); do
     gcloud projects remove-iam-policy-binding "$P" --member "serviceAccount:$SA" --role "$role" --all
   done
   gcloud iam service-accounts delete "$SA" --project "$P"
   ```
4. If the legacy run lifted the key-creation policy for this project, restore it:
   ```bash
   gcloud org-policies delete iam.managed.disableServiceAccountKeyCreation --project <PROJECT_ID>
   gcloud resource-manager org-policies delete iam.disableServiceAccountKeyCreation --project <PROJECT_ID>
   ```

See also [Google Cloud](https://docs.jellycloud.io/cloud-providers/gcp) in the docs, which also lists
the permissions for a least-privilege custom role.
