# First deployment

This is an operator procedure, not a workflow. Keep sync disabled until the
remote state and private access have been verified. Use the approved Cloudflare
account connected to Hermes. Do not select another account to avoid a blocker.

## Before any Terraform operation

- Verify the account email and billing profile. Only an operator may activate
  R2 in the dashboard. There is no automatic subscription or paid-service
  activation. The free allowance is shared across the account, not a spending cap.
- Obtain a read token with Workers R2 Storage Read, Account Analytics Read and
  Billing Read, and a separate Workers R2 Storage Write token for the apply.
  Scope both to this account. Never grant Billing Write.
- Require affirmative evidence for the [billing checks](usage.md) before the
  first local init: check coverage, one active subscription, the anchor and
  all three current-period R2 usage dimensions with the read token. Confirm
  each is below 80%. Missing rows (including on a new account) are not zero.
  Stop on unknowns. Verify in the dashboard that the chosen name is **unused**.
  If it exists, stop; never point this code at it. The live guard expects a
  provisioned bucket with state and deliberately rejects empty listings.
- Provision Terraform >= 1.10 (1.9.8 lacks S3 lockfiles), Bash 4.4+, curl
  with `--json`, jq 1.7+, SOPS, age, AWS CLI v2 and TFLint with the [factory
  policy](ci.md). Use encrypted local storage with restricted access. Prepare
  a trusted, owner-only `.env` **outside this checkout** using the names in
  `.env.example`. See [secrets](secrets.md) before handling any key.

## Create with local state

Start in the repository root in a private Bash session. `PRIVATE` denotes an
absolute path to your protected directory. Export only the credentials needed
for the current step. Initially `.env` supplies the read token and account;
S3 credentials will be created after the bucket. Do not use shell tracing.

```bash
set -euo pipefail
umask 077
set -a
source "$PRIVATE/.env"
set +a
export TF_VAR_account_id="$CLOUDFLARE_ACCOUNT_ID"
export TF_VAR_bucket_name=backend-infrastructure
work=$(mktemp -d "$PRIVATE/bootstrap.XXXXXXXX")
cp src/{providers,variables,resources,data,outputs}.tf "$work/"
terraform -chdir="$work" init
terraform -chdir="$work" validate
terraform -chdir="$work" plan -out=tfplan.backend
```

The scratch root intentionally excludes `backend.tf`. Disabling the backend
at init is sufficient for validation, **not** for the first local plan. Inspect
`terraform -chdir="$work" show tfplan.backend` privately. Require exactly two
creates: the new Standard bucket (`force_destroy = false`) and its managed
`r2.dev` access set to false. The data source reads the new ID. Reject any
other mutation. Switch `CLOUDFLARE_API_TOKEN` to the write token through the
protected environment, then run `terraform -chdir="$work" apply tfplan.backend`.
If the managed-domain write is rejected, keep the false pin, preserve local
state, block further work and follow [the incident procedure](ci.md).

## Migrate before placing secrets in R2

1. Confirm Standard storage, managed access disabled and no custom domains.
   Create separate bucket-scoped Object Read Only and Object Read & Write S3
   key pairs. **Capture each access key ID and secret at creation**; the secret
   will not be shown again. Protect a backup of the local state. Load the write
   pair as `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` from the external
   environment for migration. Ensure the remote state key is not already in use.
2. Add the S3 backend to the **same** scratch root. Render validated values only:

   ```bash
   [[ $TF_VAR_account_id =~ ^[0-9a-f]{32}$ ]]
   [[ $TF_VAR_bucket_name =~ ^[a-z0-9][a-z0-9-]{1,62}[a-z0-9]$ ]]
   cp src/backend.tf "$work/"
   sed -e "s/<account-id>/$TF_VAR_account_id/g" -e "s/<bucket>/$TF_VAR_bucket_name/g" \
     backend.hcl.tpl > "$work/backend.resolved.hcl"
   terraform -chdir="$work" init -migrate-state -backend-config=backend.resolved.hcl
   ```

3. Approve only the intended copy. Confirm the remote key
   `backend-infrastructure.tfstate` exists, check the state lineage and both
   managed addresses, then take an [offline backup](secrets.md). If interrupted,
   keep the private scratch root intact. Do not initialize a second empty state.
4. Return to the read token and read-only S3 pair. Run `bash scripts/r2-guard.sh`.
   Require a pass **and** no remediation for bootstrap. Verify a no-change
   `terraform -chdir="$work" plan -lock=false -detailed-exitcode` (exit 0).
   Resolve any discrepancy before continuing. Only then upload the encrypted
   objects and test the [decryption round trip](secrets.md).
5. Retire the scratch directory securely after verifying recovery. Configure
   [repository secrets and CI](ci.md). For subsequent local work use `src/`
   directly, render its ignored `backend.resolved.hcl` and initialize with
   `-backend-config=backend.resolved.hcl` after a passing guard. Do not migrate again.
