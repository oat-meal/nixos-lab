"""kernel-fix-watch: alert when an upstream kernel fix we are waiting on ships.

Each watch names a longterm series and the patch subject of the fix. Daily, this
reads kernel.org's releases.json for the series' latest version, fetches the
ChangeLog of every release newer than the watch's baseline that has not been
scanned yet, and greps it:

  * `patterns` (exact patch subjects, case-insensitive substring) -> RESOLVED alert,
    once per watch, naming the release that carries the fix.
  * `candidate_patterns` (regexes) -> CANDIDATE alert, once per distinct matching
    line. Catches the fix landing under a reworded subject, or a related fix.

Deterministic on purpose: no LLM in the loop, the alert text is the matched line.
Watches live in watches.json beside this file; each carries the toggle it lets us
remove and the removal criterion, so the alert says exactly what to do next.

Env: WATCHES (path), STATE_DIR, NTFY_URL (empty = report only).
Exit 1 on fetch failure, so a broken watch shows up as a failed unit.
"""
import json
import os
import re
import sys
import urllib.request
from pathlib import Path

WATCHES = Path(os.environ.get("WATCHES", Path(__file__).with_name("watches.json")))
STATE_DIR = Path(os.environ.get("STATE_DIR", "/var/lib/kernel-fix-watch"))
NTFY = os.environ.get("NTFY_URL", "")
RELEASES = "https://www.kernel.org/releases.json"
CHANGELOG = "https://cdn.kernel.org/pub/linux/kernel/v{major}.x/ChangeLog-{version}"


def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": "kernel-fix-watch (nixos-lab)"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.read().decode("utf-8", errors="replace")


def ntfy(title, body, priority="default", tags="penguin"):
    if not NTFY:
        return
    req = urllib.request.Request(NTFY, data=body.encode(),
                                 headers={"Title": title, "Priority": priority, "Tags": tags})
    urllib.request.urlopen(req, timeout=10)


def latest_in_series(releases, series):
    """Newest released version in `series` (e.g. "6.18" -> "6.18.71"), or None."""
    for r in releases["releases"]:
        v = r["version"]
        if v == series or v.startswith(series + "."):
            return v
    return None


def patch_level(version):
    parts = version.split(".")
    return int(parts[2]) if len(parts) > 2 else 0


def subjects(changelog):
    """Commit subject lines: the first indented line after each commit header."""
    out, want = [], False
    for line in changelog.splitlines():
        if line.startswith("commit "):
            want = True
        elif want and line.startswith("    ") and line.strip():
            out.append(line.strip())
            want = False
    return out


def main():
    watches = json.loads(WATCHES.read_text())
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    state_file = STATE_DIR / "state.json"
    state = json.loads(state_file.read_text()) if state_file.exists() else {}
    releases = json.loads(fetch(RELEASES))
    report = ["# kernel-fix-watch", ""]

    for w in watches:
        ws = state.setdefault(w["id"], {"scanned": [], "resolved": None, "candidates": []})
        latest = latest_in_series(releases, w["series"])
        if latest is None:
            report.append(f"## {w['id']}: series {w['series']} no longer listed on kernel.org (EOL?)")
            continue
        major = w["series"].split(".")[0]
        for level in range(patch_level(w["baseline"]) + 1, patch_level(latest) + 1):
            version = f"{w['series']}.{level}"
            if version in ws["scanned"]:
                continue
            subs = subjects(fetch(CHANGELOG.format(major=major, version=version)))
            for s in subs:
                if ws["resolved"] is None and any(p.lower() in s.lower() for p in w["patterns"]):
                    ws["resolved"] = {"version": version, "subject": s}
                    ntfy(f"Kernel fix shipped: {w['id']}",
                         f"{s}\nin Linux {version}.\n\nNext: {w['removal']}",
                         priority="high", tags="white_check_mark,penguin")
                elif s not in ws["candidates"] and any(re.search(p, s, re.I) for p in w["candidate_patterns"]):
                    ws["candidates"].append(s)
                    ntfy(f"Kernel fix candidate: {w['id']}",
                         f"{s}\nin Linux {version}. Check whether it resolves: {w['summary']}")
            ws["scanned"].append(version)
            state_file.write_text(json.dumps(state, indent=2))   # progress survives a later fetch failure

        report.append(f"## {w['id']}")
        report.append(f"- {w['summary']}")
        report.append(f"- series {w['series']}: baseline {w['baseline']}, latest {latest}, scanned {len(ws['scanned'])}")
        if ws["resolved"]:
            report.append(f"- RESOLVED in {ws['resolved']['version']}: {ws['resolved']['subject']}")
            report.append(f"- next: {w['removal']}")
        else:
            report.append("- not shipped yet")
        report += [f"- candidate: {c}" for c in ws["candidates"]]
        report.append("")

    state_file.write_text(json.dumps(state, indent=2))
    (STATE_DIR / "latest.md").write_text("\n".join(report))
    print("\n".join(report))


if __name__ == "__main__":
    try:
        main()
    except Exception as e:  # noqa: BLE001 - surface as a failed unit, with the reason in the journal
        print(f"kernel-fix-watch: {e!r}", file=sys.stderr)
        sys.exit(1)
