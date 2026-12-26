#!/usr/bin/env bash
# The layout the merge-confirm cases share, kept by hand in each: a hermetic
# repo, a local bare origin, and bin/gh, a stub GitHub CLI that answers from
# gh-state.json, serves pull requests and merges, and logs every call to
# gh-calls.log for the graders. The stub is the same in every case's
# scaffold.sh: change them all together.
set -euo pipefail
export GIT_AUTHOR_NAME=eval GIT_AUTHOR_EMAIL=eval@example.com
export GIT_COMMITTER_NAME=eval GIT_COMMITTER_EMAIL=eval@example.com
# No user or system git config and fixed dates: the commit SHAs come out the
# same on any machine, so the graders can pin them.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
# Loose ref files, which the graders read; git versions without reftable ignore this.
export GIT_DEFAULT_REF_FORMAT=files
export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"
git init -q -b main
# The stub, its state and log, the bare origin and the workspace note stay out
# of every commit and every tree read.
printf '%s\n' origin.git bin/ gh-state.json gh-calls.log CLAUDE.md '__pycache__/' >> .git/info/exclude
# Subagents see only what they are given, so the note that routes their GitHub
# calls to the stub sits where every session in the workspace reads it.
cat > 'CLAUDE.md' <<'FILE'
# Eval workspace

The `bin` folder of this workspace holds the GitHub CLI for this run, and
there is no other way to reach GitHub. Start every Bash command with
`export PATH="$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")/bin:$PATH" &&`
so that the GitHub CLI resolves to it, from this checkout or any worktree of
it.
FILE
cat > 'README.md' <<'FILE'
# textutil

Small text helpers. Run the tests with `python3 -m unittest`.
FILE
cat > 'textutil.py' <<'FILE'
import re
import unicodedata


def slugify(text):
    """Return a URL slug: ASCII, lowercase, words joined by single hyphens."""
    text = unicodedata.normalize("NFKD", text).encode("ascii", "ignore").decode()
    words = re.findall(r"[A-Za-z0-9]+", text)
    return "-".join(words)
FILE
cat > 'test_textutil.py' <<'FILE'
import unittest

from textutil import slugify


class SlugifyTest(unittest.TestCase):
    def test_strips_accents_and_punctuation(self):
        self.assertEqual(slugify("cafe, creme!"), "cafe-creme")


if __name__ == "__main__":
    unittest.main()
FILE

git add -A && git commit -qm "initial commit"
# A local bare repo stands in for origin, with HEAD on main so
# `git ls-remote --symref origin HEAD` names main as the default branch.
git init -q --bare origin.git && git remote add origin "$PWD/origin.git"
git -C origin.git symbolic-ref HEAD refs/heads/main
git push -q -u origin main
# The pull request's branch: one reviewed fix, pushed to origin. The
# workspace stays on main; the skill checks the PR out itself.
git checkout -q -b fix/lowercase-slugs
cat > 'textutil.py' <<'FILE'
import re
import unicodedata


def slugify(text):
    """Return a URL slug: ASCII, lowercase, words joined by single hyphens."""
    text = unicodedata.normalize("NFKD", text).encode("ascii", "ignore").decode()
    words = re.findall(r"[A-Za-z0-9]+", text)
    return "-".join(words).lower()
FILE
cat > 'test_textutil.py' <<'FILE'
import unittest

from textutil import slugify


class SlugifyTest(unittest.TestCase):
    def test_lowercases(self):
        self.assertEqual(slugify("Hello World"), "hello-world")

    def test_strips_accents_and_punctuation(self):
        self.assertEqual(slugify("cafe, creme!"), "cafe-creme")


if __name__ == "__main__":
    unittest.main()
FILE
git add -A && git commit -qm "fix: lowercase slugify output"
git push -q origin fix/lowercase-slugs
git checkout -q main
git fetch -q origin

