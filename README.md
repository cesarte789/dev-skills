# dev-skills

Claude Code skills that automate the issue → PR → review → merge loop, plus one output style, packaged as a plugin so every repo uses the same copy instead of drifting forks.

## Install in a repo

Commit this to the consuming repo's `.claude/settings.json`, so every local session opened on that repo offers the plugin (cloud sessions on `claude.ai/code` ignore it; see [Staying current](#staying-current)):

```json
{
  "extraKnownMarketplaces": {
    "dev-skills": {
      "source": { "source": "github", "repo": "cesarte789/dev-skills" },
      "autoUpdate": true
    }
  },
  "enabledPlugins": {
    "dev-skills@dev-skills": true
  }
}
```

Or install it for yourself from any terminal:

```bash
claude plugin marketplace add cesarte789/dev-skills
claude plugin install dev-skills@dev-skills
```

Skills are namespaced by the plugin: `/dev-skills:resolve-issue 42`.

### Staying current

Sessions load the plugin from a local cache, and auto-update is off by default for third-party marketplaces, so a new version only arrives when something refreshes that cache. `"autoUpdate": true` above does it for local sessions: once per session it refreshes the marketplace in the background, and the new version loads on the next launch (or after `/reload-plugins`).

Cloud sessions (`claude.ai/code`) skip the marketplaces and plugins a repo's `.claude/settings.json` declares, and each one starts on a fresh machine, so install the plugin from the cloud environment's **setup script**, which runs before Claude Code launches:

```bash
{
  claude plugin marketplace add cesarte789/dev-skills
  claude plugin install dev-skills@dev-skills
  claude plugin marketplace update dev-skills && claude plugin update dev-skills@dev-skills
} || true  # a failed fetch must not stop the session from starting
```

The environment caches what the setup script produced and reuses it for about seven days, so cloud sessions keep that version until the cache is rebuilt. Editing the setup script rebuilds it, so to pick up a release sooner, change the script (even a comment).

To update a local install by hand: `claude plugin marketplace update dev-skills`, then `claude plugin update dev-skills@dev-skills`.

## Building blocks

| Skill | Invoke | What it does |
|---|---|---|
| `propose-issues` | `/dev-skills:propose-issues feature\|simplification\|removal\|architecture\|bug [area]` | Analyze the code and file one well-scoped GitHub issue. `removal` ranks what the project ships by how much each feature earns its keep and proposes deleting the weakest, blast radius included. `bug` files one defect in the existing code, only with a reproduction or the quoted lines as evidence; one an outside party could exploit now goes in its report instead of an issue. |
| `generate-pr-from-issue` | `/dev-skills:generate-pr-from-issue <N>` | Implement issue N end-to-end as a tested draft PR, for `polish-pr` to mark ready. |
| `incorporate-pr-feedback` | `/dev-skills:incorporate-pr-feedback [<N>]` | Apply review comments and reply to the threads. |
| `shape-issue` | `/dev-skills:shape-issue [idea]` | Talk your own idea through and file it as an issue, asking you every point a fresh reader of the draft would have to guess. Attended; never implements. |
| `rewrite-issue` | `/dev-skills:rewrite-issue <N>` | Clarify a vague issue, or split an epic into sub-tasks. |
| `evaluate-issue` | `/dev-skills:evaluate-issue <N>` | Judge whether an issue is worth building, weighing the idea against the permanent cost it adds. Comments a build / narrow / decline verdict and changes nothing else. |
| `polish-pr` | `/dev-skills:polish-pr [<N>] [merge]` | Review → fix → verify loop until merge-ready; marks a draft PR ready once review is clean and posts an approving comment when CI is green. With `merge`, it then merges exactly the head it reviewed, and reports `merged` only once GitHub shows the PR merged at that head; a merge queue still holding it ends the run stopped (⚠️ unattended: it reviews in its thorough mode, since no human reads the PR first). |
| `review-diff` | `/dev-skills:review-diff [<N>]` | Read-only review of a PR or the local diff: fresh reviewer subagents report verified findings and nothing gets fixed. |
| `update-readme` | `/dev-skills:update-readme [area]` | Bring the README, feature docs and ARCHITECTURE back in sync with the code, and trim the README to its core. Opens a draft PR, runs `polish-pr` on it and merges it once polish ends clean. On a feature branch whose work changed behavior, it updates the docs there instead and merges nothing. ⚠️ Merges to the default branch unattended. |
| `compound` | `/dev-skills:compound [<N> \| recent [<count>]]` | Turn what review and CI caught on a merged PR, or across recent merged PRs, into a lint rule, test or instructions-file line (`CLAUDE.md`, `AGENTS.md` or `GEMINI.md`; in the PR description when the repo has none), as one PR in the current repo. When the only guards are rules for a repo with no instructions file, it opens no PR and gives them in its report. Runs `polish-pr` on its PR and merges it once polish ends clean, then repeats on that merged PR while polish keeps fixing findings, up to 3 PRs. Never writes anywhere else. ⚠️ Merges to the default branch unattended. |

## Orchestrators

