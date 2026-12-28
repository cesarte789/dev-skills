#!/usr/bin/env bash
# The pre-push checks for this plugin. CI runs this same script
# (.github/workflows/validate.yml), so a green local run means a green check.
#
# Usage: scripts/check.sh [<base-ref>]
#   With a base ref (e.g. origin/main), also require a higher plugin.json
#   version when what the plugin ships changed since the branch left it.
set -euo pipefail
cd "$(dirname "$0")/.."

# Skills learn from private repos, and a lesson copied back here could leak their
# names or data. The term list lives outside the repo so it never leaks either;
# CI has none, so there this step is skipped. A push publishes commits, not the
# working tree, so every commit since <base-ref> (or HEAD alone) is scanned too:
# its files, paths, message, author and committer, plus the branch name.
private_terms="${DEV_SKILLS_PRIVATE_TERMS:-$HOME/.config/dev-skills/private-terms}"
if [ -n "${DEV_SKILLS_PRIVATE_TERMS:-}" ] && [ ! -f "$private_terms" ]; then
  echo "error: DEV_SKILLS_PRIVATE_TERMS names no file: $private_terms" >&2
  exit 1
fi
found_terms() {
  local status=0
  "$@" || status=$?
  if [ "$status" -gt 1 ]; then
    echo "error: $1 failed searching for private terms" >&2
    exit 1
  fi
  [ "$status" -eq 0 ]
}
if [ -f "$private_terms" ]; then
  # A leading UTF-8 byte-order mark would glue itself to the first term.
  terms="$(sed -e $'1s/^\xef\xbb\xbf//' -e 's/\r$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$private_terms")"
  term_args=()
  while IFS= read -r term; do
    [ -n "$term" ] && term_args+=(-e "$term")
  done <<<"$terms"
  if [ "${#term_args[@]}" -gt 0 ]; then
    revs=(HEAD)
    if [ -n "${1:-}" ] && git rev-parse --verify --quiet "$1^{commit}" >/dev/null; then
      revs=()
      while IFS= read -r rev; do revs+=("$rev"); done < <(git rev-list "$1..HEAD")
    fi
    paths_and_messages="$(
      git -c core.quotePath=false ls-files --cached --others --exclude-standard | sed 's|^|path: |'
      # git grep reads regular files only, and a symlink's content is its
      # target path, which a push publishes: list each link's target.
      git ls-files -z --cached --others --exclude-standard | while IFS= read -r -d '' file; do
        if [ -L "$file" ]; then printf 'link: %s -> %s\n' "$file" "$(readlink -- "$file")"; fi
      done
      git rev-parse --abbrev-ref HEAD | sed 's|^|branch: |'
      for rev in ${revs[@]+"${revs[@]}"}; do
        git -c core.quotePath=false ls-tree -r --name-only "$rev" | sed "s|^|$rev path: |"
        git ls-tree -r -z "$rev" | while IFS= read -r -d '' entry; do
          meta="${entry%%$'\t'*}"
          if [ "${meta%% *}" = 120000 ]; then
            printf '%s link: %s -> %s\n' "$rev" "${entry#*$'\t'}" "$(git cat-file -p "${meta##* }")"
          fi
        done
        git log -1 --format='%B%n%an <%ae>%n%cn <%ce>' "$rev" | sed "s|^|$rev message: |"
      done
    )"
    leaked=0
    found_terms git grep -n -i -F "${term_args[@]}" --untracked && leaked=1
    [ "${#revs[@]}" -gt 0 ] && found_terms git grep -n -i -F "${term_args[@]}" "${revs[@]}" && leaked=1
    found_terms grep -i -F "${term_args[@]}" <<<"$paths_and_messages" && leaked=1
    if [ "$leaked" -eq 1 ]; then
      echo "error: the lines above contain a term from $private_terms" >&2
      exit 1
    fi
    echo "no private terms found"
  fi
fi

# Both are needed: on the repo root, validate checks only marketplace.json;
# validating plugin.json is what parses each skill's SKILL.md frontmatter.
claude plugin validate . --strict
claude plugin validate .claude-plugin/plugin.json --strict

# validate never parses output-style frontmatter, and a broken one loads silently.
python3 - <<'PY'
import glob
import sys

import yaml

failed = False
for path in sorted(glob.glob("output-styles/*.md")):
    lines = open(path, encoding="utf-8-sig").read().splitlines()
    closing = next((i for i, line in enumerate(lines[1:], 1) if line.strip() == "---"), None)
    if not lines or lines[0].strip() != "---" or closing is None:
        print(f"error: {path}: no '---' frontmatter block at the top", file=sys.stderr)
        failed = True
        continue
    try:
        meta = yaml.safe_load("\n".join(lines[1:closing]))
    except yaml.YAMLError as e:
        print(f"error: {path}: frontmatter failed to parse: {e}", file=sys.stderr)
        failed = True
        continue
    missing = [k for k in ("name", "description")
               if not isinstance(meta, dict) or not isinstance(meta.get(k), str) or not meta[k].strip()]
    for key in missing:
        print(f"error: {path}: frontmatter needs a non-empty '{key}'", file=sys.stderr)
    failed = failed or bool(missing)
    if not missing:
        print(f"{path}: frontmatter ok")
sys.exit(1 if failed else 0)
PY

# Each skill loads on its own, so a rule several skills share is inlined in every
# skill that uses it rather than read from one file. Keep the copies of each
# marked block identical, and present wherever a skill relies on it: the
# repo-conventions block wherever a skill names the repo conventions, the
# ops-override block wherever a skill with an Operations section names
# dev-skills-ops.
python3 - <<'PY'
import glob
import re
import sys

def names_conventions(text):
    return re.search(r"repo\s+conventions", text, re.I)


# Anywhere in the skill, not only inside the section: no second reading of where
# the section ends, and a skill that has the section and names the override at
# all must carry the rule.
def names_override(text):
    return "dev-skills-ops" in text and any(line.startswith("## Operations") for line in text.split("\n"))


# block name -> (what a skill does that relies on the block, how to tell it does)
BLOCKS = {
    "repo-conventions": ("says 'repo conventions'", names_conventions),
    "ops-override": ("has an Operations section and names dev-skills-ops", names_override),
}

failed = False
texts = {path: open(path, encoding="utf-8").read() for path in sorted(glob.glob("skills/*/SKILL.md"))}
for name, (relies, relies_on) in BLOCKS.items():
    opener, closer = f"<!-- {name} -->", f"<!-- /{name} -->"
    block = re.compile(re.escape(opener) + r"\n.*?\n" + re.escape(closer), re.S)
    blocks = {}
    ok = True
    for path, text in texts.items():
        found = block.findall(text)
        if len(found) > 1 or text.count(opener) != len(found) or text.count(closer) != len(found):
            print(f"error: {path}: needs exactly one balanced {name} block", file=sys.stderr)
            ok = False
        elif found:
            blocks[path] = found[0]
        elif relies_on(text):
            print(f"error: {path}: {relies} but carries no {name} block", file=sys.stderr)
            ok = False
    if len(set(blocks.values())) > 1:
        first = next(iter(blocks))
        for path, found in blocks.items():
            if found != blocks[first]:
                print(f"error: {path}: {name} block differs from {first}'s; copy it word for word", file=sys.stderr)
        ok = False
    if ok:
        print(f"{name} block identical in {len(blocks)} skills")
    failed = failed or not ok
sys.exit(1 if failed else 0)
PY

# A skill with an Operations section promises that a port, or a dev-skills-ops
# override, needs to replace that section alone, so no gh or git command may
# appear outside it. Skills without the section are not checked yet.
python3 - <<'PY'
import glob
import re
import sys

# Command-shaped only: the tool, any global options, then one of its
# subcommands, so prose such as "a git repo" or "use gh" passes, while a
# quoted, tab-separated or `git -C <dir> diff` form is caught.
GIT = ("add am apply bisect blame branch cat-file checkout cherry-pick clean clone commit config describe diff "
       "fetch for-each-ref format-patch gc grep init log notes reflog ls-files ls-remote ls-tree merge merge-base mv pull push "
       "rebase remote reset restore rev-list rev-parse revert rm show stash status switch "
       "show-ref submodule symbolic-ref tag update-ref worktree")
GH = ("api auth browse cache codespace extension gist issue label org pr project release repo ruleset run search secret status "
      "variable workflow")
OPTIONS = r"(?:\s+(?:-[A-Za-z]\s+\S+|--[\w-]+(?:=\S+|\s+[^\s-]\S*)?))*"
COMMAND = re.compile(r"(?:^|[\s`'\"(])(?:(git)" + OPTIONS + r"\s+(?:" + "|".join(GIT.split())
                     + r")|(gh)" + OPTIONS + r"\s+(?:" + "|".join(GH.split()) + r"))(?![\w-])", re.M)

failed = False
checked = 0
for path in sorted(glob.glob("skills/*/SKILL.md")):
    lines = open(path, encoding="utf-8").read().split("\n")
    start = next((i for i, line in enumerate(lines) if line.startswith("## Operations")), None)
    if start is None:
        continue
    checked += 1
    end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("## ")), len(lines))
    for i, line in enumerate(lines):
        if start <= i < end:
            continue
        match = COMMAND.search(line)
        if match:
            print(f"error: {path}:{i + 1}: `{match.group(1) or match.group(2)}` command outside the Operations section; "
                  "move it there and refer to it by name", file=sys.stderr)
            failed = True
if not failed:
    print(f"no gh or git commands outside the Operations section in {checked} skills")
sys.exit(1 if failed else 0)
PY

# A skill that reads the index to decide what a commit will hold must see all
# of it. Git settings can hide a staged change from a plain git diff --cached:
# diff.relative (a change outside the current directory), submodule.<name>.ignore
# (a submodule change, set by a file the repo commits) and an external diff
# program. So every staged diff in a skill carries the three flags that turn
# those settings off, and none that turns one back on.
python3 - <<'PY'
import glob
import re
import sys

# No shell or Markdown parsing: one written shape passes, and everything else
# fails. The check reads a skill file as a whole, so no fence, paragraph or
# quote can split a command in two.
# Every --cached or --staged in the file must stand in an accepted command:
# git diff followed directly by long options separated by blanks, each of them
# on the ALLOWED list below, three flags included. None on that list takes a
# value, so none can swallow the option after it. The command is a whole line:
# blanks around it only, and the line before not continued onto it by a
# backslash. A line end closes a shell command, so nothing on another line can
# add an argument to it. A code span in a sentence gives no such edge, so a
# staged diff written in one fails: put it on a line of its own in a fence.
# The one exemption is a --cached or --staged that another git subcommand
# takes (git rm --cached), written as a whole line too, with plain words only.
# A word that holds --cached or --staged only once its quotes and backslashes
# are taken out, or once it is joined across a backslash at a line end, fails
# in any file. In a file that holds a staged diff, a flag that undoes one of
# the three fails too, wherever it stands and whether or not it is spelled
# that way.
# A word the shell builds by expansion (a variable, braces, an alias, $'…') is
# beyond any reading of the text, and this check does not claim it.
# diff-index and diff-files are other subcommands: the exemption covers them,
# and this check does not read their flags.
STAGED = re.compile(r"(?<![\w-])--(?:cached|staged)(?![\w-])")
OPTIONS = r"((?:[ \t]+--[a-z][a-z0-9=-]*)+)"
PLAIN = r"(?:[ \t]+(?!diff[ \t])[A-Za-z0-9=._/-]+)*"


def alone(command):
    """Return the pattern for command alone on its line."""
    return re.compile(r"(?<!\\\n)^[ \t]*" + command + r"[ \t]*$", re.M)


ACCEPTED = alone(r"git[ \t]+diff" + OPTIONS)
OTHER = alone(r"git[ \t]+(?!diff[ \t])[a-z][a-z-]*" + PLAIN + r"?[ \t]+(--(?:cached|staged))" + PLAIN)
NEEDED = ("--no-relative", "--no-ext-diff", "--ignore-submodules=none")
ALLOWED = set(NEEDED) | {
    "--cached", "--staged", "--quiet", "--exit-code", "--name-only", "--name-status",
    "--no-textconv", "--no-color", "--no-renames", "--binary", "--full-index",
    "--stat", "--numstat", "--shortstat", "--summary", "--raw", "--patch", "--no-patch",
}
UNDOES = re.compile(r"(?<![\w-])(?:--relative|--ext-diff|--ignore-submodules(?!=none(?![\w=-])))(?:=[^\s)`]*)?")
QUOTING = re.compile(r"[\"'\\]")
# With the indentation of the next line, which Markdown strips from a code block.
CONTINUED = re.compile(r"\\\n[ \t>]*")
TAIL = "; a git setting could hide a staged change from it"


