---
name: simplify-loop
description: >-
  Continuously simplify the codebase, one change at a time, with minimal human
  involvement: propose a simplification issue, ship it as a tested PR, polish it
  to merge-ready, merge it, then re-analyze the now-simpler code and repeat. Use
  for an autonomous cleanup run. Optionally pass a max number of iterations and/or
  an area (e.g. "5 src/ui"). Chains propose-issues -> resolve-issue (vet -> PR
  -> polish -> merge, close with a verdict, or stop on questions only a person
  can answer), in a loop. NOTE: merges to the
  default branch, compound's guard PRs included, and closes issues without
  human vetting of each idea or PR — use only where that is acceptable.
---

# Simplify loop

> The other skills named here ship in the same `dev-skills` plugin. Invoke them
> with the Skill tool by the name the session lists, `dev-skills:<name>` (e.g.
> `dev-skills:polish-pr`), or the bare name where the skills are installed
> unprefixed.

> `<default>` below is the repo's default branch, whatever its name. Resolve it
> once per run: `git ls-remote --symref origin HEAD` names it in its
> `ref: refs/heads/<default>` line (or `gh repo view --json defaultBranchRef`).

Run an autonomous simplification loop. Each pass finds **one** worthwhile
simplification, ships it through to a merged PR, then re-analyzes the updated
codebase for the next one. Sequential by design: the next proposal is made
against the code *after* the previous simplification has landed, so each pass
builds on a strictly simpler tree.

> ⚠️ This runs unattended and **merges to the default branch** and **closes
> issues** on its own, with everything `resolve-issue` warns about. No human
> vets each idea or reviews each PR before it lands. Use it only on a
> repo/branch where that is acceptable (e.g. low-stakes cleanup, or a protected
> default branch with required CI gating the merge). On a default branch that
> requires no status check, only `resolve-issue`'s own CI waits guard each
> merge, and GitHub will not stop a merge that skips them. If you want to review
> before merge, use `propose-and-ship` with kind `simplification` instead — it
> ships *to* a PR and stops.

## Arguments

`[<max-iterations>] [<area>]` — both optional.

- `<max-iterations>` — leading integer; the hard cap on proposals this run
  resolves, merged or rejected. Default **3**. This is the loop's safety stop;
  never run unbounded. Rejections count too: a rejection can still merge a
  comment-only PR, and the cap is there to bound unattended merges.
- `<area>` — remaining words narrow the focus (a module, path, or layer), passed
  straight through to `propose-issues` (e.g. `src/ui`, `api/billing`).

## Each iteration

Run these stages in order. Capture the issue and PR numbers as you go.

1. **Sync.** First check that local `<default>` holds no unpushed commits:

   ```bash
   git fetch origin --quiet
   git show-ref --verify --quiet 'refs/heads/<default>' && git rev-list --count 'refs/remotes/origin/<default>..refs/heads/<default>'
   ```

   With no local `<default>` (`git show-ref` exits 1 and prints no count),
   nothing is unpushed: continue. A count above 0 — the proposal would be made
   against commits that never landed, and the sync would fail after the first
   merge — or a fetch or a count that fails: **stop the loop** before
   proposing anything, leave the checkout as it is, and report the count or
   the failure.

   Then make sure local `<default>` is current so the analysis sees the latest
   merged state:

   ```bash
   git checkout <default> && git pull --ff-only
   ```

2. **Propose.** Run the **propose-issues** skill with kind `simplification` and
   the area. It studies the current code and files one sharp issue.
   - If it files nothing: **stop the loop**. Report and exit. When it named no
     settling issues, the codebase is clean for now. Otherwise what is left is
     already proposed or turned down: say so, and list the open ones as work
     `resolve-issue` or `resolve-issues` can pick up.
   - Otherwise capture the issue number, and read the labels of the issue it
     filed, with a REST call that works wherever `gh` does:

     ```bash
     gh api 'repos/{owner}/{repo}/issues/<N>' --jq '.labels[].name'
     ```

   - If they include `removal-proposal`, it proposed deleting a whole feature
     instead of simplifying one: **stop the loop** and leave the issue open
     for a human. The loop never deletes a feature on its own. Labels that
     cannot be read stop the loop the same way.

3. **Resolve.** Run the **resolve-issue** skill on that issue number, followed
   by `unattended`. It vets
   the issue, implements it as a PR, polishes it and merges it — or closes it
   with a verdict, or leaves it open with its questions posted. Everything about building, polishing and merging lives
   there; react only to the outcome its report opens with:
   - **`merged`** or **`rejected`** — continue to stage 4.
   - **Anything else — stop the loop** and report what it left open; never
     pile more autonomous merges on top of it. (`split` means a sharp proposal
     came out vague. On `needs-answer`, report the question comment's URL: the
     proposal needs a person's answer before it can ship.)

4. **Loop.** Increment the resolved-count. If it is below `<max-iterations>`, go
   back to stage 1 and analyze the freshly-merged tree for the next
   simplification.

## Report

Summarize the whole run: each iteration's issue and outcome with URLs — merged
PR, or closed with a verdict (plus any comment-only PR it merged) — how many
simplifications landed and how many proposals were rejected, the stage whose
rule ended the loop (e.g. stage 1: unpushed commits on local `<default>`;
stage 2: `propose-issues` filed nothing, or filed a
removal proposal; stage 3:
`resolve-issue` ended neither `merged` nor `rejected`; stage 4: cap reached),
and anything left open (a removal proposal, a PR that stalled in polish, a
blocked merge, sub-issues from a split, a proposal waiting on an answer with
its question comment's URL). After the per-iteration lines, list every guard PR
`compound` opened during the run with its state: merged, or left open and why
(or say none did), then each **Plugin
suggestions** entry `resolve-issue` reported, verbatim: in a consuming
repo these are the only way a flaw in these skills reaches a human. End on
`<default>`, synced to the last merge, unless stage 1 stopped the loop.

## Tip

For a hands-off long run you can wrap a single invocation with the built-in
`/loop`, but the loop above is self-contained — one invocation already iterates
until one of stages 1–4 ends it.
