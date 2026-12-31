# Secrets and recovery

Git contains one public age recipient, matching the Infra convention, and
empty field names only. Neither plaintext nor encrypted objects belong in Git.
Use a protected directory on encrypted storage outside the checkout (`PRIVATE`),
`umask 077` and an owner-only `.env`. Never put a secret in a command argument,
terminal transcript, workflow artifact or Terraform variable file.

- `CLOUDFLARE_ACCOUNT_ID` identifies the approved account. Export it separately
  as `TF_VAR_account_id`. `CLOUDFLARE_API_TOKEN` selects the read or write
  provider token for the task, never both. See [CI permissions](ci.md).
- `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` are the active bucket-scoped
  S3 pair, not the Cloudflare API token. Save both pairs at creation. Revoke
  and replace a lost key; it cannot be derived from a token later.
- `AGE_BOOTSTRAP_KEY_FILE` points to the independently protected private identity
  for the recipient in `.sops.yaml`. `SOPS_AGE_KEY_FILE` points to the working
  identity file. Never overwrite the bootstrap copy with a recovered key.

## Circular dependency

The age identity in R2 is itself encrypted **to its own public recipient**.
It cannot unlock itself. Neither the bucket nor its state can recover a lost
bootstrap identity. Keep a tested offline copy independent of the bucket and
its access keys. CI needs no age key to sync Terraform.

## Store and verify

After [state migration](setup.md), verify the guard, private access and the
public recipient with `age-keygen -y "$AGE_BOOTSTRAP_KEY_FILE"`. Stop if it
does not match. From the repository root use a restricted shell with tracing
off, `set -euo pipefail`, `umask 077` and the bucket write pair. The filename
override selects the single `secrets/*.enc.yaml` rule, not a Git destination.
The project input below is a private YAML document prepared outside Git.

```bash
endpoint="https://${CLOUDFLARE_ACCOUNT_ID}.r2.cloudflarestorage.com"
destination="s3://${TF_VAR_bucket_name}/secrets"
jq -Rs '{age_private_key:.}' < "$AGE_BOOTSTRAP_KEY_FILE" |
  sops encrypt --filename-override secrets/bootstrap.enc.yaml > "$PRIVATE/bootstrap.enc.yaml"
sops encrypt --filename-override secrets/project.enc.yaml \
  < "$PRIVATE/project.yaml" > "$PRIVATE/project.enc.yaml"
aws --endpoint-url "$endpoint" --region auto s3 cp "$PRIVATE/bootstrap.enc.yaml" \
  "$destination/bootstrap/age.enc.yaml" --storage-class STANDARD
aws --endpoint-url "$endpoint" --region auto s3 cp "$PRIVATE/project.enc.yaml" \
  "$destination/projects/project.enc.yaml" --storage-class STANDARD
```

Switch to the read-only pair. Use a fresh private working directory `verify`
inside `PRIVATE`. Supply only the external bootstrap identity to the first
decryption. Compare the ciphertext, then verify decryption and its MAC without
printing or saving the project plaintext:

```bash
verify=$(mktemp -d "$PRIVATE/verify.XXXXXXXX")
aws --endpoint-url "$endpoint" --region auto s3 cp "$destination/bootstrap/age.enc.yaml" "$verify/age.enc.yaml"
aws --endpoint-url "$endpoint" --region auto s3 cp "$destination/projects/project.enc.yaml" "$verify/project.enc.yaml"
SOPS_AGE_KEY_FILE="$AGE_BOOTSTRAP_KEY_FILE" sops decrypt --extract '["age_private_key"]' \
  "$verify/age.enc.yaml" > "$verify/identity"
export SOPS_AGE_KEY_FILE="$verify/identity"
cmp -s "$AGE_BOOTSTRAP_KEY_FILE" "$SOPS_AGE_KEY_FILE"
cmp -s "$PRIVATE/project.enc.yaml" "$verify/project.enc.yaml"
sops decrypt "$verify/project.enc.yaml" > /dev/null
```

Remove private working copies securely after verification. Repeat the round
trip before retiring old credentials or rotating an identity.

## Backup policy

After migration, after each state change and before any destructive operation,
copy the state object to offline encrypted storage using a read-only pair.
Keep versioned, access-controlled copies; do not overwrite the last known good
backup. Record its checksum, serial and lineage privately. Back up encrypted
secret objects separately from the bootstrap identity. Test restoration regularly
in isolation. If state is missing, suspend sync, reconcile the latest safe
serial against Cloudflare and require operator approval before restoring. Never
recreate an existing bucket or apply an empty state over it.