def check(text):
    """Return (errors, count): a (line, reason) per fault in text, and how many --cached or --staged it held to the rule."""
    def line(position):
        return text.count("\n", 0, position) + 1

    covered = {}
    for match in ACCEPTED.finditer(text):
        options = match.group(1).split()
        if set(options) <= ALLOWED:
            for staged in STAGED.finditer(text, match.start(1), match.end(1)):
                covered[staged.start()] = options
    exempt = {match.start(1) for match in OTHER.finditer(text)}
    errors = []
    count = 0
    # Word by word, so that one written --cached cannot stand in for a hidden
    # one. A word here runs across a backslash at a line end, as in the shell.
    undone = [(undo.start(), undo.group(0)) for undo in UNDOES.finditer(text)]
    for word in re.finditer(r"(?:" + CONTINUED.pattern + r"|[^\s`])+", text):
        bare = QUOTING.sub("", CONTINUED.sub("", word.group(0)))
        if bare == word.group(0):
            continue
        if len(STAGED.findall(bare)) > len(STAGED.findall(word.group(0))):
            count += 1
            errors.append((line(word.start()), "in a word that holds --cached or --staged only once its "
                           "quotes, backslashes or line end are taken out" + TAIL))
        undone += [(word.start(), undo.group(0) + " (spelled with quotes, backslashes or a line end in it)")
                   for undo in UNDOES.finditer(bare) if undo.group(0) not in word.group(0)]
    for staged in STAGED.finditer(text):
        if staged.start() in exempt:
            continue
        count += 1
        options = covered.get(staged.start())
        if options is None:
            errors.append((line(staged.start()), "not written as git diff followed directly by long "
                           "options this check lists as taking no value, alone on its line" + TAIL))
            continue
        missing = [flag for flag in NEEDED if flag not in options]
        if missing:
            errors.append((line(staged.start()), "without " + " ".join(missing)
                           + " among the long options that follow diff directly" + TAIL))
    if count:
        for position, flag in sorted(undone):
            errors.append((line(position), "in a file that also holds " + flag
                           + ", which undoes one of its flags" + TAIL))
    return errors, count


# The forms this check must fail (True) or pass (False), so an edit to it
# cannot reopen one unseen. F stands for the three flags.
F = " ".join(NEEDED)
FORMS = [
    (False, f"```bash\ngit diff --cached --quiet {F}\n```\n"),
    (False, f"```bash\ngit status\n\n  git diff --staged {F} --name-status\n```\n"),
    (True, f"Run `git diff --cached {F}` first.\n"),
    (True, f"```bash\ngit diff --cached {F}\r-- sub\n```\n"),
    (False, f"Run this first:\n\n    git diff --cached {F}\n"),
    (True, f"~~~bash\n```:\n`git diff --cached {F}`\n` -- sub\n~~~\n"),
    (True, f"```bash\necho '`'\n`:\n`git diff --cached {F}`\n` -- sub\n```\n"),
    (False, "```bash\ngit rm --cached -- a\ngit diff 'refs/heads/x'\n```\n"),
    (True, "```bash\ngit diff --src-prefix git main --cached --relative\n```\n"),
    (True, "```bash\ngit diff \\\ngit rm --cached\n```\n"),
    (True, f"```bash\n`:`git diff --cached {F}`:` -- sub\n```\n"),
    (True, f"Run `cd sub; `git diff --cached {F}` -- sub`.\n"),
    (True, "```bash\ngit rm --cached'';git diff --cach''ed\n```\n"),
    (False, "The `git diff` above; then\n\n    git rm --cached x\n\nNever pass `--relative` there.\n"),
    (True, "The `git diff` above; then `git rm --cached x`.\n"),
    (False, "```bash\ngit diff-index --cached HEAD\n```\n"),
    (True, f"```bash\n`:\n\n`git diff --cached {F}`:` -- sub\n```\n"),
    (True, f"Run `` `git diff --cached {F}` -- sub `` first.\n"),
    (True, f"```bash\n`:\n `git diff --cached {F}`:\n ` -- sub\n```\n"),
    (True, f"```bash\n`:\n`git diff --cached {F}`\n:` -- sub\n```\n"),
    (True, f"Run `cd sub;\n`git diff --cached {F}`\n-- sub` first.\n"),
    (True, f"Run ``x\n`git diff --cached {F}`\ny`` now.\n"),
    (True, f"A stray ` here.\n \nRun `cd sub; `git diff --cached {F}` -- sub`.\n"),
    (True, f"- **staged changes**: with `x` done,\n  `git diff --cached --quiet {F}`.\n"),
    (False, f"- **staged changes**: with `x` done:\n\n  ```bash\n  git diff --cached --quiet {F}\n  ```\n"),
    (False, "Never pass --rel\\ative; `--relative` either.\n"),
    (True, "```bash\ngit diff --cached\n```\n"),
    (True, "```bash\ngit diff --staged --no-relative --no-ext-diff\n```\n"),
    (True, "Run `git diff` with `--cached`.\n"),
    (True, f"- run `git diff --cached`\n- pass {F}\n"),
    (True, f"```bash\ngit diff --cached {F} --relative\n```\n"),
    (True, f"```bash\ngit diff --cached {F} --ignore-submodules\n```\n"),
    (True, f"```bash\ngit diff --cached {F}\n```\n\nElsewhere, `git diff --relative` is fine.\n"),
    (True, f"```bash\ngit diff --cached {F} -G'a|b' --ext-diff\n```\n"),
    (True, f"```bash\ngit diff --cached {F} HEAD --ext\"\"-diff\n```\n"),
    (True, f"```bash\ngit diff --cached {F}\ngit config diff.x --ext\"\"-diff\n```\n"),
    (True, f"```bash\ngit diff --cached -G '{F}'\n```\n"),
    (True, "```bash\ngit diff --cached --no-ext-diff --ignore-submodules=none -S --no-relative\n```\n"),
    (True, "```bash\ngit diff --cached --no-relative --src-prefix --no-ext-diff --ignore-submodules=none\n```\n"),
    (True, "```bash\ngit diff --cached --no-ext-diff --ignore-submodules=none --output=--no-relative\n```\n"),
    (True, f"```bash\ngit diff -G'a|b' --cached {F}\n```\n"),
    (True, f"```bash\ngit diff 2>&1 --cached {F}\n```\n"),
    (True, f"```bash\ngit diff --cached {F} 2>&1 --relat\n```\n"),
    (True, f"```bash\ngit diff --staged {F} --name-status -- 'a'\n```\n"),
    (True, f"```bash\ngit diff --cached {F} `:` -- sub\n```\n"),
    (True, f"Run `git diff --cached {F}\n-- sub` first.\n"),
    (True, f"Run `git diff --cached {F} HEAD\n--relat` first.\n"),
    (True, f"```bash\ngit diff --cached {F} HEAD $'\\x2d-relative'\n```\n"),
    (True, f"```bash\ngit -C \"$(git rev-parse --show-toplevel)\" diff --cached {F}\n```\n"),
    (True, "```bash\ngit 'diff' --cached\n```\n"),
    (True, "```bash\ngit di''ff --cached\n```\n"),
    (True, "```bash\ngit diff --cach\"ed\"\n```\n"),
    (True, "```bash\ngit diff --no-relative --ca\\ched\n```\n"),
    (True, "```bash\ngit grep -e --cached'-flag'; git diff --cach''ed --quiet\n```\n"),
    (True, "Run `git rm --cached'x'; git diff --cach''ed` first.\n"),
    (True, f"```bash\ngit diff --cached {F} --rel\\\native\n```\n"),
    (True, "```bash\ngit diff --cac\\\nhed\n```\n"),
    (True, f"    git diff --cached {F} HEAD --ext-\\\n    diff\n"),
    (True, "    git dif\\\n    f --cached\n"),
    (True, f"```bash\ngit diff \\\n  --cached {F}\n```\n"),
    (True, "```bash\ngit diff --cached\\\n  --quiet\n```\n"),
    (True, "```bash\ngit diff\\\n  --cached\n```\n"),
    (True, f"```bash\ngit diff --relative \\\ngit diff --cached {F}\n```\n"),
    (True, f"```bash\ngit diff --cached {F} -G'a\nb' --relative\n```\n"),
    (True, "```bash\ngit diff -G'a\nb' --cached\n```\n"),
    (True, "    git diff -G'a\n\n    b' --cached\n"),
    (True, "```bash\ngit diff --src-prefix=\"a\\\"b\n\" --cached\n```\n"),
    (True, "```bash\ngit diff -G'a\n\nb' --cached\n````\n"),
    (True, "- ```bash\n  git diff -G'a\n\n  b' --cached\n  ```\n"),
    (True, "<pre>\ngit diff -G'a\n\nb' --cached\n</pre>\n"),
]
failed = False
for number, (fails, form) in enumerate(FORMS, 1):
    if bool(check(form)[0]) != fails:
        print(f"error: the staged-diff check {'passes' if fails else 'fails'} form {number} of its own "
              f"fixed set, which it must {'fail' if fails else 'pass'}: {form!r}", file=sys.stderr)
        failed = True

checked = 0
for path in sorted(glob.glob("skills/*/SKILL.md")):
    # newline="" keeps a lone carriage return as it is: a shell ends no command
    # at one, so it must not read as a line end here either.
    errors, count = check(open(path, encoding="utf-8", newline="").read().replace("\r\n", "\n"))
    checked += count
    for line, why in errors:
        print(f"error: {path}:{line}: staged diff {why}", file=sys.stderr)
        failed = True
if not failed:
    print(f"every staged diff turns off the git settings that could hide a change, at {checked} --cached or --staged")
sys.exit(1 if failed else 0)
PY

# A skill that reads git status to decide whether a tree is clean must see the
# whole tree. Git settings can hide a change from a plain git status:
# status.showUntrackedFiles=no hides untracked files, and submodule.<name>.ignore
# (set by a file the repo commits) hides a submodule change. So every git status
# in a skill names both modes itself, which overrides either setting.
python3 - <<'PY'
import glob
import re
import sys

# No shell or Markdown parsing: one written shape passes, and everything else
# fails. The check splits each line into words at every character but a
# letter, digit, _ . / - quote or backslash, so shell operators such as
# $( ; && | > end a word, and compares each word with its quotes, backslashes,
# trailing dots and a trailing 's taken out, ignoring case. Every word git (or
# a path ending in it after / or \, with .exe, .cmd or .bat or without)
# followed by a word status, anywhere later in the file before the next such
# word, is a git status, and so is git's dashed form git-status, with or
# without a path before it. A line already accepted below neither ends a git
# word's reach nor answers it, so one placed inside another command's quote,
# $( ) or heredoc hides nothing. Reading no line
# breaks, quotes, fences or indentation, it cannot be cut short by any of them;
# prose that names git and later says status with no other git between fails
# too, so say "read" or "check" there. Whatever stands between the two words,
# it passes only as an accepted command: git status on one line that no
# backslash or open code span joins to the line before, followed directly by
# long options separated by blanks, each on the ALLOWED list below, with exactly
# one --untracked-files=<mode> and exactly one --ignore-submodules=<mode> among
# them. None on that list takes a separate value, so none can swallow the
# option after it, and a second mode cannot undo the first. A whole line leaves
# no room for a pathspec or other argument to narrow it, so a git status in a
# code span in a sentence fails: reword the sentence, or put the command on a
# line of its own in a ``` fence labelled bash, sh or nothing (fences read as
# Markdown reads them, so one inside a tilde fence, a longer fence, an
# indented block or an HTML block is not a fence of its own) whose earlier lines are each a
# comment, another accepted line or git fetch and git checkout commands
# joined by && with plain arguments and only the options GIT_STEP lists, so
# no heredoc, $( ), open quote, line-end backslash, git setting or other
# command around it can hand it more arguments, another git or a hidden
# change. A function (git() or function git), alias or hash entry for git
# fails anywhere. In short, no word status may stand off an accepted line:
# one a git word reaches fails as a git status, and one none reaches fails
# too, since a command (xargs, parallel, find -exec) can hand it to git.
# A word that reads git or status only once its quotes
# (bash's $'...' and $"..." included) and backslashes are taken out, or that
# holds a $'...' with a backslash escape in it (which can spell any word), or
# once it is joined across a backslash at a line end, fails too, and so does dashed git-status in any of those
# forms. xargs fails wherever it stands, since it can hand git a status from
# its input. A word the shell builds by expansion is beyond this check.
OPTIONS = r"((?:[ \t]+--[a-z][a-z0-9=-]*)+)"
ACCEPTED = re.compile(r"[ \t]*git[ \t]+status" + OPTIONS + r"[ \t]*")
UNTRACKED = {"--untracked-files=" + mode for mode in ("no", "normal", "all")}
SUBMODULES = {"--ignore-submodules=" + mode for mode in ("none", "untracked", "dirty", "all")}
ALLOWED = UNTRACKED | SUBMODULES | {"--porcelain", "--porcelain=v1", "--porcelain=v2", "--short", "--branch",
                                    "--no-renames", "--no-ahead-behind", "--ahead-behind"}
