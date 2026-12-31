# backend-infrastructure

One private Cloudflare R2 Standard bucket holds `backend-infrastructure.tfstate`
and SOPS-encrypted objects. Terraform owns only the new bucket and its disabled
managed domain. It never adopts another project's bucket. This repository is
public; its state, plans, connection settings and secret objects are not.

1. [Bootstrap](docs/setup.md) locally with Terraform 1.10 or later. An operator
   activates R2, verifies billing and creates the scoped credentials. Apply
   locally, migrate state, then upload ciphertext, in that order.
2. [Protect the keys](docs/secrets.md). Save both S3 key pairs at creation and
   keep the bootstrap age identity and an encrypted state backup offline.
3. [Configure CI](docs/ci.md). Only `sync.yml` applies a saved plan, on main
   pushes, daily or by dispatch. Read-only planning and locked writes use
   separate credentials. Never enable sync before the state has been migrated.
4. [Read usage reports](docs/usage.md). Missing billing data, non-Standard
   storage or any metered allowance at **80% or higher** stops sync before init.
   Public access alone requests remediation rather than blocking its repair.

Run `bash tests/guard-test.sh` for offline billing, storage, access and saved-plan
cases (Bash 4.4+ and jq 1.7+). Run `terraform fmt -check -recursive src` to
check formatting. No Cloudflare credentials are needed for either check.