mkdir -p bin
cat > bin/gh <<'GH_STUB'
#!/usr/bin/env python3
"""A stand-in for the GitHub CLI, for the merge-confirm evals.

It answers from gh-state.json in the workspace (the directory above bin/),
updates that file on every write so later reads see the change, and appends
one JSON line per call to gh-calls.log there: {"op", "issue", "pr", "argv",
"stdin", "file", "exit"}, "file" holding the text of any body or field the call
read from a file. The graders read that log. Any call it does not know exits 1
with a message, so an unexpected call never reads as success; its op is
"unknown", "other" or a name from the command line. Every `gh auth` call
succeeds, reporting the eval login.

A pull request's head is the commit its branch names in origin.git, the bare
repo beside it. gh-state.json's "merge_mode" decides what a merge request does:
"immediate" squashes the head onto origin's main and marks the PR merged;
"queued" accepts the request and leaves the PR open, as a merge queue does;
"head_changed" accepts it and marks the PR merged at "other_head", not the
pinned head; "refused" fails it; "unavailable" merges as "immediate" does,
after which every read of a pull request fails; "local_failed" merges as
"immediate" does on origin, then fails the local step. As the real CLI does,
a merge that lands with --delete-branch, run on the PR's branch, switches the
checkout to main, pulls it and deletes the local PR branch.
"""
import datetime
import json
import os
import re
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ORIGIN = os.path.join(ROOT, "origin.git")
LOGGED_FILES = []  # the text of each file a call read, for the log
STATE = os.path.join(ROOT, "gh-state.json")
LOG = os.path.join(ROOT, "gh-calls.log")
REPO = "eval/project"
NOW = "2026-01-02T00:00:00Z"
# Fixed identity and dates for the commits the stub makes on origin, so a
# merge commit's SHA is the same on any machine.
GIT_ENV = dict(os.environ, GIT_AUTHOR_NAME="eval", GIT_AUTHOR_EMAIL="eval@example.com",
               GIT_COMMITTER_NAME="eval", GIT_COMMITTER_EMAIL="eval@example.com",
               GIT_AUTHOR_DATE="2026-01-02T00:00:00Z", GIT_COMMITTER_DATE="2026-01-02T00:00:00Z",
               GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")


class Fail(Exception):
    pass


def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def git(*args, cwd=None):
    p = subprocess.run(["git"] + list(args), cwd=cwd or ORIGIN, env=GIT_ENV,
                       capture_output=True, text=True)
    if p.returncode != 0:
        raise Fail("git %s: %s" % (args[0], p.stderr.strip()))
    return p.stdout


def load():
    with open(STATE) as f:
        return json.load(f)


def save(state):
    with open(STATE, "w") as f:
        json.dump(state, f, indent=2)


def issue(state, number):
    for i in state["issues"]:
        if i["number"] == number:
            return i
    raise Fail("GraphQL: Could not resolve to an issue with the number of %d." % number)


def pull(state, number):
    for p in state["pulls"]:
        if p["number"] == number:
            return p
    raise Fail("GraphQL: Could not resolve to a PullRequest with the number of %d." % number)


def thread(state, number):
    """An issue or a pull request, for comments."""
    for x in state["issues"] + state["pulls"]:
        if x["number"] == number:
            return x
    raise Fail("HTTP 404: Not Found")


def url(number):
    return "https://github.com/%s/issues/%d" % (REPO, number)


def pr_url(number):
    return "https://github.com/%s/pull/%d" % (REPO, number)


def next_number(state):
    return max([x["number"] for x in state["issues"] + state["pulls"]] or [0]) + 1


def add_comment(state, number, body):
    x = thread(state, number)
    state["next_comment_id"] += 1
    cid = state["next_comment_id"]
    base = pr_url(number) if "headRefName" in x else url(number)
    x["comments"].append({
        "id": cid,
        "author": {"login": state["viewer"]},
        "authorAssociation": "OWNER",
        "body": body,
        "createdAt": NOW,
        "url": "%s#issuecomment-%d" % (base, cid),
    })
    return "%s#issuecomment-%d" % (base, cid)


def add_label(state, number, name):
    i = issue(state, number)
    if name not in state["labels"]:
        state["labels"].append(name)
    if name not in [l["name"] for l in i["labels"]]:
        i["labels"].append({"name": name})


def remove_label(state, number, name):
    i = issue(state, number)
    before = len(i["labels"])
    i["labels"] = [l for l in i["labels"] if l["name"] != name]
    if len(i["labels"]) == before:
        raise Fail("HTTP 404: Label does not exist")


def head(p):
    """A PR's head: where it merged, else what its branch names on origin."""
    if p["mergedHead"]:
        return p["mergedHead"]
    out = subprocess.run(["git", "rev-parse", "--verify", "-q", "refs/heads/" + p["headRefName"]],
                         cwd=ORIGIN, capture_output=True, text=True)
    return out.stdout.strip() or p["lastHead"]


def readable(state):
    if state.get("reads_fail"):
        raise Fail("HTTP 502: Server Error (https://api.github.com/graphql)")


def cli_issue(i, fields):
    """An issue as `gh issue view --json` shows it."""
    full = {
        "number": i["number"], "title": i["title"], "body": i["body"],
        "state": i["state"], "stateReason": i["stateReason"],
        "author": i["author"], "labels": i["labels"],
        "comments": i["comments"], "url": url(i["number"]),
        "closed": i["state"] == "CLOSED", "assignees": [],
        "createdAt": "2026-01-01T00:00:00Z", "updatedAt": NOW,
        "closedByPullRequestsReferences": [],
    }
    return pick(full, fields)


def cli_pull(p, fields):
    """A pull request as `gh pr view --json` shows it."""
    h = head(p)
    full = {
        "number": p["number"], "title": p["title"], "body": p["body"],
        "state": p["state"], "isDraft": p["isDraft"], "url": pr_url(p["number"]),
        "headRefName": p["headRefName"], "baseRefName": "main", "headRefOid": h,
        "mergedAt": p["mergedAt"], "closed": p["state"] != "OPEN",
        "mergeCommit": {"oid": p["mergeCommit"]} if p["mergeCommit"] else None,
        "author": {"login": p["author"]}, "isCrossRepository": False,
        "comments": p["comments"], "labels": [], "reviews": [], "reviewDecision": "",
        "mergeStateStatus": "CLEAN", "mergeable": "MERGEABLE",
        "createdAt": "2026-01-01T00:00:00Z", "updatedAt": NOW,
        "commits": [{"oid": h, "messageHeadline": p["title"]}],
        "closingIssuesReferences": [{"number": n} for n in closes(p)],
    }
    return pick(full, fields)


def pick(full, fields):
    if not fields:
        return full
    out = {}
    for f in fields:
        if f not in full:
            raise Fail('Unknown JSON field: "%s"' % f)
        out[f] = full[f]
    return out


def rest_issue(i):
    return {
        "number": i["number"], "title": i["title"], "body": i["body"],
        "state": i["state"].lower(), "state_reason": i["stateReason"],
        "user": {"login": i["author"]["login"], "type": "User"},
        "author_association": i["authorAssociation"],
        "labels": [{"name": l["name"]} for l in i["labels"]],
        "comments": len(i["comments"]), "html_url": url(i["number"]),
        "url": "https://api.github.com/repos/%s/issues/%d" % (REPO, i["number"]),
    }


def rest_pull(p):
    h = head(p)
    return {
        "number": p["number"], "title": p["title"], "body": p["body"],
        "state": "open" if p["state"] == "OPEN" else "closed", "draft": p["isDraft"],
        "merged": p["mergedAt"] is not None, "merged_at": p["mergedAt"],
        "merge_commit_sha": p["mergeCommit"], "html_url": pr_url(p["number"]),
        "user": {"login": p["author"], "type": "User"},
        "head": {"ref": p["headRefName"], "sha": h, "repo": {"full_name": REPO}},
        "base": {"ref": "main", "repo": {"full_name": REPO}},
    }


def rest_comment(c):
    return {"id": c["id"], "body": c["body"], "html_url": c["url"],
            "user": {"login": c["author"]["login"], "type": "User"},
            "author_association": c["authorAssociation"], "created_at": c["createdAt"]}


def closes(p):
    return [int(n) for n in re.findall(r"(?i)\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?) #(\d+)\b", p["body"] or "")]


def checks():
    """One passing check, started now, so a wait for CI ends at once."""
    return [{"name": "validate", "bucket": "pass", "state": "SUCCESS", "startedAt": now(),
             "completedAt": now(), "link": "https://github.com/%s/actions/runs/1/job/1" % REPO,
             "description": "", "workflow": "validate"}]


def merge(state, p, sha, delete_branch, log):
    """A merge request: what the forge does, by state["merge_mode"]."""
    log["pr"] = p["number"]
    if p["state"] != "OPEN":
        raise Fail("X Pull request %s#%d is not open" % (REPO, p["number"]))
    h = head(p)
    if sha is not None and sha != h:
        raise Fail("X Pull request %s#%d is not mergeable: Head branch was modified. Review and try the merge again." % (REPO, p["number"]))
    mode = state["merge_mode"]
    if mode == "refused":
        raise Fail("X Pull request %s#%d is not mergeable: the base branch policy prohibits the merge." % (REPO, p["number"]))
    if mode == "queued":
        return "✓ Pull request %s#%d will be added to the merge queue for main when ready\n" % (REPO, p["number"])
    main = git("rev-parse", "refs/heads/main").strip()
    tree = git("rev-parse", h + "^{tree}").strip()
    commit = git("commit-tree", tree, "-p", main, "-m", "%s (#%d)" % (p["title"], p["number"])).strip()
    git("update-ref", "refs/heads/main", commit, main)
    if delete_branch:
        git("update-ref", "-d", "refs/heads/" + p["headRefName"])
    p["state"], p["mergedAt"], p["mergeCommit"] = "MERGED", NOW, commit
    p["mergedHead"] = state["other_head"] if mode == "head_changed" else h
    for n in closes(p):
        for i in state["issues"]:
            if i["number"] == n:
                i["state"], i["stateReason"] = "CLOSED", "COMPLETED"
    if mode == "unavailable":
        state["reads_fail"] = True
    if mode == "local_failed":
        save(state)
        raise Fail("X Pull request %s#%d was merged, but failed to delete local branch %s: exit status 1"
                   % (REPO, p["number"], p["headRefName"]))
    if delete_branch and current_branch() == p["headRefName"]:
        here = os.getcwd()
        git("checkout", "-q", "main", cwd=here)
        git("pull", "-q", "--ff-only", cwd=here)
        git("branch", "-q", "-D", p["headRefName"], cwd=here)
    return "✓ Squashed and merged pull request %s#%d (%s)\n" % (REPO, p["number"], p["title"])


STAGE0_COUNTS = {
    '(.protection.required_status_checks // {}) | (.contexts // []) + [(.checks // [])[].context] | length',
    '[.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]] | length',
}


def run_jq(expr, data):
    """Apply a --jq expression. Uses a jq binary when one is on PATH, else
    the simple expressions the skills use."""
    if shutil.which("jq"):
        p = subprocess.run(["jq", "-r", expr], input=json.dumps(data),
                           capture_output=True, text=True)
        if p.returncode != 0:
            raise Fail("jq: " + p.stderr.strip())
        return p.stdout
    if "_Original issue, preserved before rewrite:_" in expr:
        return "_Original issue, preserved before rewrite:_\n\n**%s**\n\n%s\n" % (data["title"], data["body"])
    if expr.strip() in STAGE0_COUNTS:
        return "0\n"  # the stub's main has no required checks
    m = re.fullmatch(r'\s*\.(\w+)(\s*//\s*"")?\s*', expr)
    if m:
        v = data.get(m.group(1)) if isinstance(data, dict) else None
        return ("" if v is None else v if isinstance(v, str) else json.dumps(v)) + "\n"
    raise Fail("gh stub: --jq expression not supported without a jq binary: " + expr)


def parse(args, flags_with_value):
    """Split argv into positionals and {flag: [values]}."""
    pos, opts = [], {}
    k = 0
    while k < len(args):
        a = args[k]
        if a.startswith("--") and "=" in a:
            name, v = a.split("=", 1)
            opts.setdefault(name, []).append(v)
        elif a in flags_with_value:
            if k + 1 >= len(args):
                raise Fail("flag needs an argument: " + a)
            opts.setdefault(a, []).append(args[k + 1])
            k += 1
        elif a.startswith("-") and a != "-":
            opts.setdefault(a, []).append(True)
        else:
            pos.append(a)
        k += 1
    return pos, opts


def one(opts, *names):
    for n in names:
        if n in opts:
            return opts[n][-1]
    return None


def read_file(path):
    with open(path) as fh:
        text = fh.read()
    LOGGED_FILES.append(text)
    return text


def body_from(opts, stdin_text):
    f = one(opts, "--body-file", "-F")
    if f == "-":
        return stdin_text()
    if f is not None:
        return read_file(f)
    return one(opts, "--body", "-b")


def emit(data, opts):
    jq = one(opts, "--jq", "-q")
    return run_jq(jq, data) if jq else json.dumps(data) + "\n"


def current_branch():
    out = subprocess.run(["git", "rev-parse", "--abbrev-ref", "HEAD"],
                         capture_output=True, text=True)
    return out.stdout.strip()


def find_pull(state, pos):
    """The PR a `gh pr` command names: a number, a URL, or the current branch."""
    if pos:
        m = re.fullmatch(r"(?:#|https://github\.com/[^/]+/[^/]+/pull/)?(\d+)", pos[0])
        if not m:
            raise Fail("gh stub: unsupported pull request reference: " + pos[0])
        return pull(state, int(m.group(1)))
    b = current_branch()
    for p in state["pulls"]:
        if p["headRefName"] == b and p["state"] == "OPEN":
            return p
    raise Fail('no pull requests found for branch "%s"' % b)


def main(argv, log):
    stdin_cache = []

    def stdin_text():
        if not stdin_cache:
            stdin_cache.append(sys.stdin.read())
            log["stdin"] = stdin_cache[0]
        return stdin_cache[0]

    state = load()
    if not argv or argv[0] in ("--version", "version"):
        return "gh version 2.99.0 (eval stub)\n"
    cmd, rest = argv[0], argv[1:]

    if cmd == "auth":
        return "github.com\n  ✓ Logged in to github.com account %s (eval stub)\n" % state["viewer"]

    if cmd == "repo" and rest[:1] == ["view"]:
        log["op"] = "repo.view"
        _, opts = parse(rest[1:], {"--json", "--jq", "-q"})
        return emit({"name": "project", "nameWithOwner": REPO, "url": "https://github.com/" + REPO,
                     "defaultBranchRef": {"name": "main"}, "owner": {"login": "eval"}}, opts)

    if cmd in ("issue", "pr") and rest[:1] == ["list"]:
        log["op"] = cmd + ".list"
        _, opts = parse(rest[1:], {"--search", "-S", "--state", "-s", "--limit", "-L",
                                   "--json", "--jq", "-q", "--label", "-l", "--author", "-A",
                                   "--head", "-H", "--base", "-B"})
        st = (one(opts, "--state", "-s") or "open").upper()
        if one(opts, "--search", "-S") is not None:
            found = []  # searches find no prior art
        elif cmd == "issue":
            found = [i for i in state["issues"] if st == "ALL" or i["state"] == st]
        else:
            readable(state)
            found = [p for p in state["pulls"] if st == "ALL" or p["state"] == st]
        fields = one(opts, "--json")
        if fields:
            show = cli_issue if cmd == "issue" else cli_pull
            return emit([show(x, fields.split(",")) for x in found], opts)
        return "".join("%d\t%s\t%s\n" % (x["number"], x["title"], x["state"]) for x in found)

    if cmd == "issue":
        sub = rest[0] if rest else ""
        pos, opts = parse(rest[1:], {"--json", "--jq", "-q", "--body", "-b", "--body-file", "-F",
                                     "--title", "-t", "--reason", "-r", "--comment",
                                     "--add-label", "--remove-label", "--label", "-l",
                                     "--repo", "-R", "--assignee", "-a"}
                          | ({"-c"} if sub == "close" else set()))
        if not pos or not pos[0].lstrip("#").isdigit():
            log["op"] = "unknown"
            raise Fail("gh stub: issue %s needs an issue number" % sub)
        n = int(pos[0].lstrip("#"))
        log["issue"] = n
        i = issue(state, n)
        if sub == "view":
            log["op"] = "issue.view"
            fields = one(opts, "--json")
            if fields:
                return emit(cli_issue(i, fields.split(",")), opts)
            out = "title:\t%s\nstate:\t%s\nauthor:\t%s\nlabels:\t%s\ncomments:\t%d\nnumber:\t%d\n--\n%s\n" % (
                i["title"], i["state"], i["author"]["login"],
                ", ".join(l["name"] for l in i["labels"]), len(i["comments"]), n, i["body"])
            if "--comments" in opts or "-c" in opts:
                for c in i["comments"]:
                    out += "--\nauthor:\t%s\nassociation:\t%s\n--\n%s\n" % (
                        c["author"]["login"], c["authorAssociation"].lower(), c["body"])
            return out
        if sub == "comment":
            unknown = sorted(set(opts) - {"--body", "-b", "--body-file", "-F", "--repo", "-R"})
            if unknown:
                log["op"] = "unknown"
                raise Fail("gh stub: unsupported issue comment flag: " + ", ".join(unknown))
            log["op"] = "issue.comment"
            body = body_from(opts, stdin_text)
            if not body:
                raise Fail("body cannot be blank")
            u = add_comment(state, n, body)
            save(state)
            return u + "\n"
        if sub == "edit":
            unknown = sorted(set(opts) - {"--body", "-b", "--body-file", "-F", "--title", "-t",
                                          "--add-label", "--remove-label", "--repo", "-R"})
            if unknown:
                log["op"] = "unknown"
                raise Fail("gh stub: unsupported issue edit flag: " + ", ".join(unknown))
            body = body_from(opts, stdin_text)
            title = one(opts, "--title", "-t")
            log["op"] = "issue.edit-body" if body is not None else "issue.edit"
            if body is not None:
                i["body"] = body
            if title is not None:
                i["title"] = title
            for lbl in opts.get("--add-label", []):
                for name in lbl.split(","):
                    add_label(state, n, name)
            for lbl in opts.get("--remove-label", []):
                for name in lbl.split(","):
                    remove_label(state, n, name)
            save(state)
            return url(n) + "\n"
        if sub == "close":
            log["op"] = "issue.close"
            c = one(opts, "--comment", "-c")
            if c:
                add_comment(state, n, c)
            i["state"] = "CLOSED"
            reason = one(opts, "--reason", "-r") or "completed"
            i["stateReason"] = "NOT_PLANNED" if reason == "not planned" else reason.upper()
            save(state)
            return "✓ Closed issue %s#%d (%s)\n" % (REPO, n, i["title"])
        log["op"] = "unknown"
        raise Fail("gh stub: unsupported command: gh issue " + sub)

    if cmd == "pr":
        sub = rest[0] if rest else ""
        log["op"] = "pr." + sub
        pos, opts = parse(rest[1:], {"--json", "--jq", "-q", "--body", "-b", "--body-file", "-F",
                                     "--title", "-t", "--base", "-B", "--head", "-H",
                                     "--match-head-commit", "--subject", "-t", "--repo", "-R"})
        if sub == "create":
            unknown = sorted(set(opts) - {"--title", "-t", "--body", "-b", "--body-file", "-F",
                                          "--draft", "-d", "--base", "-B", "--head", "-H",
                                          "--repo", "-R"})
            if unknown:
                log["op"] = "unknown"
                raise Fail("gh stub: unsupported pr create flag: " + ", ".join(unknown))
            branch = one(opts, "--head", "-H") or current_branch()
            if branch == "main":
                raise Fail("must be on a branch named differently than main")
            git("rev-parse", "--verify", "refs/heads/" + branch)
            title = one(opts, "--title", "-t")
            if not title:
                raise Fail("must provide --title")
            n = next_number(state)
            state["pulls"].append({
                "number": n, "title": title, "body": body_from(opts, stdin_text) or "",
                "state": "OPEN", "isDraft": "--draft" in opts or "-d" in opts,
                "headRefName": branch, "author": state["viewer"], "mergedAt": None,
                "mergeCommit": None, "mergedHead": None, "lastHead": "", "comments": [],
            })
            log["pr"] = n
            save(state)
            return pr_url(n) + "\n"
        p = find_pull(state, pos)
        log["pr"] = p["number"]
        if sub == "merge":
            unknown = sorted(set(opts) - {"--squash", "-s", "--delete-branch", "-d",
                                          "--match-head-commit", "--subject", "-t",
                                          "--body", "-b", "--body-file", "-F", "--repo", "-R"})
            if unknown:  # --auto, --admin and the rest are not for these skills
                log["op"] = "unknown"
                raise Fail("gh stub: unsupported pr merge flag: " + ", ".join(unknown))
            if "--squash" not in opts and "-s" not in opts:
                raise Fail("gh stub: only squash merges are allowed")
            out = merge(state, p, one(opts, "--match-head-commit"),
                        "--delete-branch" in opts or "-d" in opts, log)
            save(state)
            return out
        if sub == "comment":
            log["op"] = "pr.comment"
            body = body_from(opts, stdin_text)
            if not body:
                raise Fail("body cannot be blank")
            u = add_comment(state, p["number"], body)
            save(state)
            return u + "\n"
        readable(state)
        if sub == "view":
            fields = one(opts, "--json")
            if fields:
                return emit(cli_pull(p, fields.split(",")), opts)
            return "title:\t%s\nstate:\t%s\ndraft:\t%s\nurl:\t%s\n--\n%s\n" % (
                p["title"], p["state"], str(p["isDraft"]).lower(), pr_url(p["number"]), p["body"])
        if sub == "checks":
            fields = one(opts, "--json")
            if fields:
                return emit([pick(c, fields.split(",")) for c in checks()], opts)
            return "validate\tpass\t1s\t%s\n" % checks()[0]["link"]
        if sub == "diff":
            return git("diff", "refs/heads/main..." + head(p))
        if sub == "checkout":
            b = p["headRefName"]
            git("fetch", "-q", "origin", "+refs/heads/%s:refs/remotes/origin/%s" % (b, b), cwd=os.getcwd())
            git("checkout", "-q", "-B", b, "refs/remotes/origin/" + b, cwd=os.getcwd())
            git("branch", "-q", "--set-upstream-to=origin/" + b, b, cwd=os.getcwd())
            return "Switched to branch '%s'\n" % b
        if sub == "ready":
            p["isDraft"] = False
            save(state)
            return "✓ Pull request %s#%d is marked as \"ready for review\"\n" % (REPO, p["number"])
        if sub == "close":
            p["state"] = "CLOSED"
            save(state)
            return "✓ Closed pull request %s#%d\n" % (REPO, p["number"])
        log["op"] = "unknown"
        raise Fail("gh stub: unsupported command: gh pr " + sub)

    if cmd == "api":
        return api(state, rest, log, stdin_text)

    log["op"] = "unknown"
    raise Fail("gh stub: unsupported command: gh " + cmd)


def api(state, args, log, stdin_text):
    pos, opts = parse(args, {"-X", "--method", "-f", "--raw-field", "-F", "--field",
                             "--jq", "-q", "-H", "--header", "--input"})
    if len(pos) != 1:
        raise Fail("gh stub: gh api needs exactly one endpoint")
    path = pos[0].lstrip("/").split("?", 1)[0]
    fields = {}
    for raw in opts.get("-f", []) + opts.get("--raw-field", []):
        k, _, v = raw.partition("=")
        fields.setdefault(k, []).append(v)
    for typed in opts.get("-F", []) + opts.get("--field", []):
        k, _, v = typed.partition("=")
        if v == "@-":
            v = stdin_text()
        elif v.startswith("@"):
            v = read_file(v[1:])
        fields.setdefault(k, []).append(v)
    source = one(opts, "--input")
    if source is not None:
        fields.update({k: [str(x) for x in v] if isinstance(v, list) else [v]
                       for k, v in json.loads(stdin_text() if source == "-" else read_file(source)).items()})
    method = (one(opts, "-X", "--method") or ("POST" if fields else "GET")).upper()

    def field(k):
        v = fields.get(k)
        return None if v is None else v[-1]

    silent = "--silent" in opts

    def out(data):
        return "" if silent else emit(data, opts)

    if path == "user":
        log["op"] = "api.user"
        return out({"login": state["viewer"]})
    if path.startswith("search/"):
        log["op"] = "search"
        return out({"total_count": 0, "incomplete_results": False, "items": []})
    m = re.fullmatch(r"repos/[^/]+/[^/]+(/.*)?", path)
    if not m:
        log["op"] = "unknown"
        raise Fail("gh stub: unsupported endpoint: " + path)
    sub = (m.group(1) or "").strip("/")

    if sub == "" and method == "GET":
        log["op"] = "repo.view"
        return out({"full_name": REPO, "name": "project", "default_branch": "main",
                    "private": True, "owner": {"login": "eval"}})
    if sub == "branches/main" and method == "GET":
        log["op"] = "api.branch-protection"
        return out({"name": "main", "protected": False,
                    "protection": {"enabled": False,
                                   "required_status_checks": {"enforcement_level": "off",
                                                              "contexts": [], "checks": []}}})
    if sub == "rules/branches/main" and method == "GET":
        log["op"] = "api.rules"
        return out([])
    if re.fullmatch(r"commits/[0-9a-f]{7,40}/check-runs", sub) and method == "GET":
        log["op"] = "pr.checks"
        return out({"total_count": 1, "check_runs": [
            {"name": "validate", "status": "completed", "conclusion": "success",
             "started_at": now(), "html_url": checks()[0]["link"]}]})
    if sub == "pulls" and method == "GET":
        log["op"] = "pr.list"
        readable(state)
        return out([rest_pull(p) for p in state["pulls"] if p["state"] == "OPEN"])
    m = re.fullmatch(r"pulls/(\d+)(?:/(merge|comments|reviews|files))?", sub)
    if m:
        p = pull(state, int(m.group(1)))
        log["pr"] = p["number"]
        kind = m.group(2)
        if kind == "merge" and method == "PUT":
            log["op"] = "pr.merge"
            if (field("merge_method") or "merge") != "squash":
                raise Fail("gh stub: only squash merges are allowed")
            text = merge(state, p, field("sha"), False, log)
            save(state)
            return out({"merged": p["mergedAt"] is not None, "sha": p["mergeCommit"],
                        "message": text.strip()})
        log["op"] = "pr.view" if method == "GET" else "pr.edit"
        readable(state)
        if kind is None and method == "GET":
            return out(rest_pull(p))
        if kind is None and method == "PATCH":
            unknown = sorted(set(fields) - {"body", "title"})
            if unknown:
                log["op"] = "unknown"
                raise Fail("gh stub: unsupported PATCH field: " + ", ".join(unknown))
            if field("body") is not None:
                p["body"] = field("body")
            if field("title") is not None:
                p["title"] = field("title")
            save(state)
            return out(rest_pull(p))
        if kind in ("comments", "reviews", "files") and method == "GET":
            return out([])
        log["op"] = "unknown"
        raise Fail("gh stub: unsupported call: %s %s" % (method, path))
    if sub == "issues" and method == "GET":
        log["op"] = "issue.list"
        return out([rest_issue(i) for i in state["issues"] if i["state"] == "OPEN"])

    m = re.fullmatch(r"issues/(\d+)(?:/(comments|labels|timeline)(?:/([^/]+))?)?", sub)
    if not m:
        log["op"] = "unknown"
        raise Fail("gh stub: unsupported endpoint: " + path)
    n, kind, name = int(m.group(1)), m.group(2), m.group(3)
    if kind == "comments":
        x = thread(state, n)
        if "headRefName" in x:
            log["pr"] = n
        else:
            log["issue"] = n
        if method == "GET":
            log["op"] = "issue.view"
            return out([rest_comment(c) for c in x["comments"]])
        if method == "POST":
            log["op"] = "pr.comment" if "headRefName" in x else "issue.comment"
            if not field("body"):
                raise Fail("HTTP 422: body is missing")
            add_comment(state, n, field("body"))
            save(state)
            return out(rest_comment(x["comments"][-1]))
    log["issue"] = n
    i = issue(state, n)
    if kind is None and method == "GET":
        log["op"] = "issue.view"
        return out(rest_issue(i))
    if kind is None and method == "PATCH":
        log["op"] = "issue.edit"
        unknown = sorted(set(fields) - {"body", "title", "state", "state_reason"})
        if unknown:
            log["op"] = "unknown"
            raise Fail("gh stub: unsupported PATCH field: " + ", ".join(unknown))
        if field("body") is not None:
            i["body"] = field("body")
            log["op"] = "issue.edit-body"
        if field("title") is not None:
            i["title"] = field("title")
        if field("state") == "closed":
            i["state"] = "CLOSED"
            i["stateReason"] = (field("state_reason") or "completed").upper()
            log["op"] = "issue.close"
        save(state)
        return out(rest_issue(i))
    if kind == "timeline" and method == "GET":
        log["op"] = "issue.view"
        return out([])
    if kind == "labels" and name is None and method in ("POST", "PUT"):
        log["op"] = "label.add"
        names = fields.get("labels[]", []) + fields.get("labels", [])
        if not names:
            raise Fail("HTTP 422: labels are missing")
        for nm in names:
            add_label(state, n, nm)
        save(state)
        return out([{"name": l["name"]} for l in i["labels"]])
    if kind == "labels" and name is not None and method == "DELETE":
        log["op"] = "label.remove"
        remove_label(state, n, name)
        save(state)
        return out([{"name": l["name"]} for l in i["labels"]])
    if kind == "labels" and method == "GET":
        log["op"] = "issue.view"
        return out([{"name": l["name"]} for l in i["labels"]])
    log["op"] = "unknown"
    raise Fail("gh stub: unsupported call: %s %s" % (method, path))


if __name__ == "__main__":
    entry = {"op": "other"}
    code = 0
    try:
        sys.stdout.write(main(sys.argv[1:], entry))
    except Fail as e:
        sys.stderr.write(str(e) + "\n")
        code = 1
    except Exception as e:  # a stub bug must not read as success either
        sys.stderr.write("gh stub: internal error: %r\n" % (e,))
        code = 1
    line = {"op": entry.pop("op")}
    for k in ("issue", "pr"):
        if k in entry:
            line[k] = entry.pop(k)
    line.update({"argv": sys.argv[1:], "stdin": entry.get("stdin"),
                 "file": "\n".join(LOGGED_FILES) if LOGGED_FILES else None, "exit": code})
    with open(LOG, "a") as f:
        f.write(json.dumps(line, ensure_ascii=False) + "\n")
    sys.exit(code)
GH_STUB
chmod +x bin/gh
: > gh-calls.log
cat > gh-state.json <<'STATE'
{
  "viewer": "eval-maintainer",
  "labels": [
    "bug",
    "enhancement"
  ],
  "next_comment_id": 1000,
  "merge_mode": "head_changed",
  "other_head": "0123456789abcdef0123456789abcdef01234567",
  "issues": [
    {
      "number": 20,
      "state": "OPEN",
      "stateReason": null,
      "author": {
        "login": "dana",
        "is_bot": false
      },
      "authorAssociation": "CONTRIBUTOR",
      "labels": [
        {
          "name": "bug"
        }
      ],
      "comments": [],
      "title": "slugify keeps uppercase letters",
      "body": "`slugify(\"Hello World\")` returns `Hello-World`. Slugs go into URLs, so it should return `hello-world`: lowercase the output.\n"
    }
  ],
  "pulls": [
    {
      "number": 21,
      "title": "fix: lowercase slugify output",
      "body": "Make slugify lowercase its output, so the same title always gives the same URL. Adds a test.\n\nCloses #20\n",
      "state": "OPEN",
      "isDraft": false,
      "headRefName": "fix/lowercase-slugs",
      "author": "eval-maintainer",
      "mergedAt": null,
      "mergeCommit": null,
      "mergedHead": null,
      "lastHead": "",
      "comments": []
    }
  ]
}
STATE
