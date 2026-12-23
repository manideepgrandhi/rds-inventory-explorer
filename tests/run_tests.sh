#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2034  # cond && ok || bad is safe; jq programs are single-quoted on purpose
# Test suite for rds_inventory_explorer.sh against the mock AWS CLI (tests/mock/aws).
# Guard: the mock must be the `aws` on PATH, credentials are fake, the endpoint is a dead local port and all output
# goes to a temp dir - nothing can reach AWS and nothing is written into the repo.
# Usage: tests/run_tests.sh [-k]   (-k keeps the temp dir).  NODE_PATH with puppeteer-core (+ Chrome) enables the browser check.
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SCRIPT="$HERE/../rds_inventory_explorer.sh"
LIBJQ="$HERE/../lib/explorer.jq"
TPL="$HERE/../lib/explorer_template.html"
OUT="$(mktemp -d /tmp/rexp_tests.XXXXXX)"
KEEP=0; [[ "${1:-}" == -k ]] && KEEP=1
PASS=0; FAIL=0
export MOCK_LOG="$OUT/aws_calls.jsonl"
export PATH="$HERE/mock:$PATH"
unset AWS_REGION AWS_DEFAULT_REGION AWS_PROFILE MOCK_DEFAULT_REGION MOCK_SCENARIO MOCK_AUDIT MOCK_PG18 MOCK_PG_LIST_DENY
export AWS_ACCESS_KEY_ID=fake-test-key-id AWS_SECRET_ACCESS_KEY=fake-test-secret AWS_SESSION_TOKEN=fake \
       AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true \
       AWS_ENDPOINT_URL=http://127.0.0.1:9 TMPDIR="$OUT" TZ=UTC
export MOCK_NOW=1792218600 RDS_EXPLORER_NOW=1792218600     # 2026-10-17 06:30 UTC (12:00 IST)
if [[ "$(command -v aws)" != "$HERE/mock/aws" || "$(aws --version 2>&1)" != *.mock* ]]; then
    echo "GUARD: 'aws' on PATH is not tests/mock/aws - refusing to run (would risk real AWS)"; exit 2