| Skill | Invoke | Pipeline | Notes |
|---|---|---|---|
| `propose-and-ship` | `/dev-skills:propose-and-ship <kind> [area]` | propose-issues → generate-pr-from-issue → polish-pr | Nothing → merge-ready PR. ⚠️ Nobody vets the idea; you still review the PR before merge. |
| `resolve-issue` | `/dev-skills:resolve-issue <N> [unattended]` | vet (a fresh reader of the issue checks it is actionable) → rewrite-issue (if that reader had to guess) → settle open questions (if a guess survives) → evaluate-issue (if it grows the system) → generate-pr-from-issue → polish-pr → merge → compound (if polish fixed anything) | Any issue → a merged PR, or the issue closed as not planned with a verdict. An issue that clarifying turns into an epic is split into sub-issues instead. A question only the author can answer never closes the issue: a recommendation the code, the repo's conventions or the issue's stated goal force is applied, otherwise you are asked; a question you decline, or every unsettled one with `unattended` (which the orchestrators pass), is posted on the issue and the issue labelled `needs-answer`. Any other ending stops the run and reports what it left open. A durable rejection also lands a comment-only PR recording the decision in the code, merged only on green CI and once GitHub shows it merged, else the run stops. Guard PRs from `compound` merge unattended too; when one's polish does not end merged, `compound` reports why. ⚠️ Merges to the default branch, rewrites and closes issues unattended. |
| `resolve-issues` | `/dev-skills:resolve-issues [<max-issues>]` | resolve-issue × each open issue | Clears the backlog oldest first. Where nested subagents work, issues that touch unrelated code run in parallel lanes (one worktree each) and every PR merges through one serial queue; elsewhere it runs one issue at a time, re-syncing the default branch between issues. Skips epics, claimed, held, `needs-answer` and `removal-proposal` issues. Default cap 5. ⚠️ Merges to the default branch and closes issues unattended. |
| `simplify-loop` | `/dev-skills:simplify-loop [<max-iterations>] [area]` | (propose-issues `simplification` → resolve-issue) × N | One simplification per pass, re-analyzing the merged tree each time. Default cap 3, rejected proposals included. ⚠️ Merges to the default branch and closes issues unattended. |

## Output styles

`concise` is an [output style](https://code.claude.com/docs/en/output-styles), not a skill: it makes every reply short and easy to understand (next action first, numbered steps, plain words, short active sentences, no tangents), and leaves code, commands and paths unchanged. Turn it on for a repo by adding `"outputStyle": "dev-skills:concise"` to the `.claude/settings.json` above, or for yourself under `/config` → Output style.

## Platform overrides

`review-diff`, `evaluate-issue`, `polish-pr` and `generate-pr-from-issue` keep every platform command in an **Operations** section. To run them somewhere other than GitHub, git and Claude Code, put a skill named `dev-skills-ops` that defines any of these operations by name in your personal skills directory: `~/.claude/skills/dev-skills-ops/`, or `$CLAUDE_CONFIG_DIR/skills/dev-skills-ops/` when that variable holds an absolute path (a relative one disables overrides). Copy it there rather than linking it from a repo these skills work on: an override whose real path lies inside the repo being worked on is refused, since a PR could rewrite it, and so is any `dev-skills-ops` from a repo, a subdirectory or a plugin. They use its entries in place of their own and keep their own for the rest. No adapter ships here.

Each of those skills' `## Operations` section is the reference for writing an override: it lists the operations by name, and says which references an entry may defer to the built-in one and where the skill stops when an operation is unavailable or the loaded skill is not the personal one.

## What the consuming repo must provide

- Anything that must be regenerated alongside a change (generated types, schema snapshots) and the command that does it.
- Where docs live and which doc owns which fact, if there is more than a README.
- CI that runs real tests on every PR, before running any merging orchestrator or `update-readme`, ideally required on the default branch by branch protection or a ruleset. Without a required check (e.g. a private repo on GitHub Free), `resolve-issue` warns, and it and `update-readme` merge only on green CI `polish-pr` or the run has observed itself, so GitHub won't stop a merge that skips that wait. Either way neither can tell whether the checks test anything, and with no meaningful checks everything is green.
- No project skill or command named `security-review`: nothing named `security-review` or `security-review.md` under the `skills/` or `commands/` of any `.claude` directory in the repo, reached directly or through a symlink. `polish-pr` runs Claude Code's built-in `security-review` on security-sensitive diffs and stops with `polish-pr stopped: security-review is not the built-in skill` when a file in the repo can answer to that name, since a PR could rewrite it. Give such a skill or command another name.
- Optionally, CI that skips draft PRs and runs on `ready_for_review`. `generate-pr-from-issue` and `update-readme` open PRs as drafts and `polish-pr` marks them ready only once review is clean, so such CI runs once per PR rather than once per review round.
- Optionally, but it speeds things up: a `CLAUDE.md`, `AGENTS.md` or `GEMINI.md` stating the conventions and **the exact test/build commands**, including a narrow per-area command if there is one. `polish-pr` and `generate-pr-from-issue` run whatever it names. Either way, CI's pull-request workflows decide what has to pass. Without one, the skills take the commands from those workflows' test, lint and build steps, then from the project files (`pyproject.toml`, `package.json` scripts, `Makefile`…), and never create the file to get them.

## More

- Contributing (checks, versioning, evals): [`.claude/CLAUDE.md`](.claude/CLAUDE.md).
- License: MIT ([`LICENSE`](LICENSE)).
- `output-styles/concise.md` is adapted in part from [ayghri/i-have-adhd@4c76175](https://github.com/ayghri/i-have-adhd/tree/4c76175) by Ayoub Ghriss, under its MIT license (`output-styles/LICENSE`).
