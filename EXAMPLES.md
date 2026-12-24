# Examples

Sample output below comes from the test mock (fake accounts). Times in the log are the time of the run.

## Current login, every enabled region

```bash
./rds_inventory_explorer.sh -A -o ./out
```

Sample output:

```text
2026-10-17 12:00:01 [INFO] [default] discovery: probing 4 region(s), 8 at a time
2026-10-17 12:00:03 [INFO] [default] reading 2 region(s) in full, up to 4 at a time
2026-10-17 12:00:05 [INFO] Wrote ./out/rds_inventory_explorer_111111111111_20261017_120000.html
2026-10-17 12:00:05 [INFO] keep-reports: 0 old report file(s) deleted from ./out (keeping 30 days)
2026-10-17 12:00:05 [INFO] Result: 1 global cluster(s), 4 cluster(s), 13 instance(s) (4 standalone) in 1 account(s) / 2 region(s) with databases; 4 pending maintenance action(s) (1 past due); 3 error(s); 23 AWS call(s), 0 CloudWatch
```

Without `-A` the shipped conf has `all-regions=no`, so only `region=` (or the profile's default region) is read.

## Two profiles, HTML + the three CSVs, and save the data for merging

```bash
./rds_inventory_explorer.sh -P prod,dev -A -F html,csv --save-data -o ./out
```

Sample output:

```text
2026-10-17 12:00:05 [INFO] Wrote ./out/rds_inventory_explorer_111111111111_20261017_120000.html
2026-10-17 12:00:05 [INFO] Wrote ./out/rds_inventory_explorer_111111111111_20261017_120000_inventory.csv
2026-10-17 12:00:05 [INFO] Wrote ./out/rds_inventory_explorer_111111111111_20261017_120000_pending.csv
2026-10-17 12:00:05 [INFO] Wrote ./out/rds_inventory_explorer_111111111111_20261017_120000_insights_findings.csv
2026-10-17 12:00:05 [INFO] Wrote ./out/rds_inventory_explorer_111111111111_20261017_120000_data.json
```

## CSVs only

```bash
./rds_inventory_explorer.sh -A -F csv -o ./out
```

Sample output:

```text
2026-10-17 12:00:05 [INFO] Wrote ./out/rds_inventory_explorer_111111111111_20261017_120000_inventory.csv
2026-10-17 12:00:05 [INFO] Wrote ./out/rds_inventory_explorer_111111111111_20261017_120000_pending.csv
2026-10-17 12:00:05 [INFO] Wrote ./out/rds_inventory_explorer_111111111111_20261017_120000_insights_findings.csv
```

A leading-zero account id is written so Excel keeps the zero, e.g. `="077539374103"`.

## Check the settings without calling AWS

```bash
./rds_inventory_explorer.sh --check-config
./rds_inventory_explorer.sh --check-config --parallel 9
```

Sample output:

```text
Config file:     /home/dba/rds-inventory-explorer/rds_inventory_explorer.conf (next to the script)
Script folder:   /home/dba/rds-inventory-explorer

Settings in effect (name, value, source: conf = the config file above, CLI = command line):
  profile                  (empty)                          conf
  all-regions              no                               conf
  region                   (empty)                          conf
  discover                 yes                              conf
  probe-parallel           8                                conf
  parallel                 9                                CLI
  ...
Account names (2):
  111111111111 = prod-payments
  222222222222 = nonprod-shared

E-mail: off (alert-email is empty)
Webhooks: off (alert-webhooks is empty)

OK: configuration is valid (no AWS calls made)
```

## Only some engines or servers

```bash
./rds_inventory_explorer.sh -P prod -A -e 'aurora-*' -i 'orders-*'
```

Sample output:

```text
2026-10-17 12:00:01 [INFO] Filters: engine=aurora-* identifier=orders-*
2026-10-17 12:00:04 [INFO] Wrote ./rds_inventory_explorer_111111111111_20261017_120000.html
2026-10-17 12:00:04 [INFO] Result: 0 global cluster(s), 1 cluster(s), 3 instance(s) (0 standalone) in 1 account(s) / 1 region(s) with databases; 2 pending maintenance action(s) (0 past due); 3 error(s); 23 AWS call(s), 0 CloudWatch
```

## Log file and old-report cleanup

```bash
./rds_inventory_explorer.sh -P prod -r us-east-1 -l ./logs/inventory.log --keep-reports 30
```

Sample output:

```text
2026-10-17 12:00:02 [INFO] Wrote ./rds_inventory_explorer_111111111111_20261017_120000.html
2026-10-17 12:00:02 [INFO] keep-reports: deleted rds_inventory_explorer_old.html (older than 30 days)
2026-10-17 12:00:02 [INFO] keep-reports: 1 old report file(s) deleted from . (keeping 30 days)
```

## Summary e-mail

Set `alert-email=dba-team@example.com` in `rds_inventory_explorer.conf`, or:

```bash
./rds_inventory_explorer.sh -P prod,nonprod -A --alert-email dba-team@example.com
./rds_inventory_explorer.sh --alert-test --alert-email dba-team@example.com
```

Sample output:

```text
2026-10-17 12:00:06 [INFO] E-mail sent to dba-team@example.com: [rds_inventory_explorer] INVENTORY (WITH ERRORS): 19 resources in 2 account(s), 5 pending maintenance action(s), 8 error(s)
```

The e-mail has the HTML summary, a text version, and the HTML report and inventory CSV attached as `rds_inventory_2026-10-17.html` and `rds_inventory_2026-10-17.csv`.

## Skip Insights checks you do not care about

```bash
./rds_inventory_explorer.sh -A --skip-checks default_port,gp2_storage,stopped
```

Sample output:

```text
2026-10-17 12:00:04 [INFO] Wrote ./rds_inventory_explorer_111111111111_20261017_120000.html
```

## Simplified page: tabs and Parameters

The HTML report has three tabs: **Inventory**, **Insights** and **Parameters**. Pending maintenance stays on each resource card (Pending maintenance section and the "N pending" badge), in the list's Pending column, in the header chip "5 with pending maintenance", and in the `_pending.csv` file.

The Parameters tab shows only the By resource table. Show offers "Show: all" and "Show: problems only". Clicking a parameter group name (for example `aurora-mysql-custom`) opens the values set in that one group:

```text
Parameter group aurora-mysql-custom   Cluster group · aurora-mysql8.0 · 111111111111 · us-east-1
Used by: orders-aurora CLUSTER, orders-1 MEMBER, orders-2 MEMBER, orders-3 MEMBER

Values set in this group   3 parameter(s)
Parameter                  Value   Set by                      Allowed values
require_secure_transport   OFF     You (changed from default)  —
binlog_format              ROW     You (changed from default)  —
general_log                0       You (changed from default)  —
```

## Parameters tab

```bash
./rds_inventory_explorer.sh -P prod -A --with-parameters -F html,csv
```

Sample output:

```text
2026-10-17 12:00:06 [INFO] Wrote ./rds_inventory_explorer_111111111111_20261017_120000.html
2026-10-17 12:00:06 [INFO] Wrote ./rds_inventory_explorer_111111111111_20261017_120000_parameters.csv
```

## Parameter baseline

```bash
cp lib/parameters.baseline.example ~/parameters.baseline
./rds_inventory_explorer.sh -P prod -A --with-parameters --baseline ~/parameters.baseline -F html,csv
#   report.html#tab=parameters&sh=problems shows only the servers that fail the baseline;
#   &gc=NAME one global cluster; &grp=ACCOUNT|REGION|cluster|GROUP the values set in one parameter group
#   --baseline none turns it off
```

Sample output:

```text
2026-10-17 12:00:01 [INFO] Baseline: parameters.baseline (20 rule(s), sha256 ...)
2026-10-17 12:00:07 [INFO] Wrote ./rds_inventory_explorer_111111111111_20261017_120000_baseline.csv
```

## Merge several accounts

```bash
./rds_inventory_explorer.sh --merge ~/Downloads/rds --baseline ~/parameters.baseline -o ~/Downloads/rds/merged
```

Sample output:

```text
2026-10-17 12:00:01 [INFO] Wrote /home/dba/Downloads/rds/merged/rds_inventory_explorer_111111111111_222222222222_20261017_120000.html
2026-10-17 12:00:01 [INFO] Merged 2 account(s) from 1 file(s): 1 global cluster(s), 4 cluster(s), 14 instance(s) (5 standalone) in 3 region(s) with databases; 5 pending maintenance action(s) (1 past due, relative to merge time); 6 error(s); 0 AWS calls
```

## See the exact AWS calls first

```bash
./rds_inventory_explorer.sh -P prod -A --dry-run
```

Sample output:

```text
rds_inventory_explorer.sh v2.4.1 dry run - no AWS calls are made (and never any CloudWatch call)
  profiles : prod
  regions  : all enabled per account; discovery probe (8 in parallel), full read only where databases (or a probe error) are found
  output   : ./rds_inventory_explorer_<account>_YYYYmmdd_HHMMSS.html
```

## Another settings file

```bash
./rds_inventory_explorer.sh --config ~/my_inventory.conf -A
```

The file must be a complete copy of `rds_inventory_explorer.conf`. Sample output when a setting is missing:

```text
2026-10-17 12:00:00 [ERROR] Config /home/dba/my_inventory.conf is missing 1 required setting(s): parallel
    Every setting must be in the file (a value may be empty where the shipped rds_inventory_explorer.conf says so).
    Copy the missing lines from the shipped rds_inventory_explorer.conf.
```

## Windows Git Bash, offline merge

```bash
./rds_inventory_explorer.sh --merge ~/Downloads/rds -F html,csv -o ~/Downloads/rds/merged
```

Sample output: the same `Merged ...` line as above, plus the CSV files.

## Open a report straight on the Insights tab

```text
rds_inventory_explorer_111111111111_20261017_120000.html#tab=insights
```