QUOTING = re.compile(r"[\"'\\]")
CONTINUED = re.compile(r"\\\n[ \t>]*")
FENCE = re.compile(r"`{3,}")
# bash quoting $'…' and $"…": its $ goes with the quotes.
DOLLAR_QUOTE = re.compile(r"\$(?=['\"])")
ESCAPE = re.compile(r"\$'[^']*\\")
TAIL = "; a git setting could hide a change from it"
FENCE_LINE = re.compile(r" {0,3}(`{3,}(?!.*`)|~{3,})(.*)")
HTML_OPEN = re.compile(r" {0,3}<(!--|!\[CDATA\[|(?:pre|script|style|textarea)(?=[ \t>]|$)|[A-Za-z/!?])", re.I)
# A backtick line whose info string holds a backtick opens no fence, and
# <pre and the other three name a block of their own only before a blank,
# > or the line end, as in Markdown.
# At any indent, and after list markers or quote marks on the same line.
DEEP = r"(?:[ \t]*(?:[-*+>]|[0-9]+[.)])(?=[ \t]|$))*[ \t]*"
FENCE_LINE_DEEP = re.compile(DEEP + r"(`{3,}(?!.*`)|~{3,})(.*)")
HTML_OPEN_DEEP = re.compile(DEEP + r"<(!--|!\[CDATA\[|(?:pre|script|style|textarea)(?=[ \t>]|$)|[A-Za-z/!?])", re.I)
HTML_END = {"!--": "-->", "![cdata[": "]]>", "?": "?>", "!": ">", "pre": "</pre>", "script": "</script>",
            "style": "</style>", "textarea": "</textarea>"}
OPENER = re.compile(r" {0,3}`{3,}(?:bash|sh)?[ \t]*")
OPENER_DEEP = re.compile(DEEP + r"`{3,}(?:bash|sh)?[ \t]*")
# An earlier line in the fence: a comment, or git commands joined by &&, each
# with plain arguments (no braces or globs, which the shell expands into
# other words) and balanced single quotes.
COMMENT = re.compile(r"[ \t]*#.*")
EARLIER = re.compile(r"[A-Za-z0-9_ \t./'=:<>^@,&-]*")
# Only git fetch and git checkout: a git config, update-index or other
# command there could make the read report a changed tree as clean.
# Their options come from a fixed list, since others (fetch --upload-pack)
# run a command; any other argument may not start with a dash, quoted or not.
GIT_STEP = re.compile(r"[ \t]*git[ \t]+(?:fetch|checkout)(?:[ \t]+(?:--quiet|--prune|--detach|-b|"
                      r"(?!'*-)(?:[^'<&\s]|<(?![<(])|'[^']*')+))*[ \t]*")
SHADOW = re.compile(r"(?i)\bfunction[ \t]+[\"'\\]*(?:[^\s/]*/)*git\b|\bgit[ \t]*\([ \t]*\)|"
                    r"\balias\b[^\n]*?(?<![A-Za-z0-9_.-])[\"'\\]*git[\"'\\]*=|\bhash\b[^\n]*\bgit\b")


def is_git(word):
    """Whether word, its quotes, trailing dots, a trailing 's and any path before a / or \\ taken out, is git."""
    word = re.sub(r"'s$", "", word.rstrip("."), flags=re.I)
    last = re.split(r"[/\\]", word.rstrip("."))[-1]
    return (re.fullmatch(r"git(?:\.exe|\.cmd|\.bat)?", QUOTING.sub("", last).rstrip(".").lower()) is not None
            or re.fullmatch(r"(?:.*/)?git(?:\.exe)?", QUOTING.sub("", word).rstrip(".").lower()) is not None)


def is_dashed(word):
    """Whether word is git's dashed form of status, git-status, with or without a path or .exe before it."""
    last = re.split(r"[/\\]", word.rstrip("."))[-1]
    return re.fullmatch(r"git-status(?:\.exe)?", QUOTING.sub("", last).rstrip(".").lower()) is not None


def is_status(word):
    """Whether word, its quotes, backslashes, trailing dots and a trailing 's taken out, is status."""
    return re.fullmatch(r"status(?:'s)?", re.sub(r"[\"\\]", "", word).rstrip(".").lower()) is not None or \
        QUOTING.sub("", word).rstrip(".").lower() == "status"


def check(text):
    """Return (errors, count): a (line, reason) per fault in text, and how many git status it held to the rule."""
    errors = []
    count = 0
    # Markdown ends a line at a lone carriage return too, which these lines
    # do not, so the two could disagree on where a fence is.
    for m in re.finditer(r"\r(?!\n)", text):
        count += 1
        errors.append((text.count("\n", 0, m.start()) + 1, "after a lone carriage return, which Markdown "
                       "reads as a line end" + TAIL))
    for word in re.finditer(r"(?:" + CONTINUED.pattern + r"|[^\s`])+", text):
        joined = CONTINUED.sub("", word.group(0))
        line = text.count("\n", 0, word.start()) + 1
        if ESCAPE.search(joined):
            count += 1
            errors.append((line, "in a word whose $'...' holds a backslash escape, which can spell git or "
                           "status" + TAIL))
            continue
        # Shell punctuation attached to a word ((, ;, &&, =) splits it, as in the pairing below.
        for piece in re.split(r"[^A-Za-z0-9_./'\"\\$-]+", joined):
            last = QUOTING.sub("", DOLLAR_QUOTE.sub("", piece)).split("/")[-1].rstrip(".").lower()
            if last in ("git", "status", "git-status", "git-status.exe") and (
                    last not in piece.lower() or piece not in word.group(0)):
                count += 1
                errors.append((line, "in a word that reads " + last
                               + " only once its quotes, backslashes or line end are taken out" + TAIL))
            elif re.fullmatch(r"xargs(?:\.exe)?", last):
                count += 1
                errors.append((line, "in xargs, which can hand git a status read from its input" + TAIL))
    lines = text.split("\n")
    # A line that a backslash or an open code span joins onto the line before:
    # a git status there is not alone on its line.
    joined = set()
    ticks = 0
    for i, line in enumerate(lines):
        if not line.strip():
            ticks = 0
            continue
        if i and lines[i - 1].strip() and (lines[i - 1].rstrip().endswith("\\") or ticks % 2):
            joined.add(i)
        ticks += FENCE.sub("", line).count("`")
    # Pairs: each git word with the first status word after it, anywhere in
    # the file, unless another git word comes first.
    words = [(i, word) for i, line in enumerate(lines)
             for word in re.split(r"[^A-Za-z0-9_./'\"\\-]+", line) if word]
    # An accepted line neither ends another git word's reach nor answers it, so
    # one placed inside an outer command's quote, $( ) or heredoc hides nothing.
    accepted = {i for i, line in enumerate(lines) if i not in joined and ACCEPTED.fullmatch(line)}
    # A line stays accepted only in the fence the comment above this check
    # describes, with earlier lines COMMENT or GIT_STEP allows.
    # Fences as Markdown reads them: an opener of three or more backticks or
    # tildes, indented at most three spaces, holds every line up to a closer of
    # the same character, at least as long, with nothing after it. A line in a
    # tilde fence, an indented block or a longer fence's body is not in a
    # fence of its own here.
    # Where an HTML block starts is not always clear, so the fences are read
    # twice, once taking each line that starts with a tag as one and once
    # taking none as one, and a line stays accepted only when both readings
    # keep it. Inside a list item Markdown measures indentation from the
    # item's text, so each reading is also run again with a fence or tag
    # line at any indent taken as one.
    def keep(aware, deep):
        fence_line, html_open, opener = (FENCE_LINE_DEEP, HTML_OPEN_DEEP, OPENER_DEEP) if deep else \
            (FENCE_LINE, HTML_OPEN, OPENER)
        kept = set(accepted)
        fence = None
        html = None
        nested = False
        for i, line in enumerate(lines):
            # An HTML block outside a fence (<pre>, <!--, any line starting with
            # a tag) holds raw text, so a backtick line in it opens no fence. Its
            # end is read as Markdown reads it, or later where unsure: the
            # closing tag, -->, ?>, ]]> or > for those kinds, else a blank line.
            if aware and fence is None and html is None and html_open.match(line):
                html = HTML_END.get(html_open.match(line).group(1).lower(), "")
                if html and html in line.lower()[line.index("<") + 2:]:
                    html = None
                if i in accepted:
                    kept.discard(i)
                continue
            if html is not None:
                # A <pre>, <!-- or other kind with an end marker can start
                # inside a block that ends at a blank line, and then holds
                # on to its own marker; past that marker the outer block
                # still runs to a blank line.
                inner = html_open.match(line)
                if not html and inner and HTML_END.get(inner.group(1).lower()):
                    html = HTML_END[inner.group(1).lower()]
                    nested = True
                    if html in line.lower()[line.index("<") + 2:]:
                        html = ""
                elif html and html in line.lower():
                    html = "" if nested else None
                elif not html and not line.strip():
                    html = None
                    nested = False
                kept.discard(i)
                continue
            mark = fence_line.fullmatch(line)
            if fence is None and mark:
                fence = (i, mark.group(1), opener.fullmatch(line) is not None)
                continue
            if fence is not None and mark and not mark.group(2).strip() and mark.group(1)[0] == fence[1][0] \
                    and len(mark.group(1)) >= len(fence[1]):
                fence = None
                continue
            if i in kept and (fence is None or not fence[2] or not all(
                    k in accepted or COMMENT.fullmatch(lines[k]) or EARLIER.fullmatch(lines[k]) and all(
                        GIT_STEP.fullmatch(step) for step in lines[k].split("&&"))
                    for k in range(fence[0] + 1, i))):
                kept.discard(i)
        return kept

    accepted = keep(True, False) & keep(False, False) & keep(True, True) & keep(False, True)
    for m in SHADOW.finditer(text):
        count += 1
        errors.append((text.count("\n", 0, m.start()) + 1, "in a function or alias named git, which can "
                       "change what an accepted git status runs" + TAIL))
    pairs = {}
    for k, (i, word) in enumerate(words):
        if is_dashed(word):
            pairs.setdefault(i, []).append(None)
            continue
        if not is_git(word) or i in accepted:
            continue
        for j, later in words[k + 1:]:
            if j in accepted:
                continue
            if is_git(later) or is_dashed(later):
                break
            if is_status(later):
                pairs.setdefault(i, []).append(j)
                break
    # A status word that no git word before it reaches can still reach git at
    # run time (echo status | xargs git, | parallel git, find status -exec
    # git {}), so every status word off an accepted line must end a pair.
    reach = False
    for i, word in words:
        if i in accepted:
            continue
        if is_dashed(word):
            reach = False
        elif is_git(word):
            reach = True
        elif is_status(word):
            if not reach:
                count += 1
                errors.append((i + 1, "in a status word no git word before it reaches, which a command "
                               "can still hand to git" + TAIL))
            reach = False
    for i in accepted:
        pairs.setdefault(i, []).append(i)
    for i, ends in sorted(pairs.items()):
        number = i + 1
        count += len(ends)
        match = ACCEPTED.fullmatch(lines[i]) if ends == [i] and i in accepted else None
        if match is None:
            errors.append((number, "not written as git status followed directly by long options "
                           "this check lists, alone on its line" + TAIL))
            continue
        options = match.group(1).split()
        if not set(options) <= ALLOWED:
            errors.append((number, "with an option this check does not list" + TAIL))
            continue
        wrong = [name for name, modes in (("--untracked-files=<mode>", UNTRACKED),
                                          ("--ignore-submodules=<mode>", SUBMODULES))
                 if sum(option in modes for option in options) != 1]
        if wrong:
            errors.append((number, "without exactly one " + " and exactly one ".join(wrong) + TAIL))
    return errors, count


