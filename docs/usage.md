# R2 usage and stop conditions

Run `bash scripts/r2-guard.sh` with the read-only Cloudflare token, account ID
and `TF_VAR_bucket_name`. Exit 0 means billing and storage checks passed; also
check `remediation_required` before treating the bucket as private. Exit 1
means stop. The script emits a single sanitized JSON report, never a raw API
response. `bash scripts/r2-guard.sh --fixture tests/guard-fixtures/ok.json`
uses the same checks offline. No S3 key, object download or write is needed.

| Account-wide measure | Included | Stop at or above |
| --- | ---: | ---: |
| Standard storage | 10 GB-month | 8 GB-month |
| Class A requests | 1,000,000 | 800,000 |
| Class B requests | 10,000,000 | 8,000,000 |
| Egress | Free | Not metered by this gate |
| Buckets | First 100,000 | Reported separately from the three usage dimensions |

The 80 percent rule applies to **each** metered dimension independently.
It is a safety margin, not a guarantee of zero cost: billing may lag, other
projects share allowances and stopping Terraform does not stop other callers.
Stop unnecessary writes, investigate and wait for verified headroom. Never
respond by enabling paid usage. See [R2 pricing](https://developers.cloudflare.com/r2/pricing/).

## Authoritative inputs

The guard requires HTTP 200 for billing and R2 reads, stopping sync on HTTP 206
Partial Content and redirects even if the body contains a success response.

1. With Billing Read, get [`/accounts/{account_id}/billable-usage/info`](https://developers.cloudflare.com/api/billing/usage/methods/get-info-v1/).
   Require coverage, exactly one active subscription (no `end_timestamp`) and
   one distinct `billing_cycle_anchor_timestamp`. In UTC let `A` be the anchor
   and `D` be 2,592,000 seconds. The start is `A + floor((now - A)/D) * D`.
   The interval includes its start and excludes `start + D`. These are **not**
   calendar months. Future anchors, unsupported timestamps and ambiguity stop sync.
2. Get [`/accounts/{account_id}/billable-usage`](https://developers.cloudflare.com/api/billing/usage/methods/get-v1/)
   **without query parameters** for the current period. For both current and
   completed periods, verify every row against the account, subscription (when
   supplied) and billing window. Require all 23 mandatory fields in the
   [v1 `billable-usage-api_usage_record` schema](https://github.com/cloudflare/api-schemas/blob/490dda2e068126589d065c5746aaf0315f97ff10/openapi.json),
   even for other services. An explicit null account name or description is
   valid; an omitted field is not. V1 reports usage, not corrections, so
   `ChargeClass` must be present and null. Pricing quantities and costs must
   have the expected numeric types but never count toward an allowance.
   Identify R2 using `ServiceName`, `ConsumedUnit`, `ChargeDescription` and,
   when present, `ServiceFamilyName`. If only the description or unit mentions
   R2, stop: neither service field confirms which service to charge.
   Sum `ConsumedQuantity` only for R2 rows, grouped by
   `ConsumedUnit` and class. Add charges before computing percentages: ten rows of
   0.8 GB-months must stop at exactly 80%.
   Impossible charge dates, multiple pages or a mismatched reported row count
   invalidate the snapshot. Both billing endpoints must include `errors` and
   `messages`, even when explicitly null. GB-months measure storage;
   request/count units need unambiguous Class A or B labels. If one row names
   both a request class and GB-months, the guard stops rather than guessing
   which allowance to charge. Unknown units, missing dimensions, partial or
   unreadable responses and a different billing start also stop the job.
   A measured zero is different from an absent row.
3. Each dimension reports `source: billing`, value, allowance and percent.
   A separate account-wide GraphQL operations estimate is labeled
   `source: analytics-estimate`, `informational: true`. It may be null. It can
   neither trigger a threshold nor fill a missing charge. A failure report
   identifies the unverifiable stage; unavailable values are not substituted.
4. Read `result_info.total_count` from the first unfiltered [bucket list](https://developers.cloudflare.com/api/r2/buckets/methods/list/).
   A total larger than that page requires a nonblank continuation cursor.
   If the count and pagination disagree, stop and retry once the count settles.
   The first unfiltered bucket page must contain distinct, nonblank bucket names.
   For a complete list, the backend bucket must appear on this page; for a
   paginated list, it may be on a later page. The guard does not fetch more
   bucket pages. It requires Standard on the direct backend read and on the
   first page if that page reports the backend's class. Other buckets' classes
   do not affect this check. Check every object page (up to 1,000 objects per request).
   Missing or repeated cursors on truncated pages, grouped prefixes that hide
   objects, empty results or any storage class other than Standard fail closed.
   Read managed and custom domains.
   Public access or a remaining attachment requests [remediation](ci.md) without
   suppressing an independent billing or storage stop.

## Request cost and reports

A complete guard run makes two billing reads, one informational GraphQL query,
one bucket list, one bucket read, two domain reads and one ListObjects request
per page. With one page that is eight HTTP calls. Budget ListBuckets and each
ListObjects page as Class A: with one page and the two scheduled checks that
is 120 list operations per 30 days, before extra pushes, dispatches, Terraform
state reads/writes, locking or other clients. Historical reporting adds a
billing-info read and a dated usage read, not another object traversal.

`usage.yml` uploads `r2-usage-<yyyy-mm-dd>` (UTC) even on a stop verdict. On
the first run with a completed window, it checks for an existing artifact from
this repository's main `usage.yml` schedule or dispatch, then requests the
previous window with `from` and `to` dates if needed. It verifies those billing
rows against the preceding anchor window, not the current snapshot. It uploads
`r2-period-summary-<start>-<end>` with the **exclusive** end date. For example,
`2026-02-14` through `2026-03-16` excludes March 16. Keep artifacts for at least
one full period. If evidence is unavailable, the job fails and retries the
missing summary on the next run. Reports precede enforcement of the exit codes.

Daily review integration is tracked in
[software-factory#89](https://github.com/aethen22org/software-factory/issues/89).
Until integrated, review daily reports, missing runs and completed summaries
manually. Treat public-access flags as incidents even on a passing run.
