#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
fixtures=tests/guard-fixtures
scratch=$(mktemp -d tests/guard-test.XXXXXXXX)
trap 'rm -rf -- "$scratch"' EXIT
export scratch
# Even an optional analytics fetch must not leave the machine in fixture mode.
unset CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID
curl() { touch "$scratch/network"; return 90; }
export -f curl

check() {
  local file=$1 expected=$2 assertion=$3 output status=0
  shift 3
  output=$(bash scripts/r2-guard.sh --fixture "$file" "$@") || status=$?
  if [[ $status != "$expected" || -e $scratch/network ]] ||
     ! jq -bse --argjson status "$status" 'length == 1 and
       (.[0].verdict == (if $status == 0 then "pass" else "stop" end)) and
       (tostring | test("hidden|BillingAccountId|demo|next/|example.invalid|test") | not)' <<<"$output" >/dev/null ||
     ! jq -be "$assertion" <<<"$output" >/dev/null; then
    printf 'FAIL %s: expected exit %s and %s; got %s: %s\n' "$file" "$expected" "$assertion" "$status" "$output" >&2
    exit 1
  fi
  printf 'PASS %s: exit %s (%s)\n' "${file##*/}" "$status" "$assertion"
}

check "$fixtures/ok.json" 0 '
  .period.start == "2026-01-15" and .period.end == "2026-02-14" and .completed_period == null and
  all(.usage[]; .source == "billing") and .usage.storage.value == 3 and .usage.storage.percent == 30 and
  .usage.class_a.value == 799999 and .usage.class_b.value == 7999999 and .bucket_count == 2 and
  .analytics.source == "analytics-estimate" and .analytics.informational and .analytics.requests == 90000000 and
  .objects_standard and .bucket_standard and .remediation_required == false'
check "$fixtures/boundary-80.json" 1 '.reason == "allowance" and .usage.storage.percent == 80'
check "$fixtures/rollover.json" 0 '
  .period.start == "2026-03-16" and .period.end == "2026-04-15" and .usage.class_a.value == 1 and
  .completed_period.start == "2026-02-14" and .completed_period.end == .period.start'
check "$fixtures/rollover.json" 0 '.period.start == "2026-02-14" and .usage.class_a.value == 99 and .usage.storage.value == 7.99' --completed 2026-02-14
check "$fixtures/rollover.json" 1 '.reason == "unverifiable_period"' --completed 2026-02-01
jq -b '.completed_usage.http_status = 206' "$fixtures/rollover.json" > "$scratch/partial-summary.json"
check "$scratch/partial-summary.json" 1 '.reason == "unverifiable_billing" and .usage == null' --completed 2026-02-14
jq -b 'del(.completed_usage.result[0].ChargeDescription)' "$fixtures/rollover.json" > "$scratch/omitted.json"
check "$scratch/omitted.json" 1 '.reason == "unverifiable_billing" and .usage == null' --completed 2026-02-14
jq -b 'del(.completed_usage.result[2].BilledCost)' "$fixtures/rollover.json" > "$scratch/no-cost.json"
check "$scratch/no-cost.json" 1 '.reason == "unverifiable_billing" and .usage == null' --completed 2026-02-14
jq -b '.completed_usage.result[0].ChargePeriodEnd = "2026-02-29T00:00:00Z"' "$fixtures/rollover.json" > "$scratch/date.json"
check "$scratch/date.json" 1 '.reason == "unverifiable_billing" and .usage == null' --completed 2026-02-14
jq -b '.completed_usage.result += [(.usage.result[1] | .ServiceName = "Workers Standard" | .ConsumedUnit = "Count")]' \
  "$fixtures/rollover.json" > "$scratch/mixed-windows.json"
