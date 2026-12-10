#!/usr/bin/env python3
"""An AI reviewer for smashtb, asking opencode to review a pull request of
a repository, using that repository' reviewer agent.

Point SMASHTB_REVIEWER at this file. smashtb runs it in two ways:

    opencode_reviewer.py start <label> <url> <sha>
    opencode_reviewer.py status <id>

* `start` answers "skip <reason>" when the label is not one to review, or the
  pull request is not one of the repository reviewed, and otherwise
  "started <id>", then does the review before it exits. It checks the pull
  request out, with its base as the branch main, has opencode review it with
  the agent in ~/dev/opencode-mono-clone/.opencode/agents/reviewer.md, and
  writes opencode's answer, Markdown, to a file.
* `status` answers "running", or "done <file>" once that file is written.

opencode is asked to give each finding as a list item whose text starts, after
the item's number or bullet and any checkbox, with a pointer to the code, in
backticks, with lines as they are at the pull request's head:
`code/src/foo/foo.ml:58`, or `code/src/foo/foo.ml:58-63`.

The checkout borrows the objects of the clone in ~/dev/opencode-mono-clone, so
that only what that clone lacks is fetched, with gh's credentials. It is removed
once the review is over. The repository reviewed is the one that clone was
made from, its remote origin on GitHub: to review another one, change CLONE
below.

Of the agent file, only the instructions are used, not the frontmatter, so the
rules here apply: the agent can read, search and list files, and run shell
commands, such as git diff, git log or grep, but only in a sandbox made with
bubblewrap (bwrap), which must be installed. Commands cannot write anywhere but
in a /tmp of their own, which is thrown away, have no network, and do not see
your home directory, but for the checkout. So the agent cannot change anything
or post to GitHub. opencode runs with a private server (--standalone), so that
your opencode service and its sessions are left alone, and without the
checkout's own opencode config, which the pull request could change.

Environment, all optional:

  OPENCODE_REVIEWER_LABELS  the labels to review, separated by commas, case ignored,
                            e.g. review-P0,review-P1; all by default
  OPENCODE_REVIEWER_MODEL   the model, as opencode's --model takes it; opencode's
                            default model otherwise
  OPENCODE_REVIEWER_DIR     where the reviews go, one directory each;
                            $XDG_STATE_HOME/smashtb/opencode-reviews by default

Each review's directory holds opencode's events and logs, and review.md, or
error.txt when the review failed; and the checkout, while the review runs.
"""

import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time

# A clone of the only repository reviewed, which is its remote origin on GitHub:
# the agent is read there, and checkouts borrow its objects.
CLONE = os.path.expanduser("~/dev/opencode-mono-clone")
AGENT_FILE = os.path.join(CLONE, ".opencode", "agents", "reviewer.md")

PR_URL = re.compile(r"https://github\.com/([^/]+)/([^/]+)/pull/([0-9]+)")
# A remote on GitHub: https://github.com/o/r.git, git@github.com:o/r, ...
GITHUB_REMOTE = re.compile(r"(?:https://|ssh://)?(?:[^@/]+@)?github\.com[:/]"
                           r"([^/]+)/([^/]+?)(?:\.git)?/?")
REVIEW_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
AGENT = "smashtb-reviewer"
# Where commands find programs, in the sandbox, where your home is hidden.
SANDBOX_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# The agent's rules. They apply in order, the last that matches winning, after
# opencode's own defaults: everything is denied, then reading, searching and
# listing files and running commands are allowed, but reading secrets. opencode
# asks for "external_directory" before a command changes to a directory out of
# the working directory: that stays denied.
PERMISSIONS = [
    {"action": "*", "resource": "*", "effect": "deny"},
    {"action": "read", "resource": "*", "effect": "allow"},
    {"action": "grep", "resource": "*", "effect": "allow"},
    {"action": "glob", "resource": "*", "effect": "allow"},
    {"action": "list", "resource": "*", "effect": "allow"},
    {"action": "shell", "resource": "*", "effect": "allow"},
    {"action": "read", "resource": "*.env", "effect": "deny"},
    {"action": "read", "resource": "*.env.*", "effect": "deny"},
]

