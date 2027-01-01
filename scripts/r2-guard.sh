#!/usr/bin/env bash
# Read-only. Only the allowlisted report below may reach stdout or an artifact.
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C

fixture='' completed='' stage=arguments
period=null previous=null usage=null estimate=null count=null bucket_ok=null objects_ok=null public=null

# Failures must still leave a usable report. Never echo curl, jq, object or API error text.
finish() {
  trap - EXIT
  local report
  report=$(jq -bcn --arg stage "$stage" --arg summary "$completed" \
    --argjson period "${period:-null}" --argjson previous "${previous:-null}" \
    --argjson usage "${usage:-null}" --argjson estimate "${estimate:-null}" \
    --argjson count "${count:-null}" --argjson bucket "${bucket_ok:-null}" \
    --argjson objects "${objects_ok:-null}" --argjson access "${public:-null}" '
    {period: $period, usage: $usage} +
    (if $summary != "" then {} else {
      completed_period: $previous,
      analytics: {source:"analytics-estimate", informational:true, requests:$estimate},
      bucket_count: $count, bucket_standard: $bucket, objects_standard: $objects,
      public_access: $access,
      remediation_required: (if $access != null then $access.managed or $access.attached > 0 else null end)
    } end) |
    .reason = (if $stage != "verified" then "unverifiable_" + $stage
      elif any($usage[]; .percent >= 80) then "allowance"
      elif $summary == "" and ($bucket != true or $objects != true) then "storage_class"
      elif .remediation_required then "public_access" else "within_limits" end) |
    .verdict = (if .reason == "within_limits" or .reason == "public_access" then "pass" else "stop" end)
  ' 2>/dev/null) || report='{"verdict":"stop","reason":"unverifiable_report"}'
  printf '%s\n' "$report"
  if [[ $stage == verified ]] && jq -e '.verdict == "pass"' <<<"$report" >/dev/null; then exit 0; fi
  exit 1
}
trap finish EXIT

# Send the bearer header on stdin, not on the command line. Do not follow redirects.
request() {
  printf 'Authorization: Bearer %s\n' "$CLOUDFLARE_API_TOKEN" |
    curl -q --fail --silent --connect-timeout 10 --max-time 60 --header @- \
      --write-out '\n%{response_code}\n' "$@"
}

# Match curl's two outputs: one JSON body, then the HTTP status as a separate number.
# Only offline fixtures can override the default 200 via http_status.
fixture_response() {
  jq -bce --arg field "$1" --argjson index "${2:-0}" '
    (if $field == "pages" then .pages[$index] else .[$field] end) |
    ., (if has("http_status") then .http_status else 200 end)' <<<"$fixture"
}

fetch() {
  local field=$1 path=$2 index=${3:-0}
  if [[ -n $fixture ]]; then
    fixture_response "$field" "$index"
  else
    request "$base/$path"
  fi | jq -bcse --arg api "${path%%[/?]*}" '
    # curl --fail still succeeds on partial content and redirects.
    select(length == 2 and .[1] == 200) | .[0] |
    # Billing permits explicit nulls; neither API permits omitted envelope fields.
    select(.success == true and .result != null and has("errors") and has("messages") and
      (.errors == [] or ($api == "billable-usage" and .errors == null)) and
      (if $api == "billable-usage" then
         .messages == null or (.messages | type == "array" and all(.[]; .message | type == "string"))
       else .messages | type == "array" end))'
}

# Both billing endpoints must return a complete snapshot. Round-trip dates because
# fromdateiso8601 can normalize an impossible day into the following month.
billing_filters='
  def matches_if_present($key; $expected): (has($key) | not) or .[$key] == $expected;
  def complete($rows):
    ($rows | length) as $size |
    (has("result_info") | not) or (.result_info |
      .is_truncated == false and (.cursor == null or .cursor == "") and
      matches_if_present("page"; 1) and matches_if_present("total_pages"; 1) and
      matches_if_present("count"; $size) and matches_if_present("total_count"; $size));
  def instant: sub("\\.0+Z$";"Z") as $s | ($s | fromdateiso8601) |
    if todateiso8601 == $s then . else error("timestamp") end;
'

# Periods are half-open UTC intervals. Do not approximate the anchor by a month or a day of month.
windows() {
  jq -bce --arg now "$now" "$billing_filters"'
    def window($start): {start_at: ($start | todateiso8601), end_at: ($start + 2592000 | todateiso8601)} |
      . + {start: .start_at[:10], end: .end_at[:10]};
    select(complete(.result.subscriptions)) |
    ($now | instant) as $time | .result | select(.covered == true) | .subscriptions |
    select(type == "array" and length > 0) |
    select(all(.[]; (.start_timestamp | instant) as $start |
      (.id | type == "string" and test("\\S")) and $start <= $time and
      (has("end_timestamp") == false or (.end_timestamp | instant | . >= $start and . <= $time)))) |
    (map(.billing_cycle_anchor_timestamp | instant) | unique) as $anchors |
    map(select(has("end_timestamp") | not)) | select(length == 1 and ($anchors | length) == 1) |
    $anchors[0] as $anchor | select($anchor <= $time) |
    ($time - (($time - $anchor) % 2592000)) as $start |
    {subscription: .[0].id, current: window($start),
     previous: (if $start > $anchor then window($start - 2592000) else null end)}'
}

# ConsumedQuantity is per charge period. Never add cumulative pricing quantities,
# charge amounts, or sampled GraphQL requests to the billable dimensions.
billed() {
  jq -bce --argjson period "$period" --arg now "$now" --arg account "$account" --arg sub "$subscription" "$billing_filters"'
    def text: type == "string" and test("\\S");
    def finite_number: type == "number" and isfinite and (isnan | not);
    def nullable_text($key): has($key) and (.[$key] | . == null or type == "string");
    # Validate the v1 usage record before filtering by service. The pricing and
    # cost columns are mandatory evidence of completeness, never usage inputs.
    def complete_charge:
      all((.ServiceProviderName, .InvoiceIssuerName, .HostProviderName, .ServiceName,
           .BillingCurrency, .PricingUnit); text) and
      nullable_text("BillingAccountName") and nullable_text("ChargeDescription") and
      .ChargeCategory == "Usage" and has("ChargeClass") and .ChargeClass == null and
      (.ConsumedUnit | type == "string") and (.ConsumedQuantity | finite_number and . >= 0) and
      all((.PricingQuantity, .CumulatedPricingQuantity); finite_number and floor == .) and
      all((.ListCost, .ContractedCost, .EffectiveCost, .BilledCost, .CumulatedContractedCost); finite_number) and
      ((has("ServiceFamilyName") | not) or (.ServiceFamilyName | text));
    # jq treats underscores as word characters. Split them before matching
    # both the service token and its units, classes and storage hints.
    def billing_label: ascii_downcase | gsub("_+"; " ");
    # Only service fields establish attribution. A conflicting hint in the
    # description or unit makes it unsafe to discard the row as unrelated.
    def mentions_r2: . != null and (billing_label | test("\\br2\\b"));
    def r2_charge:
      if (.ServiceName | mentions_r2) or (.ServiceFamilyName | mentions_r2) then true
      elif (.ChargeDescription | mentions_r2) or (.ConsumedUnit | mentions_r2) then error("ambiguous R2 service")
      else false end;
    def metric:
      (.ConsumedUnit | billing_label) as $unit |
      ([.ServiceFamilyName, .ServiceName, .ChargeDescription, .ConsumedUnit] | join(" ") | billing_label) as $label |
      ($label | test("\\bclass[ -]?a\\b")) as $class_a |
      ($label | test("\\bclass[ -]?b\\b")) as $class_b |
      if $label | test("infrequent|\\bia\\b") then error("nonstandard")
      # Never move a request charge into storage (or vice versa) on conflicting evidence.
      elif ($class_a or $class_b) and ($label | test("\\bgb[- ]months?\\b")) then error("conflicting units")
      elif $unit | test("^gb[- ]months?$") then "storage"
      elif $unit | test("^(class[ -]?[ab] )?(operations?|requests?|count)$|^class[ -]?[ab]$") then
        if $class_a == $class_b then error("missing or ambiguous request class")
        elif $class_a then "class_a" else "class_b" end
      else error("unknown unit") end;
    # jq add rounds after each charge: ten 0.8 rows can pass the 8 GB-month stop.
    # Align decimal digits by place, carry once, then convert the total to a number.
    def decimal_total:
      map(select(. > 0) | tostring | ascii_downcase | split("e") |
        (.[0] | split(".")) as $parts |
        {digits:($parts | join("") | explode | reverse),
         places:(($parts[1] | length) - ((.[1] // "0") | tonumber))}) as $terms |
      ([0, $terms[].places] | max) as $scale |
      if $scale > 324 then error("unsupported precision") else . end |
      reduce $terms[] as $n ([0];
        reduce range($n.digits | length) as $i (.;
          .[$scale - $n.places + $i] += ($n.digits[$i] - 48))) |
      reduce .[] as $digit ({carry:0, digits:""};
        (.carry + ($digit // 0)) as $d |
        {carry:($d / 10 | floor), digits:(($d % 10 | tostring) + .digits)}) |
      (((.carry | tostring) + .digits | sub("^0+(?=.)";"")) + "e-" + ($scale | tostring) | tonumber);
    def dimension($key; $limit):
      [.[] | select(.metric == $key) | .quantity] |
      if length == 0 then error("missing metric") else decimal_total end |
      {source:"billing", value:., allowance:$limit, percent:(. * 100 / $limit)};
    ($period.start_at | instant) as $start | ($period.end_at | instant) as $end | ($now | instant) as $time |
    select(complete(.result)) |
    .result | select(type == "array" and length > 0) |
    # A mixed account or period invalidates the snapshot, even on a non-R2 row.
    map(
      (.ChargePeriodStart | instant) as $from | (.ChargePeriodEnd | instant) as $to |
      if (complete_charge | not) or .BillingAccountId != $account or
         (.SubscriptionId != null and .SubscriptionId != $sub) or (.BillingPeriodStart | instant) != $start or
         $from < $start or $from > $time or $to > $end or $from >= $to
      then error("incomplete charge") else . end |
      select(r2_charge) | {metric:metric, quantity:.ConsumedQuantity}) |
    {storage:dimension("storage";10), class_a:dimension("class_a";1000000), class_b:dimension("class_b";10000000)}'
}

# A query, never a mutation. Its absence, failure or value cannot change the gate.
analytics() {
  if [[ -n $fixture ]]; then
    fixture_response analytics
  else
    local query
    query=$(jq -bcn --arg id "$account" --argjson window "$period" --arg now "$now" '{
      query:"query($id:string!, $start:Time, $end:Time){viewer{accounts(filter:{accountTag:$id}){r2OperationsAdaptiveGroups(limit:1,filter:{datetime_geq:$start,datetime_leq:$end}){sum{requests}}}}}",
      variables:{id:$id,start:$window.start_at,end:$now}}')
    request --json "$query" https://api.cloudflare.com/client/v4/graphql
  fi | jq -bcse 'select(length == 2 and .[1] == 200) | .[0] | select(.errors == null or .errors == []) |
    .data.viewer.accounts[0].r2OperationsAdaptiveGroups[0].sum.requests | select(type == "number" and isfinite and . >= 0)'
}

inspect_objects() {
  local page cursor='' seen='|' index=0 standard=true
  while :; do
    page=$(fetch pages "$bucket_path/objects?per_page=1000${cursor:+&cursor=$cursor}" "$index" |
      jq -bce 'select(.result | type == "array" and length > 0 and all(.[]; .storage_class | type == "string")) |
        # A grouped prefix hides keys whose storage class has not been inspected.
        select(.result_info | (has("delimited") | not) or .delimited == []) |
        {standard:all(.result[]; .storage_class == "Standard"), next:(.result_info |
          if .is_truncated == true then .cursor | if type == "string" and test("\\S") then @uri else error("cursor") end
          elif .is_truncated == false and (.cursor == null or .cursor == "") then ""
          else error("truncation") end)}')
    if [[ $(jq -br '.standard' <<<"$page") != true ]]; then standard=false; fi
    cursor=$(jq -bre '.next' <<<"$page")
    [[ -n $cursor ]] || break
    [[ $seen != *"|$cursor|"* ]] || return 1
    seen+="$cursor|"
    index=$((index + 1))
  done
  objects_ok=$standard
}

collect() {
  local bucket=${TF_VAR_bucket_name-backend-infrastructure} windows_json managed custom
  if [[ ${1:-} == --fixture ]]; then
    [[ $# -ge 2 && -f $2 ]] || return 1
    fixture=$(jq -bcse 'select(length == 1) | .[0] | select(type == "object")' "$2")
    now=$(jq -bre '.now' <<<"$fixture")
    bucket=backend-infrastructure
    account=test
    shift 2
  else
    stage=credentials
    account=${CLOUDFLARE_ACCOUNT_ID:-}
    [[ $account =~ ^[0-9a-f]{32}$ && $bucket =~ ^[a-z0-9][a-z0-9-]{1,62}[a-z0-9]$ && -n ${CLOUDFLARE_API_TOKEN:-} ]] || return 1
    now=$(date -u +%FT%TZ)
    base="https://api.cloudflare.com/client/v4/accounts/$account"
  fi
  if (( $# )); then
    [[ $# == 2 && $1 == --completed && $2 =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
    completed=$2
  fi
  stage=period
  windows_json=$(fetch info billable-usage/info | windows)
  subscription=$(jq -bre '.subscription' <<<"$windows_json")
  period=$(jq -bce '.current' <<<"$windows_json")
  previous=$(jq -bc '.previous' <<<"$windows_json")
  if [[ -n $completed ]]; then
    # Only the immediately preceding window is eligible for a historical report.
    period=$(jq -bce --arg start "$completed" 'select(.start == $start)' <<<"$previous")
    local last
    last=$(jq -br '.end_at | fromdateiso8601 - 1 | todateiso8601[:10]' <<<"$period")
    stage=billing
    usage=$(fetch completed_usage "billable-usage?from=$completed&to=$last" | billed)
  else
    estimate=$(analytics) || estimate=null
    stage=billing
    usage=$(fetch usage billable-usage | billed)
    stage=buckets
    # This first page is unfiltered. A larger total requires a continuation
    # cursor, but the count itself needs no additional ListBuckets requests.
    count=$(fetch buckets r2/buckets | jq -bce --arg name "$bucket" '
      (.result.buckets | select(type == "array" and length > 0)) as $rows |
      ($rows | length) as $size |
      select(all($rows[]; .name | type == "string" and test("\\S"))) |
      select(($rows | unique_by(.name) | length) == $size) |
      # The list may omit storage_class, but must not contradict a Standard read.
      select(all($rows[] | select(.name == $name); (has("storage_class") | not) or .storage_class == "Standard")) |
      .result_info |
      select(.total_count | type == "number" and isfinite and floor == . and . >= $size) |
      (.total_count > $size) as $more |
      select($more or any($rows[]; .name == $name)) |
      select((has("is_truncated") | not) or .is_truncated == $more) |
      select(if $more then .cursor | type == "string" and test("\\S")
             else .cursor == null or .cursor == "" end) |
      .total_count')
    bucket_path="r2/buckets/$bucket"
    bucket_ok=$(fetch bucket "$bucket_path" | jq -bc --arg name "$bucket" '.result |
      if .name == $name and (.storage_class | type == "string") then .storage_class == "Standard" else error("bucket") end')
    stage=objects
    inspect_objects
    stage=domains
    # Validate the domain records, but keep identifiers out of the report.
    managed=$(fetch managed "$bucket_path/domains/managed" | jq -bc '.result |
      if (.enabled | type == "boolean") and all((.bucketId, .domain); type == "string" and test("\\S"))
      then .enabled else error("managed") end')
    # Unlike objects, the custom-domain list has no next-page request. A page cannot prove privacy.
    custom=$(fetch custom "$bucket_path/domains/custom" | jq -bce '
      select(.result_info == null) | .result.domains |
      select(type == "array" and all(.[]; (.enabled | type == "boolean") and
        all((.domain, .status.ownership, .status.ssl); type == "string" and test("\\S")))) |
      {attached:length,custom:any(.[]; .enabled)}')
    public=$(jq -bc --argjson managed "$managed" '. + {managed:$managed}' <<<"$custom")
  fi
  stage=verified
}

collect "$@" 2>/dev/null
