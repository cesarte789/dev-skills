---
name: propose-and-ship
description: >-
  Go from nothing to a merge-ready PR: propose a new issue, implement it as a
  tested PR, then review-and-fix until clean. Use to autonomously explore and ship
  an improvement. Pass the kind ("feature", "simplification", "removal",
  "architecture", or "bug", optionally with an area). Chains propose-issues ->
  generate-pr-from-issue -> polish-pr. NOTE: Claude chooses what to build with
  no human vetting of the idea — best for low-stakes / exploratory work.
---

# Propose and ship

> The other skills named here ship in the same `dev-skills` plugin. Invoke them
> with the Skill tool by the name the session lists, `dev-skills:<name>` (e.g.
> `dev-skills:polish-pr`), or the bare name where the skills are installed
> unprefixed.

End-to-end pipeline that invents an improvement and ships it. Each stage is an
existing skill — invoke them in order and stop early if a stage says to.

> ⚠️ This runs unattended from idea to PR. No one reviews *what* gets built before
> it's implemented. Use it where a speculative PR is welcome (you'll still review
> the PR before merge). For anything you care about scoping yourself, write the
> issue and use `resolve-issue` instead — note that one also merges the PR once it
> polishes clean.

## Stage 1 — Propose

Run the **propose-issues** skill with the requested kind and area.

- If it files an issue: capture the issue number and continue.
- If it files nothing: **stop** and report that there's nothing new to build.
  Pass on any settling issues it named; an open one is still work, for
  `resolve-issue` rather than a fresh proposal.
- Either way, keep any **Withheld defects** section its report carries (a `bug`
  run can describe a defect it did not file because an outside party could
  exploit it now) for this run's report. Never put that text in an issue, a
  comment, a commit or a PR.

## Stage 2 — Generate the PR

Run the **generate-pr-from-issue** skill on the issue from Stage 1.

- If it opens a PR: capture the PR number and continue.
- If it determines no code change is warranted: **stop** and report.
- Any other ending — a `generate-pr-from-issue stopped: …` line, a
  clarification request, an `issue comment not posted: …` line, or no PR for
  any other reason: **stop** and report why, with the issue left open.

## Stage 3 — Polish to merge-ready

Run the **polish-pr** skill on the PR from Stage 2 (review → fix → verify loop
until clean, or until it stops without a clean result, e.g. its cap, a
steering abort, or a review failure).

## Report

Summarize the run: the proposed issue, the PR URL, polish iterations, final
test/build status, and anything left open. Repeat the **Withheld defects**
section kept in Stage 1, if any. Make clear the PR still needs your
review before merge — this skill ships *to* a PR, not past it.
