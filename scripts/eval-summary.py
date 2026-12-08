#!/usr/bin/env python3
"""Print the job summary of .github/workflows/evals.yml as markdown.

Usage: eval-summary.py <result.json> <runner exit code> <case glob>

Reads the document `claude plugin eval --json` writes (schemaVersion 1) and
prints one row per case: its score (the mean run score --threshold is compared
against) and the runs that reached the threshold out of the runs made. The
documented fields are cases[].name and cases[].aggregates.score; a run's own
score is not documented, so a case whose runs carry no readable score shows
`?` for the runs passed rather than a guess. Unknown fields are ignored, as the
format asks.

Exits 1 when the run checked nothing (no case matched the glob) or ended 0
without a readable result, so the job can never pass on an empty run; any other
failure is already the eval step's own.
"""
import json
import sys

REASONS = {
    "cost_ceiling": "the --max-cost-usd ceiling was hit before every run started",
    "interrupted": "the run was interrupted",
    "auth_failed": "the API key was rejected",
}


def number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def run_score(run):
    if not isinstance(run, dict):
        return None
    score = number(run.get("score"))
    if score is None and isinstance(run.get("aggregates"), dict):
        score = number(run["aggregates"].get("score"))
    return score


def cell(text):
    return str(text).replace("|", "\\|").replace("\n", " ")


def summary(doc, code, glob):
    lines = ["## Evals", ""]
    threshold = number((doc.get("suite") or {}).get("threshold"))
    threshold = 1.0 if threshold is None else threshold
    cases = doc.get("cases") if isinstance(doc.get("cases"), list) else []
    if not cases:
        lines.append(f"No case matched `--case {cell(glob)}`: nothing was evaluated.")
        return lines, 1
    lines += [f"Threshold {threshold:g}.", "", "| Case | Score | Runs passed |", "| --- | --- | --- |"]
    for case in cases:
        case = case if isinstance(case, dict) else {}
        score = number((case.get("aggregates") or {}).get("score"))
        runs = ((case.get("arms") or {}).get("with")) or []
        runs = runs if isinstance(runs, list) else []
        scores = [run_score(run) for run in runs]
        if runs and None not in scores:
            passed = f"{sum(s >= threshold for s in scores)}/{len(runs)}"
        else:
            passed = f"?/{len(runs)}" if runs else "?"
        lines.append(f"| {cell(case.get('name', '?'))} | {'?' if score is None else f'{score:.2f}'} | {passed} |")
    if doc.get("partial"):
        reason = doc.get("partialReason")
        lines += ["", f"Stopped early: {REASONS.get(reason, cell(reason or 'no reason given'))}. The scores above are partial."]
    elif code not in (0, 1):
        lines += ["", f"The runner exited with code {code}."]
    return lines, 0


def main():
    path, glob = sys.argv[1], sys.argv[3]
    try:
        code = int(sys.argv[2])
    except ValueError:
        code = None  # the eval step never ran, e.g. a setup step failed first
    try:
        with open(path, encoding="utf-8") as f:
            doc = json.load(f)
        if not isinstance(doc, dict):
            raise ValueError("not a JSON object")
    except (OSError, ValueError) as e:
        print("## Evals\n")
        if code is None:
            print("No result: the eval step did not run.")
        else:
            print(f"No readable result: the runner exited with code {code} ({cell(e)}).")
        return 1 if code == 0 else 0
    lines, status = summary(doc, code, glob)
    print("\n".join(lines))
    return status


if __name__ == "__main__":
    sys.exit(main())