check "$scratch/mixed-windows.json" 1 '.reason == "unverifiable_billing" and .usage == null' --completed 2026-02-14
check "$fixtures/missing-usage.json" 1 '.reason == "unverifiable_billing" and .usage == null and .analytics.requests == 17'
check "$fixtures/partial.json" 1 '.reason == "unverifiable_objects" and .objects_standard == null'
check "$fixtures/public-access.json" 0 '.remediation_required and .public_access.managed and .public_access.custom'
check "$fixtures/storage-class.json" 1 '.reason == "storage_class" and .bucket_standard and .objects_standard == false'

# Perturb one field at a time; a malformed row must not be silently dropped.
variant() {
  jq -b "$1" "$fixtures/ok.json" > "$scratch/case.json"
  check "$scratch/case.json" "$2" "$3"
}
# Keep the success body intact: curl --fail alone accepts partial responses and redirects.
variant '.info.http_status = 302' 1 '.reason == "unverifiable_period" and .period == null'
variant '.usage.http_status = 206' 1 '.reason == "unverifiable_billing" and .usage == null'
variant '.pages[1].http_status = 206' 1 '.reason == "unverifiable_objects" and .objects_standard == null'
variant '.custom.http_status = 307' 1 '.reason == "unverifiable_domains" and .public_access == null'
variant '.analytics.http_status = 206' 0 '.analytics.requests == null and .usage.storage.value == 3'

# V1 requires these fields even on a non-R2 charge. No partial totals may escape.
for field in ServiceProviderName InvoiceIssuerName HostProviderName BillingAccountId BillingAccountName \
  ServiceName ChargeCategory ChargeClass ChargeDescription ChargePeriodStart ChargePeriodEnd \
  BillingPeriodStart BillingCurrency ConsumedQuantity ConsumedUnit PricingQuantity PricingUnit \
  CumulatedPricingQuantity ListCost ContractedCost EffectiveCost BilledCost CumulatedContractedCost; do
  jq -b --arg field "$field" 'del(.usage.result[0][$field])' "$fixtures/ok.json" > "$scratch/omit-$field.json"
  check "$scratch/omit-$field.json" 1 '.reason == "unverifiable_billing" and .usage == null and .bucket_count == null'
done
variant '.usage.result[1].ChargeClass = "Correction"' 1 '.reason == "unverifiable_billing"'
variant '.usage.result[1].BillingAccountName = false' 1 '.reason == "unverifiable_billing"'
variant '.usage.result[3].PricingQuantity = 0.5' 1 '.reason == "unverifiable_billing"'
variant '.usage.result[3].EffectiveCost = "0"' 1 '.reason == "unverifiable_billing"'
variant '.usage.result[3] |= (.PricingQuantity = 800000 | .CumulatedPricingQuantity = 9000000 | .BilledCost = 8)' \
  0 '.usage.class_a.value == 799999 and .usage.storage.value == 3'
variant '.info.messages = [{code:10}]' 1 '.reason == "unverifiable_period"'
variant '.usage.messages = [{message:"hidden"}]' 0 '.usage.storage.value == 3'

# Even an unrelated service must belong to this account and billing window.
variant '.usage.result[0].BillingAccountId = "hidden"' 1 '.reason == "unverifiable_billing" and .usage == null'
variant '.usage.result[0].SubscriptionId = "other"' 1 '.reason == "unverifiable_billing" and .usage == null'
variant '.usage.result[0].BillingPeriodStart = "2026-01-01T00:00:00Z"' 1 '.reason == "unverifiable_billing"'

# A single misclassified request could leave the account just below the stop.
for service in 'R2 Class A Operations' 'R2_Class_A_Operations'; do
  jq -b --arg service "$service" '.usage.result += [(.usage.result[3] | .ConsumedQuantity = 1 |
    .ServiceName = $service | .ConsumedUnit = "Class A requests")]' "$fixtures/ok.json" > "$scratch/$service.json"
  check "$scratch/$service.json" 1 '.reason == "allowance" and .usage.class_a.value == 800000 and .usage.class_a.percent == 80'
done
# The completed window uses a generic Requests unit, so only the service names the class.
jq -b '.completed_usage.result[1].ConsumedQuantity = 799999 |
  .completed_usage.result += [(.completed_usage.result[1] | .ConsumedQuantity = 1 | .ServiceName = "R2_Class_A_Operations")]' \
  "$fixtures/rollover.json" > "$scratch/completed-boundary.json"