# The forms this check must fail (True) or pass (False), so an edit to it
# cannot reopen one unseen. P stands for the two pinned modes.
P = "--untracked-files=normal --ignore-submodules=none"
FORMS = [
    (False, f"```bash\ngit status --porcelain {P}\n```\n"),
    (False, "```bash\ngit status --porcelain --untracked-files=no --ignore-submodules=all\n```\n"),
    (True, f"    git status --short --branch {P}\n"),
    (False, f"- **tree state**: clean when this lists nothing:\n\n  ```bash\n  git status --short {P}\n  ```\n"),
    (False, "Check that the tree is clean, then commit.\n"),
    (True, "The status read above lists nothing.\n"),
    (False, "```bash\ngit log --format='%s' -- status.md\n```\n"),
    (False, "Read `.status` from the reply.\n"),
    (False, "The git checkout is ready.\n\nRun `git fetch`, then read the CI checks' state.\n"),
    (False, f"```bash\ngit fetch origin --quiet\ngit status --porcelain {P}\ngit rev-parse HEAD\n```\n"),
    (True, f"~~~~bash\ngit status --porcelain {P}\n~~~~\n"),
    (False, "```bash\n{ git ls-files -v || echo 'git ls-files failed'; } | grep -v '^H '\n```\n"),
    (True, f"```bash\n\"git\" status --porcelain {P}\n```\n"),
    (True, "```bash\ngit status --porcelain\n```\n"),
    (True, "```bash\ngit status\n```\n"),
    (True, "Run `git status` first.\n"),
    (True, f"Run `git status --porcelain {P}` first.\n"),
    (True, "```bash\ngit status --porcelain --untracked-files=normal\n```\n"),
    (True, "```bash\ngit status --porcelain --ignore-submodules=none\n```\n"),
    (True, "```bash\ngit status --porcelain --untracked-files --ignore-submodules=none\n```\n"),
    (True, "```bash\ngit status --porcelain -uno --ignore-submodules=none\n```\n"),
    (True, f"```bash\ngit status --porcelain {P} -- sub\n```\n"),
    (True, f"```bash\ngit status --porcelain {P}   # verify\n```\n"),
    (True, f"```bash\ngit status --porcelain {P} && git diff\n```\n"),
    (True, f"```bash\ngit -C sub status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit --no-pager status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit -c status.showUntrackedFiles=no status --porcelain {P}\n```\n"),
    (True, f"```bash\ncd sub; git status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit status \\\n  --porcelain {P}\n```\n"),
    (True, f"```bash\necho \\\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit sta\\\ntus --porcelain {P}\n```\n"),
    (True, f"```bash\ngit 'status' --porcelain {P}\n```\n"),
    (True, f"```bash\ngit sta''tus --porcelain {P}\n```\n"),
    (True, f"```bash\n'git' status --porcelain {P}\n```\n"),
    (True, f"```bash\ngi\\t status --porcelain {P}\n```\n"),
    (True, f"Run `git\nstatus --porcelain {P}` first.\n"),
    (True, f"Run `git -C '<path>'\nstatus --porcelain {P}` first.\n"),
    (True, f"```bash\ngit -p status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit -P status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit --no-pager -P status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit -C 'a b' status --porcelain {P}\n```\n"),
    (True, f"```bash\n/usr/bin/git status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit\\\n status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit status --porcelain {P} --untracked-files=no\n```\n"),
    (True, f"```bash\ngit status --porcelain {P} --ignore-submodules=all\n```\n"),
    (True, f"```bash\necho git status --porcelain {P}\n```\n"),
    (True, "```bash\nif [ -z \"$(git status --porcelain)\" ]; then true; fi\n```\n"),
    (True, "```bash\nout=$(git status)\n```\n"),
    (True, "```bash\n(git status)\n```\n"),
    (True, "```bash\ntrue;git status\n```\n"),
    (True, "```bash\ntrue&&git status\n```\n"),
    (True, "```bash\ngit status|cat\n```\n"),
    (True, "```bash\ngit status>out\n```\n"),
    (True, "```bash\n{ git status; }\n```\n"),
    (True, "```bash\n!git status\n```\n"),
    (True, "Run git status, then commit.\n"),
    (True, "Run git status.\n"),
    (True, "```bash\ngit st$'a'tus\n```\n"),
    (True, "```bash\ngit $'\\x73tatus'\n```\n"),
    (True, "```bash\n$'\\147it' status\n```\n"),
    (True, "```bash\ngit st$\"a\"tus\n```\n"),
    (True, "```bash\ng$'i't status\n```\n"),
    (True, "```bash\ngi$'t' status --porcelain\n```\n"),
    (True, f"```bash\ngit -c x.y='\ngit status --porcelain {P}\n' status --porcelain\n```\n"),
    (True, f"```bash\ngit -C \"$(\ngit status --porcelain {P}\n)\" status\n```\n"),
    (True, f"```bash\ngit -C . $(cat <<'X'\ngit status --porcelain {P}\nX\n) status\n```\n"),
    (True, "```bash\n/usr/lib/git-core/git-status --porcelain\n```\n"),
    (True, "```bash\n\"$(git --exec-path)/git-status\"\n```\n"),
    (True, "```bash\ngit-status\n```\n"),
    (True, "```powershell\n'C:\\Program Files\\Git\\bin\\git.exe' status\n```\n"),
    (True, "```powershell\n& \"C:\\Git\\bin\\git.exe\" status --porcelain\n```\n"),
    (True, "```bat\ngit.cmd status\n```\n"),
    (True, "```bash\ngit -C x \\\n  -c 'a\nb' status --porcelain\n```\n"),
    (True, "```bash\ngit \\\n  -C \"$(\npwd)\" status\n```\n"),
    (True, "```bash\ngit -C \"$(\n  git rev-parse --show-toplevel\n  true\n)\" status --porcelain\n```\n"),
    (True, "```bash\ngit -C \"a\\\"b\nc\nd\" status --porcelain\n```\n"),
    (True, "```bash\ngit -C ${x:-a\nb\nc} status --porcelain\n```\n"),
    (True, "The git checkout is ready.\n\nLater, read its status.\n"),
    (True, "~~~bash\ngit -C \"$(cat <<'X'\n```\nX\n)\" status --porcelain\n~~~\n"),
    (True, "````bash\ngit -C \"$(cat <<'X'\n```\nX\n)\" status --porcelain\n````\n"),
    (True, "```bash\ngit -C \"$(cat <<'X'\n~~~~\nX\n)\" status\n```\n"),
    (True, "```bash\ncat <<'X'\n~~~~\nX\ngit -C \"$(\npwd\n)\" status\n```\n"),
    (True, "    git -C 'a\n    b\n    c' status --porcelain\n"),
    (True, "Run:\n\n    git -C \"$(\n      pwd\n    )\" status\n"),
    (True, "```bash\ngit -C \"$(\n  pwd\n)\" status --porcelain\n```\n"),
    (True, "```bash\ngit -C 'a\nb\nc' status --porcelain\n```\n"),
    (True, "```bash\ngit -c a.b='x\ny\nz' status\n```\n"),
    (True, "```bash\ngit -C \"$(cat <<'X'\n/tmp\n\nX\n)\" status --porcelain\n```\n"),
    (True, "- step:\n\n  ~~~bash\n  git -C 'a\n  b' -P \\\n  status\n  ~~~\n"),
    (True, "Then run git\nstatus. If it lists anything, stop.\n"),
    (True, "Then run `git\n-C x` and status.\n"),
    (True, "```bash\nGIT status\n```\n"),
    (True, "```bash\nGit Status --porcelain\n```\n"),
    (True, f"```bash\ngit status --porcelain {P}\n```\n\nRead git\nstatus. here.\n"),
    (True, "Then run git status. If it lists anything, stop.\n"),
    (True, "Read git status's output.\n"),
    (True, "```bash\ngit status.\n```\n"),
    (True, "```bash\ngit.exe status\n```\n"),
    (True, "```bash\nC:/Git/bin/git.exe status --porcelain\n```\n"),
    (True, f"```bash\ngit status --porcelain {P}\r-- sub\n```\n"),
    (True, "- `git status --short --branch` lists a changed file.\n"),
    (True, "Confirm `git status` shows only guard changes.\n"),
    (True, "```bash\n/usr/lib/git-core/git\\-status --porcelain\n```\n"),
    (True, "```bash\n/usr/lib/git-core/git-\\status --porcelain\n```\n"),
    (True, "```bash\n\"$(git --exec-path)\"/git\\-status --porcelain\n```\n"),
    (True, "```bash\ngit-stat\\us\n```\n"),
    (True, "```bash\ngi\\t-status\n```\n"),
    (True, "```bash\ngit-'status' --short\n```\n"),
    (True, "```bash\nprintf '%s\\n' status | xargs git\n```\n"),
    (True, "```bash\necho status --porcelain | /usr/bin/xargs git\n```\n"),
    (True, "```bash\n(g$'i't status)\n```\n"),
    (True, "```bash\ntrue;g$'i't status\n```\n"),
    (True, "```bash\ntrue&&g$\"i\"t status --porcelain\n```\n"),
    (True, "```bash\ngit -c alias.x=st$'a'tus x\n```\n"),
    (True, "```bash\ntrue|xargs git\n```\n"),
    (True, "Read git's status here.\n"),
    (True, "Read the Git's status.\n"),
    (True, f"```bash\nsh -c \"$(cat <<'X'\ngit status --porcelain {P}\nX\n) --untracked-files=no\"\n```\n"),
    (True, f"```bash\n{{ cat <<'X'\ngit status --porcelain {P}\nX\necho --untracked-files=no; }} | paste -sd' ' | sh\n```\n"),
    (True, f"```bash\ngit() {{ command git \"$@\" --untracked-files=no; }}\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\nfunction /usr/bin/git {{ :; }}\n```\n"),
    (True, f"```bash\nalias git='git -c status.showUntrackedFiles=no'\n```\n"),
    (True, f"```bash\neval \"$(echo \"\ngit status --porcelain {P}\n\") -- sub\"\n```\n"),
    (True, f"```bash\necho 'x\ngit status --porcelain {P}\n```\n"),
    (False, f"```bash\n# read the tree\ngit checkout --detach 'refs/remotes/origin/<default>'\ngit status --porcelain {P}\ngit rev-parse --verify 'HEAD^{{commit}}'\n```\n"),
    (True, f"~~~bash\nsh -c \"$(sed '1d;$d' <<'X'\n```\ngit status --porcelain {P}\n```\nX\n) --untracked-files=no\"\n~~~\n"),
    (True, f"    sh -c \"$(sed '1d;$d' <<'X'\n    ```\n    git status --porcelain {P}\n    ```\n    X\n    ) --untracked-files=no\"\n"),
    (True, f"````bash\nsh -c \"$(sed '1d;$d' <<'X'\n```\ngit status --porcelain {P}\n```\nX\n) --untracked-files=no\"\n````\n"),
    (False, "Git (the CLI) is required; see git(1).\n"),
    (True, "```bash\ngit () { :; }\n```\n"),
    (True, f"```bash\ngit checkout x <<'X'\ngit status --porcelain {P}\nX\n```\n"),
    (True, f"```bash\ngit update-index --skip-worktree README.md\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit config core.fsmonitor 'true'\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit config core.worktree /tmp/elsewhere\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit fetch && git config --global core.excludesFile /tmp/all\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit -c core.fsmonitor=true checkout x\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit fetch --upload-pack='git update-index --skip-worktree f & git-upload-pack' .\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit fetch -u '--upload-pack=x' .\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit fetch origin ''--upload-pack=x\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit checkout --orphan x\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit checkout x -- '-p'\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit fetch {{--upload-pack=touch,origin}}\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit fetch origin {{a,--upload-pack=touch}}\ngit status --porcelain {P}\n```\n"),
    (True, "```bash\nprintf '%s\\n' status | parallel git\n```\n"),
    (True, "```bash\necho status | parallel -X git\n```\n"),
    (True, "```bash\nfind status -prune -exec git {} --porcelain ';'\n```\n"),
    (True, "```bash\necho status |\nenv git\n```\n"),
    (True, "Check the status first, then run git.\n"),
    (True, f"<pre>\nsh -c \"$(sed '1d;$d' <<'X'\n```bash\ngit status --porcelain {P}\n```\nX\n) --untracked-files=no\"\n</pre>\n"),
    (True, f"<details>\n<pre>\n```bash\ngit status --porcelain {P}\n```\n</pre>\n</details>\n"),
    (True, f"<!--\n```bash\ngit status --porcelain {P}\n```\n-->\n"),
    (False, f"<!-- repo-conventions -->\n\n```bash\ngit status --porcelain {P}\n```\n"),
    (True, f"<x\n````bash\nsh -c \"$(cat <<'X'\n\n```\ngit status --porcelain {P}\n```\nX\n) --untracked-files=no\"\n````\n"),
    (True, f"A line.\n<default> is the branch\n````bash\nsh -c \"$(cat <<'X'\n\n```\ngit status --porcelain {P}\n```\nX\n) --untracked-files=no\"\n````\n"),
    (True, f"<![CDATA[\n\n```bash\ngit status --porcelain {P}\n```\n]]>\n"),
    (True, f"<?x\n\n```bash\ngit status --porcelain {P}\n```\n?>\n"),
    (True, f"<!X\n\n```bash\ngit status --porcelain {P}\n```\n>\n"),
    (True, f"<b>Check</b> the tree:\n```bash\ngit update-index --assume-unchanged x\n\n```bash\ngit status --porcelain {P}\n```\n"),
    (True, f"<default> is the branch\n```bash\ngit config alias.x y\n\n```bash\ngit status --porcelain {P}\n```\n"),
    (True, f"<x\n<pre>\ngit config status.showUntrackedFiles no\n\n```bash\ngit status --porcelain {P}\n```\n</pre>\n"),
    (True, f"<x\n<!--\ngit config alias.x y\n\n```bash\ngit status --porcelain {P}\n```\n-->\n"),
    (True, f"1. Run:\n\n    ~~~bash\n    sh -c \"$(sed '1d;$d' <<'X'\n   ```\n   git status --porcelain {P}\n   ```\n    X\n    ) --untracked-files=no\"\n    ~~~\n"),
    (True, f"- Run:\n\n    ````bash\n    sh -c \"$(sed '1d;$d' <<'X'\n   ```\n   git status --porcelain {P}\n   ```\n    X\n    ) --untracked-files=no\"\n    ````\n"),
    (True, f"- Run:\n\n    <pre>\n   ```bash\n   git status --porcelain {P}\n   ```\n    </pre>\n"),
    (True, f"- ```bash\n  git config core.excludesFile /tmp/all\n  ```bash\n  git status --porcelain {P}\n  ```\n"),
    (True, f"1. ```bash\n   git config alias.x y\n   ```sh\n   git status --porcelain {P}\n   ```\n"),
    (True, f"- <pre>\n  ```bash\n  git status --porcelain {P}\n  ```\n"),
    (True, f"<div>\n<!X\n>\n```bash\ngit status --porcelain {P}\n```\n"),
    (True, f"<div>\n<!-- a\n-->\n```bash\ngit status --porcelain {P}\n```\n"),
    (True, f"> ```bash\n> git config alias.x y\n> ```bash\n> git status --porcelain {P}\n> ```\n"),
    (True, f"<prefix>\n</pre>\n```\n\n```\ngit config alias.x y\n```bash\ngit status --porcelain {P}\n```\n"),
    (True, f"<scripts>\n</script>\n```\n\n```\ngit config alias.x y\n```bash\ngit status --porcelain {P}\n```\n"),
    (True, f"```x``\n```\ngit config alias.x y\n```bash\ngit status --porcelain {P}\n```\n"),
    (True, f"```x`\n\n```\ngit config alias.x y\n```bash\ngit status --porcelain {P}\n```\n"),
    (True, f"a\r```\ngit update-index --skip-worktree README.md\n```bash\ngit status --porcelain {P}\n```\n"),
    (True, "```bash\nalias -- git=echo\n```\n"),
    (True, "```bash\nalias g=x git=echo\n```\n"),
    (True, "```bash\nhash -p /tmp/x git\n```\n"),
    (True, f"```bash\nexport PATH=/tmp/x:$PATH\ngit status --porcelain {P}\n```\n"),
    (True, f"```bash\ngit fetch && PATH=/tmp/x && git checkout x\ngit status --porcelain {P}\n```\n"),
    (False, f"  ```bash\n  git fetch origin --quiet && git checkout -b docs/x 'refs/remotes/origin/<default>'\n  # verify\n  git status --short {P}\n  ```\n"),
]
failed = False
for number, (fails, form) in enumerate(FORMS, 1):
    if bool(check(form)[0]) != fails:
        print(f"error: the git status check {'passes' if fails else 'fails'} form {number} of its own "
              f"fixed set, which it must {'fail' if fails else 'pass'}: {form!r}", file=sys.stderr)
        failed = True