PROMPT = """\
Review GitHub pull request {ref}: "{title}", by {author}.{draft} smashtb's \
classifier labelled it {label}. Its description is at the end.

Your working directory is a git checkout of it, made for this review, without \
jj: HEAD is the pull request's head, commit {head}, and the branch main is the \
tip of its base branch on GitHub, {base}.

You can run shell commands, but in a sandbox: nothing can be written but in \
/tmp, there is no network, and of your home directory only the working \
directory is there. So do not try to build, test or install anything.

Your last message is the review, shown as Markdown next to the pull request: \
put all of it there, and nothing else.

Give each finding as an item of a list, whose text starts with a pointer to \
the code it is about, in backticks, right after the item's number or bullet and \
its checkbox, if it has one: the file's path from the root of the repository, a \
colon, and the line in the file as it is at HEAD, such as \
`code/src/foo/foo.ml:58`, or its first and last lines, such as \
`code/src/foo/foo.ml:58-63`. The review may be parsed, to post each finding on \
GitHub as a comment on the lines it points at. So give one pointer per item: a \
finding about several places points at the main one, and names the others in \
its text. Point at lines that the diff shows when you can, and at the closest \
one when a finding is about no line in particular, such as a missing test.

Description:

{body}
"""


class Failure(Exception):
    pass


def tell(msg):
    """Say [msg] where smashtb shows it: in run.sh's terminal."""
    print(msg, file=sys.stderr, flush=True)


def fail(msg):
    tell("opencode_reviewer: " + msg)
    sys.exit(1)


def reviews_dir():
    d = os.environ.get("OPENCODE_REVIEWER_DIR")
    if d:
        return os.path.abspath(os.path.expanduser(d))
    state = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
    return os.path.join(state, "smashtb", "opencode-reviews")


def run(argv, cwd=None, what=None):
    """What [argv] prints, or Failure with what went wrong, saying [what] was
    run, or the start of [argv]."""
    what = what or " ".join([os.path.basename(argv[0])] + argv[1:3])
    try:
        p = subprocess.run(argv, cwd=cwd, stdin=subprocess.DEVNULL,
                           capture_output=True, text=True)
    except OSError as e:
        raise Failure("could not run %s: %s" % (argv[0], e.strerror or e))
    if p.returncode != 0:
        said = (p.stderr or p.stdout).strip().splitlines()
        raise Failure("%s failed: %s" % (what, said[-1] if said else
                                         "exit code %d" % p.returncode))
    return p.stdout


def write(path, text):
    """Write [path] whole or not at all, as `status` may look at any time."""
    with open(path + ".new", "w", encoding="utf-8") as f:
        f.write(text)
    os.replace(path + ".new", path)


def instructions(agent):
    """The instructions in an opencode agent file: what follows its frontmatter,
    if it has one. opencode makes the agent's system prompt of them."""
    lines = agent.splitlines(keepends=True)
    if lines and lines[0].strip() == "---":
        for i in range(1, len(lines)):
            if lines[i].strip() == "---":
                return "".join(lines[i + 1:]).strip()
    return agent.strip()


def reviewed_repo():
    """owner/repo of the repository reviewed: the origin of CLONE."""
    try:
        origin = run(["git", "remote", "get-url", "origin"], cwd=CLONE).strip()
    except Failure as e:
        fail("cannot tell which repository %s is a clone of: %s" % (CLONE, e))
    m = GITHUB_REMOTE.fullmatch(origin)
    if not m:
        fail("the origin of %s is not a repository on github.com: %s" % (CLONE, origin))
    return "%s/%s" % m.groups()