check "$scratch/completed-boundary.json" 1 '.reason == "allowance" and .usage.class_a.value == 800000' --completed 2026-02-14
variant '.usage.result += [(.usage.result[4] | .ConsumedQuantity = 1 | .ServiceFamilyName = "Cloudflare_R2" |
  .ServiceName = "Operations" | .ConsumedUnit = "Class_B_requests")]' \
  1 '.reason == "allowance" and .usage.class_b.value == 8000000'
# Only a distinct R2 token in a service field can establish attribution.
variant '.usage.result[0] |= (.ServiceName = "R20_Class_A_Operations" | .ConsumedUnit = "Class A requests")' \
  0 '.usage.class_a.value == 799999'
variant '.usage.result[0].ChargeDescription = "R2_Class_A_Operations"' 1 '.reason == "unverifiable_billing" and .usage == null'
variant '.usage.result[0].ConsumedUnit = "R2_Requests"' 1 '.reason == "unverifiable_billing" and .usage == null'
variant '.usage.result[3] |= (.ServiceName = "R2_Class_B_Operations" | .ConsumedUnit = "Class A requests")' \
  1 '.reason == "unverifiable_billing" and .usage == null'
variant '.usage.result += [(.usage.result[3] | .ConsumedQuantity = 1 |
  .ServiceName = "Class A Operations" | del(.ChargeDescription))]' \
  1 '.reason == "unverifiable_billing" and .usage == null'
variant 'del(.usage.result[3].ChargeDescription)' 1 '.reason == "unverifiable_billing" and .usage == null'
variant '.usage.result[3].ChargeDescription = ["Class B"]' 1 '.reason == "unverifiable_billing"'
variant '.usage.result[3].ServiceFamilyName = false' 1 '.reason == "unverifiable_billing"'
# V1 permits an explicit null description and implicit units on unrelated services.
variant '.usage.result[0] |= (.SubscriptionId = null | .ChargeDescription = null | .ConsumedUnit = "")' 0 '.usage.class_a.value == 799999'
variant '.usage.result += [(.usage.result[3] | .ConsumedQuantity = 1 |
  .ServiceName = "Class A Operations" | .ChargeDescription = "R2 Class A Operations usage measured in Requests")]' \
  1 '.reason == "unverifiable_billing" and .usage == null'
variant '.usage.result += [(.usage.result[3] | .ConsumedQuantity = 1 |
  .ServiceName = "Class A Operations" | .ConsumedUnit = "R2 Requests")]' \
  1 '.reason == "unverifiable_billing" and .usage == null'
variant '.usage.result += [(.usage.result[3] | .ConsumedQuantity = 1 |
  .ServiceName = "Class A Operations" | .ServiceFamilyName = "R2")]' \
  1 '.reason == "allowance" and .usage.class_a.value == 800000'
variant '.usage.result += [(.usage.result[3] | .ConsumedQuantity = 1 | .ConsumedUnit = "GB-months")]' \
  1 '.reason == "unverifiable_billing" and .usage == null'
variant '.usage.result[4].ChargeDescription = "R2 usage measured in GB-months"' \
  1 '.reason == "unverifiable_billing" and .usage == null'
variant '.usage.result[3].ConsumedUnit = "Class B requests"' 1 '.reason == "unverifiable_billing"'
variant '.usage.result[3].ServiceName = "R2"' 1 '.reason == "unverifiable_billing"'
variant '.usage.result[3] |= (.ServiceName = "R2" | .ChargeDescription = "Class A operations")' \
  0 '.usage.class_a.value == 799999'
# Test the aggregate, not just a single charge already at the boundary.
variant '.usage.result |= (.[1] as $row | [range(10) | $row + {ConsumedQuantity:0.8}] + .[3:])' \
  1 '.reason == "allowance" and .usage.storage.value == 8 and .usage.storage.percent == 80'