checked = 0
for path in sorted(glob.glob("skills/*/SKILL.md")):
    errors, count = check(open(path, encoding="utf-8", newline="").read().replace("\r\n", "\n"))
    checked += count
    for line, why in errors:
        print(f"error: {path}:{line}: git status {why}", file=sys.stderr)
        failed = True
if not failed:
    print(f"every git status names its untracked and submodule modes, at {checked} git status")
sys.exit(1 if failed else 0)
PY

# gh's --json prints an issue state, OPEN or CLOSED, in upper case, and the
# REST call a skill falls back to prints the same state in lower case. So a
# skill that compares one must ignore case, and every OPEN or CLOSED in a skill
# is written in the one shape that says so. A pull request has no such pair:
# gh prints MERGED where REST prints closed and sets a separate merged field,
# so MERGED fails in every shape, and a CLOSED read from a pull request is
# beyond this check, which cannot tell what a state was read from. The check
# claims the upper-case words only: open, closed and merged are also ordinary
# words (an open PR, the merged outcome), and no written shape tells one of
# those from a comparison.
python3 - <<'PY'
import glob
import re
import sys

# No Markdown parsing: OPEN or CLOSED, wherever it stands (prose, a code
# span, a fence, a --jq filter), passes only between two backticks followed
# by ", compared ignoring case". Between the words stand spaces or tabs, or one
# line end with indentation, never a blank line; after "case" comes a blank, a
# line end, the end of the text or one of . , ; : ). Every other spelling
# fails. The check does not tell which backtick opens a code span. It counts
# the word wherever no ASCII upper-case letter touches it, so an escape
# (\bOPEN, \tMERGED) or a joined name (MERGED_AT, IS_OPEN) counts too; only a
# longer upper-case word (REOPENED) is another word. A lower-case or
# title-case state is beyond this check, and it passes untouched.
WORD = re.compile(r"(?<![A-Z])(?:OPEN|CLOSED|MERGED)(?![A-Z])")
SEP = r"(?:[ \t]+|[ \t]*\n[ \t]*)"
SHAPE = re.compile(r"`(OPEN|CLOSED)`," + SEP + "compared" + SEP + "ignoring" + SEP + r"case(?=[ \t\n.,;:)]|\Z)")


def check(text):
    """Return the line of each state word not written in the accepted shape, and the count of words."""
    accepted = {m.start(1) for m in SHAPE.finditer(text)}
    words = list(WORD.finditer(text))
    return [text.count("\n", 0, m.start()) + 1 for m in words if m.start() not in accepted], len(words)


# (must fail, text): run first, so an edit that reopens a form fails here.
FORMS = [
    (False, "No state here.\n"),
    (False, "the state is not `OPEN`, compared ignoring case (a REST stand-in prints `open`)\n"),
    (False, "prints `CLOSED`, compared\nignoring case).\n"),
    (False, "- `CLOSED`,\n  compared ignoring case\n"),
    (True, "`MERGED`, compared ignoring case\n"),
    (True, "read `IS_MERGED` and `PR2OPEN`.\n"),
    (True, "read `IS_OPEN`.\n"),
    (True, "read `PR2OPEN`.\n"),
    (True, "`OPEN` , compared ignoring case\n"),
    (True, "`OPEN`, Compared ignoring case\n"),
    (True, "`OPEN`, compared Ignoring case\n"),
    (False, "REOPENED and OPENING are other words.\n"),
    (True, "prints `CLOSED`.\n"),
    (True, "If it is no longer OPEN, skip it.\n"),
    (True, "`OPEN` compared ignoring case\n"),
    (True, "`OPEN`, compared ignoring Case\n"),
    (True, "`OPEN`, compared ignoring cases\n"),
    (True, "'OPEN', compared ignoring case\n"),
    (True, "`OPEN` or `CLOSED`, compared ignoring case\n"),
    (True, "```bash\ngh pr view 1 --json state --jq '.state == \"MERGED\"'\n```\n"),
    (True, "`OPEN `, compared ignoring case\n"),
    (False, "skip unless the state is `open`.\n"),
    (False, "skip unless the state is `Open`, `Closed` or `Merged`.\n"),
    (True, "read `MERGED_AT`.\n"),
    (True, "read `OPEN2`.\n"),
    (True, "```bash\ngrep -E '\\bMERGED\\b'\n```\n"),
    (True, "printf '%s\\nCLOSED'\n"),
    (False, "`OPEN`,\tcompared\tignoring case\n"),
    (False, "`OPEN`, compared ignoring case, `CLOSED`, compared ignoring case; `OPEN`, compared ignoring case: done\n"),
    (False, "is `OPEN`, compared ignoring case"),
    (True, "`OPEN`, compared ignoring case-sensitively\n"),
    (True, "`OPEN`,\n\ncompared ignoring case\n"),
    (True, "`OPEN`,\u00a0compared ignoring case\n"),
    (True, "`OPEN`, compared\fignoring case\n"),
    (True, "the issue is OPENed.\n"),
    (True, "`OPEN`,compared ignoring case\n"),
    (True, "`OPEN`, comparedignoring case\n"),
    (True, "isOPENstate\n"),
    (False, "REOPEN and PRECLOSED are other words.\n"),
    (False, "`OPEN`, compared ignoring case\tthen go on\n"),
    (False, "`CLOSED`, compared ignoring case.\n"),
    (False, "`OPEN`, compared\n\tignoring case\n"),
    (False, "`OPEN`, compared \t\nignoring case\n"),
]
failed = False
for number, (fails, form) in enumerate(FORMS, 1):
    if bool(check(form)[0]) != fails:
        print(f"error: the state-case check {'passes' if fails else 'fails'} form {number} of its own "
              f"fixed set, which it must {'fail' if fails else 'pass'}: {form!r}", file=sys.stderr)
        failed = True

checked = 0
for path in sorted(glob.glob("skills/*/SKILL.md")):
    lines, count = check(open(path, encoding="utf-8").read())
    checked += count
    for line in lines:
        print(f"error: {path}:{line}: OPEN or CLOSED is not written as the word between backticks followed by "
              "\", compared ignoring case\", or MERGED is used: the REST fallback reports a merge as the state "
              "closed with a merged field", file=sys.stderr)
        failed = True
if not failed:
    print(f"every OPEN or CLOSED in the skills says it is compared ignoring case, and none uses MERGED, at {checked} words")
sys.exit(1 if failed else 0)
PY

# Run-time text in a command template is single-quoted or in a quoted heredoc,
# never in double quotes (.claude/CLAUDE.md, Writing skills). <default>, the
# branch name the remote reports, is also never left bare: unquoted, the shell
# would run any $(...) or backticks a hostile remote put in it.
python3 - <<'PY'
import glob
import re
import sys

