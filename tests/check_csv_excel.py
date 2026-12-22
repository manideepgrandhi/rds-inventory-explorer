#!/usr/bin/env python3
"""Excel-safe CSV cells: leading-zero account IDs, formula guard, jq / page JS identity.
This tool quotes a cell only when it contains , " CR or LF, so plain cells are compared unquoted."""
import json, re, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
fail = 0

def ok(m): print("  ok   " + m)
def bad(m):
    global fail
    fail += 1
    print("  FAIL " + m)

def jq_cell(values):
    src = (ROOT / "lib/csv.jq").read_text()
    prelude = src.split("\ndef line:")[0]
    with tempfile.NamedTemporaryFile("w", suffix=".jq", delete=False) as f:
        f.write(prelude + "\n[.[] | cell] | join(\",\")\n")
        path = f.name
    r = subprocess.run(["jq", "-r", "-f", path], input=json.dumps(values), capture_output=True, text=True)
    Path(path).unlink(missing_ok=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr)
    return r.stdout.rstrip("\r\n")

def js_cell(values):
    src = (ROOT / "lib/explorer_template.html").read_text()
    m = re.search(r"function csvCell\(x\) \{.*?\n  \}", src, re.S)
    if not m:
        raise RuntimeError("could not find csvCell in explorer_template.html")
    js = m.group(0) + "\nconst vals = " + json.dumps(values) + ";\nprocess.stdout.write(vals.map(csvCell).join(','));\n"
    r = subprocess.run(["node", "-e", js], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr)
    return r.stdout

cases = [
    (["011111111111"], '"=""011111111111"""'),
    (["077539374103"], '"=""077539374103"""'),
    (["111111111111"], "111111111111"),
    (["0"], "0"),
    (["7/7"], "7/7"),
    (["=1+1"], "'=1+1"),
    (["+cmd"], "'+cmd"),
    (["@x"], "'@x"),
    (["-hack"], "'-hack"),
    (["-5"], "-5"),
    (["a,b"], '"a,b"'),
    ([""], ""),
]
node = subprocess.run(["sh", "-c", "command -v node"], capture_output=True).returncode == 0
for vals, want in cases:
    got = jq_cell(vals)
    (ok if got == want else bad)(f"jq csv cell {vals!r} -> {got!r}" + ("" if got == want else f" expected {want!r}"))
    if node:
        jsg = js_cell(vals)
        (ok if jsg == want else bad)(f"page csvCell {vals!r} -> {jsg!r}" + ("" if jsg == want else f" expected {want!r}"))
row = ["077539374103", "111111111111", "0", "7/7", "=1+1"]
jq = jq_cell(row)
if node:
    (ok if jq == js_cell(row) else bad)("jq csv cell and page csvCell are byte-identical on the same row")
if "'=\"077539374103\"" in jq:
    bad("formula guard mangled the =\"...\" wrapper")
else:
    ok("formula guard does not mangle the =\"...\" wrapper")
sys.exit(1 if fail else 0)