def check_out(d, gh, repo, number, base):
    """Check the pull request out in d/checkout, at its head, with the tip of its
    base as the branch main, as the agent reviews what HEAD has that main has
    not. The checkout borrows CLONE's objects, so that only what CLONE lacks is
    fetched, and gh gives git its credentials. Return the checkout, the objects
    it borrows, and the commit checked out."""
    checkout = os.path.join(d, "checkout")
    objects = run(["git", "rev-parse", "--path-format=absolute", "--git-path", "objects"],
                  cwd=CLONE).strip()
    run(["git", "init", "--quiet", checkout])
    write(os.path.join(checkout, ".git", "objects", "info", "alternates"), objects + "\n")
    pull = "refs/pull/%s/head" % number
    run(["git", "-c", "credential.helper=",
         "-c", "credential.helper=!%s auth git-credential" % shlex.quote(gh),
         "fetch", "--quiet", "--no-tags", "--update-head-ok", "https://github.com/" + repo,
         "+refs/heads/%s:refs/heads/main" % base, "+%s:%s" % (pull, pull)],
        cwd=checkout, what="fetching the pull request and %s from GitHub" % base)
    run(["git", "checkout", "--quiet", "--detach", pull], cwd=checkout)
    return checkout, objects, run(["git", "rev-parse", "HEAD"], cwd=checkout).strip()


def sandbox_shell(d, bwrap, bash, workdir, objects):
    """A bash for opencode, that runs each command in a sandbox. opencode runs
    commands as `$SHELL -c <command>`, so this is a script named bash, which
    opencode reads as bash, that has bwrap run bash with: everything read-only;
    a /tmp, /run and home directory of their own, empty, so that sockets there,
    of ssh-agent, D-Bus or Docker, cannot be reached; the working directory back,
    and the git objects it borrows; no network; a process namespace of its own;
    nothing from the environment but what is set here; and an end with its
    parent, as opencode runs commands in a session of their own, which stopping
    the review's process group misses."""
    home = os.path.expanduser("~")
    argv = [bwrap, "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc",
            "--tmpfs", "/tmp", "--tmpfs", "/run", "--tmpfs", home,
            "--ro-bind", objects, objects, "--ro-bind", workdir, workdir,
            "--unshare-all", "--die-with-parent", "--clearenv",
            "--setenv", "PATH", SANDBOX_PATH, "--setenv", "HOME", home,
            "--setenv", "TERM", "dumb"]
    for name in ("LANG", "LC_ALL"):
        if os.environ.get(name):
            argv += ["--setenv", name, os.environ[name]]
    argv += [bash, "--noprofile", "--norc"]
    path = os.path.join(d, "bin", "bash")
    os.makedirs(os.path.dirname(path))
    write(path, "#!/bin/sh\n# opencode's shell, written by opencode_reviewer.py\n"
          "exec %s \"$@\"\n" % " ".join(shlex.quote(a) for a in argv))
    os.chmod(path, 0o755)
    return path


def start(label, url, sha):
    m = PR_URL.fullmatch(url)
    if not m:
        fail("not a pull request on github.com: %r" % url)
    owner, repo, number = m.groups()
    labels = [s.strip() for s in os.environ.get("OPENCODE_REVIEWER_LABELS", "").split(",")
              if s.strip()]
    if labels and label.casefold() not in [s.casefold() for s in labels]:
        print("skip %s is not one of %s" % (label, ", ".join(labels)))
        return
    reviewed = reviewed_repo()
    if ("%s/%s" % (owner, repo)).lower() != reviewed.lower():
        print("skip only pull requests of %s are reviewed" % reviewed)
        return
    opencode = shutil.which("opencode") or fail("opencode is not in PATH")
    gh = shutil.which("gh") or fail("gh is not in PATH")
    bwrap = (shutil.which("bwrap")
             or fail("bwrap is not in PATH, so the agent's commands cannot be sandboxed"))
    bash = shutil.which("bash", path=SANDBOX_PATH) or fail("bash is not in " + SANDBOX_PATH)
    if not os.path.isfile(AGENT_FILE):
        fail("there is no reviewer agent at " + AGENT_FILE)
    sweep()
    review_id = "%s-%s-%s-%s-%s" % (owner, repo, number, sha[:7],
                                    time.strftime("%Y%m%dT%H%M%S"))
    d = os.path.join(reviews_dir(), review_id)
    os.makedirs(d)
    write(os.path.join(d, "meta.json"), json.dumps({
        "url": url, "sha": sha, "label": label, "pid": os.getpid(),
        "started": time.time(),
    }, indent=1))
    print("started " + review_id, flush=True)
    try:
        review(d, gh, opencode, bwrap, bash, owner, repo, number, url, sha, label)
    except Exception as e:
        why = str(e) if isinstance(e, Failure) else "%s: %s" % (type(e).__name__, e)
        write(os.path.join(d, "error.txt"), why + "\n")
        fail(why)
    finally:
        shutil.rmtree(os.path.join(d, "checkout"), ignore_errors=True)