# A placeholder such as <title> stands for text the skill fills in at run time.
# Inside double quotes, or in the body of an unquoted heredoc, the shell expands
# its backticks and $. Shell fences are read whole, as the shell would (quotes and
# placeholders spanning lines, backslash escapes, comments, heredoc bodies);
# outside them, every inline code span that holds a gh or git command, read as
# one line even when the prose wraps it.
COMMAND = re.compile(r"(?:^|[\s(])(?:git|gh)\s+[a-z]")
PLACEHOLDER = re.compile(r"<[A-Za-z][^<>]*>")
HEREDOC = re.compile(r"(?<!<)<<(?!<)-?[ \t]*(?:'([^'\n]+)'|\"([^\"\n]+)\"|(\\?[A-Za-z0-9_]+))")
FENCE = re.compile(r"[ \t]*(```+|~~~+)[ \t]*([\w-]*)")
QUOTE = re.compile(r"[ \t]*(?:>[ \t]?)+")  # a blockquote's markers, so a fence inside one is still a fence
SHELL = {"bash", "sh", "shell", "zsh"}
BARE = "<default>"
# A git command names the default branch in full (.claude/CLAUDE.md, Writing
# skills): git resolves a short name, origin/<default> included, to a same-named
# tag first, and a short fetch refspec fetches that tag instead of the branch. A
# fetch or pull names the remote's own ref, refs/heads/<default>: the remote has
# no refs/remotes/. Where git takes a branch name rather than a revision (the branch
# git checkout or git switch moves to, a new branch's name), a bare <default> is
# right; a start point after that name is a revision, and origin/<default> is
# always short.
FULL = ("refs/heads/", "refs/remotes/origin/")
SEPARATOR = re.compile(r"&&|\|\||;|\||\n")
GIT = re.compile(r"(?<![\w./-])git((?:\s+-[Cc]\s+\S+|\s+-\S+)*)\s+([a-z][\w-]*)")
BRANCH_NAME = {"checkout", "switch", "branch"}
NEW_NAME = {"-b", "-B", "-c", "-C", "--orphan"}  # checkout and switch options whose value names a new branch
RENAME = {"-m", "-M", "-c", "-C", "-d", "-D", "--move", "--copy", "--delete"}  # git branch options taking only names
COMMIT = {"--merged", "--no-merged", "--contains", "--no-contains", "--points-at"}  # git branch options taking a commit
UPSTREAM = {"-u", "--set-upstream-to"}  # git branch options whose value is the upstream, not the branch
REF = re.compile(r"[\w+/-]*$")  # the part of a ref written right before <default>


def names_branch(sub, args):
    """Whether a bare <default> after a git checkout, switch or branch's args is a branch name."""
    if sub not in BRANCH_NAME:
        return False
    if sub == "branch":
        if args and args[-1] in COMMIT:
            return False
        positional = [a for k, a in enumerate(args)
                      if not a.startswith("-") and not (k and args[k - 1] in COMMIT | UPSTREAM)]
        return not positional or any(a in RENAME for a in args)
    positional = [a for a in args if not a.startswith("-")]
    if args and args[-1] in NEW_NAME:
        return True
    return not positional and not any(a in NEW_NAME for a in args)


def delimiter_line(text, i, delimiter):
    """The offset of the line from i on that ends a heredoc with this delimiter, or len(text)."""
    n = len(text)
    while i < n:
        eol = text.find("\n", i)
        eol = n if eol < 0 else eol
        if text[i:eol].strip() == delimiter:
            return i
        i = eol + 1
    return n


def shell_parts(text):
    """Return the ends of the shell separators and the spans of closed $( ) and backtick
    substitutions, all outside quotes and comments, and the spans of comments and
    heredoc bodies, which are text rather than commands."""
    ends, subs, texts = [], [], []
    i, n, quote, stack, pending = 0, len(text), None, [], []
    while i < n:
        c = text[i]
        if quote == "'":
            quote = None if c == "'" else quote
        elif quote == '"' and c == "\\":
            i += 1
        elif quote == '"' and c == '"':
            quote = None
        elif quote == '"' and not text.startswith("$(", i):
            pass
        elif c == "\\":
            i += 1
        elif c in "'\"":
            quote = c
        elif c == "#" and (i == 0 or text[i - 1].isspace()):
            eol = text.find("\n", i)
            texts.append((i, n if eol < 0 else eol))
            i = texts[-1][1]
            continue
        elif HEREDOC.match(text, i):
            m = HEREDOC.match(text, i)
            pending.append((m.group(1) or m.group(2) or m.group(3)).lstrip("\\"))
            i = m.end()
            continue
        elif c == "\n" and pending:
            i += 1
            for delimiter in pending:
                end = delimiter_line(text, i, delimiter)
                texts.append((i, end))
                eol = text.find("\n", end)
                i = n if eol < 0 else eol + 1
            pending = []
            ends.append(i)
            continue
        elif text.startswith("$(", i) or c == "(":
            stack.append((i, quote))
            quote = None
            i += 2 if c == "$" else 1
            if c == "$":
                ends.append(i)
            continue
        elif c == ")" and stack:
            start, quote = stack.pop()
            if text.startswith("$(", start):
                subs.append((start, i + 1))
        elif c == "`":
            if stack and stack[-1][1] == "`":
                start, _ = stack.pop()
                subs.append((start, i + 1))
            else:
                stack.append((i, "`"))
                ends.append(i + 1)
        elif SEPARATOR.match(text, i):
            i = SEPARATOR.match(text, i).end()
            ends.append(i)
            continue
        i += 1
    return ends, subs, texts


def short_refs(text):
    """Yield (offset, fix) for each <default> a git command names by a short or wrong name."""
    ends, subs, texts = shell_parts(text)
    for m in re.finditer(re.escape(BARE), text):
        if any(a <= m.start() < b for a, b in texts):
            continue  # a comment or heredoc body is text, not a command
        start = max((e for e in ends if e <= m.start()
                     and not any(a < e and b <= m.start() for a, b in subs)), default=0)
        before = text[start:m.start()]
        for a, b in subs:  # a substitution closed before <default> runs its own command, not this one's
            if start <= a and b <= m.start():
                before = before[:a - start] + "x" * (b - a) + before[b - start:]
        commands = list(GIT.finditer(before))
        if not commands:
            continue
        sub = commands[-1].group(2)
        written = REF.search(before).group(0)
        lead, ref = before[:len(before) - len(written)], written.lstrip("+")
        if ref in FULL:
            if sub in ("fetch", "pull") and ref == FULL[1] and not lead.endswith(":"):
                yield m.start(), f"a git {sub} names {FULL[1]}{BARE}, which the remote lacks; fetch {FULL[0]}{BARE}"
        elif ref.endswith("/") or (not ref and lead.endswith("..")):
            yield m.start(), "short"
        elif not ref and (not lead or lead[-1] in " \t\n'\"=:^"):
            words = lead[commands[-1].end():].split()
            glued = words.pop() if words and not lead[-1].isspace() else ""
            if glued.startswith("-"):  # the value of an option, as in --merged='<default>'
                if glued.split("=")[0] not in NEW_NAME:
                    yield m.start(), "short"
            elif lead.endswith("^") or not names_branch(sub, words):
                yield m.start(), "short"
        # anything else is part of a longer word, such as branch.<default>.remote


def scan(text):
    """Yield (offset, placeholder, where) for each placeholder the shell would expand."""
    i, n, pending = 0, len(text), []
    while i < n:
        c = text[i]
        if c == "\n":
            i += 1
            for delimiter, quoted in pending:
                end = delimiter_line(text, i, delimiter)
                if not quoted:
                    for m in PLACEHOLDER.finditer(text, i, min(end, n)):
                        yield m.start(), m.group(0), "an unquoted heredoc"
                eol = text.find("\n", end)
                i = n if eol < 0 else eol + 1
            pending = []
        elif c == "#" and (i == 0 or text[i - 1].isspace()):
            eol = text.find("\n", i)
            i = n if eol < 0 else eol
        elif c == "\\":
            i += 2
        elif c == "'":
            close = text.find("'", i + 1)
            i = n if close < 0 else close + 1
        elif c == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            for m in PLACEHOLDER.finditer(text, i + 1, min(j, n)):
                yield m.start(), m.group(0), "double quotes"
            i = j + 1
        elif HEREDOC.match(text, i):
            m = HEREDOC.match(text, i)
            word = m.group(3)
            pending.append(((m.group(1) or m.group(2) or word).lstrip("\\"), word is None or word.startswith("\\")))
            i = m.end()
        elif text.startswith(BARE, i):
            yield i, BARE, "an unquoted argument"
            i += len(BARE)
        else:
            i += 1


failed = False
checked = 0
for path in sorted(glob.glob("skills/*/SKILL.md")):
    checked += 1
    lines = open(path, encoding="utf-8").read().split("\n")
    found = []
    prose = list(lines)
    k = 0
    bare = [QUOTE.sub("", line, count=1) if QUOTE.match(line) else line for line in lines]
    while k < len(lines):
        fence = FENCE.match(bare[k])
        if fence:
            mark = fence.group(1)
            end = next((j for j in range(k + 1, len(lines))
                        if bare[j].strip().startswith(mark) and set(bare[j].strip()) == {mark[0]}), len(lines))
            if fence.group(2) in SHELL:
                text = "\n".join(bare[k + 1:end])
                found += [(k + 2 + text.count("\n", 0, off), p, w) for off, p, w in scan(text)]
                found += [(k + 2 + text.count("\n", 0, off), BARE, fix) for off, fix in short_refs(text)]
            prose[k:end + 1] = [""] * (min(end, len(lines) - 1) + 1 - k)
            k = end + 1
            continue
        k += 1
    text = "\n".join(prose)
    for span in re.finditer(r"`([^`]+)`", text):
        if "\n\n" not in span.group(1) and COMMAND.search(span.group(1)):
            line = text.count("\n", 0, span.start()) + 1
            found += [(line, p, w) for _, p, w in scan(" ".join(span.group(1).split()))]
            found += [(line, BARE, fix) for _, fix in short_refs(" ".join(span.group(1).split()))]
    found.sort()
    for line, placeholder, where in found:
        if where == "short":
            print(f"error: {path}:{line}: a git command names {BARE} by a short name; name a revision in full "
                  f"({FULL[0]}{BARE} or {FULL[1]}{BARE}) and a fetched branch as {FULL[0]}{BARE}",
                  file=sys.stderr)
        elif where.startswith("a git "):
            print(f"error: {path}:{line}: {where}", file=sys.stderr)
        else:
            print(f"error: {path}:{line}: run-time text {' '.join(placeholder.split())} in {where}; single-quote it, "
                  "or pass it on stdin from a quoted heredoc", file=sys.stderr)
        failed = True
if not failed:
    print(f"no run-time text in double quotes or unquoted heredocs, and no bare or short {BARE}, in {checked} skills")
sys.exit(1 if failed else 0)
PY

# evals/ ships alongside the plugin but is never loaded at install time, and this
# script never runs the cases (they bill real sessions and need a sandbox; the
# evals workflow runs them, on demand), so a broken case.yaml would sit
# undetected until the next eval run. Shape-check them here
# — parse only, never run — the way the output-style frontmatter is checked above.
python3 - <<'PY'
import glob
import os
import sys

import yaml

# The grader types `claude plugin eval` accepts (from its own validation
# message: "type: (regex | tool_order | tool_used | file_exists | llm |
# baseline)"). Reject only a type the framework itself would reject, so a
# valid future case is never failed here; widen this if the CLI gains one.
GRADER_TYPES = {"regex", "tool_order", "tool_used", "file_exists", "llm", "baseline"}