variant '.usage.result |= (.[1] as $row | [[0.1,4.1,3.8][] | $row + {ConsumedQuantity:.}] + .[3:])' \
  1 '.reason == "allowance" and .usage.storage.value == 8 and .usage.storage.percent == 80'
variant '.usage.result[1].ConsumedQuantity = 7.99999998 | .usage.result[2].ConsumedQuantity = 1e-8' \
  0 '.usage.storage.value == 7.99999999 and .usage.storage.percent < 80'
variant '.usage.result[3].ConsumedQuantity = 800000' 1 '.reason == "allowance" and .usage.class_a.percent == 80'
variant '.usage.result[4].ConsumedQuantity = 8000000' 1 '.reason == "allowance" and .usage.class_b.percent == 80'
variant 'del(.info.messages)' 1 '.reason == "unverifiable_period"'
variant '.info.result_info = {is_truncated:false,count:0}' 1 '.reason == "unverifiable_period"'
variant '.info.result_info = {is_truncated:true,cursor:"hidden"}' 1 '.reason == "unverifiable_period"'
variant '.info.result.subscriptions = []' 1 '.reason == "unverifiable_period"'
variant '.info.result.subscriptions[0].end_timestamp = .now' 1 '.reason == "unverifiable_period"'
variant '.info.result.subscriptions += .info.result.subscriptions' 1 '.reason == "unverifiable_period"'
variant '.info.result.subscriptions += [(.info.result.subscriptions[0] | .billing_cycle_anchor_timestamp = "2026-01-16T00:00:00Z")]' 1 '.reason == "unverifiable_period"'
variant '.info.result.subscriptions += [(.info.result.subscriptions[0] | .id = "old" | .end_timestamp = "2026-01-14T00:00:00Z")]' 1 '.reason == "unverifiable_period"'
variant '.usage.result_info = {is_truncated:false,total_count:6}' 1 '.reason == "unverifiable_billing"'
variant '.usage.result_info = {is_truncated:false,page:1,total_pages:2}' 1 '.reason == "unverifiable_billing"'
variant '.usage.result_info = {is_truncated:false,page:2,total_pages:1}' 1 '.reason == "unverifiable_billing"'
variant '.usage.result_info = {is_truncated:false,page:1,total_pages:1,count:5,total_count:5}' 0 '.usage.storage.value == 3'
variant 'del(.usage.errors)' 1 '.reason == "unverifiable_billing" and .usage == null'
variant '.usage.errors = [{message:"hidden"}]' 1 '.reason == "unverifiable_billing"'
variant 'del(.usage.result[1].ConsumedQuantity)' 1 '.reason == "unverifiable_billing"'
variant '.usage.result[1].ConsumedQuantity = -1' 1 '.reason == "unverifiable_billing"'
variant '.usage.result[1].ServiceFamilyName = "R2 Infrequent Access"' 1 '.reason == "unverifiable_billing"'
variant '.usage.result[1].ConsumedUnit = "bytes"' 1 '.reason == "unverifiable_billing"'
variant '.usage.result[3].ConsumedUnit = ""' 1 '.reason == "unverifiable_billing"'
variant '.usage.result[3].BillingPeriodStart = "2026-01-01T00:00:00Z"' 1 '.reason == "unverifiable_billing"'
variant '.usage.result = []' 1 '.reason == "unverifiable_billing"'
variant '.usage.success = false' 1 '.reason == "unverifiable_billing"'
# ok.json returns one of two buckets. The unfiltered first page needs a continuation.
variant 'del(.buckets.result_info.cursor)' 1 '.reason == "unverifiable_buckets" and .bucket_count == null and .bucket_standard == null'
variant '.buckets.result_info.cursor = " "' 1 '.reason == "unverifiable_buckets" and .bucket_count == null'
variant '.buckets.result_info.cursor = true' 1 '.reason == "unverifiable_buckets" and .bucket_count == null'
variant '.buckets.result_info.total_count = 1' 1 '.reason == "unverifiable_buckets" and .bucket_count == null'
variant '.buckets.result_info.is_truncated = false' 1 '.reason == "unverifiable_buckets" and .bucket_count == null'
variant '.buckets.result_info = {total_count:1, is_truncated:true}' 1 '.reason == "unverifiable_buckets" and .bucket_count == null'
variant '.buckets.result_info = {total_count:1, cursor:""}' 0 '.bucket_count == 1 and .objects_standard'
# A successful direct read cannot make a contradictory bucket list reliable.
variant '.buckets.result.buckets[0].storage_class = "InfrequentAccess"' \
  1 '.reason == "unverifiable_buckets" and .bucket_standard == null and .objects_standard == null'