def review(d, gh, opencode, bwrap, bash, owner, repo, number, url, sha, label):
    ref = "%s/%s#%s" % (owner, repo, number)
    os.environ["GIT_TERMINAL_PROMPT"] = "0"
    tell("fetching %s with gh" % ref)
    pr = json.loads(run([gh, "pr", "view", url, "--json",
                         "title,body,author,baseRefName,isDraft"]))
    with open(AGENT_FILE, encoding="utf-8") as f:
        system = instructions(f.read())
    tell("checking %s out" % ref)
    checkout, objects, head = check_out(d, gh, "%s/%s" % (owner, repo), number,
                                        pr["baseRefName"])
    shell = sandbox_shell(d, bwrap, bash, checkout, objects)
    prompt = PROMPT.format(
        ref=ref, title=pr["title"], author=(pr.get("author") or {}).get("login", "?"),
        draft=" It is a draft." if pr.get("isDraft") else "",
        label=label, head=head[:10], base=pr["baseRefName"],
        body=pr.get("body", "").strip() or "(none)",
    )

    cmd = [opencode, "run", "--standalone", "--archived", "--agent", AGENT,
           "--format", "json", "--title", "smashtb review of " + ref]
    model = os.environ.get("OPENCODE_REVIEWER_MODEL")
    if model:
        cmd += ["--model", model]
    cmd.append(prompt)
    # This config comes last, so its shell wins over yours.
    config = {"shell": shell, "agents": {AGENT: {
        "description": "Reviews a pull request for smashtb, as " + AGENT_FILE + " says",
        "mode": "primary",
        "hidden": True,
        "system": system,
        "permissions": PERMISSIONS,
    }}}
    # The checkout's own config is left out, as the pull request could change it.
    env = dict(os.environ, SHELL=shell, OPENCODE_CONFIG_CONTENT=json.dumps(config),
               OPENCODE_DISABLE_PROJECT_CONFIG="1")
    tell("asking opencode to review %s, in %s" % (ref, checkout))
    texts, cost = ask_opencode(cmd, checkout, env, d)
    if not texts:
        raise Failure("opencode gave no review; see %s" % d)

    moved = ""
    if head != sha:
        moved = ("> This reviews commit %s: the pull request moved on to it from %s "
                 "since smashtb asked.\n\n" % (head[:7], sha[:7]))
    path = os.path.join(d, "review.md")
    write(path, "<!-- opencode's review of %s at %s -->\n\n%s%s\n" % (url, head, moved, texts))
    tell("review of %s written to %s, for $%.4f" % (ref, path, cost))