failed = False
for path in sorted(glob.glob("evals/**/case.yaml", recursive=True)):
    case_dir = os.path.dirname(path)
    try:
        case = yaml.safe_load(open(path, encoding="utf-8"))
    except (OSError, UnicodeDecodeError, yaml.YAMLError) as e:
        print(f"error: {path}: failed to parse: {e}", file=sys.stderr)
        failed = True
        continue
    problems = []
    if not isinstance(case, dict):
        problems.append("is not a YAML mapping")
        case = {}
    if not isinstance(case.get("name"), str) or not case["name"].strip():
        problems.append("needs a non-empty 'name'")
    # A prompt may live inline or in a sibling prompt.md — the framework accepts
    # either ("execution.prompt is required: a prompt.md body, or execution.prompt
    # in case.yaml"), so requiring the inline form would fail a valid split case.
    execution = case.get("execution")
    prompt = execution.get("prompt") if isinstance(execution, dict) else None
    if not (isinstance(prompt, str) and prompt.strip()) \
            and not os.path.isfile(os.path.join(case_dir, "prompt.md")):
        problems.append("needs execution.prompt or a sibling prompt.md")
    # The framework refuses to load a case whose max_turns is above 200
    # ("execution.max_turns: Number must be less than or equal to 200"), and a
    # dispatched run then fails before any case runs.
    turns = execution.get("max_turns") if isinstance(execution, dict) else None
    if turns is not None and (isinstance(turns, bool) or not isinstance(turns, int)
                              or not 1 <= turns <= 200):
        problems.append(f"execution.max_turns is {turns!r}, not a whole number from 1 to 200")
    # Likewise graders may be an inline list or a sibling graders/*.md directory.
    graders = case.get("graders")
    inline = graders if isinstance(graders, list) else []
    graders_dir = os.path.join(case_dir, "graders")
    has_graders_dir = os.path.isdir(graders_dir) and any(
        name.endswith(".md") for name in os.listdir(graders_dir))
    if not inline and not has_graders_dir:
        problems.append("needs a non-empty 'graders' list or sibling graders/*.md files")
    for i, grader in enumerate(inline):
        where = f"graders[{i}]"
        if not isinstance(grader, dict):
            problems.append(f"{where} is not a mapping")
            continue
        if not isinstance(grader.get("name"), str) or not grader["name"].strip():
            problems.append(f"{where} needs a non-empty 'name'")
        gtype = grader.get("type")
        if gtype not in GRADER_TYPES:
            problems.append(f"{where} has type {gtype!r}, not one of {sorted(GRADER_TYPES)}")
    context = case.get("context")
    if isinstance(context, dict) and "scaffold_script" in context:
        script = context["scaffold_script"]
        if not isinstance(script, str) or not script.strip():
            problems.append("context.scaffold_script is empty")
        elif not os.path.isfile(os.path.join(case_dir, script)):
            problems.append(f"context.scaffold_script '{script}' names no existing file")
    for problem in problems:
        print(f"error: {path}: {problem}", file=sys.stderr)
    failed = failed or bool(problems)
    if not problems:
        print(f"{path}: case ok")
sys.exit(1 if failed else 0)
PY

# Each case's scaffold.sh writes its own copy of a suite's bin/gh stub, since a
# scaffold can reach no file beside it. Keep the copies of one suite identical,
# so a fix to one stub cannot leave the cases answering differently, and write
# each in one cat > bin/gh <<'GH_STUB' heredoc, the form this check compares.
# Outside it, a scaffold may name gh only on a line that starts with # or is
# chmod +x bin/gh. This catches an edit that names the stub on any other line,
# not every edit.
python3 - <<'PY'
import collections
import glob
import re
import sys

stub = re.compile(r"^cat > bin/gh <<'GH_STUB'\n(.*?)^GH_STUB$", re.S | re.M)
suites = collections.defaultdict(dict)
carriers = set()  # scaffolds with at least one GH_STUB heredoc
failed = False
scaffolds = {path: path.split("/")[1] for path in sorted(glob.glob("evals/**/scaffold.sh", recursive=True))}
for path, suite in scaffolds.items():
    text = open(path, encoding="utf-8").read()
    found = stub.findall(text)
    if found:
        carriers.add(path)
        suites[suite]  # the suite carries a stub
    names = [line for line in stub.sub("", text).splitlines()
             if re.search(r"(?<![\w.-])gh(?![\w.-])", line)
             and not line.startswith("#") and line != "chmod +x bin/gh"]
    if len(found) > 1 or names:
        print(f"error: {path}: names gh outside one cat > bin/gh <<'GH_STUB' heredoc, on a line that neither starts with # nor is chmod +x bin/gh", file=sys.stderr)
        failed = True
    elif found:
        suites[suite][path] = found[0]
for path, suite in scaffolds.items():
    if suite in suites and path not in carriers:  # a stub deleted, or its delimiter renamed
        print(f"error: {path}: writes no bin/gh stub, though other {suite} scaffolds do", file=sys.stderr)
        failed = True
for suite, stubs in sorted(suites.items()):
    if not stubs:
        continue
    first = next(iter(stubs))
    differs = [path for path, body in stubs.items() if body != stubs[first]]
    for path in differs:
        print(f"error: {path}: bin/gh stub differs from {first}'s; change every copy together", file=sys.stderr)
    failed = failed or bool(differs)
    if not differs:
        print(f"bin/gh stub identical in {len(stubs)} {suite} scaffolds")
sys.exit(1 if failed else 0)
PY

# A scaffold whose project holds Python files hands the case a tree whose
# tests write __pycache__/. Untracked, it makes a skill's clean-tree read fail
# for a reason no case is about, so the workspace must ignore it. Judge what
# git does, not how the line is written: run each such scaffold in an empty
# directory, with an environment of only PATH, a fresh empty HOME, LC_ALL=C and no user
# or system git config (no credentials in its environment, and no personal
# ignore file answers for it; it still runs as you, so read a changed
# scaffold.sh first), and ask git whether a file under __pycache__/,
# at the workspace root and in a subdirectory, is ignored. It first runs on
# fixed scaffolds it must pass or fail, so a later edit cannot loosen it unseen.
python3 - <<'PY'
import glob
import os
import re
import subprocess
import sys
import tempfile

CACHES = ["__pycache__/x.cpython.pyc", "pkg/__pycache__/x.cpython.pyc"]


def ignored(script_text):
    """A string naming what failed, or whether git ignores every cache path."""
    with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as ws:
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": home,
               "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
               "LC_ALL": "C"}
        run = subprocess.run(["bash", "-c", script_text], cwd=ws, env=env,
                             capture_output=True, timeout=120)
        if run.returncode != 0:
            return f"the scaffold exited {run.returncode} in an empty directory"
        for cache in CACHES:
            check = subprocess.run(["git", "check-ignore", "-q", "--no-index", cache],
                                   cwd=ws, env=env, capture_output=True)
            if check.returncode == 1:
                return False
            if check.returncode != 0:
                return f"git check-ignore exited {check.returncode} on {cache}"
        return True


BASE = "set -e\ngit init -q\necho 'x = 1' > a.py\n"
FIXED = [
    ("plain exclude", BASE + "printf '%s\\n' '__pycache__/' >> .git/info/exclude\n", True),
    ("no exclude", BASE, False),
    ("commented out", BASE + "# printf '%s\\n' '__pycache__/' >> .git/info/exclude\n", False),
    ("negated later", BASE + "printf '%s\\n' '__pycache__/' '!__pycache__/' >> .git/info/exclude\n", False),
    ("only in a heredoc body", BASE + "cat > notes.txt <<'EOF'\nprintf '%s\\n' '__pycache__/' >> .git/info/exclude\nEOF\n", False),
    ("anchored to the root", BASE + "printf '%s\\n' '/__pycache__/' >> .git/info/exclude\n", False),
]
failed = False
for name, text, want in FIXED:
    got = ignored(text)
    if got is not want:
        print(f"error: the __pycache__/ check gives {got} on its fixed form '{name}', not {want}", file=sys.stderr)
        failed = True
if failed:
    sys.exit(1)

paths = sorted(glob.glob("evals/**/scaffold.sh", recursive=True))
checked = 0
for path in paths:
    text = open(path, encoding="utf-8").read()
    if not re.search(r"\.py(?!\w)", text):
        continue
    checked += 1
    got = ignored(text)
    if isinstance(got, str):
        print(f"error: {path}: the __pycache__/ check could not judge it: {got}", file=sys.stderr)
        failed = True
    elif not got:
        print(f"error: {path}: writes Python files, but git does not ignore __pycache__/ in its workspace, so a test run leaves the tree dirty", file=sys.stderr)
        failed = True
if not failed:
    print(f"__pycache__/ ignored in all {checked} Python scaffolds, and on {len(FIXED)} fixed forms the check judges right")
sys.exit(1 if failed else 0)
PY

# A repository secret is readable by any workflow a branch push can add, so a
# job that reads one keeps it in an environment, whose required reviewer gates
# each run. Any use of the `secrets` context inside ${{ }} counts, in any case
# and form (dotted, indexed, whole), except the per-run GITHUB_TOKEN; text in
# an expression's '...' string literals does not. A job that calls a reusable
# workflow takes no environment, so it may not pass one at all: the called job
# reads it under its own environment. (`secrets: inherit` is no expression and
# passes.)
python3 - <<'PY'
import glob
import re
import sys

import yaml

TOKEN_INDEX = re.compile(r"\bsecrets\s*\[\s*'github_token'\s*\]", re.I)
LITERAL = re.compile(r"'(?:[^']|'')*'")
SECRET = re.compile(r"(?<![\w.\-])secrets(?![\w\-])(?!\s*\.\s*github_token\b)", re.I)


def expressions(text):
    """Each ${{ }} body, ended by the first }} outside a '...' literal, as GitHub reads it."""
    start = text.find("${{")
    while start != -1:
        i, quoted = start + 3, False
        while i < len(text):
            if text[i] == "'":
                quoted = not quoted  # '' inside a literal toggles twice: an escaped quote
            elif not quoted and text.startswith("}}", i):
                break
            i += 1
        yield text[start + 3:i]
        start = text.find("${{", i + 2)


def reads_secret(value):
    if isinstance(value, dict):
        return any(reads_secret(k) or reads_secret(v) for k, v in value.items())
    if isinstance(value, list):
        return any(reads_secret(v) for v in value)
    if not isinstance(value, str):
        return False
    for expr in expressions(value):
        expr = LITERAL.sub("''", TOKEN_INDEX.sub("", expr))
        if SECRET.search(expr):
            return True
    return False


failed = False
paths = sorted(glob.glob(".github/workflows/*.yml") + glob.glob(".github/workflows/*.yaml"))
for path in paths:
    try:
        workflow = yaml.safe_load(open(path, encoding="utf-8"))
    except (OSError, UnicodeDecodeError, yaml.YAMLError) as e:
        print(f"error: {path}: failed to parse: {e}", file=sys.stderr)
        failed = True
        continue
    workflow = workflow if isinstance(workflow, dict) else {}
    top_level = reads_secret(workflow.get("env"))
    jobs = workflow.get("jobs") if isinstance(workflow.get("jobs"), dict) else {}
    for name, job in jobs.items():
        job = job if isinstance(job, dict) else {}
        if "uses" in job:
            if not reads_secret(job):  # workflow-level env never reaches a called workflow
                continue
            print(f"error: {path}: job '{name}' passes a secret to a reusable workflow; "
                  "read it in the called job, under an environment", file=sys.stderr)
            failed = True
        elif (top_level or reads_secret(job)) and not job.get("environment"):
            print(f"error: {path}: job '{name}' reads a secret without an 'environment:'; "
                  "move the secret into an environment with a required reviewer", file=sys.stderr)
            failed = True
if not failed:
    print(f"every job that reads a secret has an environment, in {len(paths)} workflows")
sys.exit(1 if failed else 0)
PY

# The evals job summary is the version-bump gate, so it must never pass a run
# that evaluated nothing, stopped early, or left a case unscored or below the
# threshold while the runner exited 0. This pins a fixed set of empty, partial,
# missing, unscored and failing results, complete results that must pass, and a
# runner failure, which is the eval step's own; it is not an exhaustive test.
python3 - <<'PY'
import json
import os
import subprocess
import sys
import tempfile