variant '.buckets.result_info = {total_count:1} | .buckets.result.buckets = [null]' \
  1 '.reason == "unverifiable_buckets" and .bucket_count == null'
variant '.buckets.result.buckets[0].name = " "' 1 '.reason == "unverifiable_buckets"'
variant '.buckets.result_info = {total_count:2} | .buckets.result.buckets += .buckets.result.buckets' \
  1 '.reason == "unverifiable_buckets" and .bucket_count == null'
variant '.buckets.result_info = {total_count:1} | .buckets.result.buckets[0].name = "hidden-other"' \
  1 '.reason == "unverifiable_buckets" and .bucket_count == null'
# The target may be on a later page. Other buckets need not use Standard.
variant '.buckets.result.buckets = [{name:"hidden-other",storage_class:"InfrequentAccess"}]' \
  0 '.bucket_count == 2 and .bucket_standard'
variant '.buckets.result_info = {total_count:2} | .buckets.result.buckets[0].storage_class = "Standard" |
  .buckets.result.buckets += [{name:"hidden-other",storage_class:"InfrequentAccess"}]' \
  0 '.bucket_count == 2 and .bucket_standard'
variant '.pages[1] = .pages[0]' 1 '.reason == "unverifiable_objects"'
variant 'del(.pages[1].result_info.is_truncated)' 1 '.reason == "unverifiable_objects"'
variant '.pages[1].result_info.delimited = ["hidden/"]' 1 '.reason == "unverifiable_objects" and .objects_standard == null'
variant '.bucket.result.storage_class = "InfrequentAccess"' 1 '.bucket_standard == false and .reason == "storage_class"'
variant 'del(.managed.result.bucketId)' 1 '.reason == "unverifiable_domains" and .public_access == null'
variant 'del(.managed.result.domain)' 1 '.reason == "unverifiable_domains" and .public_access == null'
variant '.managed.result.domain = " "' 1 '.reason == "unverifiable_domains"'
variant 'del(.managed.result.enabled)' 1 '.reason == "unverifiable_domains"'
variant '.managed.errors = null' 1 '.reason == "unverifiable_domains"'
variant 'del(.custom.messages)' 1 '.reason == "unverifiable_domains"'
jq -b '.managed.result.enabled = false' "$fixtures/public-access.json" > "$scratch/custom.json"
check "$scratch/custom.json" 0 '.remediation_required and .public_access.custom and .public_access.managed == false'
jq -b '.custom.result.domains[0].enabled = false' "$scratch/custom.json" > "$scratch/disabled.json"
check "$scratch/disabled.json" 0 '.remediation_required and .public_access.custom == false and .public_access.attached == 1'
for field in ownership ssl; do
  jq -b --arg field "$field" 'del(.custom.result.domains[0].status[$field])' "$scratch/custom.json" > "$scratch/no-$field.json"
  check "$scratch/no-$field.json" 1 '.reason == "unverifiable_domains" and .public_access == null'
done

# Exercise the exact jq filters without running workflow shell or Terraform.
policy='' r2_result='' extracting=''
while read -r line; do
  case $line in
    'R2_RESULT: >-') extracting=r2 ;;
    'steps:') extracting='' ;;
    'terraform show -json tfplan.backend | jq -e '*) extracting=plan ;;
    "' > /dev/null"*) if [[ $extracting == plan ]]; then break; fi ;;
    *)
      case $extracting in
        r2) r2_result+="$line " ;;
        plan) policy+="$line " ;;
      esac ;;
  esac