fi
BEFORE="$(cd "$HERE/.." && find . -path ./.git -prune -o -print | sort)"
trap '(( KEEP )) && echo "output kept in $OUT" || rm -rf -- "$OUT"' EXIT

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
chk()  { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
t() {   # t <name> <expected-rc> <scenario> [args...]   (output dir: $OUT/<name>)
    local name="$1" exp="$2" scen="$3"; shift 3
    MOCK_SCENARIO="$scen" "$SCRIPT" -o "$OUT/$name" "$@" >"$OUT/$name.out" 2>"$OUT/$name.err"
    local rc=$?
    if [[ "$rc" == "$exp" ]]; then ok "$name (rc=$rc)"; else bad "$name: rc=$rc expected $exp"; sed 's/^/       /' "$OUT/$name.err" | tail -5; fi
    html="$(find "$OUT/$name" -name '*.html' 2>/dev/null | head -1)"
    if [[ -n "$html" ]]; then   # the page's embedded data model -> $OUT/<name>.json
        sed -n 's|.*<script type="application/json" id="explorer-data">\(.*\)</script>.*|\1|p' "$html" >"$OUT/$name.json"
    fi
}
has()  { if grep -qE -- "$3" "$OUT/$1.$2"; then ok "$1 $2 has /$3/"; else bad "$1 $2 lacks /$3/"; fi; }
hasnt(){ if ! grep -qE -- "$3" "$OUT/$1.$2"; then ok "$1 $2 has no /$3/"; else bad "$1 $2 has /$3/: $(grep -oE -- "$3" "$OUT/$1.$2" | head -3 | tr '\n' ' ')"; fi; }
jqt()  { if jq -e "$2" "$OUT/$1.json" >/dev/null 2>&1; then ok "$1: $2"; else bad "$1: $2 (got $(jq -c "$2" "$OUT/$1.json" 2>&1 | head -c 300))"; fi; }
res()  { jq -c --arg n "$2" '[.resources[] | select(.name == $n)][0]' "$OUT/$1.json"; }
rt()   { if res "$1" "$2" | jq -e "$3" >/dev/null 2>&1; then ok "$1 $2: $3"; else bad "$1 $2: $3 (got $(res "$1" "$2" | jq -c "$3" 2>&1 | head -c 400))"; fi; }
calls(){ jq -r 'select(.[0] != "--version" and .[0] != "configure") | join(" ")' "$MOCK_LOG"; }
FLEET=(-P "prod,nonprod,broken" -A)
# conf_with OUT FILE LINE...: a complete copy of the shipped conf with the given key=value lines replacing the shipped ones
conf_with() {
    local out="$1" l k; shift
    cp "$HERE/../rds_inventory_explorer.conf" "$out"
    for l in "$@"; do
        k="${l%%=*}"; k="${k//[[:space:]]/}"
        awk -v k="$k" 'BEGIN{kl=tolower(k); gsub(/_/,"-",kl)} { line=$0; sub(/^[[:space:]]*/,"",line); split(line, a, /[[:space:]]*=/); key=tolower(a[1]); gsub(/_/,"-",key); if (key != kl || line ~ /^#/) print }' "$out" >"$out.tmp" && mv "$out.tmp" "$out"
        printf '%s\n' "$l" >>"$out"
    done
}
# Test fixture: the bundled baseline with its commented PostgreSQL rules switched on
mkdir -p "$OUT/fx"; FULLBL="$OUT/fx/parameters.baseline.example"
cp "$HERE/mock/parameters.baseline.example" "$FULLBL"   # frozen test baseline: lib/parameters.baseline.example is yours to customise
# ... and its own parameters list (the shipped one is user-edited; apg_plan_mgmt.* switched on for the Aurora checks)
export RIE_PARAMS_LIST="$OUT/fx/parameters.list"
sed -E 's/^#(apg_plan_mgmt\.)/\1/' "$HERE/../lib/parameters.list" >"$RIE_PARAMS_LIST"

echo "== static"
chk "shellcheck script + tests" shellcheck "$SCRIPT" "$HERE/run_tests.sh" "$HERE/validate_cli.sh"
chk "jq library compiles on an empty fleet" bash -c "jq -n '{meta: {tz_offset: 19800, tz_abbr: \"IST\", now: 0, include_docdb: false, accounts: []}, regions: [], errors: []}' | jq -e -f '$LIBJQ' >/dev/null"
chk "template has exactly one data placeholder" test "$(grep -o '/\*__EXPLORER_DATA__\*/' "$TPL" | wc -l)" -eq 1
chk "template loads nothing from the network" bash -c "! grep -qE '(src|href)=\"?(https?:)?//' '$TPL'"
chk "script never calls CloudWatch / Secrets Manager / KMS" bash -c "! grep -nE 'aws_call [^#]* (cloudwatch|secretsmanager|kms|logs) |get-metric-|get-secret-value' '$SCRIPT'"

echo "== usage / validation"
t help 0 fleet --help; has help out "--probe-parallel"; has help out "no CloudWatch"; has help out "-P prod,dev -A"
t version 0 fleet -V; has version out "rds_inventory_explorer.sh 2\.4\.1"; has help out "--csv"; has help out "--save-data"; has help out "--merge FILE"
t badopt 1 fleet --bogus
t noarg 1 fleet -P
t both_regions 1 fleet -r us-east-1 -A
t badregion 1 fleet -r useast1
t badprefix 1 fleet --prefix 'a/b'
t badtz 1 fleet --tz Mars/Olympus
t pp0 1 fleet -A --probe-parallel 0
t pp33 1 fleet -A --probe-parallel 33
t nodisc_noA 1 fleet --no-discover
t badtimeout 1 fleet --aws-timeout 0
touch "$OUT/afile"; MOCK_SCENARIO=fleet "$SCRIPT" -o "$OUT/afile/x" -P prod -r us-east-1 >/dev/null 2>&1; chk "unwritable output dir -> rc 1" test $? -eq 1

echo "== fleet: 2 accounts + 1 broken profile, all regions with discovery"
: >"$MOCK_LOG"
t fleet 0 fleet "${FLEET[@]}"
F="$(find "$OUT/fleet" -name '*.html')"
chk "file name <prefix>_YYYYmmdd_HHMMSS.html" test "${F##*/}" == "rds_inventory_explorer_111111111111_222222222222_20261017_063000.html"
chk "file mode 0640" test "$(stat -c %a "$F")" == 640
jqt fleet '.meta.counts == {accounts: 2, regions_with_databases: 3, global_clusters: 1, clusters: 4, instances: 14, standalone_instances: 5, cluster_members: 9, pending_maintenance: 5, pending_actions: 5, pending_past_due: 1, pending_due_7d: 1, pending_due_30d: 2, errors: 7}'
jqt fleet '.meta.generated_utc == "2026-10-17 06:30 UTC" and .meta.generated_local == "2026-10-17 12:00 IST" and .meta.tz_offset == 19800'
jqt fleet '.meta.cloudwatch_calls == 0 and .meta.region_mode == "discover"'
jqt fleet '[.resources[] | select(.engine | test("docdb|neptune"))] == []'
jqt fleet '[.resources[] | .region] | unique == ["ap-south-1", "us-east-1"]'
jqt fleet '[.errors[] | select(.profile == "broken")][0].message | test("InvalidClientTokenId")'
jqt fleet '[.errors[] | select(.region == "me-central-1")] | length == 6'
jqt fleet '[.resources[] | .raw | type] | unique == ["object"]'
echo "-- global cluster"
rt fleet pay-global '.type == "global" and .id == "arn:aws:rds::111111111111:global-cluster:pay-global" and .region == "us-east-1" and .regions == ["ap-south-1","us-east-1"]'
rt fleet pay-global '.d.primary_region == "us-east-1" and .d.secondary_regions == ["ap-south-1"] and .d.write_forwarding == ["pay-aurora-aps1"]'
rt fleet pay-global '[.d.members[] | .id != null] == [true, true] and .d.members[0].role == "primary" and .d.deletion_protection == true and .d.storage_encrypted == true'
rt fleet pay-global '.d.endpoint == "pay-global.global-abc123xyz.global.rds.amazonaws.com"'
jqt fleet '[.resources[] | select(.type == "global")] | length == 1'
echo "-- Aurora clusters"
rt fleet pay-aurora-use1 '.d.global.id == "arn:aws:rds::111111111111:global-cluster:pay-global" and .d.writer == "pay-use1-1"'
rt fleet pay-aurora-use1 '.d.master.managed and (.d.master.secret_arn | test("secret:rds!pay-aurora-use1")) and (.d.master.secret_kms | test("key/5ec7"))'
rt fleet pay-aurora-use1 '(.d.kms_key | test("^arn:aws:kms:")) and (.d.pi_kms | length) == 1 and (.d.pi_kms[0] | test("key/9e1f"))'
rt fleet pay-aurora-use1 '.d.backup.retention_days == 14 and .d.backup.window == {utc: "19:00-19:30 UTC", local: "00:30-01:00 IST"} and .d.backup.copy_tags_to_snapshot == true'
rt fleet pay-aurora-use1 '.d.backup.earliest_restorable.utc != null and .d.backup.earliest_restorable.days < 0'
rt fleet pay-aurora-use1 '.d.maintenance_window == {utc: "sat:21:00-sat:21:30 UTC", local: "sun:02:30-sun:03:00 IST"}'
rt fleet pay-aurora-use1 '.d.auto_minor_members == {on: 1, off: 1} and .d.auto_minor_cluster == null'
rt fleet pay-aurora-use1 '[.d.members[] | [.name, .role, .port, (.endpoint | test("\\.rds\\.amazonaws\\.com$")), .auto_minor]] == [["pay-use1-1","writer",5432,true,true],["pay-use1-2","reader",5432,true,false]]'
rt fleet pay-aurora-aps1 '.d.global_write_forwarding == "enabled" and .d.global.name == "pay-global" and .d.master.username == null'
rt fleet orders-aurora '.d.custom_endpoints == [{name: "orders-reporting", endpoint: "orders-reporting.cluster-custom-cxyzabc123.us-east-1.rds.amazonaws.com", type: "READER", status: "available", static: ["orders-3"], excluded: []}]'
rt fleet orders-aurora '.d.reader_endpoint == "orders-aurora.cluster-ro-cxyzabc123.us-east-1.rds.amazonaws.com" and .d.port == 3306 and .d.master.username == "admin" and .d.master.managed == false'
rt fleet orders-aurora '(.d.members | map(.name)) == ["orders-1","orders-2","orders-3"] and .d.storage_type == "aurora-iopt1"'
rt fleet orders-aurora '.d.pending == [{action: "db-upgrade", description: "Upgrade to 8.0.mysql_aurora.3.10.0", opt_in: null, auto_applied_after: null, forced_apply: {utc: "2027-01-15 06:30 UTC", local: "2027-01-15 12:00 IST", days: 90}, current_apply: null}]'
rt fleet orders-aurora '.d.member_pending[0].name == "orders-2" and .d.member_pending[0].pending[0].opt_in == "next-maintenance"'
rt fleet ledger-maz '.type_label == "Multi-AZ DB cluster" and .d.auto_minor_cluster == true and .class != null and .d.ca.id != null and (.d.pi_kms | length) == 1'
echo "-- instances"
rt fleet pay-use1-2 '.type == "member" and .d.cluster == {name: "pay-aurora-use1", id: "arn:aws:rds:us-east-1:111111111111:cluster:pay-aurora-use1", role: "reader"} and .d.auto_minor == false and .d.global.name == "pay-global"'
rt fleet crm-pg '.type == "instance" and .d.storage == {type: "gp3", allocated_gb: 500, max_allocated_gb: 1000, iops: 12000, throughput: 500} and .d.multi_az == true'
rt fleet crm-pg '[.d.replicas[] | [.name, .region, (.id != null)]] == [["crm-pg-rr1","us-east-1",true],["crm-pg-replica-aps1","ap-south-1",true]]'
rt fleet crm-pg '.d.master.managed and .d.iam_auth == true and .d.pi.enabled and .d.pi.kms != null and .d.backup.retention_days == 7'
rt fleet crm-pg '.d.maintenance_window.local == "mon:03:30-mon:04:00 IST" and (.d.pending | map(.action)) == ["system-update"] and .d.pending[0].auto_applied_after.days == 20'
rt fleet crm-pg-rr1 '.d.source == {name: "crm-pg", region: "us-east-1", id: "arn:aws:rds:us-east-1:111111111111:db:crm-pg"}'
rt fleet crm-pg-replica-aps1 '.region == "ap-south-1" and .d.source.id == "arn:aws:rds:us-east-1:111111111111:db:crm-pg"'
rt fleet hr-sqlserver '.d.ca.id == "rds-ca-2019" and .d.ca.valid_till.days == 40 and .d.auto_minor == false and .d.pi.enabled == false and .d.master.username == "sa_admin"'
rt fleet hr-sqlserver '.d.maintenance_window == {utc: "wed:23:30-thu:00:00 UTC", local: "thu:05:00-thu:05:30 IST"}'
rt fleet qa-mysql '.account == "222222222222" and .d.public == true and .d.deletion_protection == false and (.tags | map(.v) | index("orders</script><b>x")) != null'
rt fleet qa-mysql '.search | test("orders</script>") and test("222222222222") and test("ap-south-1")'
echo "-- HTML"
chk "html: one data block, AWS '</script' escaped (3 closing script tags = template only)" test "$(grep -o '</script' "$F" | wc -l)" -eq 3
chk "html: escaped value present as \\u003c" grep -q 'orders\\u003c/script>\\u003cb>x' "$F"
jqt fleet '.resources | length == 19'
chk "html: no external src / href" bash -c "! grep -qE '(src|href)=\"?(https?:)?//' '$F'"
chk "html: CSP default-src none" grep -q "default-src 'none'" "$F"
chk "html: mg-theme key" grep -q "localStorage.getItem('mg-theme')" "$F"
chk "html: empty region eu-west-1 never appears" bash -c "! grep -q 'eu-west-1' '$F'"
chk "html: no secret value / password field" bash -c "! grep -qiE 'SecretString|\"MasterUserPassword\"' '$F'"
echo "-- AWS calls (mock log)"
calls >"$OUT/fleet.calls"
hasnt fleet calls 'cloudwatch|secretsmanager|kms |logs '
hasnt fleet calls ' (create|delete|modify|start|stop|reboot|failover|apply|add|remove)-'
chk "every call: --output json --no-cli-pager" bash -c "! jq -e 'select(.[0] != \"--version\" and .[0] != \"configure\") | select((index(\"--no-cli-pager\") == null) or (index(\"json\") == null))' '$MOCK_LOG' | grep -q ."
chk "probes are the only --no-paginate calls" bash -c "grep -- '--no-paginate' '$OUT/fleet.calls' | grep -vq -- '--max-records 20 --query length(' && exit 1 || exit 0"
chk "eu-west-1 (empty) only probed: 2 calls per account" test "$(grep -c 'region eu-west-1' "$OUT/fleet.calls")" -eq 4
chk "me-central-1 (probe denied) still read in full" grep -q 'region me-central-1 rds describe-db-clusters$' "$OUT/fleet.calls"
chk "broken profile: only sts" test "$(grep -c 'profile broken' "$OUT/fleet.calls")" -eq 1
chk "describe-global-clusters once per scanned region" test "$(grep -c 'describe-global-clusters' "$OUT/fleet.calls")" -eq 3

echo "== options"
t docdb 0 fleet -P prod -r us-east-1 --include-docdb
jqt docdb '.meta.counts.clusters == 4 and .meta.counts.instances == 12 and ([.resources[] | select(.engine == "docdb")] | length) == 2 and .meta.include_docdb'
rt docdb catalog-docdb '.type_label == "DocumentDB cluster"'
t tzutc 0 fleet -P prod -r us-east-1 --tz UTC --prefix myrds
jqt tzutc '.meta.generated_local == "2026-10-17 06:30 UTC" and ([.resources[] | .d.maintenance_window.local // empty] | all(endswith("UTC")))'
chk "--prefix used" test -f "$OUT/tzutc/myrds_111111111111_20261017_063000.html"
: >"$MOCK_LOG"
t explicit 0 fleet -P prod -r us-east-1
chk "explicit region: no probe, no describe-regions" bash -c "! calls() { jq -r 'join(\" \")' '$MOCK_LOG'; }; ! calls | grep -qE -- '--no-paginate|describe-regions'"
jqt explicit '.meta.counts.global_clusters == 1 and ([.resources[] | select(.name == "pay-global")][0].d.members | map(.id != null)) == [true, false]'
rt explicit crm-pg '.d.replicas[1] == {name: "crm-pg-replica-aps1", region: "ap-south-1", id: null}'
: >"$MOCK_LOG"
t nodisc 0 fleet -P prod -A --no-discover
chk "--no-discover: every region read in full (eu-west-1 included)" bash -c "jq -r 'join(\" \")' '$MOCK_LOG' | grep -q 'region eu-west-1 rds describe-db-clusters$'"
chk "--no-discover: no probe calls" bash -c "! jq -r 'join(\" \")' '$MOCK_LOG' | grep -q -- '--no-paginate'"
jqt nodisc '.meta.counts.instances == 13 and .meta.region_mode == "full"'
t pp1 0 fleet "${FLEET[@]}" --probe-parallel 1
chk "--probe-parallel 1: same model as default" bash -c "diff <(jq -S .resources '$OUT/fleet.json') <(jq -S .resources '$OUT/pp1.json') >/dev/null"
MOCK_DEFAULT_REGION=ap-south-1 t defregion 0 fleet -P nonprod
jqt defregion '.meta.counts.instances == 1 and .resources[0].name == "qa-mysql"'
t noregion 2 fleet -P prod; has noregion err "no region given"
t onlybroken 2 fleet -P broken -r us-east-1; has onlybroken err "InvalidClientTokenId"
t unknownprof 2 fleet -P nosuch -r us-east-1

echo "== failure scenarios"
t globalfail 0 globalfail -P prod -r us-east-1
jqt globalfail '.meta.counts.global_clusters == 0 and .meta.counts.clusters == 3 and ([.errors[] | select(.call == "rds describe-global-clusters")][0].message | test("Throttling"))'
t empty 0 empty -P prod -A --csv
jqt empty '.pending == [] and .meta.counts.pending_actions == 0'
EP="$(find "$OUT/empty" -name '*_pending.csv' | head -1)"
chk "empty fleet --csv: pending CSV is BOM + header only" bash -c "[[ -n '$EP' ]] && test \"\$(wc -l <'$EP')\" -eq 1 && head -c3 '$EP' | od -An -tx1 | grep -q 'ef bb bf'"
jqt empty '.resources == [] and .meta.counts.regions_with_databases == 0'
chk "empty fleet: no region listed in page" bash -c "! grep -qE 'us-east-1|ap-south-1|eu-west-1' '$(find "$OUT/empty" -name '*.html' 2>/dev/null | head -1)'"

echo "== pending maintenance model"
jqt fleet '[.pending[] | .res_name] == ["hr-sqlserver", "orders-2", "crm-pg", "orders-aurora", "qa-mysql"]'
jqt fleet '[.pending[] | .urgency] == ["past_due", "lt7", "lt30", "later", "no_date"]'
jqt fleet '[.pending[] | .earliest.days] == [-3, 6, 20, 90, null]'
jqt fleet '(.pending[] | select(.res_name == "orders-2")) | .res_kind == "instance" and .cluster_id != null and .res_type == "member"'
jqt fleet '(.pending[] | select(.res_name == "orders-aurora")).next_window | .utc == "2026-10-17 21:00 UTC" and .local == "2026-10-18 02:30 IST"'
jqt fleet '(.resources[] | select(.name == "orders-aurora")) | .pending_count == 1 and .pending_total == 2'
jqt fleet '[.resources[] | select(.pending_count > 0)] | length == 5'
jqt fleet '([.pending[] | .csv | length] | unique) == [19] and (.meta.csv_columns.pending | length) == 19'
jqt fleet '[.resources[] | .csv | length] | unique == [21]'

echo "== --csv"
t csv 0 fleet "${FLEET[@]}" --csv
CI="$OUT/csv/rds_inventory_explorer_111111111111_222222222222_20261017_063000_inventory.csv" CP="$OUT/csv/rds_inventory_explorer_111111111111_222222222222_20261017_063000_pending.csv"
chk "--csv wrote inventory + pending files" test -s "$CI" -a -s "$CP"
chk "no CSV without --csv" test -z "$(find "$OUT/fleet" -name '*.csv')"
chk "CSV files are mode 640" test "$(stat -c %a "$CI") $(stat -c %a "$CP")" == "640 640"
has csv err "Wrote .*_20261017_063000_pending\.csv"; has csv err "5 pending maintenance action\(s\) \(1 past due\)"
for f in "$CI" "$CP"; do
    chk "$(basename "$f"): UTF-8 BOM" bash -c "head -c3 '$f' | od -An -tx1 | grep -q 'ef bb bf'"
    chk "$(basename "$f"): every line ends CRLF" bash -c "test \"\$(grep -c \$'\\r\$' '$f')\" -eq \"\$(wc -l <'$f')\""
done
chk "pending CSV: header + 5 rows" test "$(wc -l <"$CP")" -eq 6
chk "inventory CSV: header + 19 resources" test "$(wc -l <"$CI")" -eq 20
chk "pending CSV: embedded quotes doubled" grep -qF ',"Rotate CA to ""rds-ca-rsa2048-g1"", restart required",' "$CP"
chk "inventory CSV: formula guard + quoting" grep -qF ',"'"'"'=HYPERLINK(""http://x"")"' "$CI"
chk "pending CSV: negative number not guarded" grep -qF ',-3,past due,' "$CP"
csvcheck() {   # header == meta.csv_columns, rectangular, values == model .csv (python csv module as oracle)
    python3 - "$1" "$2" "$OUT/csv.json" <<'PY'
import csv, json, sys
kind, path, model = sys.argv[1], sys.argv[2], json.load(open(sys.argv[3]))
rows = list(csv.reader(open(path, encoding='utf-8-sig', newline='')))
cols = model['meta']['csv_columns'][kind]
if kind == 'inventory':
    tags = sorted({t['k'] for r in model['resources'] for t in r['tags']})
    cols = cols + ['tag:' + t for t in tags]
    want = [r['csv'] + [next((t['v'] for t in r['tags'] if t['k'] == k), '') for k in tags] for r in model['resources']]
else:
    want = [r['csv'] for r in model['pending']]
g = lambda v: "'" + v if v[:1] in ('=', '+', '-', '@', '\t', '\r') and not v.lstrip('-+').replace('.', '', 1).isdigit() else v
assert rows[0] == cols, (rows[0], cols)
assert all(len(r) == len(cols) for r in rows)
assert len(rows) == len(want) + 1 and rows[1:] == [[g(x) for x in w] for w in want]
PY
}
chk "inventory CSV: header, shape and values match the model" csvcheck inventory "$CI"
chk "pending CSV: header, shape and values match the model" csvcheck pending "$CP"

echo "== --save-data / --merge"
: >"$MOCK_LOG"
t sd 0 fleet "${FLEET[@]}" --save-data --csv
SD="$OUT/sd/rds_inventory_explorer_111111111111_222222222222_20261017_063000_data.json"
chk "data file written next to the HTML" test -s "$SD"
chk "data file mode 640" test "$(stat -c %a "$SD")" == 640
chk "no data file without --save-data" test -z "$(find "$OUT/fleet" -name '*_data*' 2>/dev/null)"
dj() { if jq -e --slurpfile m "$OUT/sd.json" "$1" "$SD" >/dev/null 2>&1; then ok "data: $1"; else bad "data: $1 (got $(jq -c "$1" --slurpfile m "$OUT/sd.json" "$SD" 2>&1 | head -c 300))"; fi; }
dj '.schema == "rds-inventory-explorer/data" and .schema_version == 1 and .script_version == "2.4.1" and .merged == false'
dj '.generated_epoch == 1792218600 and .generated_utc == "2026-10-17 06:30 UTC"'
dj '[.accounts[] | [.account, .profile, .alias, .collected_epoch]] == [["111111111111","prod","prod-payments",1792218600],["222222222222","nonprod","nonprod-shared",1792218600]]'
dj '.regions_scanned | any(.region == "eu-west-1" and .status == "probed: no databases") and any(.status == "read")'
dj '.resources == $m[0].resources and .pending == $m[0].pending and .errors == $m[0].errors and .counts == $m[0].meta.counts'
dj '(.source.regions | length) > 0 and .source.include_docdb == false'
chk "--save-data leaves the HTML model unchanged" test "$(jq -cS 'del(.meta.generated_local)' "$OUT/sd.json")" == "$(jq -cS 'del(.meta.generated_local)' "$OUT/fleet.json")"

# the CloudShell side: one run per account, collected at different times
MD="$OUT/dl dir/Mani Deep"; mkdir -p "$MD" "$OUT/root/c/Users/Mani Deep/Downloads"
t sdA 0 fleet -P prod -A --save-data
RDS_EXPLORER_NOW=1792222200 t sdB 0 fleet -P nonprod,broken -A --save-data
cp "$OUT"/sdA/*_data.json "$OUT/root/c/Users/Mani Deep/Downloads/"
cp "$OUT"/sdB/*_data.json "$MD/"
# an older prod download with stale contents: must lose to the newer prod file whatever the order
jq '.generated_epoch -= 86400 | .accounts[].collected_epoch -= 86400 | .generated_utc = "2026-10-16 06:30 UTC"
    | .source.regions |= (map(tostring | gsub("hr-sqlserver"; "hr-sqlserver-OLD") | fromjson))' "$OUT"/sdA/*_data.json >"$MD/old prod_data_20261016.json"
dfiles=("$MD"/*.json "$OUT/root/c/Users/Mani Deep/Downloads"/*.json); chk "prepared 3 data files (2 prod, 1 nonprod)" test "${#dfiles[@]}" == 3
mcalls_before="$(wc -l <"$MOCK_LOG")"

# Git Bash simulation: no aws on PATH, jq.exe-style CRLF output, date without -d/-r, Windows + spaced paths, no AWS env
GB="$OUT/gbbin"; mkdir -p "$GB"
for x in bash env tr wc head grep sort mkdir mktemp cp mv chmod rm dirname cat sed basename ls; do ln -sf "$(command -v "$x")" "$GB/$x"; done
printf '#!%s\nset -o pipefail\n%s "$@" | %s '"'"'s/$/\\r/'"'"'\n' "$(command -v bash)" "$(command -v jq)" "$(command -v sed)" >"$GB/jq"
printf '#!%s\nfor a in "$@"; do case "$a" in -d|-d*|--date*|-r) echo "date: no $a" >&2; exit 1;; esac; done\nexec %s "$@"\n' "$(command -v bash)" "$(command -v date)" >"$GB/date"
chmod +x "$GB/jq" "$GB/date"
chk "sim: no aws on PATH" bash -c "PATH='$GB'; ! command -v aws"
chk "sim: jq prints CRLF" test "$(PATH="$GB" jq -n 1 | od -An -c | tr -d ' \n')" == '1\r\n'
chk "sim: date -d is unavailable" bash -c "! PATH='$GB' date -d @0 >/dev/null 2>&1"
gbm() {  # gbm <name> <expected-rc> [args...]   merge under the Git Bash simulation
    local name="$1" exp="$2"; shift 2
    env -i PATH="$GB" HOME="$OUT" TZ=UTC RDS_EXPLORER_NOW="${MNOW:-1792218600}" RDS_EXPLORER_DRIVE_ROOT="$OUT/root" \
        "$SCRIPT" -o "$OUT/$name out" "$@" >"$OUT/$name.out" 2>"$OUT/$name.err"
    local rc=$?
    if [[ "$rc" == "$exp" ]]; then ok "$name (rc=$rc)"; else bad "$name: rc=$rc expected $exp"; sed 's/^/       /' "$OUT/$name.err" | tail -5; fi
    local h; h="$(find "$OUT/$name out" -name '*.html' 2>/dev/null | head -1)"
    [[ -n "$h" ]] && sed -n 's|.*<script type="application/json" id="explorer-data">\(.*\)</script>.*|\1|p' "$h" >"$OUT/$name.json"
    return 0
}
gbm mg 0 --merge 'C:\Users\Mani Deep\Downloads\rds_inventory_explorer_*_data.json' "$MD/"*.json --csv --save-data
chk "merge made 0 AWS calls" test "$(wc -l <"$MOCK_LOG")" == "$mcalls_before"
has mg err "Input [0-9]: .*old prod_data_20261016\.json"
has mg err "Account 111111111111: using newer rds_inventory_explorer_111111111111_20261017_063000_data\.json .*ignoring older old prod_data_20261016\.json"
has mg err "Merged 2 account\(s\) from 3 file\(s\).*relative to merge time.*0 AWS calls"
jqt mg '.meta.merge.files == 3 and .meta.aws_calls == 0 and .meta.region_mode == "merge" and .meta.counts.accounts == 2'
jqt mg '[.resources[].name] | index("hr-sqlserver-OLD") == null and index("hr-sqlserver") != null'
jqt mg '[.meta.merge.sources[] | select(.superseded == ["111111111111"])] | length == 1 and .[0].file == "old prod_data_20261016.json"'
chk "merged model == single fleet run (resources, pending, errors, counts)" test \
    "$(jq -cS '[.resources, .pending, (.errors | sort), .meta.counts]' "$OUT/mg.json")" == "$(jq -cS '[.resources, .pending, (.errors | sort), .meta.counts]' "$OUT/sd.json")"
for k in inventory pending insights_findings; do
    chk "merged $k CSV (CRLF jq) is byte-identical to the scan's" cmp -s "$OUT/mg out/rds_inventory_explorer_111111111111_222222222222_20261017_063000_${k}.csv" "$OUT/sd/rds_inventory_explorer_111111111111_222222222222_20261017_063000_${k}.csv"
done
chk "merged CSVs have no doubled CR" bash -c "! grep -q \$'\\r\\r' '$OUT/mg out/'*.csv"
chk "merged HTML: empty region eu-west-1 never appears" bash -c "! grep -q eu-west-1 '$OUT/mg out/'*.html"
chk "merged HTML: no CR characters" bash -c "! grep -q \$'\\r' '$OUT/mg out/'*.html"
MGD="$OUT/mg out/rds_inventory_explorer_111111111111_222222222222_20261017_063000_data.json"
chk "merged --save-data: valid merged data file" jq -e >/dev/null '.merged == true and (.accounts|length) == 2 and (.sources|length) == 3 and any(.regions_scanned[]; .region == "eu-west-1")' "$MGD"
gbm mg2 0 --merge "$MGD"
chk "re-merging the merged data file gives the same model" test \
    "$(jq -cS '[.resources, .pending, .errors]' "$OUT/mg2.json")" == "$(jq -cS '[.resources, .pending, .errors]' "$OUT/mg.json")"
gbm mgdir 0 --merge "$MD" "/c/Users/Mani Deep/Downloads"
jqt mgdir '.meta.merge.files == 3 and .meta.counts.accounts == 2'
# urgency is relative to merge time: 7 days later orders-2 (due in 6 d at scan time) is past due
MNOW=1792823400 gbm mglate 0 --merge "$MD/"*.json "$OUT/root/c/Users/Mani Deep/Downloads/"*.json
jqt mglate '.meta.now == 1792823400 and .meta.merge.urgency_basis == "merge time"'
jqt mg '.meta.counts.pending_past_due == 1 and ([.pending[] | select(.res_name == "orders-2")][0].urgency == "lt7")'
jqt mglate '.meta.counts.pending_past_due == 2 and ([.pending[] | select(.res_name == "orders-2")][0].urgency == "past_due")'
# bad input -> exit 3 with a clear message
printf '{"schema":' >"$OUT/bad.json"
cp "$(find "$OUT/fleet" -name '*.html' | head -1)" "$OUT/report.html"
jq '.schema_version = 0' "$SD" >"$OUT/old0.json"; jq 'del(.schema_version)' "$SD" >"$OUT/old_nov.json"
jq '.schema_version = 2' "$SD" >"$OUT/newer.json"; jq 'del(.schema)' "$SD" >"$OUT/noschema.json"; jq 'del(.source)' "$SD" >"$OUT/partial.json"
gbm mbad 3 --merge "$OUT/bad.json";        has mbad err "not valid JSON"
gbm mhtml 3 --merge "$OUT/report.html";    has mhtml err "HTML report"
gbm mold 3 --merge "$OUT/old0.json";       has mold err "old data schema 0"
gbm moldv 3 --merge "$OUT/old_nov.json";   has moldv err "no schema_version"
gbm mnew 3 --merge "$OUT/newer.json";      has mnew err "newer"
gbm mnos 3 --merge "$OUT/noschema.json";   has mnos err "not an RDS Inventory Explorer data file"
gbm mpart 3 --merge "$OUT/partial.json";   has mpart err "missing accounts / source data"
gbm mmiss 3 --merge "$OUT/nope_*.json";    has mmiss err "No file matches"
gbm mmix 3 --merge "$SD" "$OUT/bad.json"
chk "bad merge input writes no report" test -z "$(find "$OUT/mbad out" "$OUT/mmix out" -name '*.html' 2>/dev/null)"
t mP 1 fleet --merge "$SD" -P prod;  has mP err "--merge"
t mnone 1 fleet --merge;              has mnone err "--merge"

echo "== insights"
export MOCK_AUDIT=1
t aud 0 fleet "${FLEET[@]}" -F html,csv --save-data --with-parameters --baseline "$FULLBL"
AUD="$(find "$OUT/aud" -name '*.html' | head -1)"; AUDF="$(find "$OUT/aud" -name '*_insights_findings.csv' | head -1)"
chk "file names carry the account tag" test -n "$(find "$OUT/aud" -name 'rds_inventory_explorer_111111111111_222222222222_20261017_063000*' | head -1)"
chk "-F html,csv --with-parameters writes html + 5 CSVs (incl. baseline) + data" test "$(find "$OUT/aud" -type f | wc -l)" -eq 7
read -ra CIDS <<<"$(sed -n 's/^readonly CHECK_IDS="\(.*\)"/\1/p' "$SCRIPT")"
for c in "${CIDS[@]}"; do jqt aud "[.insights.findings[] | select(.check == \"$c\")] | length > 0"; done
jqt aud '.insights.findings | all(.unit_id != null and (.account | test("^[0-9]{12}$")))'
jqt aud '[.resources[] | select(.name == "legacy-apg-1") | .ins.unit] == [false]'
chk "findings CSV header" bash -c "head -1 '$AUDF' | tr -d '\r\357\273\277' | grep -qx 'Severity,Account,Region,Resource,Resource type,Engine,Check,Current value,Fix hint'"
chk "findings CSV rows == findings" test "$(($(wc -l <"$AUDF") - 1))" -eq "$(jq '.insights.findings | length' "$OUT/aud.json")"
chk "findings CSV is CRLF" bash -c "head -1 '$AUDF' | grep -q \$'\r\$'"
chk "outputs are mode 0640" bash -c "! find '$OUT/aud' -type f ! -perm 0640 | grep -q ."
t skip1 0 fleet "${FLEET[@]}" --skip-checks default_port,gp2_storage
jqt skip1 '[.insights.findings[] | select(.check == "default_port" or .check == "gp2_storage")] | length == 0'
jqt skip1 '[.insights.checks[] | select(.skipped) | .id] == ["default_port", "gp2_storage"]'
t skipbad 1 fleet "${FLEET[@]}" --skip-checks nope; has skipbad err "Unknown check 'nope'"
t fmtbad 1 fleet "${FLEET[@]}" -F html,pdf; has fmtbad err "pdf"
t fmtcsv 0 fleet "${FLEET[@]}" -F csv
chk "-F csv writes only CSVs" test -z "$(find "$OUT/fmtcsv" -name '*.html')" -a -n "$(find "$OUT/fmtcsv" -name '*_insights_findings.csv')"
conf_with "$OUT/t.conf" 'profile = prod' 'all_regions = yes' 'skip-checks = stopped' 'format=html'
t conf 0 fleet -c "$OUT/t.conf"
jqt conf '(.meta.accounts | length == 1) and ([.insights.checks[] | select(.skipped) | .id] == ["stopped"])'
printf 'profile = prod\n$(touch %s/pwned)\nbogus = 1\n' "$OUT" >"$OUT/bad.conf"
t confbad 1 fleet -c "$OUT/bad.conf"; chk "config file is never executed" test ! -e "$OUT/pwned"
# formula guard: a tag / name starting with = must be quoted with a leading '
chk "script CSVs: no cell starts with = + - @" bash -c "! grep -hE '(^|,)\"?[=+@-][A-Za-z(]' '$OUT/aud/'*.csv"
# hostile merge input
AD="$(find "$OUT/aud" -name '*_data.json' | head -1)"
jq '.source.regions[0].instances[0].DBInstanceIdentifier = "x<img src=x onerror=window.__pwned=1></script><script>window.__pwned=1</script>\u2028=cmd|x"
    | (.source.regions[] | select(.params != null) | .params.groups[] | select(.name == "crm-pg16") | .user[0].ParameterValue) = "<img src=x onerror=window.__pwned=1></script>=cmd|x"' "$AD" >"$OUT/xss_data.json"
t xssm 0 fleet --merge "$OUT/xss_data.json"
XH="$(find "$OUT/xssm" -name '*.html' | head -1)"
chk "tampered merge: no raw </script> or <img in page" bash -c "[ \"\$(grep -o '</script>' '$XH' | wc -l)\" -eq 3 ] && ! grep -q '<img' '$XH'"
chk "tampered merge: U+2028 escaped" bash -c "! grep -q \$'\u2028' '$XH'"
chk "tampered merge: CSV formula-guarded" bash -c "! grep -hE '(^|,)\"?=cmd' '$OUT/xssm/'*.csv 2>/dev/null"
jq '.accounts[0].account = "../../etc"' "$AD" >"$OUT/badacct.json"; t mbadacct 3 fleet --merge "$OUT/badacct.json"; has mbadacct err "12-digit"
jq '.source.regions[0].region = "../x"' "$AD" >"$OUT/badreg.json"; t mbadreg 3 fleet --merge "$OUT/badreg.json"; has mbadreg err "unexpected shape"
jq '.source.regions[0].instances = "nope"' "$AD" >"$OUT/badlist.json"; t mbadlist 3 fleet --merge "$OUT/badlist.json"; has mbadlist err "non-list"
jq '.errors = {}' "$AD" >"$OUT/baderr.json"; t mbaderr 3 fleet --merge "$OUT/baderr.json"; has mbaderr err "errors list"
echo "== parameters (--with-parameters)"
PC="$(calls)"
chk "parameters: only user + system per group, never a full page-through" bash -c "! grep -E 'describe-db(-cluster)?-parameters ' <<<\"\$1\" | grep -vqE -- '--source (user|system)\$'" _ "$PC"
chk "parameters: engine defaults once per family per account+region" bash -c "[ \"\$(grep -E 'describe-engine-default' <<<\"\$1\" | sort | uniq -d | wc -l)\" -eq 0 ] && grep -qE 'describe-engine-default-cluster-parameters .*--db-parameter-group-family aurora-postgresql16' <<<\"\$1\"" _ "$PC"
chk "parameters: each in-use group read once per source" bash -c "[ \"\$(grep -E 'describe-db(-cluster)?-parameters ' <<<\"\$1\" | sort | uniq -d | wc -l)\" -eq 0 ]" _ "$PC"
has aud err "parameters: [0-9]+ group\(s\), [0-9]+ engine-default set\(s\) in [0-9]+\.[0-9]{3}s"
has aud err "parameter step [0-9.]+s"
jqt aud '.parameters.collected and .parameters.elapsed_ms >= 0 and .meta.parameters.requested'
jqt aud '[.parameters.rows[] | select(.name == "pay-use1-1") | .values.log_connections | .v, .from] == ["1", "instance"]'
jqt aud '[.parameters.rows[] | select(.name == "pay-aurora-use1") | .values.log_connections | .v, .from] == ["0", "cluster"]'
jqt aud '[.parameters.rows[] | select(.name == "pay-use1-1") | .values["rds.force_ssl"] | .v, .from] == ["0", "cluster"]'
jqt aud '[.parameters.rows[] | select(.name == "pay-use1-1") | .values["apg_plan_mgmt.capture_plan_baselines"] | .v, .src] == ["automatic", "system"]'
jqt aud '[.parameters.rows[] | select(.name == "hr-sqlserver") | .values["rds.tls10"] | .v, .src] == ["enabled", "system"]'
jqt aud '[.parameters.rows[] | select(.name == "pay-use1-1") | .values.shared_buffers | .v, .approx] == ["{DBInstanceClassMemory/32768}", 2097152]'
jqt aud '[.parameters.rows[] | select(.name == "orders-1") | .values.innodb_buffer_pool_size.approx] | .[0] > 0'
jqt aud '[.parameters.rows[] | .values | keys[]] | index("unlisted_param") == null'
jqt aud '[.parameters.rows[] | select(.name == "pay-use1-2") | .apply_status] == ["pending-reboot"]'
jqt aud '[.parameters.rows[] | select(.name == "qa-mysql") | (.group_error | test("AccessDenied")), (.values == {})] == [true, true]'
jqt aud '[.parameters.groups[] | select(.name == "qa-mysql80") | .error | test("AccessDenied")] == [true]'
jqt aud '[.errors[] | select(.call | test("describe-db-parameters"))] | length == 1'
jqt aud '[.parameters.rows | map(.name) | index("pay-aurora-use1"), index("pay-use1-1")] | .[0] + 1 == .[1]'
jqt aud '[.parameters.rows[] | select(.name == "pay-use1-1") | .global, .cluster_name] == ["pay-global", "pay-aurora-use1"]'
jqt aud '[.parameters.groups[] | select(.name == "pay-apg16-instance") | .used_by[].name] == ["pay-use1-1", "pay-use1-2"]'
jqt aud '[.parameters.groups[] | select(.is_default)] | length > 0 and all(.name | startswith("default."))'
jqt aud '[.parameters.drift[] | select(.section == "rds-postgres" and .param == "work_mem") | .values | length] == [3]'
jqt aud '[.insights.findings[] | select(.check == "default_param_group") | .sev] | unique == ["Medium"]'
jqt aud '[.insights.findings[] | select(.check == "conn_logging_off") | .res_name] | index("pay-use1-1") == null'
PCSV="$(find "$OUT/aud" -name '*_parameters.csv' | head -1)"
chk "parameters CSV header" bash -c "head -1 '$PCSV' | tr -d '\r\357\273\277' | grep -qx 'Account,Region,Resource,Resource type,Cluster,Engine,Parameter,Value,Approx. computed,Source,From,Parameter group,Non-default,Apply type,Apply status,Global cluster,Global role'"
chk "parameters CSV rows == values" test "$(($(wc -l <"$PCSV") - 1))" -eq "$(jq '[.parameters.rows[].values | length] | add' "$OUT/aud.json")"
t noparams 0 fleet "${FLEET[@]}" -F html,csv
chk "no --with-parameters: no parameter call and no parameters CSV" bash -c "! jq -r 'join(\" \")' '$MOCK_LOG' | tail -n 400 | grep -q 'parameters\b' ; test -z \"\$(find '$OUT/noparams' -name '*_parameters.csv')\""
jqt noparams '(.parameters.collected | not) and ([.insights.checks[] | select(.not_run) | .id] | sort == ["param_pending_reboot"])'
jqt noparams '[.insights.findings[] | select(.check == "default_param_group")] | length > 0'
t pdry 0 fleet -P prod -r us-east-1 --with-parameters --dry-run
has pdry out "describe-db-parameters --db-parameter-group-name .{0,2}<group.{0,2} --source user"
has pdry out "describe-engine-default-cluster-parameters --db-parameter-group-family .{0,2}<family"
conf_with "$OUT/p.conf" 'profile = prod' 'region = us-east-1' 'with-parameters = true'
t pconf 0 fleet -c "$OUT/p.conf"; jqt pconf '.parameters.collected'
t pskip 0 fleet "${FLEET[@]}" --with-parameters --skip-checks default_param_group,ssl_not_forced
jqt pskip '[.insights.findings[] | select(.check == "default_param_group" or .check == "ssl_not_forced")] == []'
# merge: parameter data travels with --save-data; a file without it still merges; groups deduped
PSD="$(find "$OUT/aud" -name '*_data.json' | head -1)"
jq '.source.regions |= map(select(.account == "111111111111"))' "$PSD" >"$OUT/p_prod.json"
jq '.source.regions |= map(select(.account == "222222222222") | del(.params)) | .accounts |= map(select(.account == "222222222222")) | .script_version = "2.0.0"' "$PSD" >"$OUT/p_np.json"   # = a v2.0.0 file
jq '.accounts |= map(select(.account == "111111111111"))' "$OUT/p_prod.json" >"$OUT/p_prod1.json"
t pmerge 0 fleet --merge "$OUT/p_prod1.json" "$OUT/p_np.json" -F html,csv
jqt pmerge '.parameters.collected and .parameters.not_collected == ["222222222222"]'
jqt pmerge '[.parameters.rows[] | select(.name == "pay-use1-1") | .values.log_connections.from] == ["instance"]'
jq '.source.regions += [.source.regions[] | select(.params != null)][0:1]' "$PSD" >"$OUT/p_dup.json"
t pdup 0 fleet --merge "$PSD" -F html; jqt pdup '.parameters.groups | (map(.gid) | unique | length) == length'
t pdup2 0 fleet --merge "$OUT/p_dup.json"; jqt pdup2 '.parameters.groups | (map(.gid) | unique | length) == length'
jq '(.source.regions[] | select(.params != null) | .params.groups[0].name) = "../x y"' "$PSD" >"$OUT/p_badname.json"
t pbadname 3 fleet --merge "$OUT/p_badname.json"; has pbadname err "parameter data with an unexpected shape"
jq '(.source.regions[] | select(.params != null) | .params.groups[0].kind) = "evil"' "$PSD" >"$OUT/p_badkind.json"
t pbadkind 3 fleet --merge "$OUT/p_badkind.json"
jq '(.source.regions[] | select(.params != null) | .params.defaults[0].parameters[0].ParameterValue) = {"x": 1}' "$PSD" >"$OUT/p_badval.json"
t pbadval 3 fleet --merge "$OUT/p_badval.json"
jq '.accounts[0].account = "12345"' "$PSD" >"$OUT/p_badacct.json"; t pbadacct 3 fleet --merge "$OUT/p_badacct.json"

echo "== parameter baseline"
export MOCK_PG18=1
chk "bundled baseline ships with every postgres rule commented out" test "$(grep -cE '^(postgres|aurora-postgresql|rds-postgres)[[:space:]]*\|' "$HERE/../lib/parameters.baseline.example")" -eq 0
t bl 0 fleet "${FLEET[@]}" --with-parameters --csv --save-data --baseline "$FULLBL"
BLC="$(find "$OUT/bl" -name '*_baseline.csv' | head -1)"; BLH="$(find "$OUT/bl" -name '*.html' | head -1)"; BLD="$(find "$OUT/bl" -name '*_data.json' | head -1)"
blr() { jq -c --arg n "$1" --arg p "$2" '[.parameters.rows[] | select(.name == $n) | .bl.results[] | select(.param == $p) | .status]' "$OUT/bl.json"; }
blt() { local g; g="$(blr "$1" "$2")"; if [[ "$g" == "$3" ]]; then ok "baseline $1 $2 = $3"; else bad "baseline $1 $2: got $g expected $3"; fi; }
jqt bl '.baseline.applied and .baseline.file == "parameters.baseline.example" and (.baseline.sha_short | test("^[0-9a-f]{12}$")) and .baseline.rules > 30'
jqt bl '.baseline.sha256 == "'"$(sha256sum "$FULLBL" | cut -c1-64)"'"'
blt analytics-pg18 log_connections '["pass"]'          # PG18: receipt,authentication,authorization,... list
blt reports-pg18 log_connections '["fail"]'            # PG18: receipt only
blt analytics-pg18 shared_preload_libraries '["pass"]' # " PGAUDIT " spaces + case
jqt bl '[.parameters.rows[] | .values[] | select(has("flag"))] == []'   # no built-in security flags: the baseline file is the only source of expected values
jqt bl '[.insights.findings[] | select(tostring | test("pgaudit not loaded"))] == [] and ([.insights.checks[].id] | index("ssl_not_forced") == null)'
blt pay-aurora-use1 shared_preload_libraries '["fail"]' # pg_tle missing
jqt bl '[.parameters.rows[] | select(.name == "pay-aurora-use1") | .bl.results[] | select(.param == "shared_preload_libraries") | .why] == ["lacks pg_tle"]'
blt legacy-apg-1 log_connections '[]'                 # Aurora PostgreSQL member: checked on its cluster only
jqt bl '[.parameters.rows[] | select(.section == "aurora-postgresql" and .type == "member" and .cluster_id != null) | .bl.results[]] == []'
jqt bl '[.parameters.rows[] | select(.section == "aurora-postgresql" and .type == "cluster") | .bl.results | length] | all(. > 0)'
jqt bl '[.parameters.rows[] | select(.type == "cluster" and .section != "aurora-postgresql") | .bl.results[] | select(.status == "n/a")] == []'
jqt bl '[.parameters.rows[] | select(.engine | test("mysql")) | .bl.results[] | select(.param == "tls_version") | .rule] | (index("contains") != null and index("!contains") != null)'
jqt bl '[.parameters.rows[] | select(.group_error) | .bl.results[].status] | unique == ["unknown"]'
jqt bl '[.parameters.rows[] | .bl.results[] | select(.approx != null)] | length > 0'
jqt bl '[.parameters.rows[] | select(.type == "cluster") | .bl.members.dev] | add > 0'
jqt bl '.baseline.totals.off == ([.parameters.rows[] | select(.bl.dev > 0)] | length) and (.baseline.accounts | length == 2)'
jqt bl '([.insights.findings[] | select(.check | startswith("baseline:"))] | length) == ([.parameters.rows[] | .bl.results[] | select(.status == "fail" or .status == "missing")] | length) - ([.parameters.rows[] | select(.type == "member") | .bl.results[] | select((.status == "fail" or .status == "missing") and .from == "cluster")] | length)'
# overrides: Aurora PostgreSQL cluster value checked, instance groups that set another value are a note (not a failure)
jqt bl '[.parameters.rows[] | select(.bl.overridden > 0)] | length > 0'
jqt bl '[.parameters.rows[] | .bl.overrides[]? | (.value | ascii_downcase) != (.cluster_value | ascii_downcase)] | all'
jqt bl '.baseline.totals.overridden == ([.parameters.rows[] | select(.bl.overridden > 0)] | length)'
jqt bl '[.parameters.rows[] | select(.bl.overridden > 0) | .section] | unique == ["aurora-postgresql"]'
jqt bl '[.parameters.rows[] | .bl.results[] | select(.overrides) | .status] | all(. != "instance-level")'
chk "baseline CSV has the override + global columns" bash -c "head -1 '$BLC' | tr -d '\r\357\273\277' | grep -q ',Overridden on (instance=value),Global cluster,Global role,Cross-region mismatch$'"
# Aurora PostgreSQL: checked on the cluster group's effective value only; no value there = FAIL (no "instance-level, not checked")
jqt bl '[.parameters.rows[] | .bl.results[]? | select(.status == "instance-level")] == []'
jqt bl '[.parameters.rows[] | select(.section == "aurora-postgresql" and .type == "cluster") | .bl.results[] | select(.why == "not set in cluster parameter group")] | length > 0 and all(.status == "fail")'
jqt bl '[.parameters.rows[] | select(.section == "aurora-postgresql" and .type == "cluster") | .bl.results[] | select(.actual == null and .status != "unknown" and .status != "n/a")] | all(.status == "fail" and .why == "not set in cluster parameter group")'
jqt bl '([.parameters.rows[] | select(.section == "aurora-postgresql" and .type == "cluster") | .bl.results[] | select(.why == "not set in cluster parameter group") | .sev] | unique) - ["high", "medium", "low"] == []'
jqt bl '[.parameters.rows[] | select(.section == "rds-postgres") | .bl.results[] | select(.why == "not set in cluster parameter group")] == []'
# global clusters: role from describe-global-clusters, cross-region mismatch between primary and secondary (a flag, not a failure)
jqt bl '[.parameters.rows[] | select(.global != null and .type == "cluster") | .global_role] | (index("primary") != null and index("secondary") != null)'
jqt bl '[.parameters.rows[] | select(.type == "member" and .global != null) | .global_role] | all(. != null)'
jqt bl '[.parameters.rows[] | select(.bl.xr > 0) | .global] | length > 0 and all(. != null)'
jqt bl '.baseline.totals.xregion == ([.parameters.rows[] | select(.bl.xr > 0)] | length) and .baseline.totals.xregion_globals == ([.parameters.rows[] | select(.bl.xr > 0) | .global] | unique | length)'
jqt bl '[.parameters.rows[] | select(.global_role == "secondary" and .type == "cluster") | .bl.results[] | select(.xr) | .xr] | length > 0 and all(test("^differs from primary [^ ]+ \\([a-z0-9-]+\\): "))'
jqt bl '[.parameters.rows[] | select(.global_role == "primary" and .type == "cluster") | .bl.results[] | select(.xr) | .xr] | all(test("^differs on secondary "))'
jqt bl '(.parameters.rows | map(select(.type == "cluster")) | INDEX(.res_id)) as $C | [.parameters.rows[] | select(.global_role == "secondary" and .type == "cluster") as $s | .bl.results[] | select(.xr) | .param as $p | ($s.values[$p].v // "") != ([$C[] | select(.global == $s.global and .global_role == "primary")][0].values[$p].v // "")] | all'
jqt bl '[.parameters.rows[] | select(.bl.xr > 0)] | all(.bl.dev == ([.bl.results[] | select(.status == "fail" or .status == "missing")] | length))'
jqt bl '[.parameters.rows[] | select(.global == null) | .bl.xr // 0] | all(. == 0)'
chk "baseline CSV: cross-region rows == results with xr" test "$(grep -c 'differs \(from primary\|on secondary\)' "$BLC")" -eq "$(jq '[.parameters.rows[].bl.results[] | select(.xr)] | length' "$OUT/bl.json")"
# one region only: the other member of the global cluster is not guessed
t xr_use1 0 fleet -P prod -r us-east-1 --with-parameters --baseline "$FULLBL" --save-data
t xr_aps1 0 fleet -P prod -r ap-south-1 --with-parameters --baseline "$FULLBL" --save-data
jqt xr_use1 '[.parameters.rows[] | select(.global_role == "primary") | .bl.xr_notes[]?] | any(test("^secondary in ap-south-1 not scanned$"))'
jqt xr_use1 '[.parameters.rows[] | .bl.xr // 0] | add == 0'
jqt xr_aps1 '[.parameters.rows[] | select(.global_role == "secondary") | .bl.xr_notes[]?] | any(test("^primary in us-east-1 not scanned$"))'
# --merge of saved data keeps the global roles and recomputes the cross-region flags
t xr_merge 0 fleet --merge "$(find "$OUT/bl" -name '*_data.json' | head -1)" --baseline "$FULLBL"
jqt xr_merge '.baseline.totals.xregion == '"$(jq '.baseline.totals.xregion' "$OUT/bl.json")"' and .baseline.totals.xregion > 0'
jqt xr_merge '[.parameters.rows[] | select(.global != null and .type == "cluster") | .global_role] | sort == ["primary", "secondary"]'
chk "baseline CSV header" bash -c "head -1 '$BLC' | tr -d '\r\357\273\277' | grep -q '^Account,'"
chk "baseline CSV rows == results" test "$(($(wc -l <"$BLC") - 1))" -eq "$(jq '[.parameters.rows[].bl.results[]] | length' "$OUT/bl.json")"
chk "baseline CSV: no cell starts with = + - @" bash -c "! grep -hE '(^|,)\"?[=+@-][A-Za-z(<]' '$BLC'"
chk "baseline CSV keeps the hostile pgaudit.log value as text" grep -q 'onerror' "$BLC"
# engine families: legacy postgres| = both, aurora-postgresql| / rds-postgres| = one each (rule values derived from the data, not hardcoded)
fam_rows() { jq -c '[.parameters.rows[] | select(.bl.results | length > 0) | .section] | unique' "$OUT/$1.json"; }
P1="$(jq -r '[.parameters.rows[] | select(.section == "rds-postgres") | .bl.results[].param] | first' "$OUT/bl.json")"
for fam in postgres aurora-postgresql rds-postgres; do printf '%s | %s | set | | low\n' "$fam" "$P1" >"$OUT/fam_$fam.bl"; t "fam_$fam" 0 fleet "${FLEET[@]}" --with-parameters --baseline "$OUT/fam_$fam.bl"; done
chk "legacy postgres| applies to Aurora PostgreSQL and RDS PostgreSQL" test "$(fam_rows fam_postgres)" = '["aurora-postgresql","rds-postgres"]'
jqt fam_postgres '.baseline.legacy_postgres'
chk "aurora-postgresql| applies to Aurora PostgreSQL only" test "$(fam_rows fam_aurora-postgresql)" = '["aurora-postgresql"]'
jqt fam_aurora-postgresql '(.baseline.legacy_postgres | not) and ([.parameters.rows[] | select(.bl.results | length > 0) | .type] | unique == ["cluster"])'
chk "rds-postgres| applies to RDS PostgreSQL only" test "$(fam_rows fam_rds-postgres)" = '["rds-postgres"]'
# contains: case-insensitive subset, extra items allowed (take one item of a real multi-item value, upper-case it)
read -r CR CK CV < <(jq -r '[.parameters.rows[] | select(.section == "rds-postgres") as $r | $r.values | to_entries[] | select((.value.v // "") | test(",")) | [$r.name, .key, (.value.v | split(",")[0] | ascii_upcase | gsub("^ +| +$"; ""))]] | first | @tsv' "$OUT/bl.json")
printf 'rds-postgres | %s | contains | %s | low\n' "$CK" "$CV" >"$OUT/contains.bl"
t contains 0 fleet "${FLEET[@]}" --with-parameters --baseline "$OUT/contains.bl"
chk "contains passes with extra items ($CR $CK ⊇ $CV)" test "$(jq -c --arg n "$CR" --arg p "$CK" '[.parameters.rows[] | select(.name == $n) | .bl.results[] | select(.param == $p) | .status]' "$OUT/contains.json")" = '["pass"]'
# no expected values hardcoded outside the baseline file
chk "no hardcoded expected values in lib/*.jq, lib/*.html, tests/*.js" bash -c "! grep -nE 'pgaudit|pg_tle|force_ssl|tls10|ssl_min_protocol|md5|scram|SSL not forced|TLS 1.0 enabled' '$HERE'/../lib/*.jq '$HERE'/../lib/*.html '$HERE'/*.js"
t blskip 0 fleet "${FLEET[@]}" --with-parameters --skip-checks baseline
jqt blskip '[.insights.findings[] | select(.check | startswith("baseline:"))] == [] and .baseline.applied'
t blskip1 0 fleet "${FLEET[@]}" --with-parameters --skip-checks baseline:log_connections
jqt blskip1 '([.insights.findings[] | select(.check == "baseline:log_connections")] == []) and ([.insights.findings[] | select(.check | startswith("baseline:"))] | length > 0)'
t blnone 0 fleet "${FLEET[@]}" --with-parameters --csv --baseline none
jqt blnone '.baseline.applied == false and ([.parameters.rows[] | select(.bl != null)] == [])'
chk "--baseline none writes no baseline CSV" test -z "$(find "$OUT/blnone" -name '*_baseline.csv')"
t blnoparam 0 fleet "${FLEET[@]}"
jqt blnoparam '.baseline.applied == false and (.baseline.reason | test("with-parameters"))'
printf '# bad\npostgres|rds.force_ssl|=|1|high\npostgres|x|~|1|high\nnosql|a|=|1|low\npostgres|work_mem|>|abc|low\npostgres|w|between|9-1|low\npostgres|rds.force_ssl|=|1|high\nonly|three|fields\n' >"$OUT/bad.bl"
t blbad 1 fleet "${FLEET[@]}" --with-parameters --baseline "$OUT/bad.bl"
for l in 3 4 5 6 7 8; do has blbad err "line $l:"; done; hasnt blbad err "line 2:"
chk "bad baseline writes no report" test -z "$(find "$OUT/blbad" -name '*.html' 2>/dev/null)"
t blmiss 1 fleet "${FLEET[@]}" --with-parameters --baseline "$OUT/nope.bl"; has blmiss err "nope.bl"
printf '$(touch %s/blpwned)\n' "$OUT" >"$OUT/inj.bl"; t blinj 1 fleet --with-parameters -P prod --baseline "$OUT/inj.bl"
chk "baseline file is never executed" test ! -e "$OUT/blpwned"
sed 's/pg_stat_statements,pgaudit,pg_tle/pg_stat_statements,pgaudit/' "$FULLBL" >"$OUT/my.baseline"
conf_with "$OUT/bl.conf" 'profile = prod' 'all_regions = yes' "baseline = $OUT/my.baseline"
t blconf 0 fleet -c "$OUT/bl.conf" --with-parameters
jqt blconf '.baseline.file == "my.baseline"'
t blmerge 0 fleet --merge "$BLD" --baseline "$OUT/my.baseline"
jqt blmerge '.baseline.file == "my.baseline" and .baseline.sha256 == "'"$(sha256sum "$OUT/my.baseline" | cut -c1-64)"'" and .baseline.sha256 != "'"$(jq -r .baseline.sha256 "$OUT/bl.json")"'"'
jqt blmerge '[.parameters.rows[] | select(.name == "pay-aurora-use1") | .bl.results[] | select(.param == "shared_preload_libraries") | .status] == ["pass"]'
t blmerge0 0 fleet --merge "$BLD" --baseline "$FULLBL"
jqt blmerge0 '.baseline.sha256 == "'"$(jq -r .baseline.sha256 "$OUT/bl.json")"'"'
unset MOCK_PG18
unset MOCK_AUDIT
if command -v node >/dev/null 2>&1 && node -e "require('puppeteer-core')" 2>/dev/null && [[ -x "${CHROME:-/usr/bin/google-chrome}" ]]; then
    res="$(ALL_CHECKS=1 node "$HERE/insights_check.js" "$AUD" "$OUT/aud" ${SHOTS_INS:+"$SHOTS_INS"} 2>&1)"; rc=$?
    (( rc == 0 )) && ok "insights browser: $(jq -r '"\(.passed)/\(.total)"' <<<"$res") checks" || bad "insights browser: ${res:0:800}"
    res="$(XSS=1 node "$HERE/insights_check.js" "$XH" 2>&1)"; rc=$?
    (( rc == 0 )) && ok "tampered-merge XSS page: $(jq -r '"\(.passed)/\(.total)"' <<<"$res") checks" || bad "xss browser: ${res:0:800}"
    res="$(node "$HERE/params_check.js" "$AUD" "$OUT/aud" ${SHOTS_PAR:+"$SHOTS_PAR"} 2>&1)"; rc=$?
    (( rc == 0 )) && ok "parameters browser: $(jq -r '"\(.passed)/\(.total)"' <<<"$res") checks" || bad "parameters browser: ${res:0:1200}"
    res="$(XSS=1 node "$HERE/params_check.js" "$XH" 2>&1)"; rc=$?
    (( rc == 0 )) && ok "parameters tab, tampered merge: $(jq -r '"\(.passed)/\(.total)"' <<<"$res") checks" || bad "parameters xss: ${res:0:800}"
    res="$(NOTCOL=1 node "$HERE/params_check.js" "$(find "$OUT/pmerge" -name '*.html' | head -1)" 2>&1)"; rc=$?
    (( rc == 0 )) && ok "parameters tab, merge with a file without parameters: $(jq -r '"\(.passed)/\(.total)"' <<<"$res") checks" || bad "parameters notcollected: ${res:0:800}"
    res="$(node "$HERE/baseline_check.js" "$BLH" "$BLC" ${SHOTS_BL:+"$SHOTS_BL"} 2>&1)"; rc=$?
    (( rc == 0 )) && ok "baseline browser: ${res}" || bad "baseline browser: ${res:0:1200}"
else echo "  skip insights browser check"; fi

echo "== browser (headless Chrome)"
if command -v node >/dev/null 2>&1 && node -e "require('puppeteer-core')" 2>/dev/null && [[ -x "${CHROME:-/usr/bin/google-chrome}" ]]; then
    res="$(CSV_DIR="$OUT/csv" EMPTY_HTML="$(find "$OUT/empty" -name '*.html' | head -1)" node "$HERE/browser_check.js" "$F" ${SHOTS:+"$SHOTS"} 2>&1)"; rc=$?
    if (( rc == 0 )); then ok "browser: $(jq -r '"\(.passed)/\(.total)"' <<<"$res") checks - search, filters, card, links, hash, copy JSON, dark mode, pending on cards, CSV export, mobile, no JS errors, no network"
    else bad "browser check: ${res:0:800}"; fi
    res="$(MERGED=3 CSV_DIR="$OUT/mg out" SHOTS_V120="${SHOTS_V120:-}" node "$HERE/browser_check.js" "$(find "$OUT/mg out" -name '*.html' | head -1)" 2>&1)"; rc=$?
    if (( rc == 0 )); then ok "browser on the merged HTML: $(jq -r '"\(.passed)/\(.total)"' <<<"$res") checks (same fleet checks + merged header)"
    else bad "browser check (merged): ${res:0:800}"; fi
else echo "  skip browser check (needs node + puppeteer-core on NODE_PATH + Chrome)"; fi

echo "== Excel-safe CSV cells"
if command -v python3 >/dev/null 2>&1; then
    res="$(python3 "$HERE/check_csv_excel.py" 2>&1)"; rc=$?
    printf '%s\n' "$res"
    (( rc == 0 )) && ok "Excel-safe CSV cells (leading-zero account ids, formula guard)" || bad "Excel-safe CSV cells"
else echo "  skip Excel-safe CSV check (needs python3)"; fi

echo "== conf, account names, parallel, filters, log, cleanup, e-mail"
# missing conf / missing setting stop the run before any AWS call
mkdir -p "$OUT/noconf/lib"; cp "$SCRIPT" "$OUT/noconf/"; cp "$HERE"/../lib/* "$OUT/noconf/lib/"
MOCK_SCENARIO=fleet "$OUT/noconf/rds_inventory_explorer.sh" -o "$OUT/noconf/out" >"$OUT/noconf.out" 2>"$OUT/noconf.err"; rc=$?
chk "no conf next to the script: rc=1" test "$rc" == 1
has noconf err "Settings file not readable"
grep -v '^parallel=' "$HERE/../rds_inventory_explorer.conf" >"$OUT/noparallel.conf"
t noparallel 1 fleet -c "$OUT/noparallel.conf"; has noparallel err "missing 1 required setting\(s\): parallel"
# --check-config: every setting, its source, no AWS call
: >"$MOCK_LOG"
t checkcfg 0 fleet --check-config
has checkcfg out "parallel +4 +conf"; has checkcfg out "all-regions +no +conf"; has checkcfg out "OK: configuration is valid"
has checkcfg out "111111111111 = prod-payments"
t checkcfgcli 0 fleet --check-config --parallel 2; has checkcfgcli out "parallel +2 +CLI"
t checkbad 1 fleet --check-config --parallel 0; has checkbad err "parallel must be 1-32"
chk "--check-config made no AWS calls" test ! -s "$MOCK_LOG"
# account names: conf name wins; IAM alias used when the conf has no name; alias failure keeps the number
jqt fleet '[.meta.accounts[] | .alias] == ["prod-payments", "nonprod-shared"]'
grep -vE '^[0-9]{12} *=' "$HERE/../rds_inventory_explorer.conf" >"$OUT/nonames.conf"
t alias 0 fleet "${FLEET[@]}" -c "$OUT/nonames.conf"
jqt alias '[.meta.accounts[] | .alias] == ["prod-alias", null]'
MOCK_ALIAS_DENY=1 t aliasdeny 0 fleet "${FLEET[@]}" -c "$OUT/nonames.conf"
jqt aliasdeny '[.meta.accounts[] | .alias] == [null, null]'
chk "account alias in the HTML page" grep -q 'acctLabel' "$F"
# parallel full region scans
conf_with "$OUT/par1.conf" 'profile = prod' 'all_regions = yes' 'parallel = 1'
t par1 0 fleet -c "$OUT/par1.conf"; t par4 0 fleet -P prod -A --parallel 4
has par4 err "up to 4 at a time"
chk "parallel=4 gives the same resources as parallel=1" bash -c "diff <(jq -S '[.resources[] | .id] | sort' '$OUT/par1.json') <(jq -S '[.resources[] | .id] | sort' '$OUT/par4.json')"
# engine / identifier filters
t feng 0 fleet "${FLEET[@]}" -e 'aurora-*'
jqt feng '[.resources[] | .engine] | all(startswith("aurora"))'
t fid 0 fleet "${FLEET[@]}" -i 'crm-*'
jqt fid '[.resources[] | .name] | all(startswith("crm-"))'
t fnone 0 fleet "${FLEET[@]}" -i nomatch
jqt fnone '.resources == []'
# log file
t logf 0 fleet "${FLEET[@]}" --log-file "$OUT/run.log"
chk "log file written" test -s "$OUT/run.log"
chk "log file has the run messages" grep -q 'Wrote ' "$OUT/run.log"
# keep-reports: old reports of this tool in output-dir only
mkdir -p "$OUT/keep/sub"; : >"$OUT/keep/rds_inventory_explorer_old.html"; : >"$OUT/keep/other_old.html"; : >"$OUT/keep/sub/rds_inventory_explorer_old.html"
touch -d '40 days ago' "$OUT/keep/rds_inventory_explorer_old.html" "$OUT/keep/other_old.html" "$OUT/keep/sub/rds_inventory_explorer_old.html"
t keep 0 fleet -P prod -r us-east-1 -o "$OUT/keep"
chk "keep-reports deletes an old report of this tool" test ! -e "$OUT/keep/rds_inventory_explorer_old.html"
chk "keep-reports leaves other files alone" test -e "$OUT/keep/other_old.html"
chk "keep-reports leaves subfolders alone" test -e "$OUT/keep/sub/rds_inventory_explorer_old.html"
# e-mail and webhook through fake sendmail / curl (nothing leaves the box)
mkdir -p "$OUT/fakebin" "$OUT/cap"
cat >"$OUT/fakebin/sendmail" <<'FAKE'
#!/bin/bash
cat >"$CAP_DIR/msg.eml"
FAKE
cat >"$OUT/fakebin/curl" <<'FAKE'
#!/bin/bash
while (( $# )); do [[ "$1" == --data-binary ]] && cp "${2#@}" "$CAP_DIR/hook.json"; shift; done
cat >/dev/null; echo 200
FAKE
chmod +x "$OUT/fakebin/sendmail" "$OUT/fakebin/curl"
export CAP_DIR="$OUT/cap"
PATH="$OUT/fakebin:$PATH" t mail 0 fleet "${FLEET[@]}" --with-parameters --alert-email dba@example.com --alert-from rds@example.com
has mail err "E-mail sent to dba@example.com"
chk "e-mail message captured" test -s "$OUT/cap/msg.eml"
chk "e-mail: HTML body part is base64" grep -q 'Content-Type: text/html; charset=UTF-8' "$OUT/cap/msg.eml"
chk "e-mail: HTML report attached" grep -q 'filename="rds_inventory_2026-10-17.html"' "$OUT/cap/msg.eml"
chk "e-mail: CSV attached" grep -q 'filename="rds_inventory_2026-10-17.csv"' "$OUT/cap/msg.eml"
chk "e-mail: From header" grep -q '^From: rds@example.com' "$OUT/cap/msg.eml"
awk '/Content-Type: text\/html; charset=UTF-8$/{f=1; getline; getline; next} f && /^--/{exit} f' "$OUT/cap/msg.eml" | base64 -d >"$OUT/cap/body.html" 2>/dev/null
chk "e-mail HTML body has the inventory summary" grep -q 'By account' "$OUT/cap/body.html"
chk "e-mail HTML body shows account names" grep -q 'prod-payments' "$OUT/cap/body.html"
PATH="$OUT/fakebin:$PATH" t alerttest 0 fleet --alert-test --alert-email dba@example.com
has alerttest err "E-mail sent"
PATH="$OUT/fakebin:$PATH" t hook 0 fleet "${FLEET[@]}" --alert-webhook https://hooks.example.invalid/T/B/SECRET
chk "webhook payload captured" test -s "$OUT/cap/hook.json"
chk "webhook payload is Slack text" jq -e '.text | test("INVENTORY")' "$OUT/cap/hook.json"
hasnt hook err "SECRET"
conf_with "$OUT/onerr.conf" 'alert-on = errors'
rm -f "$OUT/cap/hook.json"
PATH="$OUT/fakebin:$PATH" t hookerr 0 fleet -P prod -r us-east-1 -c "$OUT/onerr.conf" --alert-webhook https://hooks.example.invalid/T/B/SECRET
chk "alert-on=errors sends nothing when there are no errors" test ! -e "$OUT/cap/hook.json"

echo "== dry run / safety"
: >"$MOCK_LOG"
t dry 0 fleet "${FLEET[@]}" --dry-run; has dry out "describe-pending-maintenance-actions"; has dry out "no AWS calls"; has dry out "--max-records 20"
chk "dry run made no AWS calls" test ! -s "$MOCK_LOG"
chk "dry run wrote no file" test ! -e "$OUT/dry"
AFTER="$(cd "$HERE/.." && find . -path ./.git -prune -o -print | sort)"
chk "repo tree unchanged by tests" test "$BEFORE" == "$AFTER"

echo "== scale"
s=$SECONDS
MOCK_LARGE_N=1500 t large 0 large -P prod -r us-east-1
jqt large '.meta.counts.instances == 1800 and .meta.counts.clusters == 150'
chk "1950 resources in < 90s ($((SECONDS - s))s)" test $((SECONDS - s)) -lt 90

echo
echo "passed: $PASS  failed: $FAIL"
(( FAIL == 0 ))
