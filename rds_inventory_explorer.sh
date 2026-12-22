#!/usr/bin/env bash
#
# rds_inventory_explorer.sh - one self-contained, offline HTML "explorer" for an RDS / Aurora fleet:
# Aurora global clusters, regional Aurora / Multi-AZ DB clusters and RDS instances across profiles (accounts) and regions.
# The page has a type-ahead search and account / region / type / engine dropdowns; picking a resource shows only its
# detail card (endpoints, members, master user / secret, KMS keys, backups, maintenance, CA, tags) plus "Copy JSON".
#
# READ-ONLY: rds describe-* only (+ sts get-caller-identity, ec2 describe-regions). NO CloudWatch, never a secret value.
# --save-data also writes the normalised dataset as JSON; --merge FILE... combines such files from several accounts
# into one report offline (no AWS CLI, no credentials, zero AWS calls; works in Git Bash on Windows).
# Exit: 0 report written, 1 usage, 2 pre-check / no usable profile, 3 bad merge input, 4 output/internal error, 130 interrupted.
# Data model: lib/explorer.jq (+ lib/insights.jq: Insights tab facets and audit findings). Page (HTML/CSS/JS): lib/explorer_template.html. Merge: lib/merge.jq. CSV: lib/csv.jq.

set -Eeuo pipefail
umask 077 2>/dev/null || true

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_VERSION="2.4.1"
readonly DATA_SCHEMA="rds-inventory-explorer/data" DATA_SCHEMA_VERSION=1
# Insights audit checks (lib/insights.jq); --skip-checks takes these ids, plus baseline / baseline:<parameter>
readonly CHECK_IDS="public_access storage_not_encrypted deletion_protection_off copy_tags_off single_az backup_retention_low iam_auth_off ca_expiring auto_minor_off pi_off em_off no_log_exports default_port default_master_user old_generation gp2_storage stopped default_param_group param_pending_reboot"
readonly RETIRED_CHECK_IDS="ssl_not_forced tls_old_enabled conn_logging_off md5_password"   # 2.4.0: now baseline rules; still accepted by --skip-checks
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_DIR
LIB_DIR="${RDS_EXPLORER_LIB:-$SCRIPT_DIR/lib}"
LIB="$LIB_DIR/explorer.jq"
TEMPLATE="$LIB_DIR/explorer_template.html"
CSV_LIB="$LIB_DIR/csv.jq"
EMAIL_LIB="$LIB_DIR/inventory_email.jq"
MERGE_LIB="$LIB_DIR/merge.jq"
INSIGHTS_LIB="$LIB_DIR/insights.jq"
PARAMS_LIB="$LIB_DIR/parameters.jq"
PARAMS_LIST="${RIE_PARAMS_LIST:-$LIB_DIR/parameters.list}"   # RIE_PARAMS_LIST: another list file (the tests use their own)
BASELINE_LIB="$LIB_DIR/baseline.jq"
BASELINE_PARSE="$LIB_DIR/baseline_parse.jq"
BASELINE_DEFAULT="$LIB_DIR/parameters.baseline.example"

if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
    echo "$SCRIPT_NAME: bash 4.4+ required (found $BASH_VERSION)" >&2; exit 2
fi

readonly CONFIG_NAME="rds_inventory_explorer.conf"   # loaded from $SCRIPT_DIR (required; --config FILE replaces it)
readonly REPORT_EXTS="html csv json"                  # extensions keep-reports may delete (only files starting with the prefix)
readonly MINUTES_PER_DAY=1440 MAX_PARALLEL=32 MAX_NAME_CHARS=64
# Every key the conf file must contain (a value may be empty where the conf says so). Order = --check-config order.
readonly -a REQUIRED_KEYS=(profile all-regions region discover probe-parallel parallel engine identifier include-docdb
    format output-dir prefix tz save-data log-file keep-reports with-parameters baseline skip-checks
    alert-email alert-from alert-on attach-html attach-csv attach-prefix mail-timeout
    alert-webhooks alert-webhook-format slack-max-chars webhook-timeout webhook-retries
    aws-timeout max-attempts aws-retry-mode)

# Settings: empty on purpose. Every value comes from the conf file (set_opt); CLI options override it.
PROFILES=(); REGIONS=(); ENGINES=(); IDENTIFIERS=(); FORMATS=(); SKIP_CHECKS=(); ALERT_EMAILS=(); ALERT_WEBHOOKS=()
ALL_REGIONS=""; DISCOVER=""; PROBE_PARALLEL=""; PARALLEL=""; INCLUDE_DOCDB=""
OUTPUT_DIR=""; PREFIX=""; DISPLAY_TZ=""; SAVE_DATA=""; LOG_FILE=""; KEEP_REPORTS=""
WITH_PARAMS=""; BASELINE=""; BL_JSON="null"
AWS_TIMEOUT=""; MAX_ATTEMPTS=""; AWS_RETRY_MODE_SETTING=""
ALERT_FROM=""; ALERT_ON=""; ATTACH_HTML=""; ATTACH_CSV=""; ATTACH_PREFIX=""; MAIL_TIMEOUT=""
ALERT_WEBHOOK_FORMAT=""; SLACK_MAX_CHARS=""; WEBHOOK_TIMEOUT=""; WEBHOOK_RETRIES=""
KEEP_WORKDIR=0
DRY_RUN=0
WRITE_CSV=0
WRITE_HTML=0
MERGE=0
MERGE_ARGS=()
TZ_SET=0
CSV_EOL=$'\r\n'
JQ_CRLF=0
STAMP=""
VERBOSE=0
PARAM_MS=0
FILE_TAG=""
CONFIG_FILE=""; CONFIG_AUTO=0; CHECK_CONFIG=0; ALERT_TEST=0
declare -A ACCOUNT_NAMES=()   # conf: 123456789012 = name (display only)
declare -A OPT_SRC=()         # setting -> where its value came from (conf path or "CLI")
declare -A CLI_LIST_SET=()
CUR_SRC=""
ERR_CTX=""
ERRORS_FILE=""                # where add_error writes (per-region file inside a parallel region job)

WORK=""
AWS_CALLS=0
AWS_FAILS=0
NOW=0
OUTFILE=""
declare -a ACCOUNTS_JSON=() WRITTEN=()

_log() { local l; l="$(date '+%Y-%m-%d %H:%M:%S') [$1] ${*:2}"; printf '%s\n' "$l" >&2
         if [[ -n "$LOG_FILE" && "$DRY_RUN" -eq 0 && "$CHECK_CONFIG" -eq 0 ]]; then printf '%s\n' "$l" 2>/dev/null >>"$LOG_FILE" || true; fi; }
log_info()  { _log INFO "$@"; }
log_error() { _log ERROR "$@"; }
log_debug() { [[ "$VERBOSE" -eq 1 ]] && _log DEBUG "$@"; return 0; }
die() { local code="$1"; shift; log_error "$ERR_CTX$*"; exit "$code"; }

usage() {
    cat <<USAGE
$SCRIPT_NAME v$SCRIPT_VERSION - single-file HTML RDS / Aurora inventory explorer (read-only, no CloudWatch)

Usage: $SCRIPT_NAME [options]

Scope:
  -P, --profile NAME        AWS CLI profile / account; repeatable or comma-separated (conf: profile=; empty = default chain)
  -r, --region REGION       Region(s); repeatable or comma-separated (conf: region=; empty = env / profile region)
  -A, --all-regions         Every region enabled in each account (ec2 describe-regions). Each region is first
                            probed (2 one-page calls, in parallel); only regions with a DB instance or cluster
                            are read in full. A probe that fails (AccessDenied / SCP / timeout) is reported
                            and that region is still read in full - a failed probe never counts as empty.
      --no-discover         With -A: no probe, read every enabled region in full
      --probe-parallel N    Regions probed at the same time (conf: probe-parallel=8, 1-32)
      --parallel N          Regions of one account read in full at the same time (conf: parallel=4, 1-32)
  -e, --engine LIST         Only engines matching these patterns (* and ? work), comma-separated (conf: engine=)
  -i, --identifier LIST     Only resources whose identifier matches these patterns; a cluster is kept when it or a
                            member matches (conf: identifier=)
      --include-docdb       Also list DocumentDB and Neptune clusters (conf: include-docdb=no)
      --with-parameters     Also read the parameter groups in use (Parameters tab): per group only the Source user and
                            system values, engine defaults once per family; names in lib/parameters.list only.
                            Read-only; a group that fails (e.g. AccessDenied) is shown, never fatal. Elapsed time logged.

Output:
  -o, --output-dir DIR      Directory for <prefix>_<account>_YYYYmmdd_HHMMSS.html (conf: output-dir=.)
      --prefix NAME         File name prefix (conf: prefix=rds_inventory_explorer)
      --tz ZONE             Second time zone shown next to UTC (conf: tz=Asia/Kolkata)
      --save-data           Also write <prefix>_<account>_<ts>_data.json: the normalised dataset (accounts, regions scanned,
                            errors, resources, pending actions) plus the raw describe-* output, for --merge
  -F, --format LIST         html, csv or html,csv (conf: format=html). csv writes next to the HTML:
                            <prefix>_<account>_<ts>_inventory.csv (one row per resource, tags as columns),
                            <prefix>_<account>_<ts>_pending.csv (one row per pending maintenance action) and
                            <prefix>_<account>_<ts>_insights_findings.csv (one row per resource per failed check) and,
                            with parameter data, <prefix>_<account>_<ts>_parameters.csv (one row per resource per parameter)
      --csv                 Same as -F html,csv
      --skip-checks LIST    Insights audit checks to switch off, comma-separated ids:
                            ${CHECK_IDS// /, }
                            baseline (all baseline rules) or baseline:<parameter>
      --baseline FILE       Parameter baseline (engine-family|parameter|rule|value|severity lines; never sourced), checked
                            with --with-parameters and at --merge. Conf: baseline= (empty = lib/parameters.baseline.example); "none" = off.
                            Adds a baseline view, Insights findings baseline:<parameter> and <prefix>_<account>_<ts>_baseline.csv
  -c, --config FILE         Use another complete conf instead of rds_inventory_explorer.conf next to the script.
                            The conf holds every setting (never sourced); options override it for one run.
      --check-config        Show every setting and where it came from (conf or command line), check it, call no AWS
  -l, --log-file FILE       Append every message to FILE (conf: log-file=)
      --keep-reports DAYS   Delete this tool's report files older than DAYS from output-dir (conf: keep-reports=30; 0 = keep)

E-mail and webhooks:
      --alert-email LIST    Send the summary e-mail (HTML + text, with attachments) to these addresses (conf: alert-email=)
      --alert-from ADDR     From address of the e-mail (conf: alert-from=)
      --alert-on WHEN       always | errors (conf: alert-on=always)
      --alert-test          Send a short test e-mail / webhook without calling AWS
      --mail-timeout SEC    Seconds the mail command may run (conf: mail-timeout=60)
      --alert-webhook URL   Send the summary to a Slack / JSON webhook (conf: alert-webhooks=)
      --alert-webhook-format F  slack | json (conf: alert-webhook-format=slack)

Merge (offline; no AWS CLI, credentials or AWS calls needed - e.g. Git Bash on a Windows desktop):
      --merge FILE|DIR...   Combine --save-data JSON files (folders, globs, several args, C:/... or /c/... paths) into one
                            report. Same account in two files: the newer collection wins (logged). Days left and
                            urgency are recomputed at merge time. Combine with -o, --prefix, --csv, --save-data, --tz.

Behaviour:
      --aws-timeout SEC     AWS CLI connect/read timeout (conf: aws-timeout=30)
      --max-attempts N      AWS CLI retry attempts (conf: max-attempts=5)
      --aws-retry-mode MODE AWS CLI retry mode: standard | adaptive | legacy (conf: aws-retry-mode=standard)
      --keep-workdir        Keep raw AWS responses for debugging
      --dry-run             Print the AWS calls that would run; call nothing
  -v, --verbose             Debug logging
  -h, --help / -V, --version

Examples: $SCRIPT_NAME -P prod,dev -A -o ~/rds_inventory
          $SCRIPT_NAME -A --save-data                       (in each account's CloudShell; download the .json)
          $SCRIPT_NAME --merge ~/Downloads/rds "C:/Users/me/Downloads/rds" -F html,csv -o ~/rds_merged
Exit codes: 0 report written, 1 usage, 2 pre-check (aws/jq missing, no profile has valid credentials),
            3 merge input not a valid / supported data file, 4 output error, 130 interrupted. Errors in one account / region are shown in the page, not fatal.
USAGE
}

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
add_list() {
    local -n _arr="$1"
    local _item; local -a _parts
    IFS=',' read -r -a _parts <<<"$2"
    for _item in "${_parts[@]}"; do
        _item="${_item#"${_item%%[![:space:]]*}"}"; _item="${_item%"${_item##*[![:space:]]}"}"
        [[ -n "$_item" ]] && _arr+=("$_item")
    done
    return 0
}
need_arg() { [[ "$2" -ge 2 ]] || die 1 "Option $1 requires a value (see --help)"; }

parse_args() {
    # the conf: --config FILE, else rds_inventory_explorer.conf next to the script (required either way). Never sourced.
    # --help / --version work without it.
    local a b help=0
    for (( a = 1; a <= $#; a++ )); do
        case "${!a}" in
            -c|--config) b=$(( a + 1 )); (( b <= $# )) || die 1 "--config needs a file"; CONFIG_FILE="${!b}" ;;
            --config=*) CONFIG_FILE="${!a}"; CONFIG_FILE="${CONFIG_FILE#--config=}" ;;
            -V|--version) echo "$SCRIPT_NAME $SCRIPT_VERSION"; exit 0 ;;
            -h|--help) help=1 ;;
        esac
    done
    (( help )) && { usage; exit 0; }
    if [[ -z "$CONFIG_FILE" ]]; then CONFIG_FILE="$SCRIPT_DIR/$CONFIG_NAME"; CONFIG_AUTO=1; fi
    load_config "$CONFIG_FILE"
    CUR_SRC="CLI"
    local opt
    while (( $# )); do
        opt="$1"
        if [[ "$opt" == --*=* ]]; then set -- "${opt%%=*}" "${opt#*=}" "${:2}"; opt="$1"; fi
        case "$opt" in
            -P|--profile)       need_arg "$opt" $#; set_opt profile "$2"; shift 2 ;;
            -r|--region)        need_arg "$opt" $#; set_opt region "$2"; shift 2 ;;
            -A|--all-regions)   set_opt all-regions yes; shift ;;
            --no-discover)      set_opt discover no; shift ;;
            --probe-parallel)   need_arg "$opt" $#; set_opt probe-parallel "$2"; shift 2 ;;
            --parallel)         need_arg "$opt" $#; set_opt parallel "$2"; shift 2 ;;
            -e|--engine)        need_arg "$opt" $#; set_opt engine "$2"; shift 2 ;;
            -i|--identifier)    need_arg "$opt" $#; set_opt identifier "$2"; shift 2 ;;
            --include-docdb)    set_opt include-docdb yes; shift ;;
            -o|--output-dir)    need_arg "$opt" $#; set_opt output-dir "$2"; shift 2 ;;
            --prefix)           need_arg "$opt" $#; set_opt prefix "$2"; shift 2 ;;
            --tz)               need_arg "$opt" $#; set_opt tz "$2"; shift 2 ;;
            --save-data)        set_opt save-data yes; shift ;;
            --with-parameters)  set_opt with-parameters yes; shift ;;
            --baseline)         need_arg "$opt" $#; set_opt baseline "$2"; shift 2 ;;
            --merge)            MERGE=1; shift
                                while (( $# )) && [[ "$1" != -?* ]]; do MERGE_ARGS+=("$1"); shift; done ;;
            --aws-timeout)      need_arg "$opt" $#; set_opt aws-timeout "$2"; shift 2 ;;
            --max-attempts)     need_arg "$opt" $#; set_opt max-attempts "$2"; shift 2 ;;
            --aws-retry-mode)   need_arg "$opt" $#; set_opt aws-retry-mode "$2"; shift 2 ;;
            -l|--log-file)      need_arg "$opt" $#; set_opt log-file "$2"; shift 2 ;;
            --keep-reports)     need_arg "$opt" $#; set_opt keep-reports "$2"; shift 2 ;;
            --csv)              FORMATS=(html csv); OPT_SRC[format]=CLI; shift ;;
            -F|--format)        need_arg "$opt" $#; set_opt format "$2"; shift 2 ;;
            --skip-checks)      need_arg "$opt" $#; set_opt skip-checks "$2"; shift 2 ;;
            -c|--config)        need_arg "$opt" $#; shift 2 ;;
            --check-config)     CHECK_CONFIG=1; shift ;;
            --alert-test)       ALERT_TEST=1; shift ;;
            --alert-email)      need_arg "$opt" $#; set_opt alert-email "$2"; shift 2 ;;
            --alert-from)       need_arg "$opt" $#; set_opt alert-from "$2"; shift 2 ;;
            --alert-on)         need_arg "$opt" $#; set_opt alert-on "$2"; shift 2 ;;
            --attach-html)      need_arg "$opt" $#; set_opt attach-html "$2"; shift 2 ;;
            --attach-csv)       need_arg "$opt" $#; set_opt attach-csv "$2"; shift 2 ;;
            --attach-prefix)    need_arg "$opt" $#; set_opt attach-prefix "$2"; shift 2 ;;
            --mail-timeout)     need_arg "$opt" $#; set_opt mail-timeout "$2"; shift 2 ;;
            --alert-webhook)    need_arg "$opt" $#; set_opt alert-webhooks "$2"; shift 2 ;;
            --alert-webhook-format) need_arg "$opt" $#; set_opt alert-webhook-format "$2"; shift 2 ;;
            --keep-workdir)     KEEP_WORKDIR=1; shift ;;
            --dry-run)          DRY_RUN=1; shift ;;
            -v|--verbose)       VERBOSE=1; shift ;;
            -h|--help)          usage; exit 0 ;;
            -V|--version)       echo "$SCRIPT_NAME $SCRIPT_VERSION"; exit 0 ;;
            *)                  die 1 "Unknown option: $opt (see --help)" ;;
        esac
    done
    # -r on the CLI replaces all-regions=yes from the conf
    if [[ "${OPT_SRC[region]:-}" == CLI && "${OPT_SRC[all-regions]:-}" != CLI ]]; then ALL_REGIONS=0; fi
}

