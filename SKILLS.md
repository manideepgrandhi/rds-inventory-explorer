# SKILLS.md - rds-inventory-explorer

Repeatable tasks for this repository. The rules in [AGENTS.md](AGENTS.md) apply to every task: plan first and wait for "go", PRs only, no merge or release without approval, no deletions without approval, commit as Manideep Grandhi.

## 1. Add or change a conf setting

1. Plan the change in 5 lines or fewer and wait for "go". For a report, e-mail or UI change, show a mock sample first (task 2).
2. **Settings file:** add or change the key in `rds_inventory_explorer.conf`, with a `##` note saying what it does, the allowed values and what an empty value means. Underscores and hyphens are the same in key names.
3. **Script:** in `rds_inventory_explorer.sh`:
   - add the key to `REQUIRED_KEYS` and accept it in `set_opt` (called by `load_config`), and validate it in `validate` (`int_ok`, `yn`, ...);
   - add a CLI option in `parse_args` and a help line in `usage`, if it should be overridable for one run;
   - show it in `--check-config` (`check_config` lists every `REQUIRED_KEYS` entry).
4. **Output:** change `lib/explorer.jq`, `lib/insights.jq`, `lib/parameters.jq`, `lib/baseline.jq`, `lib/csv.jq` or `lib/inventory_email.jq` as needed, and `lib/explorer_template.html` if the page shows it. Keep page, CSV and e-mail consistent.
5. **Docs:** update `README.md` (Settings file, if relevant) and `EXAMPLES.md` (new example with sample output).
6. **Tests:** add cases to `tests/run_tests.sh`. If tests build their own conf copies, check they still contain every required key.
7. Run the suite in task 3 and `./rds_inventory_explorer.sh --check-config`.
8. Open a PR and report the test counts.

## 2. Make a local mock HTML report for review

Use the mock AWS CLI, so no real AWS account is touched. Write output outside the repo.

```bash
cd /path/to/rds-inventory-explorer
OUT=/workspace/rie-review-mock; mkdir -p "$OUT/bin" "$OUT/reports"
cp tests/mock/aws "$OUT/bin/aws"
sed -e 's#^output-dir=.*#output-dir='"$OUT"'/reports#' \
    rds_inventory_explorer.conf > "$OUT/review.conf"
PATH="$OUT/bin:$PATH" MOCK_SCENARIO=fleet MOCK_AUDIT=1 \
  ./rds_inventory_explorer.sh --config "$OUT/review.conf" -P prod,nonprod -r us-east-1 -F html,csv --with-parameters
ls "$OUT/reports"
```

- `MOCK_SCENARIO` values listed in `tests/mock/aws`: `fleet` (default), `empty`, `globalfail`, `large`. `MOCK_AUDIT=1` adds the audit fleet that triggers Insights findings.
- To try a baseline, copy `lib/parameters.baseline.example` to `$OUT/parameters.baseline`, edit that copy, and pass `--baseline "$OUT/parameters.baseline"`. Do not edit the bundled file.
- For the e-mail, look at how `tests/run_tests.sh` captures mail with its local mail stub, or check the same rows in the HTML page.
- Show the page as screenshots before building the change.

## 3. Run and extend the test suite

```bash
bash tests/run_tests.sh                 # -k keeps the temp output dir
bash tests/validate_cli.sh              # needs the real AWS CLI v2
```

- Run on Linux. The script must also work on Git Bash on Windows; the suite only simulates Git Bash for `--merge`, so say when a change was not run in real Git Bash.
- Browser checks need node, Chrome and `puppeteer-core` on `NODE_PATH` (for example `NODE_PATH=/home/box/.local/lib/node_modules`); otherwise they are skipped, which hides UI problems. Check the log for "skip" lines.
- Adding a test: follow the existing helpers in `tests/run_tests.sh`. Mock data comes from `tests/mock/aws`; the baseline tests use the frozen fixture `tests/mock/parameters.baseline.example`.
- The suite checks that nothing is written into the repo.
- Read the last line: `passed: N  failed: M`.

## 4. Cut a new release

Only when Manideep says "release".

1. Check the merged changes since the last tag: `git log --oneline vLAST..origin/main`.
2. On a branch such as `release/vX.Y.Z`, make the version bump PR:
   - `SCRIPT_VERSION="X.Y.Z"` in `rds_inventory_explorer.sh`;
   - the version in the conf header (`rds_inventory_explorer.conf`) and any other mention of the current release;
   - a new row at the bottom of the README "What's new" table: version, date, features;
   - do not create `CHANGELOG.md` or What's new pages. Leave older "What's new" rows as they are.
3. Run the suite in task 3, open the PR, and wait for merge approval.
4. After the merge, with approval: `git checkout main && git pull --ff-only`, then
   `git tag -a vX.Y.Z -m "vX.Y.Z" && git push origin vX.Y.Z`.
5. The tag starts `.github/workflows/release.yml`, which builds `rds-inventory-explorer.zip` and its `.sha256` and publishes the GitHub release. Check it with `HOME=/home/box gh release view vX.Y.Z`.
6. Remind Manideep to install the new version.