def ask_opencode(cmd, workdir, env, d):
    """Run opencode, and return the text of its last step, its answer, and what
    it cost. Its events go to events.jsonl, its logs to opencode.log."""
    # The text parts of each step, by part, as a part can be sent again.
    steps = []
    cost = 0.0
    errors = []
    with open(os.path.join(d, "events.jsonl"), "w", encoding="utf-8") as events, \
            open(os.path.join(d, "opencode.log"), "w", encoding="utf-8") as logs:
        try:
            proc = subprocess.Popen(cmd, cwd=workdir, env=env, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=logs, text=True)
        except OSError as e:
            raise Failure("could not run opencode: %s" % (e.strerror or e))
        for line in proc.stdout:
            events.write(line)
            events.flush()
            try:
                e = json.loads(line)
            except ValueError:
                continue
            kind = e.get("type")
            part = e.get("part") or {}
            if kind == "step_start" or not steps:
                steps.append({})
            if kind == "text":
                steps[-1][part.get("id")] = part.get("text") or ""
            elif kind == "step_finish":
                cost += part.get("cost") or 0
            elif kind == "error":
                errors.append(error_message(e.get("error") or e))
            elif kind == "tool_use":
                # Say what it reads, looks for or runs: {"path": ...}, {"command": ...}.
                state = part.get("state") or {}
                args = state.get("input") or {}
                what = (" ".join(v for v in args.values() if isinstance(v, str))
                        if isinstance(args, dict) else "")
                tell("opencode %s %s" % (part.get("tool") or "uses a tool", what[:150]))
        code = proc.wait()
    if code != 0 or errors:
        log = os.path.join(d, "opencode.log")
        if errors:
            why = errors[-1]
        else:
            with open(log, encoding="utf-8", errors="replace") as f:
                said = [s.strip() for s in f if s.strip()]
            why = "exit code %d%s" % (code, ": " + said[-1] if said else "")
        raise Failure("opencode failed, %s; see %s" % (why, log))
    for step in reversed(steps):
        text = "\n\n".join(t.strip() for t in step.values() if t.strip())
        if text:
            return text, cost
    return "", cost


def error_message(err):
    """What an error event of opencode's says, as best it can be told."""
    if isinstance(err, dict):
        data = err.get("data")
        for msg in (data.get("message") if isinstance(data, dict) else None,
                    err.get("message"), err.get("name")):
            if isinstance(msg, str) and msg:
                return msg[:500]
    return json.dumps(err)[:500]


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


def review_pid(d):
    """The process of the review in [d], from its meta.json."""
    with open(os.path.join(d, "meta.json"), encoding="utf-8") as f:
        return json.load(f)["pid"]


def sweep():
    """Remove the checkouts left by reviews that are over: smashtb stops a review
    that runs for too long before it can remove its own."""
    root = reviews_dir()
    try:
        names = os.listdir(root)
    except FileNotFoundError:
        return
    for name in names:
        checkout = os.path.join(root, name, "checkout")
        if not os.path.isdir(checkout):
            continue
        try:
            pid = review_pid(os.path.join(root, name))
        except (OSError, ValueError, KeyError):
            continue
        if not alive(pid):
            tell("removing the checkout of %s, which is over" % name)
            shutil.rmtree(checkout, ignore_errors=True)


def status(review_id):
    if not REVIEW_ID.fullmatch(review_id):
        fail("not a review: %r" % review_id)
    d = os.path.join(reviews_dir(), review_id)
    if not os.path.isdir(d):
        fail("no review %s in %s" % (review_id, reviews_dir()))
    path = os.path.join(d, "review.md")
    if os.path.isfile(path):
        print("done " + path)
        return
    try:
        with open(os.path.join(d, "error.txt"), encoding="utf-8") as f:
            fail(f.read().strip())
    except FileNotFoundError:
        pass
    try:
        pid = review_pid(d)
    except (OSError, ValueError, KeyError) as e:
        fail("cannot read %s/meta.json: %s" % (d, e))
    if not alive(pid):
        fail("the review stopped before it was done; see %s" % d)
    print("running")


def main():
    args = sys.argv[1:]
    if len(args) == 4 and args[0] == "start":
        start(*args[1:])
    elif len(args) == 2 and args[0] == "status":
        status(args[1])
    else:
        fail("usage: opencode_reviewer.py start <label> <url> <sha> | status <id>")


if __name__ == "__main__":
    main()