done < .github/workflows/sync.yml
[[ -n $r2_result && -n $policy ]]
reply=$(jq -bce '.managed' "$fixtures/ok.json")
domain_reply() {
  printf '%s\n%s\n' "$1" "$2" | jq -bcse --arg kind "${3:-managed}" "$r2_result"
}
domain_reply "$reply" 200 | jq -be '.enabled == false' >/dev/null
for code in '' 206 302; do
  if domain_reply "$reply" "$code" >/dev/null; then
    printf 'FAIL accepted domain response with status: %s\n' "$code" >&2
    exit 1
  fi
done
for change in 'del(.errors)' '.messages = null' '.errors = [{message:"hidden"}]' '(.success = false), .' \
  'del(.result.bucketId)' 'del(.result.domain)' 'del(.result.enabled)'; do
  invalid=$(jq -bce "$change" <<<"$reply")
  if domain_reply "$invalid" 200 >/dev/null; then
    printf 'FAIL accepted invalid R2 response: %s\n' "$change" >&2
    exit 1
  fi
done
custom=$(jq -bce '.custom' "$scratch/custom.json")
domain_reply "$custom" 200 custom | jq -be '.domains | length == 1' >/dev/null
domain_reply "$(jq -bce '.custom' "$fixtures/ok.json")" 200 custom | jq -be '.domains == []' >/dev/null
# An empty first page must not prove privacy before init or after remediation.
for info in '{"is_truncated":true,"cursor":"hidden"}' '{"count":0,"total_count":1}'; do
  jq -b --argjson info "$info" '.custom.result_info = $info' "$fixtures/ok.json" > "$scratch/paged-domains.json"
  check "$scratch/paged-domains.json" 1 '.reason == "unverifiable_domains" and .public_access == null and .remediation_required == null'
  paged=$(jq -bce '.custom' "$scratch/paged-domains.json")
  if domain_reply "$paged" 200 custom >/dev/null; then
    printf 'FAIL accepted a page as the complete custom-domain list\n' >&2
    exit 1
  fi
done
for field in ownership ssl; do
  invalid=$(jq -bce '.custom' "$scratch/no-$field.json")
  if domain_reply "$invalid" 200 custom >/dev/null; then
    printf 'FAIL accepted custom domain without status.%s\n' "$field" >&2
    exit 1
  fi
done
removed=$(jq -bce '.result = {domain:.result.domains[0].domain}' <<<"$custom")
domain_reply "$removed" 200 removed | jq -be '.domain == "attached.example.invalid"' >/dev/null
if domain_reply "$removed" 200 managed >/dev/null || domain_reply "$removed" 200 custom >/dev/null; then
  printf 'FAIL accepted a removal receipt as a domain read\n' >&2
  exit 1
fi
printf 'PASS domain response policy: HTTP status, managed, custom, removal, incomplete, conflicting and multiple replies\n'

plan() {
  local actions=$1 allow=$2 expected=$3 status=0
  jq -bcn --argjson actions "$actions" '{complete:true,errored:false,
    prior_state:{values:{root_module:{resources:[{address:"cloudflare_r2_bucket.backend",values:{id:"fixture"}}]}}},
    resource_changes:[{change:{actions:$actions}}]}' |
    jq -e --arg allow "$allow" --arg bucket fixture "$policy" >/dev/null || status=$?
  [[ $status == "$expected" ]] || { printf 'FAIL plan %s allow=%s: %s\n' "$actions" "$allow" "$status" >&2; exit 1; }
}
plan '["update"]' false 0
plan '["delete"]' false 1
plan '["create","delete"]' false 1
plan '["delete","create"]' false 1
plan '["delete"]' true 0
plan '[]' true 1
printf 'PASS saved-plan policy: update, delete, both replacement orders, override, malformed change\n'