bool_set() { local -n _b="$1"; case "${3,,}" in 1|y|yes|true|on) _b=1 ;; 0|n|no|false|off) _b=0 ;;
             *) die 1 "$2 must be yes or no (got '$3')" ;; esac; }
yn() { case "$1" in 1) echo yes ;; 0) echo no ;; *) echo "$1" ;; esac; }
email_ok() { [[ "$1" =~ ^[^[:space:]@\;\|\&\$\`]+@[^[:space:]@\;\|\&\$\`]+$ ]]; }
key_name() { local k="${1//_/-}"; printf '%s' "${k,,}"; }
src_note() { OPT_SRC["$(key_name "$1")"]="$CUR_SRC"; }
set_list() {   # conf line = whole list; on the CLI the first use of an option replaces the conf list, later uses add
    local -n _l="$1"
    if [[ "$CUR_SRC" != CLI || -z "${CLI_LIST_SET[$2]:-}" ]]; then _l=(); fi
    [[ "$CUR_SRC" == CLI ]] && CLI_LIST_SET["$2"]=1
    add_list "$1" "$3"
    return 0
}
int_ok() { [[ "$2" =~ ^[0-9]+$ ]] || die 1 "$1 must be a whole number (got '$2')"; }
set_opt() { set_opt_apply "$1" "$2" || return 1; src_note "$1"; }
set_opt_apply() {
    local k v="$2" e; k="$(key_name "$1")"
    case "$k" in
        profile|profiles) set_list PROFILES profile "$v" ;;
        region|regions)   set_list REGIONS region "$v" ;;
        all-regions) bool_set ALL_REGIONS all-regions "$v" ;;
        discover) bool_set DISCOVER discover "$v" ;;
        no-discover) bool_set DISCOVER no-discover "$v"; DISCOVER=$(( 1 - DISCOVER )) ;;   # old conf key
        probe-parallel) PROBE_PARALLEL="$v" ;;
        parallel) int_ok parallel "$v"; (( 10#$v >= 1 && 10#$v <= MAX_PARALLEL )) || die 1 "parallel must be 1-$MAX_PARALLEL (got '$v')"; PARALLEL="$(( 10#$v ))" ;;
        engine|engines) set_list ENGINES engine "$v" ;;
        identifier|identifiers) set_list IDENTIFIERS identifier "$v" ;;
        include-docdb) bool_set INCLUDE_DOCDB include-docdb "$v" ;;
        format|formats) set_list FORMATS format "$v" ;;
        csv) bool_set WRITE_CSV csv "$v"; (( WRITE_CSV )) && FORMATS=(html csv) || FORMATS=(html); src_note format ;;
        output-dir) [[ -n "$v" ]] || die 1 "output-dir must not be empty (e.g. . or ./reports)"; OUTPUT_DIR="$v" ;;
        prefix) PREFIX="$v" ;;
        tz) DISPLAY_TZ="$v"; TZ_SET=1 ;;
        save-data) bool_set SAVE_DATA save-data "$v" ;;
        log-file) LOG_FILE="${v/#\~/$HOME}" ;;
        keep-reports) int_ok keep-reports "$v"; KEEP_REPORTS="$(( 10#$v ))" ;;
        with-parameters) bool_set WITH_PARAMS with-parameters "$v" ;;
        baseline) BASELINE="$v" ;;
        skip-checks) set_list SKIP_CHECKS skip-checks "$v" ;;
        alert-email|alert-emails) set_list ALERT_EMAILS alert-email "$v"
            for e in "${ALERT_EMAILS[@]}"; do email_ok "$e" || die 1 "Invalid alert-email address: $e"; done ;;
        alert-from) [[ -z "$v" ]] || email_ok "$v" || die 1 "Invalid alert-from address: $v"; ALERT_FROM="$v" ;;
        alert-on) case "${v,,}" in always|errors) ALERT_ON="${v,,}" ;; *) die 1 "alert-on must be always or errors (got '$v')" ;; esac ;;
        attach-html) bool_set ATTACH_HTML attach-html "$v" ;;
        attach-csv) bool_set ATTACH_CSV attach-csv "$v" ;;
        attach-prefix) [[ -n "$v" && "$v" =~ ^[A-Za-z0-9._-]+$ ]] || die 1 "attach-prefix must be a non-empty name of letters, digits, dot, underscore or hyphen (got '$v')"; ATTACH_PREFIX="$v" ;;
        mail-timeout) int_ok mail-timeout "$v"; (( 10#$v >= 1 )) || die 1 "mail-timeout must be at least 1 second"; MAIL_TIMEOUT="$(( 10#$v ))" ;;
        alert-webhook|alert-webhooks) set_list ALERT_WEBHOOKS alert-webhooks "$v" ;;
        alert-webhook-format) case "${v,,}" in slack|json) ALERT_WEBHOOK_FORMAT="${v,,}" ;; *) die 1 "alert-webhook-format must be slack or json (got '$v')" ;; esac ;;
        slack-max-chars) int_ok slack-max-chars "$v"; (( 10#$v >= 1 )) || die 1 "slack-max-chars must be at least 1"; SLACK_MAX_CHARS="$(( 10#$v ))" ;;
        webhook-timeout) int_ok webhook-timeout "$v"; (( 10#$v >= 1 )) || die 1 "webhook-timeout must be at least 1 second"; WEBHOOK_TIMEOUT="$(( 10#$v ))" ;;
        webhook-retries) int_ok webhook-retries "$v"; WEBHOOK_RETRIES="$(( 10#$v ))" ;;
        aws-timeout) AWS_TIMEOUT="$v" ;;
        max-attempts) MAX_ATTEMPTS="$v" ;;
        aws-retry-mode) case "${v,,}" in standard|adaptive|legacy) AWS_RETRY_MODE_SETTING="${v,,}" ;; *) die 1 "aws-retry-mode must be standard, adaptive or legacy (got '$v')" ;; esac ;;
        *) return 1 ;;
    esac
    return 0
}

# load_config FILE: key=value lines (# comments, blank lines skipped) through set_opt; "123456789012 = name" lines set
# display names. A bad line, a key listed twice, or a missing required key stops the run naming the file (and line).
load_config() {
    local f="$1" line n=0 key val k
    local -A seen=()
    if [[ ! ( -f "$f" || -p "$f" ) || ! -r "$f" ]]; then
        die 1 "Settings file not readable: $f
    Every setting comes from $CONFIG_NAME. Put the shipped file next to the script ($SCRIPT_DIR/$CONFIG_NAME),
    or point --config at a complete copy. A fresh copy is in the release zip."
    fi
    CUR_SRC="$f"
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$(( n + 1 )); line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        ERR_CTX="Config $f:$n: "
        if [[ "$line" =~ ^[[:space:]]*([0-9]{12})[[:space:]]*=[[:space:]]*(.*)$ ]]; then   # account name (display only)
            key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
            [[ "$val" =~ ^(.*[^[:space:]])?[[:space:]]+#.*$ ]] && val="${BASH_REMATCH[1]}"
            val="${val%"${val##*[![:space:]]}"}"; val="${val//[$'\001'-$'\037']/}"
            [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]] && val="${BASH_REMATCH[1]}"
            [[ -n "${seen[$key]:-}" ]] && die 1 "account $key is listed twice (also on line ${seen[$key]})"
            seen[$key]=$n; ACCOUNT_NAMES["$key"]="${val:0:$MAX_NAME_CHARS}"; continue
        fi
        [[ "$line" =~ ^[[:space:]]*([A-Za-z_-]+)[[:space:]]*=[[:space:]]*(.*[^[:space:]])?[[:space:]]*$ ]] || die 1 "expected key=value"
        key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]:-}"
        [[ "$val" =~ ^(.*[^[:space:]])[[:space:]]+#.*$ ]] && val="${BASH_REMATCH[1]}"   # trailing "  # comment"
        k="$(key_name "$key")"
        case "$k" in profiles) k=profile ;; regions) k=region ;; engines) k=engine ;; identifiers) k=identifier ;; formats) k=format ;;
                     alert-emails) k=alert-email ;; alert-webhook) k=alert-webhooks ;; no-discover) k=discover ;; csv) k=format ;; esac
        [[ -n "${seen[$k]:-}" ]] && die 1 "'$k' is set twice (also on line ${seen[$k]}); keep one line"
        seen[$k]=$n
        set_opt "$key" "$val" || die 1 "unknown key '$key'"
    done <"$f"
    ERR_CTX=""
    local -a miss=()
    for k in "${REQUIRED_KEYS[@]}"; do [[ -n "${seen[$k]:-}" ]] || miss+=("$k"); done
    local list; printf -v list '%s, ' "${miss[@]}"
    (( ${#miss[@]} )) && die 1 "Config $f is missing ${#miss[@]} required setting(s): ${list%, }
    Every setting must be in the file (a value may be empty where the shipped $CONFIG_NAME says so).
    Copy the missing lines from the shipped $CONFIG_NAME."
    return 0
}

posint() {   # posint <var> <option>
    local -n _v="$1"
    if ! [[ "$_v" =~ ^[0-9]+$ ]] || (( 10#$_v == 0 )); then die 1 "$2 must be a positive whole number"; fi
    _v=$(( 10#$_v ))
}

validate() {
    local x
    if (( MERGE )); then
        (( ${#MERGE_ARGS[@]} )) || die 1 "--merge needs at least one data file (written by --save-data)"
        [[ "${OPT_SRC[profile]:-}" == CLI || "${OPT_SRC[region]:-}" == CLI || "${OPT_SRC[all-regions]:-}" == CLI || "${OPT_SRC[discover]:-}" == CLI || DRY_RUN -eq 1 ]] \
            && die 1 "--merge reads saved data only; it cannot be combined with -P, -r, -A, --no-discover or --dry-run"
        (( ALERT_TEST )) && die 1 "--alert-test cannot be combined with --merge"
        PROFILES=(); REGIONS=(); ALL_REGIONS=0; DISCOVER=1   # scope settings from the conf do not apply offline
    fi
    [[ "$PREFIX" =~ ^[A-Za-z0-9._-]+$ ]] || die 1 "--prefix may contain only letters, digits, . _ -"
    (( ALL_REGIONS && ${#REGIONS[@]} )) && die 1 "Use either --region or --all-regions, not both"
    (( ! DISCOVER && ! ALL_REGIONS )) && die 1 "--no-discover only applies with --all-regions"
    for x in "${REGIONS[@]}"; do [[ "$x" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || die 1 "Invalid region: $x"; done
    for x in "${PROFILES[@]}"; do [[ "$x" =~ ^[A-Za-z0-9_.+@-]+$ ]] || die 1 "Invalid profile name: $x"; done
    posint AWS_TIMEOUT --aws-timeout; posint MAX_ATTEMPTS --max-attempts
    (( ${#FORMATS[@]} )) && WRITE_HTML=0
    for x in "${FORMATS[@]}"; do
        case "$x" in html) WRITE_HTML=1 ;; csv) WRITE_CSV=1 ;; *) die 1 "Unknown format '$x' (html, csv)" ;; esac
    done
    for x in "${SKIP_CHECKS[@]}"; do
        [[ "$x" == baseline || "$x" =~ ^baseline:[A-Za-z0-9_.()\ -]{1,128}$ ]] && continue
        [[ " $RETIRED_CHECK_IDS " == *" $x "* ]] && continue
        [[ " $CHECK_IDS " == *" $x "* ]] || die 1 "Unknown check '$x' for --skip-checks (known: ${CHECK_IDS// /, })"
    done
    if [[ ! "$PROBE_PARALLEL" =~ ^[0-9]+$ ]] || (( 10#$PROBE_PARALLEL < 1 || 10#$PROBE_PARALLEL > 32 )); then die 1 "--probe-parallel must be 1-32"; fi
    PROBE_PARALLEL=$(( 10#$PROBE_PARALLEL ))
    if (( ! MERGE || TZ_SET )); then   # merge without --tz re-uses the zone of the newest file (no tz database needed)
        [[ -e "/usr/share/zoneinfo/$DISPLAY_TZ" || "$DISPLAY_TZ" == UTC ]] || die 1 "Unknown time zone: $DISPLAY_TZ"
    fi
    OUTPUT_DIR="${OUTPUT_DIR/#\~/$HOME}"
    if (( ! DRY_RUN && ! CHECK_CONFIG && ! ALERT_TEST )); then
        if ! mkdir -p -- "$OUTPUT_DIR" 2>/dev/null || [[ ! -w "$OUTPUT_DIR" ]]; then die 1 "Output directory not writable: $OUTPUT_DIR"; fi
    fi
    for x in "${ALERT_WEBHOOKS[@]}"; do [[ "$x" =~ ^https?:// ]] || die 1 "alert-webhooks must be an http(s) URL: $(redact_url "$x")"; done
    if [[ -n "$LOG_FILE" ]] && (( ! CHECK_CONFIG )); then
        mkdir -p -- "$(dirname -- "$LOG_FILE")" 2>/dev/null || true
        [[ -d "$(dirname -- "$LOG_FILE")" && ( ! -e "$LOG_FILE" || -w "$LOG_FILE" ) ]] || die 1 "Log file not writable: $LOG_FILE"
    fi
    (( ${#PROFILES[@]} )) || PROFILES=("")
}

precheck_jq() {
    command -v jq >/dev/null 2>&1 || die 2 "jq not found in PATH (install jq 1.6+; Windows: winget install jqlang.jq)"
    local v; v="$(jq --version 2>/dev/null | tr -d '\r' || true)"
    [[ "$v" =~ ^jq-1\.([6-9]|[1-9][0-9]) ]] || die 2 "jq 1.6 or newer required (found ${v:-unknown})"
    [[ -r "$LIB" ]] || die 2 "Library missing: $LIB"
    [[ -r "$TEMPLATE" ]] || die 2 "Page template missing: $TEMPLATE"
    [[ -r "$CSV_LIB" ]] || die 2 "CSV library missing: $CSV_LIB"
    [[ -r "$EMAIL_LIB" ]] || die 2 "E-mail library missing: $EMAIL_LIB"
    [[ -r "$INSIGHTS_LIB" ]] || die 2 "Insights library missing: $INSIGHTS_LIB"
    [[ -r "$MERGE_LIB" ]] || die 2 "Merge library missing: $MERGE_LIB"
    [[ -r "$PARAMS_LIB" ]] || die 2 "Parameters library missing: $PARAMS_LIB"
    [[ -r "$BASELINE_LIB" && -r "$BASELINE_PARSE" ]] || die 2 "Baseline library missing: $BASELINE_LIB"
    # a native Windows jq.exe turns every LF it prints into CRLF: then the CSV is built with LF (jq adds the CR)
    if [[ "$(jq -jn '"x\n"' | wc -c | tr -d ' \r')" != 2 ]]; then CSV_EOL=$'\n' JQ_CRLF=1; log_debug "jq writes CRLF line ends; adapting"; fi
}
sha256_of() {   # sha256_of <file> -> hex digest (sha256sum, shasum or openssl)
    local o
    if command -v sha256sum >/dev/null 2>&1; then o="$(sha256sum -- "$1")"
    elif command -v shasum >/dev/null 2>&1; then o="$(shasum -a 256 -- "$1")"
    elif command -v openssl >/dev/null 2>&1; then o="$(openssl dgst -sha256 -r -- "$1")"
    else o=""; fi
    o="${o%% *}"; o="${o#\\}"; [[ "$o" =~ ^[0-9a-f]{64}$ ]] && printf '%s' "$o" || printf ''
}
load_baseline() {   # --baseline FILE (default: bundled example) -> BL_JSON {file, sha256, rules}; bad lines -> exit 1
    local f="$BASELINE" out e n
    if [[ "${f,,}" == none || "${f,,}" == off ]]; then BL_JSON="null"; log_debug "Baseline: off"; return 0; fi
    if [[ -z "$f" ]]; then [[ -r "$BASELINE_DEFAULT" ]] || { BL_JSON="null"; return 0; }; f="$BASELINE_DEFAULT"; fi
    f="$(win_path "${f/#\~/$HOME}")"
    [[ -f "$f" && -r "$f" ]] || die 1 "Baseline file not readable: $BASELINE"
    out="$(jq -Rsc -f "$BASELINE_PARSE" -- "$f" 2>/dev/null | tr -d '\r')" || die 1 "Baseline file $f could not be read as text"
    n="$(jq -r '.errors | length' <<<"$out" | tr -d '\r')"
    if [[ "$n" != 0 ]]; then
        while IFS= read -r e; do log_error "Baseline $f $e"; done < <(jq -r '.errors[]' <<<"$out" | tr -d '\r')
        die 1 "Baseline file $f has $n bad line(s); fix them or use --baseline none"
    fi
    BL_JSON="$(jq -c --arg file "${f##*/}" --arg sha "$(sha256_of "$f")" '{file: $file, sha256: $sha, rules: .rules}' <<<"$out" | tr -d '\r')"
    log_info "Baseline: ${f##*/} ($(jq -r '.rules | length' <<<"$BL_JSON" | tr -d '\r') rule(s), sha256 $(jq -r '.sha256[0:12]' <<<"$BL_JSON" | tr -d '\r'))"
}
precheck() {
    precheck_jq
    command -v aws >/dev/null 2>&1 || die 2 "AWS CLI not found in PATH (install AWS CLI v2)"
    local v; v="$(aws --version 2>&1 || true)"
    [[ "$v" =~ aws-cli/([0-9]+) ]] || die 2 "Cannot determine AWS CLI version: ${v%%$'\n'*}"
    (( BASH_REMATCH[1] >= 2 )) || die 2 "AWS CLI v2 required (found ${v%% *})"
}

# ----------------------------------------------------------------------------
# AWS access (read-only allowlist; never CloudWatch; AWS CLI v2 paginates every list call automatically)
# ----------------------------------------------------------------------------
aws_base() {   # aws_base <profile> <region>
    AWS_CMD=(aws --output json --no-cli-pager --cli-connect-timeout "$AWS_TIMEOUT" --cli-read-timeout "$AWS_TIMEOUT")
    [[ -n "$1" ]] && AWS_CMD+=(--profile "$1")
    [[ -n "$2" ]] && AWS_CMD+=(--region "$2")
    return 0
}
read_only_guard() {   # read_only_guard <service> <operation>
    case "$1:$2" in
        cloudwatch:*|logs:*|secretsmanager:*|kms:*) die 4 "internal: refusing call to $1 (not part of this report)" ;;
        sts:get-caller-identity|ec2:describe-regions|iam:list-account-aliases) return 0 ;;
        rds:describe-db-clusters|rds:describe-db-instances|rds:describe-global-clusters|rds:describe-db-cluster-endpoints) return 0 ;;
        rds:describe-pending-maintenance-actions|rds:describe-certificates) return 0 ;;
        # --with-parameters (read-only): group lists, a group's user / system parameters, engine defaults per family
        rds:describe-db-parameter-groups|rds:describe-db-cluster-parameter-groups|rds:describe-db-parameters|rds:describe-db-cluster-parameters) return 0 ;;
        rds:describe-engine-default-parameters|rds:describe-engine-default-cluster-parameters) return 0 ;;
        *) die 4 "internal: refusing non-read-only call aws $1 $2" ;;
    esac
}
LAST_ERR=""
aws_call() {   # aws_call <outfile> <profile> <region> <service> <operation> [args...]
    local out="$1" profile="$2" region="$3"; shift 3
    local rc=0
    read_only_guard "$1" "$2"
    aws_base "$profile" "$region"
    AWS_CALLS=$(( AWS_CALLS + 1 ))
    log_debug "[${profile:-default}/$region] aws $*"
    "${AWS_CMD[@]}" "$@" >"$out" 2>"$out.err" || rc=$?
    if (( rc == 0 )) && jq -e . "$out" >/dev/null 2>&1; then return 0; fi
    LAST_ERR="$(tr -s '\n' ' ' <"$out.err" | sed -E 's/aws: \[ERROR\]: //g; s/^ +//; s/ +$//')"
    [[ -n "$LAST_ERR" ]] || LAST_ERR="exit $rc, invalid or empty JSON output"
    (( ${#LAST_ERR} > 400 )) && LAST_ERR="${LAST_ERR:0:400}..."
    AWS_FAILS=$(( AWS_FAILS + 1 ))
    log_error "[${profile:-default}/$region] 'aws $1 $2' failed (rc=$rc): $LAST_ERR"
    return 1
}
add_error() {   # add_error <account> <profile> <region> <call> <message>
    jq -cn --arg a "$1" --arg p "${2:-default}" --arg r "$3" --arg c "$4" --arg m "$5" \
        '{account: $a, profile: $p, region: $r, call: $c, message: $m}' >>"${ERRORS_FILE:-$WORK/errors.jsonl}"
}
default_region() {   # default_region <profile>
    local r="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
    if [[ -z "$r" ]]; then
        local -a p=(); [[ -n "$1" ]] && p=(--profile "$1")
        r="$(aws configure get region "${p[@]}" 2>/dev/null || true)"
    fi
    printf '%s' "$r"
}

# soft <out> <key> <account> <profile> <region> <op> [args...]  -> list in <out> ([] + error recorded on failure)
soft() {
    local out="$1" key="$2" account="$3" profile="$4" region="$5"; shift 5
    if aws_call "$out.raw" "$profile" "$region" rds "$@"; then
        jq -c --arg k "$key" '.[$k] // []' "$out.raw" >"$out"; return 0
    fi
    add_error "$account" "$profile" "$region" "rds $1" "$LAST_ERR"
    printf '[]' >"$out"; return 1
}

collect_region() {   # collect_region <profile> <account> <region> <dir>
    local profile="$1" account="$2" region="$3" d="$4"
    mkdir -p "$d"
    if ! aws_call "$d/r_clusters.json" "$profile" "$region" rds describe-db-clusters; then
        add_error "$account" "$profile" "$region" "rds describe-db-clusters" "$LAST_ERR"; return 0
    fi
    if ! aws_call "$d/r_instances.json" "$profile" "$region" rds describe-db-instances; then
        add_error "$account" "$profile" "$region" "rds describe-db-instances" "$LAST_ERR"; return 0
    fi
    jq -c '.DBClusters // []' "$d/r_clusters.json" >"$d/clusters.json"
    jq -c '.DBInstances // []' "$d/r_instances.json" >"$d/instances.json"
    soft "$d/globals.json" GlobalClusters "$account" "$profile" "$region" describe-global-clusters || true
    if [[ "$(jq length "$d/clusters.json")" -gt 0 ]]; then
        soft "$d/endpoints.json" DBClusterEndpoints "$account" "$profile" "$region" describe-db-cluster-endpoints || true
    else printf '[]' >"$d/endpoints.json"; fi
    soft "$d/pma.json" PendingMaintenanceActions "$account" "$profile" "$region" describe-pending-maintenance-actions || true
    soft "$d/certs.json" Certificates "$account" "$profile" "$region" describe-certificates || true
    printf 'null' >"$d/params.json"
    if (( WITH_PARAMS )); then collect_params "$profile" "$account" "$region" "$d"; fi
    jq -cn --arg a "$account" --arg p "${profile:-default}" --arg r "$region" \
        --slurpfile clusters "$d/clusters.json" --slurpfile instances "$d/instances.json" --slurpfile globals "$d/globals.json" \
        --slurpfile endpoints "$d/endpoints.json" --slurpfile pma "$d/pma.json" --slurpfile certs "$d/certs.json" \
        --slurpfile params "$d/params.json" \
        '{account: $a, profile: $p, region: $r, clusters: $clusters[0], instances: $instances[0], globals: $globals[0],
          endpoints: $endpoints[0], pma: $pma[0], certs: $certs[0]} + (if $params[0] == null then {} else {params: $params[0]} end)' >"$d/region.json" || die 4 "Assembling region data failed"
    log_info "[${profile:-default}/$region] $(jq length "$d/clusters.json") cluster(s), $(jq length "$d/instances.json") instance(s), $(jq length "$d/globals.json") global cluster(s)"
}

# --with-parameters: only the parameters in lib/parameters.list, with as few calls as possible.
# Per in-use group: describe-db(-cluster)-parameters --source user and --source system (the values set on the group).
# Engine defaults: once per family and group kind per account + region (describe-engine-default(-cluster)-parameters),
# cached and re-used by every group of that family. Effective value = user > system > engine default.
# An error (AccessDenied ...) is recorded on that group and in the error list; never fatal.
# shellcheck disable=SC2016  # a jq program, single-quoted on purpose
PARAM_FILTER='def section: if test("^aurora-postgresql") then "aurora-postgresql" elif test("^aurora-mysql|^aurora[0-9.]*$") then "aurora-mysql"
        elif test("^postgres") then "rds-postgres" elif test("^(mysql|mariadb)") then "mysql" elif test("^sqlserver") then "sqlserver"
        elif test("^(custom-)?oracle") then "oracle" else null end;
    ($list[0][$fam | section] // []) as $keep
    | [.[] | select(.ParameterName as $n | $keep | index([$n])) | {Name: .ParameterName, ParameterValue, Source, ApplyType, IsModifiable, DataType,
        AllowedValues: (if (.AllowedValues | type) == "string" and (.AllowedValues | length) > 200 then .AllowedValues[0:200] + "..." else .AllowedValues end)}]'
params_list_json() {   # lib/parameters.list -> {"section": ["name", ...]}
    local line sec="" ; {
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"; line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
            [[ -z "$line" || "$line" == \#* ]] && continue
            if [[ "$line" =~ ^\[([a-z0-9-]+)\]$ ]]; then sec="${BASH_REMATCH[1]}"; continue; fi
            [[ -n "$sec" ]] && printf '%s\t%s\n' "$sec" "$line"
        done <"$PARAMS_LIST"; } | jq -Rsc --argjson bl "$BL_JSON" 'split("\n") | map(select(length > 0) | split("\t"))
            # a legacy [postgres] section covers RDS and Aurora PostgreSQL
            | map(if .[0] == "postgres" then (["rds-postgres", .[1]], ["aurora-postgresql", .[1]]) else . end)
            # every baseline parameter is collected too (postgres / mysql rules cover RDS and Aurora)
            + [($bl // {rules: []}).rules[] | .param as $p | {postgres: ["rds-postgres", "aurora-postgresql"], mysql: ["mysql", "aurora-mysql"]}[.family] // [.family] | .[] | [., $p]]
            | group_by(.[0]) | map({key: .[0][0], value: (map(.[1]) | unique)}) | from_entries'
}
param_fetch() {   # param_fetch <out> <profile> <region> <op> <args...>: Parameters (filtered for $fam) -> <out>, 1 on error
    local out="$1" profile="$2" region="$3"; shift 3
    if aws_call "$out.raw" "$profile" "$region" rds "$@"; then
        jq -c --arg fam "$PFAM" --slurpfile list "$WORK/params_list.json" '(.Parameters // .EngineDefaults.Parameters // []) | '"$PARAM_FILTER" "$out.raw" >"$out"
        return 0
    fi
    printf '[]' >"$out"; return 1
}
collect_params() {   # collect_params <profile> <account> <region> <dir>  -> <dir>/params.json
    local profile="$1" account="$2" region="$3" d="$4/params" t0 kind name fam key n=0 err gf
    local -a names=()
    local -A dflt=()
    t0="$(date +%s%N 2>/dev/null)"; [[ "$t0" =~ ^[0-9]+$ ]] || t0="$(date +%s)000000000"
    mkdir -p "$d"; : >"$d/groups.jsonl"; : >"$d/defaults.jsonl"
    [[ -s "$WORK/params_list.json" ]] || params_list_json >"$WORK/params_list.json" || die 4 "Reading $PARAMS_LIST failed"
    for kind in cluster instance; do
        if [[ "$kind" == cluster ]]; then
            mapfile -t names < <(jq -r '.[] | select((.Engine // "") | test("^(docdb|neptune)") | not) | .DBClusterParameterGroup // empty' "$4/clusters.json" | sort -u)
            gf=describe-db-cluster-parameter-groups
        else
            mapfile -t names < <(jq -r '.[] | select((.Engine // "") | test("^(docdb|neptune)") | not) | .DBParameterGroups[]?.DBParameterGroupName // empty' "$4/instances.json" | sort -u)
            gf=describe-db-parameter-groups
        fi
        (( ${#names[@]} )) || continue
        # one list call per kind gives every group's family
        if aws_call "$d/$kind.list" "$profile" "$region" rds "$gf"; then
            jq -c '[(.DBClusterParameterGroups // .DBParameterGroups // [])[] | {key: (.DBClusterParameterGroupName // .DBParameterGroupName), value: .DBParameterGroupFamily}] | from_entries' "$d/$kind.list" >"$d/$kind.fam"
        else add_error "$account" "$profile" "$region" "rds $gf" "$LAST_ERR"; printf '{}' >"$d/$kind.fam"; fi
        for name in "${names[@]}"; do
            n=$(( n + 1 )); err=""
            fam="$(jq -r --arg n "$name" '.[$n] // ""' "$d/$kind.fam" | tr -d '\r')"
            PFAM="$fam"
            local op=describe-db-parameters opt=--db-parameter-group-name dop=describe-engine-default-parameters
            [[ "$kind" == cluster ]] && op=describe-db-cluster-parameters opt=--db-cluster-parameter-group-name dop=describe-engine-default-cluster-parameters
            param_fetch "$d/g$n.user" "$profile" "$region" "$op" "$opt" "$name" --source user || err="$LAST_ERR"
            if [[ -z "$err" ]]; then param_fetch "$d/g$n.system" "$profile" "$region" "$op" "$opt" "$name" --source system || err="$LAST_ERR"
            else printf '[]' >"$d/g$n.system"; fi
            [[ -n "$err" ]] && add_error "$account" "$profile" "$region" "rds $op $name" "$err"
            key="$kind|$fam"
            if [[ -n "$fam" && -z "${dflt[$key]:-}" ]]; then   # engine defaults: once per family + kind (cached)
                dflt[$key]=1
                local de=""
                param_fetch "$d/d$n.json" "$profile" "$region" "$dop" --db-parameter-group-family "$fam" || { de="$LAST_ERR"; add_error "$account" "$profile" "$region" "rds $dop $fam" "$de"; }
                jq -cn --arg k "$kind" --arg f "$fam" --arg e "$de" --slurpfile p "$d/d$n.json" \
                    '{kind: $k, family: $f, parameters: $p[0], error: (if $e == "" then null else $e end)}' >>"$d/defaults.jsonl"
            fi
            jq -cn --arg k "$kind" --arg n "$name" --arg f "$fam" --arg e "$err" --slurpfile u "$d/g$n.user" --slurpfile s "$d/g$n.system" \
                '{kind: $k, name: $n, family: (if $f == "" then null else $f end), user: $u[0], system: $s[0], error: (if $e == "" then null else $e end)}' >>"$d/groups.jsonl"
        done
    done
    local t1 ms; t1="$(date +%s%N 2>/dev/null)"; [[ "$t1" =~ ^[0-9]+$ ]] || t1="$(date +%s)000000000"
    ms=$(( (t1 - t0) / 1000000 )); PARAM_MS=$(( PARAM_MS + ms ))
    jq -cn --slurpfile g "$d/groups.jsonl" --slurpfile df "$d/defaults.jsonl" --slurpfile l "$WORK/params_list.json" --argjson ms "$ms" \
        '{collected: true, list: $l[0], groups: $g, defaults: $df, elapsed_ms: $ms}' >"$4/params.json" || die 4 "Assembling parameter data failed"
    log_info "[${profile:-default}/$region] parameters: $n group(s), $(wc -l <"$d/defaults.jsonl" | tr -d ' ') engine-default set(s) in $(( ms / 1000 )).$(printf '%03d' $(( ms % 1000 )))s"
}

# Region discovery (-A): two read-only, one-page calls per region tell whether it has any DB instance / cluster.
# --no-paginate + --max-records 20 = exactly one API call each; --query length(...) prints a number.
PROBE_ARGS_I=(rds describe-db-instances --max-records 20 --query 'length(DBInstances)' --no-paginate)
PROBE_ARGS_C=(rds describe-db-clusters --max-records 20 --query 'length(DBClusters)' --no-paginate)
probe_region() {   # probe_region <profile> <region> <outfile>   (background subshell: results go to the file)
    local profile="$1" region="$2" out="$3" kind n rc ni="" nc="" ei="" ec="" e
    local -a args
    for kind in i c; do
        if [[ "$kind" == i ]]; then args=("${PROBE_ARGS_I[@]}"); else args=("${PROBE_ARGS_C[@]}"); fi
        read_only_guard "${args[0]}" "${args[1]}"
        aws_base "$profile" "$region"
        rc=0; n="$("${AWS_CMD[@]}" "${args[@]}" 2>"$out.$kind.err")" || rc=$?
        n="${n//[[:space:]]/}"
        if (( rc == 0 )) && [[ "$n" =~ ^[0-9]+$ ]]; then e=""
        else
            e="$(tr -s '\n' ' ' <"$out.$kind.err" | sed -E 's/aws: \[ERROR\]: //g; s/^ +//; s/ +$//')"
            [[ -n "$e" ]] || e="exit $rc, not a number: ${n:0:80}"
            (( ${#e} > 400 )) && e="${e:0:400}..."; n=""
        fi
        if [[ "$kind" == i ]]; then ni="$n"; ei="$e"; else nc="$n"; ec="$e"; fi
    done
    jq -cn --arg r "$region" --arg ni "$ni" --arg nc "$nc" --arg ei "$ei" --arg ec "$ec" \
        '{region: $r, instances: (if $ni == "" then null else ($ni | tonumber) end), clusters: (if $nc == "" then null else ($nc | tonumber) end),
          errors: ([if $ei != "" then {call: "rds describe-db-instances (discovery probe)", message: $ei} else empty end,
                    if $ec != "" then {call: "rds describe-db-clusters (discovery probe)", message: $ec} else empty end])}' >"$out.tmp" \
        && mv -f -- "$out.tmp" "$out"
    return 0
}
discover_regions() {   # discover_regions <profile> <account> <dir> <region...>  -> $dir/probe/<region>.json
    local profile="$1" account="$2" dir="$3" region running=0 f c m
    shift 3
    mkdir -p "$dir/probe"
    log_info "[${profile:-default}] discovery: probing ${#} region(s), $PROBE_PARALLEL at a time"
    for region in "$@"; do
        probe_region "$profile" "$region" "$dir/probe/$region.json" &
        running=$(( running + 1 ))
        if (( running >= PROBE_PARALLEL )); then wait -n || true; running=$(( running - 1 )); fi
    done
    wait || true
    for region in "$@"; do
        f="$dir/probe/$region.json"
        AWS_CALLS=$(( AWS_CALLS + 2 ))
        if [[ ! -s "$f" ]]; then   # the subshell died before writing: an error, never "empty"
            jq -cn --arg r "$region" '{region: $r, instances: null, clusters: null, errors: [{call: "rds discovery probe", message: "probe produced no result"}]}' >"$f"
        fi
        while IFS=$'\t' read -r c m; do
            AWS_FAILS=$(( AWS_FAILS + 1 ))
            log_error "[${profile:-default}/$region] discovery probe '$c' failed: $m"
            add_error "$account" "$profile" "$region" "$c" "$m (region read in full anyway)"
        done < <(jq -r '.errors[] | [.call, .message] | @tsv' "$f")
    done
}

scanned() {   # scanned <account> <profile> <region> <status>   -> regions_scanned in the --save-data file
    jq -cn --arg a "$1" --arg p "${2:-default}" --arg r "$3" --arg s "$4" '{account: $a, profile: $p, region: $r, status: $s}' >>"$WORK/scanned.jsonl"
}
collect_profile() {   # collect_profile <index> <profile>
    local idx="$1" profile="$2" account region base st
    local -a regions=()
    base="${REGIONS[0]:-$(default_region "$profile")}"
    if [[ -z "$base" ]]; then
        if (( ALL_REGIONS )); then base="us-east-1"
        else add_error "-" "$profile" "-" "region" "no region given and profile has none (use -r or -A)"; return 1; fi
    fi
    mkdir -p "$WORK/p$idx"
    if ! aws_call "$WORK/p$idx/sts.json" "$profile" "$base" sts get-caller-identity; then
        local hint=""
        [[ "$LAST_ERR" == *[Ss][Ss][Oo]* || "$LAST_ERR" == *[Ee]xpired* ]] && hint=" (run: aws sso login${profile:+ --profile $profile})"
        add_error "-" "$profile" "-" "sts get-caller-identity" "credentials invalid: $LAST_ERR$hint"
        return 1
    fi
    account="$(jq -r '.Account' "$WORK/p$idx/sts.json")"
    log_info "Profile ${profile:-default}: account $account ($(jq -r '.Arn' "$WORK/p$idx/sts.json"))"
    # display name: conf "account = name" wins; else the IAM account alias (optional, read-only; denied / none = number only)
    local aname="${ACCOUNT_NAMES[$account]:-}"
    if [[ -z "$aname" ]]; then
        local fails0=$AWS_FAILS
        if aws_call "$WORK/p$idx/alias.json" "$profile" "$base" iam list-account-aliases; then
            aname="$(jq -r '(.AccountAliases // [])[0] // "" | explode | map(select(. >= 32)) | implode | .[0:$max]' --argjson max "$MAX_NAME_CHARS" "$WORK/p$idx/alias.json" | tr -d '\r')"
        else
            AWS_FAILS=$fails0
            log_debug "Account alias for $account not available (iam:ListAccountAliases)"
        fi
    fi
    ACCOUNTS_JSON+=("$(jq -cn --arg a "$account" --arg p "${profile:-default}" --arg n "$aname" --argjson t "$NOW" '{account: $a, profile: $p, alias: (if $n == "" then null else $n end), collected_epoch: $t}')")
    if (( ALL_REGIONS )); then
        if ! aws_call "$WORK/p$idx/regions.json" "$profile" "$base" ec2 describe-regions; then
            add_error "$account" "$profile" "-" "ec2 describe-regions" "$LAST_ERR"; return 0
        fi
        mapfile -t regions < <(jq -r '.Regions[].RegionName' "$WORK/p$idx/regions.json" | sort)
    elif (( ${#REGIONS[@]} )); then regions=("${REGIONS[@]}")
    else regions=("$base"); fi
    (( ALL_REGIONS && DISCOVER && ${#regions[@]} )) && discover_regions "$profile" "$account" "$WORK/p$idx" "${regions[@]}"
    local -a todo=()
    for region in "${regions[@]}"; do
        if (( ALL_REGIONS && DISCOVER )); then
            st="$(jq -r 'if (.errors | length) > 0 then "probe-error" elif (.instances + .clusters) > 0 then "databases" else "empty" end' "$WORK/p$idx/probe/$region.json")"
            if [[ "$st" == empty ]]; then
                log_debug "[${profile:-default}/$region] discovery: no DB instance or cluster; skipped"
                scanned "$account" "$profile" "$region" "probed: no databases"; continue
            fi
        fi
        todo+=("$region")
    done
    # full reads: up to $PARALLEL regions at the same time; each job writes only its own folder (result, errors, counters)
    local running=0 d par=$PARALLEL
    (( ${#todo[@]} < 2 )) && par=1
    (( par > 1 )) && log_info "[${profile:-default}] reading ${#todo[@]} region(s) in full, up to $par at a time"
    for region in "${todo[@]}"; do
        scanned "$account" "$profile" "$region" "read"
        d="$WORK/p$idx/$region"
        if (( par == 1 )); then collect_region "$profile" "$account" "$region" "$d"; continue; fi
        if (( running >= par )); then wait -n || true; running=$(( running - 1 )); fi
        region_job "$profile" "$account" "$region" "$d" &
        running=$(( running + 1 ))
    done
    if (( par > 1 )); then
        wait || true
        for region in "${todo[@]}"; do
            d="$WORK/p$idx/$region"
            if [[ -s "$d/stats" ]]; then local c f; read -r c f <"$d/stats"; AWS_CALLS=$(( AWS_CALLS + c )); AWS_FAILS=$(( AWS_FAILS + f ))
            else log_error "[${profile:-default}/$region] region job produced no result"; add_error "$account" "$profile" "$region" "region read" "region job produced no result"; fi
            [[ -s "$d/errors.jsonl" ]] && cat -- "$d/errors.jsonl" >>"$WORK/errors.jsonl"
        done
    fi
    return 0
}
region_job() {   # region_job <profile> <account> <region> <dir>: collect_region in a background subshell
    local c0=$AWS_CALLS f0=$AWS_FAILS
    mkdir -p "$4"; ERRORS_FILE="$4/errors.jsonl"; : >"$ERRORS_FILE"
    collect_region "$1" "$2" "$3" "$4" || true
    echo "$(( AWS_CALLS - c0 )) $(( AWS_FAILS - f0 ))" >"$4/stats"
    return 0
}

# ----------------------------------------------------------------------------
# Model + page
# ----------------------------------------------------------------------------
tz_date() {   # tz_date <format> [local|utc]: NOW in DISPLAY_TZ (or the system zone / UTC); GNU date -d, else busybox/BSD, else now
    local -a z=(env "TZ=$DISPLAY_TZ"); [[ "${2:-}" == local ]] && z=(env); [[ "${2:-}" == utc ]] && z=(env TZ=UTC)
    "${z[@]}" date -d "@$NOW" "$1" 2>/dev/null || "${z[@]}" date -r "$NOW" "$1" 2>/dev/null || "${z[@]}" date "$1"
}
tz_offset_sec() {   # offset of DISPLAY_TZ at NOW in seconds (e.g. +19800 for IST)
    local z; z="$(tz_date '+%z')"
    local s="${z:0:1}" h="${z:1:2}" m="${z:3:2}"
    local v=$(( 10#$h * 3600 + 10#$m * 60 ))
    [[ "$s" == - ]] && v=$(( -v ))
    printf '%s' "$v"
}

# apply_filters: -e / -i (engine= / identifier=) on the raw region data before the model is built.
# A cluster stays when it or one of its members matches; a member stays with its kept cluster; a global cluster stays
# when it matches or one of its member clusters stays. Pending actions of dropped resources drop with them.
apply_filters() {
    (( ${#ENGINES[@]} + ${#IDENTIFIERS[@]} )) || return 0
    local ej ij
    ej="$(if (( ${#ENGINES[@]} )); then printf '%s\n' "${ENGINES[@]}" | jq -R . | jq -cs .; else echo '[]'; fi | tr -d '\r')"
    ij="$(if (( ${#IDENTIFIERS[@]} )); then printf '%s\n' "${IDENTIFIERS[@]}" | jq -R . | jq -cs .; else echo '[]'; fi | tr -d '\r')"
    jq -c --argjson eng "$ej" --argjson ids "$ij" '
      def g2re: ascii_downcase | explode | map(if . == 42 then ".*" elif . == 63 then "." else ([.] | implode | if test("[.^$+(){}|\\[\\]\\\\]") then "\\" + . else . end) end) | join("") | "^" + . + "$";
      def gm($v; $p): ($p | length) == 0 or any($p[]; . as $g | (($v // "") | ascii_downcase | test($g | g2re)));
      def lastseg: split(":") | last;
      . as $R
      | ([$R[] | .clusters[]? | {key: .DBClusterIdentifier, value: true}] | from_entries) as $ISC
      | ([$R[] | .clusters[]? | . as $c | select(gm($c.Engine; $eng)
            and (gm($c.DBClusterIdentifier; $ids) or any($c.DBClusterMembers[]?; gm(.DBInstanceIdentifier; $ids))
                 or any($R[].instances[]?; .DBClusterIdentifier == $c.DBClusterIdentifier and gm(.DBInstanceIdentifier; $ids))))
          | .DBClusterIdentifier]) as $KC
      | [$R[] | .clusters |= map(select(.DBClusterIdentifier as $n | $KC | index($n)))
              | .instances |= map(select(. as $i
                  | if ($i.DBClusterIdentifier // "") != "" and $ISC[$i.DBClusterIdentifier] then ($i.DBClusterIdentifier as $n | $KC | index($n)) != null
                    else (gm($i.Engine; $eng) and gm($i.DBInstanceIdentifier; $ids)) end))
              | .globals |= map(select(. as $g | gm($g.Engine; $eng)
                  and (gm($g.GlobalClusterIdentifier; $ids) or any($g.GlobalClusterMembers[]?; (.DBClusterArn | lastseg) as $n | $KC | index($n)))))]
    ' "$WORK/regions.json" >"$WORK/regions_f.json" || die 4 "Applying the engine / identifier filter failed"
    mv -f -- "$WORK/regions_f.json" "$WORK/regions.json"
    log_info "Filters: engine=$(IFS=,; echo "${ENGINES[*]:-all}") identifier=$(IFS=,; echo "${IDENTIFIERS[*]:-all}")"
}

build_model() {
    local -a rf=()
    mapfile -t rf < <(find "$WORK" -name region.json -type f | sort)
    # large data goes to jq only as FILES, never as arguments (ARG_MAX)
    if (( ${#rf[@]} )); then jq -cs . -- "${rf[@]}" >"$WORK/regions.json"; else printf '[]' >"$WORK/regions.json"; fi
    apply_filters
    if [[ -s "$WORK/errors.jsonl" ]]; then jq -cs . "$WORK/errors.jsonl" >"$WORK/all_errors.json"; else printf '[]' >"$WORK/all_errors.json"; fi
    : >"$WORK/accounts.jsonl"
    if (( ${#ACCOUNTS_JSON[@]} )); then printf '%s\n' "${ACCOUNTS_JSON[@]}" >"$WORK/accounts.jsonl"; fi
    local mode="explicit"; (( ALL_REGIONS )) && { if (( DISCOVER )); then mode="discover"; else mode="full"; fi; }
    jq -n --arg script "$SCRIPT_NAME" --arg version "$SCRIPT_VERSION" --argjson now "$NOW" \
        --arg gu "$(tz_date '+%Y-%m-%d %H:%M UTC' utc)" --arg gl "$(tz_date '+%Y-%m-%d %H:%M %Z')" \
        --arg tz "$DISPLAY_TZ" --arg tzabbr "$(tz_date '+%Z')" --argjson tzoff "$(tz_offset_sec)" \
        --slurpfile accounts "$WORK/accounts.jsonl" --argjson profiles "${#PROFILES[@]}" --arg rmode "$mode" \
        --argjson docdb "$INCLUDE_DOCDB" --argjson calls "$AWS_CALLS" --argjson fails "$AWS_FAILS" \
        --arg stamp "$STAMP" --argjson wp "$WITH_PARAMS" --argjson pms "$PARAM_MS" \
        '{script: $script, version: $version, now: $now, file_stamp: $stamp, generated_utc: $gu, generated_local: $gl, tz: $tz, tz_abbr: $tzabbr, tz_offset: $tzoff,
          accounts: $accounts, profiles_requested: $profiles, region_mode: $rmode, include_docdb: ($docdb == 1),
          aws_calls: $calls, aws_failures: $fails, cloudwatch_calls: 0,
          parameters: {requested: ($wp == 1), elapsed_ms: (if $wp == 1 then $pms else null end)}}' >"$WORK/meta.json" || die 4 "Building report metadata failed"
    jq -n --slurpfile meta "$WORK/meta.json" --slurpfile regions "$WORK/regions.json" --slurpfile errors "$WORK/all_errors.json" \
        '{meta: $meta[0], regions: $regions[0], errors: $errors[0]}' >"$WORK/raw.json" || die 4 "Assembling the report failed"
    jq -c -f "$LIB" "$WORK/raw.json" >"$WORK/model.json" || die 4 "Building the data model failed"
    add_insights
}

skip_json() { if (( ${#SKIP_CHECKS[@]} )); then printf '%s\n' "${SKIP_CHECKS[@]}" | jq -R . | jq -cs . | tr -d '\r'; else printf '[]'; fi; }
add_insights() {   # model.json (explorer.jq) -> + Insights facets / audit findings (insights.jq) + file tag
    jq -c --slurpfile raw "$WORK/raw.json" -f "$PARAMS_LIB" "$WORK/model.json" >"$WORK/model_p.json" || die 4 "Building the parameter data failed"
    printf '%s' "$BL_JSON" >"$WORK/baseline.json"
    jq -c --slurpfile bl "$WORK/baseline.json" -f "$BASELINE_LIB" "$WORK/model_p.json" >"$WORK/model_b.json" || die 4 "Checking the parameter baseline failed"
    jq -c --argjson skip "$(skip_json)" -f "$INSIGHTS_LIB" "$WORK/model_b.json" >"$WORK/model_i.json" || die 4 "Building the Insights data failed"
    # accounts in file names: up to 3 joined with _, else merged_<n>_accounts
    FILE_TAG="$(jq -r '[.meta.accounts[]?.account | select(test("^[0-9]{12}$"))] | unique
        | if length == 0 then "noaccount" elif length > 3 then "merged_\(length)_accounts" else join("_") end' "$WORK/model_i.json" | tr -d '\r')"
    [[ "$FILE_TAG" =~ ^[A-Za-z0-9_]+$ ]] || die 4 "Bad account tag"
    jq -c --arg tag "$FILE_TAG" '.meta.file_tag = $tag' "$WORK/model_i.json" >"$WORK/model.json" || die 4 "Building the Insights data failed"
    apply_account_names
}
account_names_json() {   # conf names as JSON object {account: name}; they win over saved names / IAM aliases
    local k; { for k in "${!ACCOUNT_NAMES[@]}"; do printf '%s\t%s\n' "$k" "${ACCOUNT_NAMES[$k]}"; done; } \
        | jq -Rcs 'split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: (.[1:] | join("\t"))}) | from_entries' | tr -d '\r'
}
apply_account_names() {   # --merge: a conf name replaces the name saved in the data file
    (( ${#ACCOUNT_NAMES[@]} )) || return 0
    jq -c --argjson n "$(account_names_json)" '.meta.accounts |= map(if $n[.account] then .alias = $n[.account] else . end)' \
        "$WORK/model.json" >"$WORK/model_n.json" || die 4 "Applying the account names failed"
        mv -f -- "$WORK/model_n.json" "$WORK/model.json"
}
file_stamp() { printf '%s' "$STAMP"; }
write_csv() {   # write_csv <kind>: <prefix>_<kind>_<ts>.csv next to the HTML, same columns / escaping as the page export
    local f; f="${OUTPUT_DIR%/}/${PREFIX}_${FILE_TAG}_$(file_stamp)_$1.csv"
    jq -j --arg kind "$1" --arg eol "$CSV_EOL" -f "$CSV_LIB" "$WORK/model.json" >"$WORK/out_$1.csv" || die 4 "Building the $1 CSV failed"
    if ! { cp -- "$WORK/out_$1.csv" "$f.tmp.$$" && mv -f -- "$f.tmp.$$" "$f"; }; then die 4 "Cannot write $f"; fi
    chmod 0640 -- "$f" 2>/dev/null || true
    log_info "Wrote $(cd -- "$(dirname -- "$f")" && pwd -P)/${f##*/}"
    WRITTEN+=("$f")
}
unix_eol() { if (( JQ_CRLF )); then tr -d '\r'; else cat; fi; }   # jq.exe (Windows) writes CRLF: keep HTML/JSON LF-only
write_data() {   # <prefix>_data_<ts>.json: the page's dataset + the raw describe-* output (input for --merge)
    local f; f="${OUTPUT_DIR%/}/${PREFIX}_${FILE_TAG}_$(file_stamp)_data.json"
    [[ -s "$WORK/scanned.jsonl" ]] || : >"$WORK/scanned.jsonl"
    [[ -s "$WORK/sources.json" ]] || printf 'null' >"$WORK/sources.json"
    jq -c --arg schema "$DATA_SCHEMA" --argjson sv "$DATA_SCHEMA_VERSION" --argjson merged "$MERGE" \
        --slurpfile raw "$WORK/raw.json" --slurpfile scanned "$WORK/scanned.jsonl" --slurpfile src "$WORK/sources.json" '
        {schema: $schema, schema_version: $sv, script_version: .meta.version,
         generated_epoch: .meta.now, generated_utc: .meta.generated_utc, generated_local: .meta.generated_local,
         merged: ($merged == 1), sources: $src[0],
         accounts: .meta.accounts, regions_scanned: (if $merged == 1 then $src[1] else $scanned end),
         counts: .meta.counts, errors, resources, pending, meta,
         source: {include_docdb: $raw[0].meta.include_docdb, regions: $raw[0].regions}}' \
        "$WORK/model.json" | unix_eol >"$WORK/out_data.json" || die 4 "Building the data file failed"
    if ! { cp -- "$WORK/out_data.json" "$f.tmp.$$" && mv -f -- "$f.tmp.$$" "$f"; }; then die 4 "Cannot write $f"; fi
    chmod 0640 -- "$f" 2>/dev/null || true
    log_info "Wrote $(cd -- "$(dirname -- "$f")" && pwd -P)/${f##*/}"
    WRITTEN+=("$f")
}
write_html() {
    local stamp; stamp="$(file_stamp)"
    OUTFILE="${OUTPUT_DIR%/}/${PREFIX}_${FILE_TAG}_${stamp}.html"
    # embed the model as JSON inside <script type="application/json">: every "<" becomes \u003c, so no "</script"
    # (or "<!--") in any AWS value can end the block; JSON.parse turns it back into "<".
    jq -r --rawfile tpl "$TEMPLATE" '
        (tojson | gsub("<"; "\\u003c") | gsub("\u2028"; "\\u2028") | gsub("\u2029"; "\\u2029")) as $data
        | ($tpl | split("/*__EXPLORER_DATA__*/")) as $p
        | if ($p | length) != 2 then error("template placeholder missing") else $p[0] + $data + $p[1] end' \
        "$WORK/model.json" | unix_eol >"$WORK/out.html" || die 4 "Rendering HTML failed"
    if ! { cp -- "$WORK/out.html" "$OUTFILE.tmp.$$" && mv -f -- "$OUTFILE.tmp.$$" "$OUTFILE"; }; then die 4 "Cannot write $OUTFILE"; fi
    chmod 0640 -- "$OUTFILE" 2>/dev/null || true
    OUTFILE="$(cd -- "$(dirname -- "$OUTFILE")" && pwd -P)/${OUTFILE##*/}"
    log_info "Wrote $OUTFILE"
    WRITTEN+=("$OUTFILE")
}

dry_run_plan() {
    local p r c
    echo "$SCRIPT_NAME v$SCRIPT_VERSION dry run - no AWS calls are made (and never any CloudWatch call)"
    echo "  profiles : $(for p in "${PROFILES[@]}"; do printf '%s ' "${p:-default}"; done)"
    if (( ALL_REGIONS && DISCOVER )); then echo "  regions  : all enabled per account; discovery probe ($PROBE_PARALLEL in parallel), full read only where databases (or a probe error) are found"
    elif (( ALL_REGIONS )); then echo "  regions  : all enabled per account; every region read in full (--no-discover)"
    else echo "  regions  : ${REGIONS[*]:-profile default}"; fi
    echo "  docdb    : $( (( INCLUDE_DOCDB )) && echo included || echo skipped)"
    echo "  params   : $( (( WITH_PARAMS )) && echo "collected (lib/parameters.list names only)" || echo "not collected (add --with-parameters)")"
    echo "  output   : ${OUTPUT_DIR%/}/${PREFIX}_<account>_YYYYmmdd_HHMMSS.html"
    for p in "${PROFILES[@]}"; do
        r="${REGIONS[0]:-<region>}"
        echo "Profile ${p:-default}:"
        aws_base "$p" "$r"; printf '    %s\n' "$(printf '%q ' "${AWS_CMD[@]}" sts get-caller-identity)"
        if (( ALL_REGIONS )); then
            printf '    %s\n' "$(printf '%q ' "${AWS_CMD[@]}" ec2 describe-regions)"
            if (( DISCOVER )); then
                echo "  discovery probe, every enabled region, $PROBE_PARALLEL at a time:"
                aws_base "$p" "<each-region>"
                printf '    %s\n' "$(printf '%q ' "${AWS_CMD[@]}" "${PROBE_ARGS_I[@]}")" "$(printf '%q ' "${AWS_CMD[@]}" "${PROBE_ARGS_C[@]}")"
                echo "  full read, only regions where a probe found a DB instance / cluster or failed:"
            fi
        fi
        for r in "${REGIONS[@]:-<each-region>}"; do
            aws_base "$p" "$r"
            for c in describe-db-clusters describe-db-instances describe-global-clusters describe-db-cluster-endpoints describe-pending-maintenance-actions describe-certificates; do
                printf '    %s\n' "$(printf '%q ' "${AWS_CMD[@]}" rds "$c")"
            done
            if (( WITH_PARAMS )); then
                echo "  parameters (--with-parameters): each in-use group once, only Source user + system; engine defaults once per family:"
                printf '    %s\n' "$(printf '%q ' "${AWS_CMD[@]}" rds describe-db-cluster-parameter-groups)" "$(printf '%q ' "${AWS_CMD[@]}" rds describe-db-parameter-groups)" \
                    "$(printf '%q ' "${AWS_CMD[@]}" rds describe-db-cluster-parameters --db-cluster-parameter-group-name '<group>' --source user)" \
                    "$(printf '%q ' "${AWS_CMD[@]}" rds describe-db-cluster-parameters --db-cluster-parameter-group-name '<group>' --source system)" \
                    "$(printf '%q ' "${AWS_CMD[@]}" rds describe-db-parameters --db-parameter-group-name '<group>' --source user)" \
                    "$(printf '%q ' "${AWS_CMD[@]}" rds describe-db-parameters --db-parameter-group-name '<group>' --source system)" \
                    "$(printf '%q ' "${AWS_CMD[@]}" rds describe-engine-default-cluster-parameters --db-parameter-group-family '<family>')" \
                    "$(printf '%q ' "${AWS_CMD[@]}" rds describe-engine-default-parameters --db-parameter-group-family '<family>')"
            fi
        done
    done
}

# shellcheck disable=SC2317  # invoked via trap
# shellcheck disable=SC2329  # invoked by trap
on_exit() {
    local rc=$?
    trap - EXIT INT TERM
    local j; for j in $(jobs -pr); do kill "$j" 2>/dev/null || true; done
    if [[ -n "$WORK" && -d "$WORK" ]]; then
        if (( KEEP_WORKDIR )); then log_info "Raw AWS responses kept in $WORK"; else rm -rf -- "$WORK"; fi
    fi
    exit "$rc"
}
# shellcheck disable=SC2317
# shellcheck disable=SC2329  # invoked by trap
on_signal() { log_error "Interrupted"; exit 130; }

write_outputs() {
    if (( WRITE_HTML )); then write_html; fi
    if (( WRITE_CSV )); then
        write_csv inventory; write_csv pending; write_csv insights_findings
        if [[ "$(jq -r '.parameters.collected' "$WORK/model.json" | tr -d '\r')" == true ]]; then write_csv parameters; fi
        if [[ "$(jq -r '.baseline.applied' "$WORK/model.json" | tr -d '\r')" == true ]]; then write_csv baseline; fi
    fi
    if (( SAVE_DATA )); then write_data; fi
}
make_work() {   # private (0700) temp dir from mktemp only: no predictable fallback name
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/rds_explorer.XXXXXX" 2>/dev/null)" && [[ -d "$WORK" ]] \
        || die 4 "Cannot create a temporary directory under ${TMPDIR:-/tmp} (mktemp -d failed)"
    chmod 700 -- "$WORK" 2>/dev/null || true
}

# ---------------------------------------------------------------------------- --check-config
setting_line() {
    local src="${OPT_SRC[$1]:-}"
    if [[ -z "$src" ]]; then src="-"; elif [[ "$src" == "$CONFIG_FILE" ]]; then src="conf"; elif [[ "$src" != CLI ]]; then src="config $src"; fi
    printf '  %-24s %-32s %s\n' "$1" "${2:-(empty)}" "$src"
}
list_txt() { local IFS=,; printf '%s' "$*"; }
setting_value() {
    case "$1" in
        profile) list_txt "${PROFILES[@]}" ;; region) list_txt "${REGIONS[@]}" ;; all-regions) yn "$ALL_REGIONS" ;;
        discover) yn "$DISCOVER" ;; probe-parallel) echo "$PROBE_PARALLEL" ;; parallel) echo "$PARALLEL" ;;
        engine) list_txt "${ENGINES[@]}" ;; identifier) list_txt "${IDENTIFIERS[@]}" ;; include-docdb) yn "$INCLUDE_DOCDB" ;;
        format) list_txt "${FORMATS[@]}" ;; output-dir) echo "$OUTPUT_DIR" ;; prefix) echo "$PREFIX" ;; tz) echo "$DISPLAY_TZ" ;;
        save-data) yn "$SAVE_DATA" ;; log-file) echo "$LOG_FILE" ;;
        keep-reports) if (( KEEP_REPORTS )); then echo "$KEEP_REPORTS days"; else echo "0 = keep all"; fi ;;
        with-parameters) yn "$WITH_PARAMS" ;; baseline) echo "${BASELINE:-(empty = lib/parameters.baseline.example)}" ;;
        skip-checks) list_txt "${SKIP_CHECKS[@]}" ;;
        alert-email) if (( ${#ALERT_EMAILS[@]} )); then list_txt "${ALERT_EMAILS[@]}"; else echo "(empty = off)"; fi ;;
        alert-from) echo "$ALERT_FROM" ;; alert-on) echo "$ALERT_ON" ;;
        attach-html) yn "$ATTACH_HTML" ;; attach-csv) yn "$ATTACH_CSV" ;; attach-prefix) echo "$ATTACH_PREFIX" ;; mail-timeout) echo "$MAIL_TIMEOUT" ;;
        alert-webhooks) if (( ${#ALERT_WEBHOOKS[@]} )); then local u; for u in "${ALERT_WEBHOOKS[@]}"; do printf '%s,' "$(redact_url "$u")"; done | sed 's/,$//'; echo
                        else echo "(empty = off)"; fi ;;
        alert-webhook-format) echo "$ALERT_WEBHOOK_FORMAT" ;; slack-max-chars) echo "$SLACK_MAX_CHARS" ;;
        webhook-timeout) echo "$WEBHOOK_TIMEOUT" ;; webhook-retries) echo "$WEBHOOK_RETRIES" ;;
        aws-timeout) echo "$AWS_TIMEOUT" ;; max-attempts) echo "$MAX_ATTEMPTS" ;; aws-retry-mode) echo "$AWS_RETRY_MODE_SETTING" ;;
    esac
}
redact_url() { if [[ "$1" =~ ^([a-zA-Z]+://[^/]+) ]]; then printf '%s/...' "${BASH_REMATCH[1]}"; else printf '<webhook>'; fi; }
check_config() {   # no AWS calls; load_config already stopped on a bad line or a missing setting
    local cfg_note a k mailer
    if (( CONFIG_AUTO )); then cfg_note="$CONFIG_FILE (next to the script)"; else cfg_note="$CONFIG_FILE (--config)"; fi
    echo "Config file:     $cfg_note"
    echo "Script folder:   $SCRIPT_DIR"
    echo; echo "Settings in effect (name, value, source: conf = the config file above, CLI = command line):"
    for k in "${REQUIRED_KEYS[@]}"; do setting_line "$k" "$(setting_value "$k")"; done
    echo; echo "Account names (${#ACCOUNT_NAMES[@]}):"
    if (( ${#ACCOUNT_NAMES[@]} )); then for a in $(printf '%s\n' "${!ACCOUNT_NAMES[@]}" | sort); do printf '  %s = %s\n' "$a" "${ACCOUNT_NAMES[$a]}"; done
    else echo "  none (IAM account alias, else the number, is shown)"; fi
    echo; if (( ${#ALERT_EMAILS[@]} )); then
        mailer="$(find_mailer)"
        echo "E-mail: to ${ALERT_EMAILS[*]} when $( [[ "$ALERT_ON" == always ]] && echo "every run" || echo "an AWS call failed")"
        case "$mailer" in
            "") echo "  mail command: none found (mail, mailx, sendmail): the run would only log a warning" ;;
            *sendmail) echo "  mail command: $mailer (HTML body with a text fallback$( (( ATTACH_HTML || ATTACH_CSV )) && echo "; with attachments" || echo "; no attachments"))" ;;
            *) echo "  mail command: $mailer (text summary only; install sendmail for the HTML body and attachments)" ;;
        esac
    else echo "E-mail: off (alert-email is empty)"; fi
    if (( ${#ALERT_WEBHOOKS[@]} )); then echo "Webhooks: ${#ALERT_WEBHOOKS[@]} ($ALERT_WEBHOOK_FORMAT payload)"; else echo "Webhooks: off (alert-webhooks is empty)"; fi
    echo; echo "OK: configuration is valid (no AWS calls made)"
}

# ---------------------------------------------------------------------------- report retention (keep-reports)
prune_reports() {
    (( KEEP_REPORTS > 0 )) && [[ -n "$OUTPUT_DIR" && -d "$OUTPUT_DIR" ]] || return 0
    local f e n=0; local -a names=()
    for e in $REPORT_EXTS; do names+=(-o -name "${PREFIX}_*.$e"); done
    while IFS= read -r -d '' f; do
        if (( DRY_RUN )); then n=$(( n + 1 )); log_info "keep-reports: would delete ${f##*/}"; continue; fi
        if rm -f -- "$f"; then n=$(( n + 1 )); log_info "keep-reports: deleted ${f##*/} (older than $KEEP_REPORTS days)"
        else log_error "keep-reports: cannot delete $f"; fi
    done < <(find "$OUTPUT_DIR" -maxdepth 1 -type f \( "${names[@]:1}" \) -mmin +$(( KEEP_REPORTS * MINUTES_PER_DAY )) -print0 2>/dev/null)
    if (( DRY_RUN )); then log_info "keep-reports: $n old report file(s) would be deleted from $OUTPUT_DIR (keeping $KEEP_REPORTS days); nothing was deleted"
    else log_info "keep-reports: $n old report file(s) deleted from $OUTPUT_DIR (keeping $KEEP_REPORTS days)"; fi
}

# ----------------------------------------------------------------------------
# Merge mode (offline): no aws CLI, no credentials, zero AWS calls. Dates are done in jq (no GNU date -d).
# ----------------------------------------------------------------------------
win_path() {   # C:\x\y, C:/x/y -> /c/x/y when that exists (Git Bash / MSYS); otherwise unchanged
    local p="${1//\\//}" root="${RDS_EXPLORER_DRIVE_ROOT:-/}"
    if [[ ! -e "$p" && "$p" =~ ^/([A-Za-z])/(.*)$ && "$root" != / ]] && ! compgen -G "$p" >/dev/null; then
        p="${BASH_REMATCH[1]}:/${BASH_REMATCH[2]}"     # /c/x (Git Bash form): honour RDS_EXPLORER_DRIVE_ROOT too
    fi
    if [[ ! -e "$p" && "$p" =~ ^([A-Za-z]):/(.*)$ ]]; then
        local alt; alt="${root%/}/${BASH_REMATCH[1],,}/${BASH_REMATCH[2]}"
        if [[ -e "$alt" ]] || compgen -G "$alt" >/dev/null; then p="$alt"
        elif command -v cygpath >/dev/null 2>&1; then
            alt="$(cygpath -u -- "$p" 2>/dev/null | tr -d '\r')"
            if [[ -n "$alt" ]] && { [[ -e "$alt" ]] || compgen -G "$alt" >/dev/null; }; then p="$alt"; fi
        fi
    fi
    printf '%s' "$p"
}
merge_files() {   # expand the --merge arguments (globs, directories) into MERGE_FILES
    local a p g; local -a hits
    MERGE_FILES=()
    for a in "${MERGE_ARGS[@]}"; do
        p="$(win_path "$a")"
        if [[ -d "$p" ]]; then
            mapfile -t hits < <({ compgen -G "${p%/}/*_data.json"; compgen -G "${p%/}/*_data_*.json"; } | sort -u)
            (( ${#hits[@]} )) || die 3 "No *_data.json file in directory: $a"
            MERGE_FILES+=("${hits[@]}")
        elif [[ -e "$p" ]]; then MERGE_FILES+=("$p")
        elif [[ "$p" == *[*?[]* ]]; then
            g="$p"; mapfile -t hits < <(compgen -G "$g" | sort)
            (( ${#hits[@]} )) || die 3 "No file matches: $a"
            MERGE_FILES+=("${hits[@]}")
        else die 3 "File not found: $a"; fi
    done
}
check_data_file() {   # check_data_file <path>: schema 1 from --save-data, or die 3 with the reason
    local f="$1" st
    [[ -r "$f" && -f "$f" ]] || die 3 "Cannot read $f"
    if head -c 200 -- "$f" | tr -d '\r' | grep -qi '<!doctype html\|<html'; then
        die 3 "$f is an HTML report, not a data file. Re-run the script in that account with --save-data and merge the *_data_*.json file"
    fi
    st="$(jq -r --arg s "$DATA_SCHEMA" 'if type != "object" then "not-object"
        elif .schema != $s then "no-schema"
        elif (.schema_version | type) != "number" then "no-version"
        elif (.source.regions | type) != "array" or (.accounts | type) != "array" or (.generated_epoch | type) != "number" then "v\(.schema_version)-incomplete"
        elif .schema_version != '"$DATA_SCHEMA_VERSION"' then "v\(.schema_version)"
        # shape checks: every account a 12-digit id, every region block well-formed (no path parts, arrays of objects)
        elif ([.accounts[] | (type == "object") and ((.account | type) == "string") and (.account | test("^[0-9]{12}$"))] | all | not) then "bad-account"
        elif ([.source.regions[] | (type == "object") and ((.account | type) == "string") and (.account | test("^[0-9]{12}$"))
               and ((.region | type) == "string") and (.region | test("^[a-z]{2}(-[a-z]+)+-[0-9]+$"))
               and ([.clusters, .instances, .globals] | all(type == "array" and all(.[]; type == "object")))
               and ([.endpoints, .pma, .certs] | all(. == null or (type == "array" and all(.[]; type == "object"))))] | all | not) then "bad-region"
        elif ((.errors // []) | type) != "array" then "bad-errors"
        # optional (v2.1.0+, --with-parameters): parameter groups with sane names, values strings or null
        elif ([.source.regions[] | .params // null | select(. != null)
               | (type == "object") and ((.groups // []) | type == "array") and ((.defaults // []) | type == "array")
                 and ((.list // {}) | type == "object" and all(.[]; type == "array" and all(.[]; type == "string")))
                 and all((.groups // [])[]; type == "object" and (.kind == "cluster" or .kind == "instance")
                         and ((.name | type) == "string") and (.name | test("^[A-Za-z0-9][A-Za-z0-9._:-]{0,254}$"))
                         and ((.family == null) or ((.family | type) == "string" and (.family | test("^[A-Za-z0-9._-]{1,64}$")))))
                 and all((.defaults // [])[]; type == "object" and (.kind == "cluster" or .kind == "instance") and ((.family | type) == "string"))
                 and all(((.groups // [])[] | (.user // [])[], (.system // [])[]), ((.defaults // [])[] | (.parameters // [])[]);
                         type == "object" and ((.Name | type) == "string")
                         and all(.ParameterValue, .Source, .ApplyType, .DataType, .AllowedValues; . == null or type == "string")
                         and (.IsModifiable == null or (.IsModifiable | type) == "boolean"))] | all | not) then "bad-params"
        else "v\(.schema_version)" end' -- "$f" 2>/dev/null | tr -d '\r')" || st="bad-json"
    case "$st" in
        "v$DATA_SCHEMA_VERSION") return 0 ;;
        bad-json|"")  die 3 "$f is not valid JSON (truncated or not a --save-data file)" ;;
        not-object|no-schema) die 3 "$f is not an RDS Inventory Explorer data file (schema \"$DATA_SCHEMA\" expected; write one with --save-data)" ;;
        bad-account)  die 3 "$f has an account that is not a 12-digit AWS account id - file rejected (damaged or edited?)" ;;
        bad-region)   die 3 "$f has a region block with an unexpected shape (bad account / region name, or non-list data) - file rejected" ;;
        bad-params)   die 3 "$f has parameter data with an unexpected shape (group name, kind or a non-string value) - file rejected" ;;
        bad-errors)   die 3 "$f has an unexpected errors list - file rejected" ;;
        no-version)   die 3 "$f has no schema_version - unsupported old format; re-run the script with --save-data" ;;
        *-incomplete) die 3 "$f is missing accounts / source data (schema ${st%-incomplete}); re-run the script with --save-data" ;;
        v*)           if (( ${st#v} < DATA_SCHEMA_VERSION )); then
                          die 3 "$f uses old data schema ${st#v} (this script reads schema $DATA_SCHEMA_VERSION); re-run the script v$SCRIPT_VERSION with --save-data in that account"
                      else die 3 "$f uses newer data schema ${st#v} (this script reads $DATA_SCHEMA_VERSION); update rds_inventory_explorer.sh"; fi ;;
    esac
}
merge_main() {
    precheck_jq
    local -a MERGE_FILES=(); local f i=0 l
    merge_files
    load_baseline
    make_work
    : >"$WORK/inputs.jsonl"
    for f in "${MERGE_FILES[@]}"; do
        check_data_file "$f"
        jq -c --argjson i "$i" --arg label "${f##*/}" '{i: $i, label: $label, d: .}' -- "$f" >>"$WORK/inputs.jsonl" || die 3 "Cannot read $f"
        log_info "Input $(( i + 1 )): $f ($(jq -r '"generated \(.generated_utc), account(s) \([.accounts[].account] | join(", "))"' -- "$f" | tr -d '\r'))"
        i=$(( i + 1 ))
    done
    jq -c -s -f "$MERGE_LIB" "$WORK/inputs.jsonl" >"$WORK/merged.json" || die 4 "Merging the data files failed"
    while IFS= read -r l; do log_info "$l"; done < <(jq -r '.superseded[] | if .same_time
        then "Account \(.account): in \(.dropped) and \(.kept) with the same collection time (\(.kept_utc)); using \(.kept) (given later)"
        else "Account \(.account): using newer \(.kept) (\(.kept_utc)); ignoring older \(.dropped) (\(.dropped_utc))" end' "$WORK/merged.json" | tr -d '\r')
    local tz abbr off
    if (( TZ_SET )); then
        tz="$DISPLAY_TZ"; abbr="$(tz_date '+%Z')"; off="$(tz_offset_sec)"
    else
        tz="$(jq -r '.tz.tz // "UTC"' "$WORK/merged.json" | tr -d '\r')"; abbr="$(jq -r '.tz.tz_abbr // "UTC"' "$WORK/merged.json" | tr -d '\r')"
        off="$(jq -r '.tz.tz_offset // 0' "$WORK/merged.json" | tr -d '\r')"; DISPLAY_TZ="$tz"
    fi
    STAMP="$(jq -rn --argjson n "$NOW" '$n | localtime | strftime("%Y%m%d_%H%M%S")' | tr -d '\r')"
    [[ "$STAMP" =~ ^[0-9]{8}_[0-9]{6}$ ]] || STAMP="$(jq -rn --argjson n "$NOW" '$n | strftime("%Y%m%d_%H%M%S")' | tr -d '\r')"
    jq -c --arg script "$SCRIPT_NAME" --arg version "$SCRIPT_VERSION" --argjson now "$NOW" --arg stamp "$STAMP" \
        --arg tz "$tz" --arg abbr "$abbr" --argjson off "$off" --argjson n "$i" '
        {meta: {script: $script, version: $version, now: $now, file_stamp: $stamp,
                generated_utc: ($now | strftime("%Y-%m-%d %H:%M UTC")),
                generated_local: ((($now + $off) | strftime("%Y-%m-%d %H:%M")) + " " + $abbr),
                tz: $tz, tz_abbr: $abbr, tz_offset: $off, accounts: .accounts, profiles_requested: (.accounts | length),
                region_mode: "merge", include_docdb: true, aws_calls: 0, aws_failures: 0, cloudwatch_calls: 0,
                merge: {files: $n, urgency_basis: "merge time", sources: .sources}},
         regions: .regions, errors: .errors}' "$WORK/merged.json" >"$WORK/raw.json" || die 4 "Assembling the merged report failed"
    jq -c '.sources, .regions_scanned' "$WORK/merged.json" >"$WORK/sources.json"
    if (( ${#ENGINES[@]} + ${#IDENTIFIERS[@]} )); then   # -e / -i also apply to merged data
        jq -c '.regions' "$WORK/raw.json" >"$WORK/regions.json" || die 4 "Reading the merged regions failed"
        apply_filters
        jq -c --slurpfile r "$WORK/regions.json" '.regions = $r[0]' "$WORK/raw.json" >"$WORK/raw_f.json" || die 4 "Applying the filter failed"
        mv -f -- "$WORK/raw_f.json" "$WORK/raw.json"
    fi
    jq -c -f "$LIB" "$WORK/raw.json" >"$WORK/model.json" || die 4 "Building the data model failed"
    add_insights
    write_outputs
    prune_reports
    send_alerts
    log_info "$(jq -r '.meta.counts | "Merged \(.accounts) account(s) from '"$i"' file(s): \(.global_clusters) global cluster(s), \(.clusters) cluster(s), \(.instances) instance(s) (\(.standalone_instances) standalone) in \(.regions_with_databases) region(s) with databases; \(.pending_actions) pending maintenance action(s) (\(.pending_past_due) past due, relative to merge time); \(.errors) error(s)"' "$WORK/model.json" | tr -d '\r'); 0 AWS calls"
    exit 0
}

# ---------------------------------------------------------------------------- e-mail and webhook alerts
find_mailer() {   # prefer sendmail (MIME: HTML body + attachments); else mail, then mailx; nothing when none exists
    local c
    command -v sendmail 2>/dev/null && return 0
    [[ -x /usr/sbin/sendmail ]] && { echo /usr/sbin/sendmail; return 0; }
    for c in mail mailx; do command -v "$c" 2>/dev/null && return 0; done
    return 0
}
attach_mime_name() {   # <attach-prefix>_YYYY-MM-DD.<ext> (UTC date of this run); files on disk keep their names
    local ext="${1##*.}" day
    if [[ "$NOW" =~ ^[1-9][0-9]*$ ]]; then day="$(date -u -d "@$NOW" +%Y-%m-%d 2>/dev/null || date -u -r "$NOW" +%Y-%m-%d)"
    else day="$(date -u +%Y-%m-%d)"; fi
    printf '%s_%s.%s' "$ATTACH_PREFIX" "$day" "$ext"
}
mime_attach() {   # mime_attach <boundary> <file>: one base64 attachment part
    local bnd="$1" f="$2" name ctype
    name="$(attach_mime_name "$f")"
    case "${f##*.}" in
        html|htm) ctype="text/html; charset=UTF-8" ;;
        csv) ctype="text/csv; charset=UTF-8" ;;
        *) ctype="application/octet-stream" ;;
    esac
    printf -- '\n--%s\nContent-Type: %s; name="%s"\nContent-Disposition: attachment; filename="%s"\nContent-Transfer-Encoding: base64\n\n' \
        "$bnd" "$ctype" "$name" "$name"
    base64 <"$f"
}
send_email() {   # send_email <subject> <text-file> <html-file> [attach...]: sendmail (multipart) or mail / mailx (text only)
    local subject="$1" text="$2" html="$3" mailer to mixed alt
    shift 3
    local -a atts=("$@") tmo=()
    command -v timeout >/dev/null 2>&1 && tmo=(timeout "$MAIL_TIMEOUT")
    mailer="$(find_mailer)"
    [[ -n "$mailer" ]] || { log_error "E-mail: no mail, mailx or sendmail found; e-mail not sent (the report is still written)"; return 1; }
    if [[ "${mailer##*/}" != sendmail ]]; then
        local -a from=(); [[ -n "$ALERT_FROM" ]] && from=(-r "$ALERT_FROM")
        log_info "E-mail: ${mailer##*/} cannot send the HTML body or attachments; sending the text summary only. Install sendmail for the HTML body and attachments"
        "${tmo[@]}" "$mailer" "${from[@]}" -s "$subject" -- "${ALERT_EMAILS[@]}" <"$text"; return
    fi
    to="$(IFS=,; printf '%s' "${ALERT_EMAILS[*]}")"
    mixed="rds_inv_$(date +%s)_$$"
    alt="rds_inv_alt_$(date +%s)_$$"
    {
        [[ -n "$ALERT_FROM" ]] && printf 'From: %s\n' "$ALERT_FROM"
        printf 'To: %s\nSubject: %s\nMIME-Version: 1.0\n' "$to" "$subject"
        if (( ${#atts[@]} )); then
            printf 'Content-Type: multipart/mixed; boundary="%s"\n\nThis is a MIME message.\n\n' "$mixed"
            printf -- '--%s\nContent-Type: multipart/alternative; boundary="%s"\n\n' "$mixed" "$alt"
        else
            printf 'Content-Type: multipart/alternative; boundary="%s"\n\n' "$alt"
        fi
        printf -- '--%s\nContent-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: 8bit\n\n' "$alt"
        cat -- "$text"
        # base64 (like the attachments): SMTP relays wrap lines over ~998 bytes and can split </tr> into < /tr>
        printf -- '\n--%s\nContent-Type: text/html; charset=UTF-8\nContent-Transfer-Encoding: base64\n\n' "$alt"
        base64 <"$html"
        printf -- '\n--%s--\n' "$alt"
        if (( ${#atts[@]} )); then
            local a; for a in "${atts[@]}"; do mime_attach "$mixed" "$a"; done
            printf -- '\n--%s--\n' "$mixed"
        fi
    } | "${tmo[@]}" "$mailer" -t -oi
}
send_webhook_alert() {   # send_webhook_alert <url> <payload-file>: POST with curl; the URL goes on stdin so it never shows in ps
    local url="$1" payload="$2" out
    command -v curl >/dev/null 2>&1 || { log_error "Alert: curl not installed; webhook skipped"; return 1; }
    out="$(printf 'url = "%s"\n' "${url//\"/\\\"}" | curl -sS --fail --max-time "$WEBHOOK_TIMEOUT" --retry "$WEBHOOK_RETRIES" \
            -H 'Content-Type: application/json' --data-binary "@$payload" -o /dev/null -w '%{http_code}' -K - 2>&1)" \
        || { log_error "Alert: webhook $(redact_url "$url") failed: ${out%%$'\n'*}"; return 1; }
    log_info "Alert: webhook $(redact_url "$url") -> HTTP $out"
}
alert_bodies() {   # alert_bodies <host> <when> <text-out> <html-out>: summary from $WORK/model.json with lib/inventory_email.jq
    local host="$1" when="$2" text_out="$3" html_out="$4" tool="$SCRIPT_NAME v$SCRIPT_VERSION"
    jq -j -f "$EMAIL_LIB" --arg mode text --arg host "$host" --arg tool "$tool" --arg when "$when" "$WORK/model.json" | unix_eol >"$text_out" || return 1
    jq -j -f "$EMAIL_LIB" --arg mode html --arg host "$host" --arg tool "$tool" --arg when "$when" "$WORK/model.json" | unix_eol >"$html_out" || return 1
    return 0
}
render_html_work() {   # render_html_work <file>: the interactive HTML report into the work dir (attachment when format has no html)
    jq -r --rawfile tpl "$TEMPLATE" '
        (tojson | gsub("<"; "\\u003c") | gsub("\u2028"; "\\u2028") | gsub("\u2029"; "\\u2029")) as $data
        | ($tpl | split("/*__EXPLORER_DATA__*/")) as $p
        | if ($p | length) != 2 then error("template placeholder missing") else $p[0] + $data + $p[1] end' \
        "$WORK/model.json" | unix_eol >"$1"
}
send_alerts() {   # send_alerts [test]: e-mail + webhooks after a run; alert-on=errors only when an AWS call / profile failed. Never changes the exit code.
    local mode="${1:-}" subject text="$WORK/alert_body.txt" html="$WORK/alert_body.html" payload="$WORK/alert_payload.json"
    local host when nerr url status
    local -a atts=()
    (( ${#ALERT_EMAILS[@]} + ${#ALERT_WEBHOOKS[@]} )) || return 0
    host="$(hostname 2>/dev/null || echo unknown)"
    when="$(date '+%Y-%m-%d %H:%M:%S %Z')"
    if [[ "$mode" == test ]]; then
        status="TEST"; subject="[$PREFIX] TEST e-mail from $host"
        printf 'Test e-mail from %s on %s at %s. No AWS calls were made.\n' "$SCRIPT_NAME v$SCRIPT_VERSION" "$host" "$when" >"$text"
        printf '%s\n' \
            '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>TEST e-mail</title></head>' \
            '<body style="margin:0;padding:0;font-family:Arial,Helvetica,sans-serif;color:#1d2939;">' \
            '<table role="presentation" width="760" cellspacing="0" cellpadding="0" style="width:760px;max-width:760px;border:1px solid #d0d5dd;">' \
            '<tr><td style="padding:16px 20px;background:#1f5fa8;color:#ffffff;"><div style="font-size:11px;letter-spacing:.04em;text-transform:uppercase;opacity:.9;">RDS inventory explorer</div>' \
            '<div style="font-size:20px;font-weight:700;margin-top:4px;">TEST</div></td></tr>' \
            "<tr><td style=\"padding:16px 20px;font-size:14px;line-height:1.5;\">Test e-mail from $(printf '%s' "$SCRIPT_NAME v$SCRIPT_VERSION" | jq -Rr @html) on $(printf '%s' "$host" | jq -Rr @html) at $(printf '%s' "$when" | jq -Rr @html). No AWS calls were made.</td></tr>" \
            '</table></body></html>' >"$html"
    else
        nerr="$(jq -r '.meta.counts.errors // 0' "$WORK/model.json" | tr -d '\r')"
        if [[ "$ALERT_ON" == errors && "$nerr" == 0 ]]; then log_info "Alerts: not sent (alert-on=errors and no errors)"; return 0; fi
        subject="[$PREFIX] $(jq -r '.meta.counts as $c | (if $c.errors > 0 then "INVENTORY (WITH ERRORS)" else "INVENTORY" end)
            + ": \([.resources[]] | length) resources in \($c.accounts) account(s), \($c.pending_actions) pending maintenance action(s), \($c.errors) error(s)"' "$WORK/model.json" | tr -d '\r')"
        status="$( [[ "$nerr" != 0 ]] && echo "INVENTORY (WITH ERRORS)" || echo INVENTORY )"
        alert_bodies "$host" "$when" "$text" "$html" || { log_error "E-mail: building the summary failed"; return 0; }
        if (( ATTACH_HTML )); then
            local hf="" w
            for w in "${WRITTEN[@]}"; do [[ "$w" == *.html ]] && hf="$w"; done
            if [[ -z "$hf" ]]; then hf="$WORK/${PREFIX}_report.html"; render_html_work "$hf" || hf=""; fi
            [[ -n "$hf" && -s "$hf" ]] && atts+=("$hf")
        fi
        if (( ATTACH_CSV )); then
            local cf="" w
            for w in "${WRITTEN[@]}"; do [[ "${w##*/}" == *_inventory.csv ]] && cf="$w"; done
            if [[ -z "$cf" ]]; then
                cf="$WORK/${PREFIX}_inventory.csv"
                jq -j --arg kind inventory --arg eol "$CSV_EOL" -f "$CSV_LIB" "$WORK/model.json" >"$cf" || cf=""
            fi
            [[ -n "$cf" && -s "$cf" ]] && atts+=("$cf")
        fi
    fi
    if (( ${#ALERT_EMAILS[@]} )); then
        if send_email "$subject" "$text" "$html" "${atts[@]}"; then log_info "E-mail sent to ${ALERT_EMAILS[*]}: $subject"
        else log_error "E-mail to ${ALERT_EMAILS[*]} failed or was not sent"; fi
    fi
    if (( ${#ALERT_WEBHOOKS[@]} )); then
        if [[ "$ALERT_WEBHOOK_FORMAT" == slack ]]; then
            jq -cn --arg h "$subject" --rawfile b "$text" --argjson max "$SLACK_MAX_CHARS" \
                '($b | sub("\n+$"; "")) as $b | {text: ("*" + $h + "*\n" + (if ($b | length) > $max then $b[0:$max] + "\n... (truncated - see the report files / e-mail)" else $b end))}' >"$payload"
        else
            if [[ "$mode" == test ]]; then jq -cn --arg s "$subject" --rawfile b "$text" '{status: "TEST", text: ($s + "\n\n" + $b)}' >"$payload"
            else jq -c --arg s "$subject" --arg st "$status" --rawfile b "$text" '{status: $st, subject: $s, counts: .meta.counts, accounts: .meta.accounts, errors: .errors, text: ($s + "\n\n" + $b)}' "$WORK/model.json" >"$payload"; fi
        fi
        for url in "${ALERT_WEBHOOKS[@]}"; do send_webhook_alert "$url" "$payload" || true; done
    fi
    return 0
}

main() {
    trap on_exit EXIT
    trap on_signal INT TERM
    parse_args "$@"
    [[ -n "$CONFIG_FILE" ]] && log_debug "Config file: $CONFIG_FILE"
    validate
    NOW="$(date +%s)"
    [[ -n "${RDS_EXPLORER_NOW:-}" ]] && NOW="$RDS_EXPLORER_NOW"   # tests: fixed clock
    if (( CHECK_CONFIG )); then check_config; exit 0; fi
    if (( ALERT_TEST )); then
        (( ${#ALERT_EMAILS[@]} + ${#ALERT_WEBHOOKS[@]} )) || die 1 "--alert-test needs alert-email or alert-webhooks (in $CONFIG_NAME or on the command line)"
        make_work; send_alerts test; exit 0
    fi
    if (( MERGE )); then merge_main; fi
    export AWS_PAGER="" AWS_MAX_ATTEMPTS="$MAX_ATTEMPTS" AWS_RETRY_MODE="${AWS_RETRY_MODE:-$AWS_RETRY_MODE_SETTING}"
    if (( DRY_RUN )); then dry_run_plan; exit 0; fi
    precheck
    load_baseline
    STAMP="$(tz_date '+%Y%m%d_%H%M%S' local)"
    make_work
    : >"$WORK/errors.jsonl"
    local i ok=0
    for i in "${!PROFILES[@]}"; do
        if collect_profile "$i" "${PROFILES[$i]}"; then ok=$(( ok + 1 )); fi
    done
    if (( ok == 0 )); then
        jq -r '"\(.profile): \(.message)"' "$WORK/errors.jsonl" | while IFS= read -r l; do log_error "$l"; done
        die 2 "No profile could be used (credentials / region); nothing to report"
    fi
    build_model
    write_outputs
    prune_reports
    send_alerts
    log_info "$(jq -r '.meta.counts | "Result: \(.global_clusters) global cluster(s), \(.clusters) cluster(s), \(.instances) instance(s) (\(.standalone_instances) standalone) in \(.accounts) account(s) / \(.regions_with_databases) region(s) with databases; \(.pending_actions) pending maintenance action(s) (\(.pending_past_due) past due); \(.errors) error(s)"' "$WORK/model.json"); $AWS_CALLS AWS call(s), 0 CloudWatch$(jq -r 'if .parameters.collected then "; parameter step \(.parameters.elapsed_ms / 1000 * 1000 | round / 1000)s (summed over regions)" else "" end' "$WORK/model.json" | tr -d '\r')"
    exit 0
}

main "$@"
