# AGENTS.md - rds-inventory-explorer

Notes for coding agents (and people) changing this repository. Owner: Manideep Grandhi.

## What this repo is

`rds_inventory_explorer.sh` (currently v2.4.1) is a **read-only** inventory of RDS and Aurora databases across accounts (AWS CLI profiles) and regions. It writes one self-contained HTML page (no server, no internet needed) covering Aurora global clusters, Aurora and Multi-AZ DB clusters, and RDS instances (standalone, read replicas and cluster members). The page has three tabs: **Inventory**, **Insights** and **Parameters** (opt-in, `--with-parameters`). Pending maintenance is shown on each resource's card, in the list's Pending column, in the header chip and in the pending CSV; there is no separate Pending maintenance tab. With `-F html,csv` it also writes CSV files, and it can send a summary e-mail and Slack / webhook alerts.

- **Read-only.** Only `sts get-caller-identity`, `iam list-account-aliases`, `ec2 describe-regions` and `rds describe-*` calls; `read_only_guard` refuses anything else. No CloudWatch, no secret values (only the ARN of a managed master secret).
- Bash 4.4+, jq and AWS CLI v2. Scans run in AWS CloudShell / Linux; `--merge` of `--save-data` files also runs offline in Git Bash on Windows.
- All settings live in one file, `rds_inventory_explorer.conf`. The script and `lib/` hold no setting values; a missing setting stops the run before any AWS call.

## Repository layout

| Path | What it owns |
|---|---|
| `rds_inventory_explorer.sh` | Entry point: CLI, conf loading, `--check-config`, AWS calls, parameters collection, output files, e-mail, webhooks, `--save-data`, `--merge`, `--dry-run`. Version in `SCRIPT_VERSION`. |
| `rds_inventory_explorer.conf` | The one settings file (`key=value`), loaded automatically; `--config FILE` uses another complete copy. |
| `rds_inventory_explorer.conf.example` | Older optional settings format, kept for reference. |
| `lib/explorer.jq` | Raw AWS output -> page model (resources, errors). |
| `lib/insights.jq` | Insights tab: fleet facets and configuration findings. |
| `lib/parameters.jq` | Parameters tab data: parameter groups -> effective values. |
| `lib/parameters.list` | Parameter names kept per engine family (edit freely). |
| `lib/parameters.baseline.example` | Default parameter baseline (copy it outside the release folder to edit). |
| `lib/baseline_parse.jq`, `lib/baseline.jq` | Read the baseline file (errors with line numbers) and check parameter rows against its rules. |
| `lib/csv.jq` | Page model -> CSV files (`-F csv` / `--csv`), Excel-safe. |
| `lib/merge.jq` | `--merge`: combines `--save-data` files. |
| `lib/inventory_email.jq` | Summary e-mail body (HTML and text). |
| `lib/explorer_template.html` | The page (CSS + JS): tabs, search, filters, cards, Copy JSON, Export CSV, Baseline CSV. |
| `README.md` | User guide: install, page, settings, merge, IAM, tests, files; "What's new" table at the bottom. |
| `EXAMPLES.md` | Usage examples. |
| `AGENTS.md` | This file. |
| `SKILLS.md` | Step-by-step repeatable tasks. Agents should follow it. |
| `docs/` | README screenshots. |
| `samples/sample.html` | Sample page from the test mock (fake accounts). |
| `tests/` | `run_tests.sh` (full suite), mock AWS CLI (`tests/mock/aws`), browser checks, CSV and AWS CLI checks. |
| `.github/workflows/release.yml` | On a `v*` tag: builds `rds-inventory-explorer.zip` + `.sha256` and publishes the release. |

The release zip holds only runtime files: the script, `lib/`, both conf files, `README.md`, `EXAMPLES.md` and `LICENSE`.

## Data flow

1. Read the conf (or `--config FILE`); CLI options override the conf for one run.
2. Collect: read-only AWS calls per profile and region (discovery probes first with `-A`; regions are read in parallel, `parallel`). With `--with-parameters`, also read the in-use parameter groups and engine defaults.
3. Model: `lib/explorer.jq` builds the resources; with parameters, `lib/parameters.jq` and the baseline (`lib/baseline_parse.jq`, `lib/baseline.jq`) add the Parameters data; `lib/insights.jq` adds the Insights data.
4. Render: the model is embedded into `lib/explorer_template.html`; `lib/csv.jq` writes the CSVs; `lib/inventory_email.jq` builds the e-mail.
5. Offline: `--save-data` in each account, then `--merge` rebuilds the page from the saved raw data with no AWS calls.

## Standing rules for changes

- **Plan first.** Give a plan of 5 lines or fewer in plain DBA terms and wait for "go" before editing any file.
- **Show before building.** For report, e-mail or UI changes, show a sample output from mock data first. For refactors, check the generated output is unchanged.
- **PRs only.** Every change, docs included, goes through a PR. Related features go in one PR. Never push to `main`; never merge or release without explicit approval. Tag only when told "release".
- **No deletions** of files, branches or folders without explicit approval of the exact list.
- **Commit as Manideep Grandhi**, never as a bot.
- **Report rules:** no hardcoded values (all settings in the conf); current conditions only; print full output paths; Excel-safe CSV (`7/7` must not become a date, account IDs keep leading zeros); no region noise at the top.
- **Docs: keep Markdown minimal.** Keep `README.md` (with the "What's new" table at the bottom, one row per release), `EXAMPLES.md`, this short `AGENTS.md` and `SKILLS.md`. Do not create `CHANGELOG.md` or What's new pages.
- **Git Bash and Linux.** The script must run on both Git Bash on Windows and Linux (CRLF from `jq.exe`, `C:\` and `/c/` paths, paths with spaces, `date` without `-d`).
- **Read-only stays read-only.**

## Testing

```bash
bash tests/run_tests.sh       # add -k to keep the temp dir
bash tests/validate_cli.sh    # real AWS CLI v2 against a dead local port and a local paging fake endpoint
```

- The suite uses the mock AWS CLI, fake credentials and a dead local endpoint, so it never calls real AWS. It refuses to run if `aws` on PATH is not the mock.
- Browser checks (`browser_check.js`, `insights_check.js`, `params_check.js`, `baseline_check.js`) need node, `puppeteer-core` (on `NODE_PATH`) and Chrome; otherwise they are skipped.
- The suite runs `--merge` in a **simulated** Git Bash (no `aws`, a jq that writes CRLF, `date` without `-d`, Windows paths). That is not a real Git Bash on Windows run.
- The last line prints `passed: N  failed: M`.
- Run `./rds_inventory_explorer.sh --check-config` after changing the conf file.
