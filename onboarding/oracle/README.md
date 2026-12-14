# JellyCloud Oracle Cloud (OCI) onboarding

`onboard.sh` connects an Oracle Cloud tenancy to JellyCloud. It creates a dedicated service user with
permissions scoped to one compartment and gives that user an API key. It then checks access as the new
user and prints the configuration to paste into JellyCloud.

Run it in [OCI Cloud Shell](https://cloud.oracle.com) (**Developer tools > Cloud Shell**) as a tenancy
administrator:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/jellycloud-io/onboarding/main/onboarding/oracle/onboard.sh)
```

When it finishes, download the private key from Cloud Shell. In the Console under
**Providers > Oracle > Connect**, paste the printed configuration and upload the key. Then delete both
files from Cloud Shell. The script prints the command to do this.

## Key concepts

- **One compartment is one JellyCloud environment.** The compartment is the main choice you make.
  The group, user and policy are named after it, so environments such as dev and prod stay isolated.
- **The root compartment is not allowed.** Pick an existing child compartment or create one
  (default name: `jellycloud`).
- **Identity domain.** You choose the domain. **Default** is recommended.
- **Rerunning is safe.** With the same compartment, the script reuses the existing group, user,
  membership and policy. Only the API key is new on each run.

## What it does

1. **Preflight.** It checks for `oci`, `jq` and `openssl`, and resolves the tenancy, its name and its home
   region. It also checks that you can read policies and groups in the root compartment.
2. **Compartment.** It lists active compartments by full path. You select one, paste a compartment OCID,
   or create a new one by giving its name and parent. The script stops if a policy with the same name
   already grants a *different* compartment, which happens when two compartments share a name under
   different parents.
3. **Identity domain.** It lists the active domains in all compartments, Default first. Choosing `n`
   prints instructions for creating a domain in the Console, and then exits. Older tenancies without
   identity domains skip this step.
4. **Group.** It reuses or creates `<compartment>_group`.
5. **User.** It reuses or creates `<compartment>_user`. A new user needs an email address, which defaults
   to yours. The user has no Console password and signs in with an API key only.
6. **Group membership.** It adds the user to the group if it isn't a member yet.
7. **Policy.** It creates `<compartment>_policy` in the root compartment. If the policy exists, it adds only
   the missing statements, after asking. Existing statements are never removed.
8. **API key.** It generates a 2048-bit RSA key pair, uploads the public key and verifies the fingerprint.
   It stops if the user already has 3 API keys or 2 customer secret keys, the OCI limits. JellyCloud
   creates a customer secret key for Object Storage, so a free slot is needed.
9. **Validation.** It signs in as the new user and runs read-only checks: the tenancy, region
   subscriptions, and instances, VCNs, block volumes, Marketplace subscriptions and buckets in the
   compartment. It retries for up to 5 minutes while the key and policy propagate.
10. **Output.** It writes the configuration file and prints it, together with the compartment OCID and the
    path to the private key.

## Names

Names are derived from the compartment name. Characters other than letters, digits, `_`, `.` and `-` are
replaced with `_`.

| Resource | Name | Example (compartment `acme-prod`) |
|---|---|---|
| Group | `<compartment>_group` | `acme-prod_group` |
| User | `<compartment>_user` | `acme-prod_user` |
| Policy (in root) | `<compartment>_policy` | `acme-prod_policy` |
| Private key | `~/<compartment>-jellycloud-key.pem` | `~/acme-prod-jellycloud-key.pem` |
| Configuration | `~/<compartment>-jellycloud-configuration.txt` | `~/acme-prod-jellycloud-configuration.txt` |

## Policy statements

Statements refer to the compartment by OCID, not by name, so they work for nested compartments and
still apply after a rename. Only `inspect tenancies` applies tenancy-wide.

```text
Allow group <GROUP> to manage instance-family in compartment id <COMPARTMENT_OCID>
Allow group <GROUP> to manage virtual-network-family in compartment id <COMPARTMENT_OCID>
Allow group <GROUP> to manage volume-family in compartment id <COMPARTMENT_OCID>
Allow group <GROUP> to manage app-catalog-listing in compartment id <COMPARTMENT_OCID>
Allow group <GROUP> to manage object-family in compartment id <COMPARTMENT_OCID>
Allow group <GROUP> to read instances in compartment id <COMPARTMENT_OCID>
Allow group <GROUP> to inspect tenancies in tenancy
```

In the Default domain, `<GROUP>` is the plain group name. In any other domain, it is
`'<Domain>'/'<group>'`.

## Identity domains

- **Default (recommended):** the script uses the standard IAM API and plain group names. Environments are
  isolated by the compartment-scoped policy, not by the domain.
- **Secondary domain:** the group, user, membership and keys are managed through the Identity Domains
  (SCIM) API, and the policy uses the domain-qualified group name.
- **New domain:** create it in the Console (**Identity & Security > Domains > Create domain**), ideally in
  the environment's compartment. Then rerun the script and select the same compartment. A compartment
  that contains a domain can't be deleted until the domain is deactivated and deleted.

## Output

Both files are written directly to your home directory, which keeps the Cloud Shell download simple:

- `~/<compartment>-jellycloud-key.pem`: the private key. Upload it to JellyCloud.
- `~/<compartment>-jellycloud-configuration.txt`: the block for the **Paste Oracle configuration** field:

  ```ini
  [DEFAULT]
  user=ocid1.user.oc1..<user>
  fingerprint=aa:bb:cc:...
  tenancy=ocid1.tenancy.oc1..<tenancy>
  region=<home-region>
  key_file=<path to your private keyfile> # TODO
  ```

The compartment OCID is printed on screen only. To download the key, use the Cloud Shell menu
(**gear > Download**) with the path the script prints.

## Rerunning

- The group, user, membership and policy are reused. The email prompt appears only when a user is created.
- Each run uploads a **new API key**, because OCI never returns the private part of an uploaded key. Old
  keys stay on the user, and the script stops at 3. Delete unused keys in the Console.
- An existing key file is backed up as `<compartment>-jellycloud-key.pem.<timestamp>.bak`.
- Rerunning with the same compartment but a *different* domain adds statements for the new group and keeps
  the old ones. Remove the old statements, group and user yourself if they're no longer needed.

## Running outside Cloud Shell

The script also runs on any machine with bash 3.2 or later (including the macOS default), the `oci` CLI, `jq` and `openssl`, authenticated as a
tenancy administrator, for example through `OCI_CLI_PROFILE`. Cloud Shell sets the tenancy OCID in
`OCI_TENANCY`; elsewhere the script asks for it, or you can set `OCI_TENANCY` yourself. The script can't
look up your email outside Cloud Shell, so enter one when it creates the user.

## Required permissions

You must be a **tenancy administrator**: you need to manage compartments, groups, users, policies and API
keys in the root compartment. The preflight step checks this.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| User already has 3 API keys | OCI limit. Delete an unused key on the user in the Console and rerun. |
| User already has 2 customer secret keys | OCI limit, and JellyCloud needs a free slot for Object Storage. Delete an unused key and rerun. |
| Validation fails right after the policy is created | Propagation delay. The script retries for 5 minutes. If it still fails, wait a few minutes and rerun. |
| Policy exists but grants a different compartment | Two compartments share a name. Rename one of them and rerun. |
| Email rejected when the user is created | The domain may require unique emails. Enter another address. |
| `EVP_DigestInit_ex: disabled for FIPS` | Cloud Shell's OpenSSL runs in FIPS mode, which blocks MD5. The script computes the fingerprint with `md5sum` or Python instead. If you see this error, update to the current script. |

See also [Oracle](https://docs.jellycloud.io/cloud-providers/oracle) in the docs.
