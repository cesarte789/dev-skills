#!/usr/bin/env python3
"""Print the job summary of .github/workflows/evals.yml as markdown.

Usage: eval-summary.py <result.json> <runner exit code> <case glob>

The exit code is the runner's, `stopped` when the eval step started but was
killed before it ended (cancelled, or the job timed out), or empty when the eval
step never ran.

Reads the document `claude plugin eval --json` writes (schemaVersion 1) and
prints one row per case: its score (the mean run score --threshold is compared
against) and the runs that reached the threshold out of the runs made. The
documented fields are cases[].name, cases[].aggregates.score and, per run in
cases[].arms.with[], `aborted` (the run scores 0). A run's own score has no
documented field: it is read from the run's `score` or `aggregates.score`
field if it has one, else computed as the documented weighted fraction of its
graders that passed (each grader's `passed`, skipping those with `scored:
false`). A run with none of these shows `?` for the runs passed rather than a
guess. Unknown fields are ignored, as the format asks.

Exits 1 when no case matched the glob, or when the runner exited 0 although the
result is partial, nothing was evaluated (no case ran, or no readable result), or
a case has no finite aggregate score or one below the threshold, so the job can
never pass on an empty, partial or failing run; any other failure is already the
eval step's own.
"""
import json
import math
import re
import sys

REASONS = {
    "cost_ceiling": "the --max-cost-usd ceiling was hit before every run started",
    "interrupted": "the run was interrupted",
    "auth_failed": "the API key was rejected",
}
STOPPED = "the eval step was stopped before it ended (cancelled, or the job timed out)"
SIGNALS = {
    2: "the cost ceiling was hit or the API key was rejected (exit 2)",
    130: "the runner was interrupted (exit 130)",
    143: "the runner was terminated (exit 143), e.g. by the job timeout",
}


def number(value):
    """The value when it is a finite number, else None: json.load accepts NaN and Infinity."""
    if isinstance(value, float):
        return value if math.isfinite(value) else None
    return value if isinstance(value, int) and not isinstance(value, bool) else None


def graded(run):
    """The weighted fraction of the run's scored graders that passed, or None."""
    for value in run.values():
        if not (isinstance(value, list) and value):
            continue
        if not all(isinstance(g, dict) and isinstance(g.get("passed"), bool) for g in value):
            continue
        total = passed = 0.0
        for grader in value:
            if grader.get("scored") is False:
                continue
            weight = number(grader.get("weight"))
            weight = 1.0 if weight is None else weight
            total += weight
            passed += weight if grader["passed"] else 0.0
        return passed / total if total > 0 else None
    return None


def run_score(run):
    if not isinstance(run, dict):
        return None
    if run.get("aborted"):
        return 0.0
    score = number(run.get("score"))
    if score is None and isinstance(run.get("aggregates"), dict):
        score = number(run["aggregates"].get("score"))
    return graded(run) if score is None else score


def score_cell(score, threshold):
    """Two decimals, or every digit when rounding would show it on the other side of the threshold."""
    if score is None:
        return "?"
    text = f"{score:.2f}"
    return text if (float(text) >= threshold) == (score >= threshold) else str(score)


def cell(text):
    return str(text).replace("|", "\\|").replace("\n", " ")


def code_span(text):
    text = str(text).replace("\n", " ")
    ticks = "`" * (max((len(run) for run in re.findall("`+", text)), default=0) + 1)
    return f"{ticks} {text} {ticks}"


def early(doc, code):
    return bool(doc.get("partial")) or code == "stopped" or code in SIGNALS


def stop_line(doc, code, below):
    if doc.get("partial"):
        reason = doc.get("partialReason")
        return f"Stopped early: {REASONS.get(reason, cell(reason or 'no reason given'))}."
    if code == "stopped":
        return f"Stopped early: {STOPPED}."
    if code in SIGNALS:
        return f"Stopped early: {SIGNALS[code]}."
    if code == 1 and not below:
        return ("The runner exited with code 1, though no case scored below the threshold: a case file "
                "failed to load, a run could not start, or a run ended on an API error. The eval step's "
                "log says which.")
    if code == 0 and below:
        return ("The runner exited with code 0, though a case above has no usable score or scored below the "
                "threshold, so this summary fails the job.")
    if isinstance(code, int) and code not in (0, 1):
        return f"The runner exited with code {code}."
    return None


def summary(doc, code, glob):
    lines = ["## Evals", ""]
    threshold = number((doc.get("suite") or {}).get("threshold"))
    threshold = 1.0 if threshold is None else threshold
    cases = doc.get("cases") if isinstance(doc.get("cases"), list) else []
    if not cases:
        if early(doc, code) or (isinstance(code, int) and code not in (0, 1)):
            lines.append(f"{stop_line(doc, code, False)} No case finished, so nothing was evaluated.")
            return lines, 1 if code == 0 else 0
        lines.append(f"No case ran under `--case` {code_span(glob)}: no case matched the glob, or each one "
                     "that did failed to load. The eval step's log says which.")
        return lines, 1
    lines += [f"Threshold {threshold:g}.", "", "| Case | Score | Runs passed |", "| --- | --- | --- |"]
    below = False
    for case in cases:
        case = case if isinstance(case, dict) else {}
        aggregates = case.get("aggregates")
        score = number(aggregates.get("score")) if isinstance(aggregates, dict) else None
        below = below or score is None or score < threshold
        runs = ((case.get("arms") or {}).get("with")) or []
        runs = runs if isinstance(runs, list) else []
        scores = [run_score(run) for run in runs]
        if runs and None not in scores:
            passed = f"{sum(s >= threshold for s in scores)}/{len(runs)}"
        else:
            passed = f"?/{len(runs)}" if runs else "?"
        lines.append(f"| {cell(case.get('name', '?'))} | {score_cell(score, threshold)} | {passed} |")
    stopped = stop_line(doc, code, below)
    if stopped:
        lines += ["", stopped + (" The scores above are partial." if early(doc, code) else "")]
    return lines, 1 if code == 0 and (below or early(doc, code)) else 0


def main():
    path, raw, glob = sys.argv[1], sys.argv[2], sys.argv[3]
    try:
        code = int(raw)
    except ValueError:
        code = "stopped" if raw == "stopped" else None  # None: the eval step never ran
    try:
        with open(path, encoding="utf-8") as f:
            doc = json.load(f)
        if not isinstance(doc, dict):
            raise ValueError("not a JSON object")
    except (OSError, ValueError) as e:
        print("## Evals\n")
        if code is None:
            print("No result: the eval step did not run.")
        elif code == "stopped":
            print(f"No result: {STOPPED}.")
        else:
            print(f"No readable result: the runner exited with code {code} ({cell(e)}).")
        return 1 if code == 0 else 0
    lines, status = summary(doc, code, glob)
    print("\n".join(lines))
    return status


if __name__ == "__main__":
    sys.exit(main())