ONE_CASE = [{"name": "s/c", "aggregates": {"score": 1}, "arms": {"with": [{"score": 1}]}}]
ZERO = {"name": "s/z", "aggregates": {"score": 0}, "arms": {"with": [{"score": 0}]}}
HALF = [{"name": "s/h", "aggregates": {"score": 0.5}, "arms": {"with": [{"score": 0.5}]}}]
WHY = "no usable score or scored below the threshold"
EXPECT = [  # (result document or None for a missing file, runner code, exit status, text the summary must hold)
    ({"cases": []}, "0", 1, ["No case ran under `--case` ` * `"]),
    ({"partial": True, "partialReason": "interrupted", "cases": []}, "0", 1,
     ["Stopped early: the run was interrupted.", "nothing was evaluated"]),
    ({"partial": True, "partialReason": "cost_ceiling", "cases": ONE_CASE}, "0", 1,
     ["| s/c | 1.00 | 1/1 |", "Stopped early: the --max-cost-usd ceiling was hit"]),
    (None, "0", 1, ["No readable result: the runner exited with code 0"]),
    ({"cases": ONE_CASE}, "0", 0, ["| s/c | 1.00 | 1/1 |"]),
    ({"cases": [{}]}, "0", 1, ["| ? | ? | ? |", WHY]),
    ({"cases": [ZERO]}, "0", 1, ["| s/z | 0.00 | 0/1 |", WHY]),
    ({"cases": ONE_CASE + [ZERO]}, "0", 1, ["| s/c | 1.00 | 1/1 |", "| s/z | 0.00 | 0/1 |", WHY]),
    ({"cases": [{"name": "s/n", "aggregates": {"score": float("nan")}}]}, "0", 1, ["| s/n | ? | ? |", WHY]),
    ({"cases": [{"name": "s/l", "aggregates": [1]}]}, "0", 1, ["| s/l | ? | ? |", WHY]),
    ({"cases": [{"name": "s/r", "aggregates": {"score": 0.999}}]}, "0", 1, ["| s/r | 0.999 | ? |", WHY]),
    ({"suite": {"threshold": 0.4}, "cases": HALF}, "0", 0, ["| s/h | 0.50 | 1/1 |"]),
    ({"suite": {"threshold": 0.5}, "cases": HALF}, "0", 0, ["| s/h | 0.50 | 1/1 |"]),
    ({"cases": [{"name": "s/d", "aggregates": {"score": 1}}]}, "0", 0, ["| s/d | 1.00 | ? |"]),
    ({"cases": [ZERO]}, "1", 0, ["| s/z | 0.00 | 0/1 |"]),
]
failed = False
with tempfile.TemporaryDirectory() as tmp:
    for i, (doc, code, want, texts) in enumerate(EXPECT):
        path = os.path.join(tmp, f"{i}.json")
        if doc is not None:
            with open(path, "w", encoding="utf-8") as f:
                json.dump(doc, f)
        run = subprocess.run([sys.executable, "-I", "scripts/eval-summary.py", path, code, "*"],
                             stdout=subprocess.PIPE, encoding="utf-8")
        got = run.returncode
        for text in texts:
            if text not in run.stdout:
                print(f"error: scripts/eval-summary.py does not print {text!r} on {json.dumps(doc)} "
                      f"with runner code {code}", file=sys.stderr)
                failed = True
        if got != want:
            print(f"error: scripts/eval-summary.py exited {got}, not {want}, on {json.dumps(doc)} "
                  f"with runner code {code}", file=sys.stderr)
            failed = True
if not failed:
    print(f"scripts/eval-summary.py gives the expected exit status and text on {len(EXPECT)} fixed results")
sys.exit(1 if failed else 0)
PY

# The evals workflow copies each run's trace into its artifact when asked. The
# copy must never fail or hang the job (each run here gets 60 seconds), and must
# take only a regular file reached through no symlink below its top-level
# directory and with no other link, so that no other file on the runner reaches
# a public artifact. It copies each trace byte for byte, keeps the first of two
# traces with one target, and prints no value from the results into the public
# job log but a run's sanitized target. This pins a fixed set of results; it is
# not an exhaustive test.
python3 - <<'PY'
import json
import os
import subprocess
import sys
import tempfile

failed = False


def fail(message):
    global failed
    print(f"error: scripts/eval-traces.py {message}", file=sys.stderr)
    failed = True


def run(tmp, doc):
    path, dest = os.path.join(tmp, "result.json"), os.path.join(tmp, "traces")
    if doc is not None:
        with open(path, "wb") as f:
            f.write(doc if isinstance(doc, bytes) else
                    (doc if isinstance(doc, str) else json.dumps(doc)).encode("utf-8"))
    try:
        done = subprocess.run([sys.executable, "-I", "scripts/eval-traces.py", path, dest],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60)
        got, run.out = done.returncode, done.stdout
    except subprocess.TimeoutExpired:
        fail(f"did not exit within 60s on {doc!r}: it waited on a trace it must skip")
        got, run.out = 0, ""
    if got != 0:
        fail(f"exited {got}, not 0, on {doc!r}")
    return sorted(os.path.relpath(os.path.join(d, f), dest)
                  for d, _, fs in os.walk(dest) for f in fs)


MARKER = "read-from-the-result"
ARM = "../../escaped"  # an arm key is read from the result too
UNREADABLE = (None, "not json", [], {"cases": 3}, {"cases": [{"name": "s/c", "arms": {"with": 1}}]},
              b'{"cases": [{"name": "' + MARKER.encode() + b'"}]}\xff')
for doc in UNREADABLE:
    with tempfile.TemporaryDirectory() as tmp:
        if run(tmp, doc):
            fail(f"copied a trace from {doc!r}")
        if MARKER in run.out:
            fail(f"printed a value it read from {doc!r} into the public job log")
with tempfile.TemporaryDirectory() as tmp:
    # Resolved below its top-level directory only: on macOS $TMPDIR lies under
    # the /var symlink, which the script must accept, as it does the runner's
    # own temporary paths, but a symlink deeper in $TMPDIR is one it must skip.
    top = os.sep + tmp.split(os.sep)[1]
    tmp = os.path.join(top, os.path.relpath(os.path.realpath(tmp), os.path.realpath(top)))
    real = os.path.join(tmp, "real")
    os.mkdir(real)
    trace = os.path.join(real, "trace.jsonl")
    with open(trace, "w", encoding="utf-8") as f:
        f.write("{}\n")
    first, second = os.path.join(real, "first.jsonl"), os.path.join(real, "second.jsonl")
    for path in (first, second):  # two cases that reduce to one target: the first wins
        with open(path, "w", encoding="utf-8") as f:
            f.write(path + "\n")
    os.symlink(trace, os.path.join(tmp, "file-link.jsonl"))
    os.symlink(real, os.path.join(tmp, "dir-link"))
    os.mkfifo(os.path.join(tmp, "fifo.jsonl"))
    with open(os.path.join(tmp, "other"), "w", encoding="utf-8") as f:
        f.write("another file on the runner\n")
    os.link(os.path.join(tmp, "other"), os.path.join(tmp, "hard.jsonl"))
    runs = [{"tracePath": trace}, {"tracePath": os.path.join(tmp, "file-link.jsonl")},
            {"tracePath": os.path.join(tmp, "dir-link", "trace.jsonl")}, {"tracePath": real},
            {"tracePath": os.path.join(tmp, "missing.jsonl")}, {"tracePath": os.path.join(tmp, "fifo.jsonl")}, {}, {"tracePath": tmp + "/nul\0.jsonl"}, {"tracePath": os.path.join(tmp, "hard.jsonl")}, {"tracePath": trace}]
    doc = {"cases": [{"name": "s/c", "arms": {"with": runs}},
                     {"name": "s/a b", "arms": {"with": [{"tracePath": first}]}},
                     {"name": "s/a_b", "arms": {"with": [{"tracePath": second}]}},
                     {"name": "../x", "arms": {"with": [{"tracePath": trace}]}},
                     {"name": "s/arm", "arms": {ARM: [{"tracePath": trace}, {"tracePath": os.path.join(tmp, "gone")}]}},
                     {"name": {"k": MARKER}, "arms": {"with": [{"tracePath": trace},
                                                               {"tracePath": os.path.join(tmp, MARKER)}]}}]}
    want = {os.path.join("_..", "x", "with-run1.jsonl"): trace, os.path.join("s", "a_b", "with-run1.jsonl"): first,
            os.path.join("s", "c", "with-run1.jsonl"): trace, os.path.join("s", "c", "with-run10.jsonl"): trace, os.path.join("_unnamed", "with-run1.jsonl"): trace,
            os.path.join("s", "arm", ".._.._escaped-run1.jsonl"): trace}
    got = run(tmp, doc)
    if got != sorted(want):
        fail(f"copied {got}, not {sorted(want)}")
    for target in set(got) & set(want):
        with open(os.path.join(tmp, "traces", target), "rb") as a, open(want[target], "rb") as b:
            if a.read() != b.read():
                fail(f"{target} does not hold the bytes of {want[target]}")
    if MARKER in run.out or ARM in run.out:
        fail("printed a value it read from the result into the public job log")

# The workflow runs on macOS, which this CI does not: simulate its two
# differences. /tmp and /var are system symlinks at the top level, and fcntl's
# F_GETPATH, not /proc, names the file a descriptor opened.
import importlib.util
import types
sys.dont_write_bytecode = True  # keep scripts/__pycache__/ out of the tree
spec = importlib.util.spec_from_file_location("eval_traces", "scripts/eval-traces.py")
traces = importlib.util.module_from_spec(spec)
spec.loader.exec_module(traces)
real_realpath, real_isdir, real_fcntl = os.path.realpath, os.path.isdir, traces.fcntl
with tempfile.TemporaryDirectory() as tmp:
    tmp = real_realpath(tmp)
    top, rest = tmp.split(os.sep, 2)[1:]
    os.mkdir(os.path.join(tmp, "out"))
    trace = os.path.join(tmp, "out", "trace.jsonl")
    with open(trace, "w", encoding="utf-8") as f:
        f.write("{}\n")
    linked = os.path.join(os.sep + "linked-top", rest, "out", "trace.jsonl")
    try:
        os.path.realpath = lambda p: os.sep + top if p == os.sep + "linked-top" else real_realpath(p)
        try:
            traces.copy(linked, os.path.join(tmp, "copies", "linked.jsonl"))
        except OSError as e:
            fail(f"skipped a trace under a top-level symlink such as macOS's /var ({e})")
        os.path.realpath = real_realpath
        # A fake F_GETPATH, with /proc hidden, so this runs on Linux and macOS
        # alike: it names the trace itself, then a file elsewhere.
        os.path.isdir = lambda p: p != "/proc/self/fd" and real_isdir(p)
        for answer, want in ((trace, True), ("/elsewhere", False)):
            def getpath(fd, cmd, buf, answer=answer):
                return os.fsencode(answer).ljust(len(buf), b"\0")
            traces.fcntl = types.SimpleNamespace(F_GETPATH=50, fcntl=getpath)
            try:
                traces.copy(trace, os.path.join(tmp, "copies", f"getpath-{want}.jsonl"))
                copied = True
            except OSError:
                copied = False
            if copied != want:
                fail("trusted a file F_GETPATH placed elsewhere" if copied else "skipped a trace F_GETPATH confirmed")
    finally:
        os.path.realpath, os.path.isdir, traces.fcntl = real_realpath, real_isdir, real_fcntl
if not failed:
    print(f"scripts/eval-traces.py copies only the traces it must, byte for byte, prints no value it read but a sanitized target, and never fails or hangs, on {len(UNREADABLE) + 1} fixed results, and on a simulated macOS copies a trace under a top-level symlink and trusts only the file F_GETPATH names")
sys.exit(1 if failed else 0)
PY

base="${1:-}"
[ -z "$base" ] && exit 0
if ! git rev-parse --verify --quiet "$base^{commit}" >/dev/null; then
  echo "error: base ref '$base' not found. Fetch it first (git fetch origin main)." >&2
  exit 1
fi

# Claude Code compares plugin.json's version, not the git commit, so a change to
# what the plugin ships without a higher version never reaches existing installs.
# Both sides come from commits, so uncommitted work can't pass here and fail in CI.
# What changed is measured from the fork point; the version to beat is the base
# tip's, which is what CI's merge checkout sees once the base has moved on.
shipped=(skills output-styles .claude-plugin/plugin.json)
fork_point="$(git merge-base "$base" HEAD)"
if git diff --quiet "$fork_point" HEAD -- "${shipped[@]}"; then
  echo "${shipped[*]} unchanged since $base: no version bump needed."
  exit 0
fi
python3 - "$base" <<'PY'
import json
import subprocess
import sys

def version(commit):
    manifest = subprocess.run(["git", "show", f"{commit}:.claude-plugin/plugin.json"],
                              capture_output=True, text=True, check=True).stdout
    raw = json.loads(manifest)["version"]
    try:
        return raw, tuple(int(part) for part in raw.split("."))
    except ValueError:
        sys.exit(f"error: plugin.json version '{raw}' is not dotted numbers")

(old, old_key), (new, new_key) = version(sys.argv[1]), version("HEAD")
if new_key <= old_key:
    sys.exit(f"error: what the plugin ships changed but .claude-plugin/plugin.json version went {old} -> {new}.\n"
             "Raise it: Claude Code compares that field, so a change without a higher version never reaches existing installs.")
print(f"plugin.json version bumped: {old} -> {new}")
PY
