# CI and incident response

Use GitHub-hosted Linux runners. Protect `main` and restrict pushes, workflow
edits, dispatch and secret administration to trusted operators. Do not enable
state synchronization until [bootstrap](setup.md) is complete. A fork or a
pull request must never receive infrastructure credentials.

## Repository secrets

| Names | Scope and use |
| --- | --- |
| `CLOUDFLARE_ACCOUNT_ID`, `R2_BUCKET_NAME` | Approved account and the exact migrated bucket. The bucket name must match Terraform and the backend. |
| `CLOUDFLARE_API_TOKEN_READ` | Workers R2 Storage Read, Account Analytics Read, Billing Read. Guard, plan, verification and reporting only. |
| `CLOUDFLARE_API_TOKEN_WRITE` | Workers R2 Storage Write on the approved account. Saved-plan apply and domain remediation only. |
| `R2_READ_ACCESS_KEY_ID`, `R2_READ_SECRET_ACCESS_KEY` | Object Read Only on this bucket. Backend initialization and unlocked plan. |
| `R2_WRITE_ACCESS_KEY_ID`, `R2_WRITE_SECRET_ACCESS_KEY` | Object Read & Write on this bucket. State and lockfile during apply only. |

Capture the S3 secrets once, at creation. Store them separately from offline
backups. API tokens are not S3 access keys. No credential is hard-coded into
HCL, passed as a backend argument or supplied to the shared quality workflow.

## What runs

- `sync.yml` runs for pushes to `main`, at 05:37 UTC daily or by manual dispatch
  on `main`. With `contents: read`, group `backend-infrastructure.tfstate` and
  `cancel-in-progress: false`, a new trigger cannot kill an active apply. Keep
  local writers out of the same window. GitHub may replace a pending run.
- First the [guard](usage.md) checks authoritative billing and storage. Any
  stop verdict prevents backend rendering and Terraform initialization. Public
  access alone is a repair request. After init, formatting, validation and TFLint
  use the trusted factory `src/cron/quality.tflint.hcl` and OPA policy at the
  pinned release. A read-only S3 key cannot create a lock, so the single plan
  uses `-lock=false`. The checked saved plan is applied in the same job with
  write credentials and `use_lockfile = true`. A stale plan must fail; start a
  fresh run rather than reusing it. Cleanup always removes the plan and backend
  descriptor. Never upload state, plans, backend settings or secret material.
- `usage.yml` runs daily at 05:17 UTC or by dispatch. It reads billing and R2,
  uses `actions: read` for summary deduplication and publishes only the
  [sanitized reports](usage.md). It has no write token or S3 key.
- `quality.yml` calls the immutable factory workflow for same-repository PRs.
  Operators must validate and enroll the exact caller hash. Do not self-enroll
  or register a runner. Until then require the full trusted quality gate on the
  actual commit, including TFLint/OPA, Trivy, shell and workflow checks and
  completed Sonar analysis. Missing evidence is a blocker, not a pass.

## Test destruction controls without touching Cloudflare

Run `bash tests/guard-test.sh` from the checkout. The final test extracts the
actual `terraform show -json` predicate from `sync.yml` and feeds it synthetic
changes. An update passes. Delete and both replacement orders fail with the
normal flag; a delete with the explicit override passes. An empty action list
fails even with the override. No shell from the workflow is executed. Confirm
that `ALLOW_DESTROY` uses **both** `github.event_name == 'workflow_dispatch'`
and the boolean `inputs.allow_destroy == true`. Neither schedule nor push can
set it. Missing prior bucket state, malformed or incomplete plans must stop.
Never exercise deletion against production as a test. Even a manual override
does not change `force_destroy = false`. Back up state independently first.

## Public access or a failed repair

Terraform pins `cloudflare_r2_managed_domain.enabled` false. After apply the
write step also disables managed access and detaches every attached custom
domain, including disabled ones. A read-only check independently re-reads both
endpoints; only `enabled: false` and an empty custom list pass. Each R2 call
must return HTTP 200 and one success response with an empty `errors` array,
a `messages` array and the expected result. Both the guard and the repair job
require `bucketId`, `domain` and `enabled` for managed access. Each custom
attachment needs `domain`, `enabled`, `status.ownership` and `status.ssl`.
The [custom-domain list](https://developers.cloudflare.com/api/r2/buckets/domains/custom/methods/list/)
has no pagination parameters. If a response includes non-null `result_info`,
the guard and sync job reject it rather than treating an empty page as proof
of privacy. Partial responses, redirects and missing fields also fail closed.

If a managed write is rejected, keep the pin, stop sync and escalate the
permission/API blocker. For a failed removal, follow the run's error annotation:
open **Cloudflare → R2 Object Storage → the affected bucket → Settings**.
Disable the public development URL and remove each custom domain under Custom
Domains. Record the domain, Actions run ID, time and result in the incident
audit trail. Re-read both settings, assess possible exposure and rotate affected
credentials before resuming. Use this same dashboard fallback immediately if
a billing or storage stop prevents automatic remediation. Never override billing
to reach a repair.
