# inventory_email.jq - summary e-mail body (text or HTML) for rds_inventory_explorer.sh.
# Input: the page's data model (model.json). Args: --arg mode text|html, --arg host, --arg tool, --arg when.
def nm: ([.meta.accounts[]? | select((.alias // "") != "") | {key: .account, value: .alias}] | from_entries);
def lab($n; $a): if $a == "-" or $a == null then "—" elif ($n[$a] // "") != "" then "\($n[$a]) (\($a))" else $a end;
def acct_html($n; $a):
  if $a == "-" or $a == null then "—"
  elif ($n[$a] // "") != "" then "\($n[$a] | @html)<div style=\"font-size:11px;color:#667085;font-weight:400;white-space:nowrap;\">\($a | @html)</div>"
  else ($a | @html) end;
def pad3($x): if $x < 100 then "0" else "" end + (if $x < 10 then "0" else "" end) + ($x | tostring);
def plural($n; $w): "\($n) \($w)" + (if $n == 1 then "" else "s" end);

nm as $n
| . as $D
| .meta.counts as $c
| .resources as $R
| ($R | length) as $total
| ($c.errors) as $nerr
| (if $nerr > 0 then "INVENTORY (WITH ERRORS)" else "INVENTORY" end) as $status
| (if $nerr > 0 then "#b54708" else "#1f5fa8" end) as $hbg
| "\($total) resources in \($c.accounts) account(s) · \($c.regions_with_databases) region(s) with databases · \($c.pending_actions) pending maintenance action(s) · \($nerr) error(s)" as $sub
| ([.meta.accounts[]?.account] | unique) as $accts
| ([ $accts[] | . as $a | [$R[] | select(.account == $a)] as $rs
     | {a: $a, regs: ([$rs[].region] | unique),
        vals: ([ $rs[] | select(.type == "global") ] | length), c: ([$rs[] | select(.type == "cluster")] | length),
        i: ([$rs[] | select(.type == "instance")] | length), m: ([$rs[] | select(.type == "member")] | length),
        p: ([$D.pending[]? | select(.account == $a)] | length), e: ([$D.errors[]? | select(.account == $a)] | length)} ]) as $AT
| ($R | group_by(.engine) | map({e: .[0].engine, n: length, g: ([.[] | select(.type == "global")] | length), c: ([.[] | select(.type == "cluster")] | length),
        i: ([.[] | select(.type != "global" and .type != "cluster")] | length), v: ([.[].version] | unique | join(", "))})
   | sort_by(-.n, .e)) as $EN
| .pending as $P
| (.insights.findings // []) as $F
| {High: ([$F[] | select(.sev == "High")] | length), Medium: ([$F[] | select(.sev == "Medium")] | length), Low: ([$F[] | select(.sev == "Low")] | length)} as $sev
| ($F | group_by([.sev, .label]) | map({sev: .[0].sev, label: .[0].label, n: ([.[].res_id] | unique | length)})
   | sort_by((if .sev == "High" then 0 elif .sev == "Medium" then 1 else 2 end), -.n, .label) | .[0:8]) as $TOP
| (.errors // []) as $ERR
| "\(.meta.script // "rds_inventory_explorer.sh") v\(.meta.version)" as $toolname
| (if $mode == "html" then
  def TH: "border:1px solid #d0d5dd;background:#f2f4f7;padding:8px 10px;font-size:11px;text-transform:uppercase;letter-spacing:.03em;color:#475467;";
  def TD: "border:1px solid #d0d5dd;padding:8px 10px;font-size:13px;line-height:1.4;vertical-align:top;";
  def th($cols): "<thead><tr>" + ([$cols[] | "<th align=\"\(.[1])\" style=\"\(TH)\">\(.[0] | @html)</th>"] | join("")) + "</tr></thead>";
  def td($v): "<td align=\"left\" style=\"\(TD)\">\($v | tostring | @html)</td>";
  def tdr($v): "<td align=\"right\" style=\"\(TD)\">\($v | tostring | @html)</td>";
  def tdh($v): "<td align=\"left\" style=\"\(TD)\">\($v)</td>";
  def table($cols; $rows): "<table width=\"100%\" cellspacing=\"0\" cellpadding=\"0\" style=\"border-collapse:collapse;width:100%;\">\n\(th($cols))\n<tbody>\n" + ([$rows[] | "<tr>" + join("") + "</tr>"] | join("\n")) + "\n</tbody></table>";
  def section($t; $tbl): "<tr><td style=\"padding:8px 20px 4px;font-size:14px;font-weight:700;\">\($t | @html)</td></tr>\n<tr><td style=\"padding:0 20px 16px;\">\n\($tbl)\n</td></tr>\n\n";
  def tile($k; $v; $col; $style): "<td style=\"\($style)\"><div style=\"font-size:11px;color:#667085;\">\($k)</div><div style=\"font-size:18px;font-weight:700;color:\($col);\">\($v)</div></td>";
  ([ $AT[] | [tdh(acct_html($n; .a)), tdh([.regs[] | @html] | join("<br>")), tdr(.vals), tdr(.c), tdr(.i), tdr(.m), tdr(.p), tdr(.e)] ]
   + [[ "<td colspan=\"2\" style=\"\(TD)font-weight:700;\">Total</td>" ]
      + ([ ([$AT[].vals] | add // 0), ([$AT[].c] | add // 0), ([$AT[].i] | add // 0), ([$AT[].m] | add // 0), ([$AT[].p] | add // 0), ([$AT[].e] | add // 0) ]
         | map("<td align=\"right\" style=\"\(TD)font-weight:700;\">\(.)</td>")) ]) as $acct_rows
  | "<!DOCTYPE html>\n<html lang=\"en\"><head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>RDS inventory explorer: \($status)</title>\n</head>\n"
  + "<body style=\"margin:0;padding:0;background:#f2f4f7;font-family:Arial,Helvetica,sans-serif;color:#1d2939;\">\n"
  + "<table role=\"presentation\" width=\"100%\" cellspacing=\"0\" cellpadding=\"0\" style=\"background:#f2f4f7;padding:0;\">\n<tr><td align=\"center\">\n"
  + "<table role=\"presentation\" width=\"760\" cellspacing=\"0\" cellpadding=\"0\" style=\"width:760px;max-width:760px;background:#ffffff;border:1px solid #d0d5dd;\">\n"
  + "<tr><td style=\"padding:16px 20px;background:\($hbg);color:#ffffff;\">\n<div style=\"font-size:11px;letter-spacing:.04em;text-transform:uppercase;opacity:.9;\">RDS inventory explorer</div>\n"
  + "<div style=\"font-size:20px;font-weight:700;margin-top:4px;\">\($status)</div>\n<div style=\"font-size:13px;margin-top:4px;\">\($sub | @html)</div>\n</td></tr>\n"
  + "<tr><td style=\"padding:16px 20px 8px;font-size:14px;line-height:1.5;\">\n<div style=\"margin-bottom:10px;\"><b>Accounts:</b> \([$accts[] | lab($n; .)] | join(", ") | @html)</div>\n"
  + "<table role=\"presentation\" cellspacing=\"0\" cellpadding=\"0\" style=\"border-collapse:collapse;\">\n<tr>\n"
  + tile("Accounts"; $c.accounts; "#1d2939"; "padding:8px 14px 8px 0;border-right:1px solid #e4e7ec;")
  + tile("Global clusters"; $c.global_clusters; "#1d2939"; "padding:8px 14px 8px 14px;border-right:1px solid #e4e7ec;")
  + tile("Clusters"; $c.clusters; "#1d2939"; "padding:8px 14px 8px 14px;border-right:1px solid #e4e7ec;")
  + tile("Instances"; $c.instances; "#1d2939"; "padding:8px 14px 8px 14px;border-right:1px solid #e4e7ec;")
  + tile("Pending actions"; $c.pending_actions; (if $c.pending_actions > 0 then "#b54708" else "#1d2939" end); "padding:8px 14px 8px 14px;border-right:1px solid #e4e7ec;")
  + tile("Errors"; $nerr; (if $nerr > 0 then "#b3261e" else "#1d2939" end); "padding:8px 0 8px 14px;")
  + "\n</tr></table>\n"
  + "<div style=\"font-size:12px;color:#667085;margin-top:8px;\">Instances: \($c.instances) (\($c.standalone_instances) standalone, \($c.cluster_members) cluster members). Pending maintenance: \($c.pending_actions) action(s), \($c.pending_past_due) past due. Generated \(.meta.generated_utc | @html) (\(.meta.generated_local | @html)). The full interactive report (HTML) and the inventory CSV are attached.</div>\n</td></tr>\n"
  + section("By account (\($accts | length))"; table([["Account","left"],["Regions","left"],["Global","right"],["Clusters","right"],["Standalone","right"],["Members","right"],["Pending","right"],["Errors","right"]]; $acct_rows))
  + section("By engine (\($EN | length))"; table([["Engine","left"],["Global clusters","right"],["Clusters","right"],["Instances","right"],["Resources","right"],["Versions","left"]];
      [$EN[] | [td(.e), tdr(.g), tdr(.c), tdr(.i), tdr(.n), td(.v)]]))
  + (if ($P | length) > 0 then
      section("Pending maintenance (\($P | length))"; table([["Account","left"],["Resource","left"],["Action","left"],["When","left"],["Urgency","left"]];
        [$P[] | . as $p
          | (if $p.auto_applied_after then [$p.auto_applied_after, "auto-applied after"] elif $p.forced_apply then [$p.forced_apply, "forced apply"] else null end) as $w
          | ({past_due: "Past due", lt7: "Due within 7 days", lt30: "Due within 30 days", later: "Later", no_date: "No date"}[$p.urgency] // $p.urgency) as $u
          | ({past_due: "#b3261e", lt7: "#b54708", lt30: "#1d2939", later: "#1d2939", no_date: "#667085"}[$p.urgency] // "#1d2939") as $uc
          | [tdh(acct_html($n; $p.account)),
             tdh("<span style=\"font-weight:600;\">\($p.res_name | @html)</span><div style=\"font-size:11px;color:#667085;font-weight:400;white-space:nowrap;\">\($p.region | @html)</div>"),
             td($p.action),
             td(if $w then "\($w[0].local) (\($w[0].days) d) · \($w[1])" else "—" end),
             tdh("<span style=\"color:\($uc);font-weight:600;\">\($u | @html)</span>")]]))
     else "" end)
  + (if ($F | length) > 0 then
      section("Insights findings: \($F | length) (\($sev.High) high, \($sev.Medium) medium, \($sev.Low) low) - top \($TOP | length) checks";
        table([["Severity","left"],["Check","left"],["Resources","right"]];
          [$TOP[] | [tdh("<span style=\"color:\(if .sev == "High" then "#b3261e" elif .sev == "Medium" then "#b54708" else "#475467" end);font-weight:600;\">\(.sev | @html)</span>"), td(.label), tdr(.n)]]))
     else "" end)
  + (if ($ERR | length) > 0 then
      section("Errors (\($ERR | length))"; table([["Account","left"],["Region","left"],["Call","left"],["Message","left"]];
        [$ERR[] | [tdh(if .account == "-" then "profile \(.profile | @html)" else acct_html($n; .account) end), td(.region), td(.call),
                   td(.message | gsub("An error occurred "; "") | if length > 170 then .[0:167] + "..." else . end)]]))
     else "" end)
  + "<tr><td style=\"padding:12px 20px;border-top:1px solid #e4e7ec;font-size:11px;color:#667085;\">\($tool | @html)\(if $host != "" then " · \($host | @html)" else "" end)\(if $when != "" then " · \($when | @html)" else "" end)</td></tr>\n"
  + "</table>\n</td></tr></table>\n</body></html>\n"
else
  def rpad($w): tostring as $s | $s + (" " * ([$w - ($s | length), 0] | max));
  def lpad($w): tostring as $s | (" " * ([$w - ($s | length), 0] | max)) + $s;
  "RDS inventory explorer: \($status)\n\($sub)\n\n"
  + "Accounts: \([$accts[] | lab($n; .)] | join(", "))\n"
  + "Global clusters: \($c.global_clusters)\nClusters: \($c.clusters)\nInstances: \($c.instances) (\($c.standalone_instances) standalone, \($c.cluster_members) cluster members)\n"
  + "Pending maintenance: \($c.pending_actions) action(s), \($c.pending_past_due) past due\nErrors: \($nerr)\n"
  + "Generated \(.meta.generated_utc) (\(.meta.generated_local))\n\n"
  + "By account (\($accts | length)):\n"
  + ([ $AT[] | "  \(lab($n; .a) | rpad(34)) \((.regs | join(", ")) | rpad(22)) global \(.vals)  clusters \(.c)  standalone \(.i)  members \(.m)  pending \(.p)  errors \(.e)" ] | join("\n")) + "\n\n"
  + "By engine (\($EN | length)):\n"
  + ([ $EN[] | "  \(.e | rpad(22)) resources \(.n | lpad(4))  (global \(.g), clusters \(.c), instances \(.i))  \(.v)" ] | join("\n")) + "\n\n"
  + (if ($P | length) > 0 then "Pending maintenance (\($P | length)):\n" + ([ $P[] | . as $p
        | (if $p.auto_applied_after then "\($p.auto_applied_after.local) (\($p.auto_applied_after.days) d)" elif $p.forced_apply then "\($p.forced_apply.local) (\($p.forced_apply.days) d)" else "—" end) as $w
        | "  \(lab($n; $p.account) | rpad(34)) \($p.res_name | rpad(22)) \($p.region | rpad(14)) \($p.action | rpad(26)) \($w | rpad(28)) \({past_due: "Past due", lt7: "Due within 7 days", lt30: "Due within 30 days", later: "Later", no_date: "No date"}[$p.urgency] // $p.urgency)" ] | join("\n")) + "\n\n" else "" end)
  + (if ($F | length) > 0 then "Insights findings: \($F | length) (\($sev.High) high, \($sev.Medium) medium, \($sev.Low) low) - top \($TOP | length) checks:\n"
        + ([ $TOP[] | "  \(.sev | rpad(8)) \(.label | rpad(50)) \(.n)" ] | join("\n")) + "\n\n" else "" end)
  + (if ($ERR | length) > 0 then "Errors (\($ERR | length)):\n" + ([ $ERR[] | "  \((if .account == "-" then "profile \(.profile)" else lab($n; .account) end) | rpad(34)) \(.region | rpad(14)) \(.call | rpad(48)) \(.message | sub("^An error occurred "; ""))" ] | join("\n")) + "\n\n" else "" end)
  + "\($tool)\(if $host != "" then " · \($host)" else "" end)\(if $when != "" then " · \($when)" else "" end)\n"
end)
