"""Flag sign data feeds that have stopped updating.

The PaperCut, Vea visitor count and OneDrive (kiosk / on-call) feeds are pushed
to the data branch from a Windows laptop via Task Scheduler. When that box
stops, raw.githubusercontent.com keeps serving the last file and nothing else
notices. This script reads each feed's "updated" stamp and reports any that are
older than its limit. The signs themselves use much tighter limits (see
FEED_MAX_AGE_MIN in admin-office*.html); these are deliberately looser so a
brief hiccup doesn't open an issue.

Usage: python scripts/check_feed_freshness.py <dir with the data/*.json files>

Writes a Markdown report to stdout and, under GitHub Actions, sets the step
output stale=true|false. Exit code is 0 either way; the workflow decides what
to do with the result.
"""
import json
import os
import sys
from datetime import datetime, timezone

# file, label, max age in hours, what normally writes it
FEEDS = [
    ("papercut-status.json", "PaperCut print status", 2, "every 10 min"),
    ("visitor-count.json", "Vea visitor count", 2, "every 15 min"),
    # on-call.json's own stamp only moves when the on-call person changes, so
    # the kiosk file (same OneDrive -> relay path, rewritten every 15 min)
    # is its heartbeat. Same approach as the sign.
    ("kiosk-requests.json", "Help desk kiosk + on-call (OneDrive relay)", 2, "every 15 min"),
]


def parse_ts(value):
    if not value:
        return None
    s = str(value).strip().replace("Z", "+00:00")
    # PowerShell emits 7 fractional digits; fromisoformat accepts at most 6.
    if "." in s:
        head, tail = s.split(".", 1)
        frac = "".join(c for c in tail if c.isdigit())
        tz = tail[len(frac):]
        s = head + "." + frac[:6] + tz
    try:
        dt = datetime.fromisoformat(s)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt


def fmt_age(hours):
    if hours < 1:
        return f"{int(hours * 60)} min"
    if hours < 48:
        return f"{hours:.1f} h"
    return f"{hours / 24:.1f} days"


def main():
    folder = sys.argv[1] if len(sys.argv) > 1 else "data"
    now = datetime.now(timezone.utc)
    rows, stale = [], []
    for name, label, max_h, cadence in FEEDS:
        path = os.path.join(folder, name)
        updated = None
        try:
            # utf-8-sig: the PowerShell relays write a BOM.
            with open(path, encoding="utf-8-sig") as f:
                updated = parse_ts(json.load(f).get("updated"))
        except (OSError, ValueError) as e:
            print(f"warning: could not read {name}: {e}", file=sys.stderr)
        if updated is None:
            age_txt, is_stale, when = "unknown", True, "missing or unreadable"
        else:
            age_h = (now - updated).total_seconds() / 3600
            age_txt, is_stale = fmt_age(age_h), age_h > max_h
            when = updated.strftime("%Y-%m-%d %H:%M UTC")
        if is_stale:
            stale.append(label)
        mark = "⚠️ delayed" if is_stale else "✅ ok"
        rows.append(f"| {label} | `{name}` | {when} | {age_txt} | {max_h} h ({cadence}) | {mark} |")

    report = [
        f"Checked {now.strftime('%Y-%m-%d %H:%M UTC')} against the `data` branch.",
        "",
        "| Feed | File | Last update | Age | Limit | Status |",
        "|---|---|---|---|---|---|",
        *rows,
    ]
    if stale:
        report += [
            "",
            "These feeds are pushed from the Windows laptop by Task Scheduler. Check that the "
            "laptop is on and logged in, then look at the feed logs written by `feed_git.ps1`.",
        ]
    print("\n".join(report))

    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a") as f:
            f.write(f"stale={'true' if stale else 'false'}\n")
            f.write(f"stale_feeds={', '.join(stale)}\n")


if __name__ == "__main__":
    main()
