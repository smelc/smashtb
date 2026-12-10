#!/usr/bin/env python3
"""An AI reviewer for smashtb, asking opencode to review a pull request.

Point SMASHTB_REVIEWER at this file. smashtb runs it in two ways:

    opencode_reviewer.py start <label> <url> <sha>
    opencode_reviewer.py status <id>

* `start` answers "skip <reason>" when the label is not one to review,
  and otherwise "started <id>", then does the review before it exits.
  It fetches the pull request and its diff with gh, gives them to opencode,
  and writes opencode's answer, Markdown, to a file.
* `status` answers "running", or "done <file>" once that file is written.

opencode runs with a private server (--standalone), so that your opencode
service and its sessions are left alone, and with an agent of its own that can
read, search and list files, and run shell commands, such as git log or git
blame, but only in a sandbox made with bubblewrap (bwrap): commands cannot
write anywhere but in a /tmp of their own, which is thrown away, have no
network, and do not see your home directory, but for the clone they run in, nor
the .env files in it that git does not track. So the agent cannot change
anything or post to GitHub. Without bwrap, it cannot run commands at all.

Environment, all optional:

  OPENCODE_REVIEWER_LABELS  the labels to review, separated by commas, case ignored,
                            e.g. review-P0,review-P1; all by default
  OPENCODE_REVIEWER_REPOS   where clones of repositories are, as owner/repo=path
                            separated by commas. opencode runs in the clone of
                            the pull request's repository, at whatever commit
                            is checked out, to read the code around the diff;
                            without one, it only has the diff.
  OPENCODE_REVIEWER_MODEL   the model, as opencode's --model takes it; opencode's
                            default model otherwise
  OPENCODE_REVIEWER_DIR     where the reviews go, one directory each;
                            $XDG_STATE_HOME/smashtb/opencode-reviews by default

Each review's directory holds the diff opencode was given, opencode's events and
logs, and review.md, or error.txt when the review failed.
"""

import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time

PR_URL = re.compile(r"https://github\.com/([^/]+)/([^/]+)/pull/([0-9]+)")
REVIEW_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
AGENT = "smashtb-reviewer"
# Bytes of diff opencode is given at most. With a clone it can read the rest.
DIFF_MAX = 400_000
# Where commands find programs, in the sandbox, where your home is hidden.
SANDBOX_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"


def permissions(shell):
    """The agent's rules. They apply in order, the last that matches winning,
    after opencode's own defaults: everything is denied, then reading, searching
    and listing files are allowed, but for secrets, and with a sandbox, running
    commands. opencode asks for "external_directory" before a command changes
    to a directory out of the working directory: that stays denied."""
    return [
        {"action": "*", "resource": "*", "effect": "deny"},
        {"action": "read", "resource": "*", "effect": "allow"},
        {"action": "grep", "resource": "*", "effect": "allow"},
        {"action": "glob", "resource": "*", "effect": "allow"},
        {"action": "list", "resource": "*", "effect": "allow"},
        {"action": "read", "resource": "*.env", "effect": "deny"},
        {"action": "read", "resource": "*.env.*", "effect": "deny"},
    ] + ([{"action": "shell", "resource": "*", "effect": "allow"}] if shell else [])

PROMPT = """\
Review GitHub pull request {ref}: "{title}", by {author}, which merges \
{head} into {base}: {files} files changed, +{additions} -{deletions}.{draft} \
Its diff is attached{cut}, and its description is at the end.{label}

{where}

{tools}

Write the review in Markdown, for someone who will read it next to the diff:
- Start with a one-line verdict: approve, approve with nits, or changes needed.
- Then the findings, most important first, each with its file and line, what \
is wrong, why it matters, and a fix. Bugs, security holes, data loss and broken \
compatibility come first; style comes last, if at all.
- Do not describe or summarize the change: the reader has the diff. If you \
found nothing, say so in one line.
- Your answer is the review and nothing else: no preamble, no closing words.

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


def clones():
    """owner/repo, lower-cased -> the path of its clone."""
    out = {}
    for pair in os.environ.get("OPENCODE_REVIEWER_REPOS", "").split(","):
        if not pair.strip():
            continue
        repo, sep, path = pair.partition("=")
        if not sep or repo.count("/") != 1 or not path.strip():
            fail("OPENCODE_REVIEWER_REPOS: %r is not owner/repo=path" % pair)
        out[repo.strip().lower()] = os.path.abspath(os.path.expanduser(path.strip()))
    return out


def run(argv, cwd=None):
    """What [argv] prints, or Failure with what went wrong."""
    try:
        p = subprocess.run(argv, cwd=cwd, stdin=subprocess.DEVNULL,
                           capture_output=True, text=True)
    except OSError as e:
        raise Failure("could not run %s: %s" % (argv[0], e.strerror or e))
    if p.returncode != 0:
        said = (p.stderr or p.stdout).strip().splitlines()
        raise Failure("%s failed: %s" % (" ".join([os.path.basename(argv[0])] + argv[1:3]),
                                         said[-1] if said else
                                         "exit code %d" % p.returncode))
    return p.stdout


def write(path, text):
    """Write [path] whole or not at all, as `status` may look at any time."""
    with open(path + ".new", "w", encoding="utf-8") as f:
        f.write(text)
    os.replace(path + ".new", path)


def env_files(root):
    """The .env files under [root] that git does not track, which may hold
    secrets. Tracked ones are left alone: they hold none, and emptying them would
    show as a change. Outside of a git repository, there are none."""
    try:
        out = run(["git", "ls-files", "-z", "--others", "--",
                   ":(glob)**/.env", ":(glob)**/.env.*"], cwd=root)
    except Failure:
        return []
    found = [os.path.join(root, f) for f in out.split("\0") if f]
    return [f for f in found if os.path.isfile(f) and not os.path.islink(f)]


def sandbox_shell(d, workdir):
    """A bash for opencode, that runs each command in a sandbox, or None without
    bwrap. opencode runs commands as `$SHELL -c <command>`, so this is a script
    named bash, which opencode reads as bash, that has bwrap run bash with:
    everything read-only; a /tmp, /run and home directory of their own, empty, so
    that sockets there, of ssh-agent, D-Bus or Docker, cannot be reached; the
    working directory back, with its untracked .env files made unreadable; no
    network; a process namespace of its own; nothing from the environment but
    what is set here; and an end with its parent, as opencode runs commands in a
    session of their own, which stopping the review's process group misses."""
    bwrap = shutil.which("bwrap")
    bash = shutil.which("bash", path=SANDBOX_PATH)
    if bwrap is None or bash is None:
        return None
    home = os.path.expanduser("~")
    argv = [bwrap, "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc",
            "--tmpfs", "/tmp", "--tmpfs", "/run", "--tmpfs", home,
            "--ro-bind", workdir, workdir]
    for f in env_files(workdir):
        argv += ["--ro-bind", "/dev/null", f]
    argv += ["--unshare-all", "--die-with-parent", "--clearenv",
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
    opencode = shutil.which("opencode") or fail("opencode is not in PATH")
    gh = shutil.which("gh") or fail("gh is not in PATH")
    clone = clones().get(("%s/%s" % (owner, repo)).lower())
    if clone is not None and not os.path.isdir(clone):
        fail("the clone of %s/%s, %s, is not a directory" % (owner, repo, clone))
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
        review(d, gh, opencode, owner, repo, number, url, sha, label, clone)
    except Exception as e:
        why = str(e) if isinstance(e, Failure) else "%s: %s" % (type(e).__name__, e)
        write(os.path.join(d, "error.txt"), why + "\n")
        fail(why)


def review(d, gh, opencode, owner, repo, number, url, sha, label, clone):
    ref = "%s/%s#%s" % (owner, repo, number)
    tell("fetching %s with gh" % ref)
    pr = json.loads(run([gh, "pr", "view", url, "--json",
                         "title,body,author,baseRefName,headRefName,headRefOid,"
                         "isDraft,additions,deletions,changedFiles"]))
    diff = run([gh, "pr", "diff", url])
    size = len(diff.encode("utf-8"))
    cut = ""
    if size > DIFF_MAX:
        diff = diff.encode("utf-8")[:DIFF_MAX].decode("utf-8", "ignore")
        diff = diff[:diff.rfind("\n") + 1]
        cut = " (cut short: it is %d bytes, of which you have the first %d)" % (size, DIFF_MAX)
    diff_path = os.path.join(d, "pr.diff")
    write(diff_path, diff)

    if clone is None:
        # Somewhere with nothing to read.
        workdir = os.path.join(d, "empty")
        os.makedirs(workdir)
        where = ("You have no checkout of %s/%s: review from the diff alone."
                 % (owner, repo))
    else:
        workdir = clone
        try:
            at = "at commit %s" % run(["git", "rev-parse", "--short", "HEAD"], cwd=clone).strip()
        except Failure:
            at = "at some commit"
        where = ("Your working directory is a clone of %s/%s, checked out %s, which "
                 "is not necessarily the pull request's base. Read, search and list "
                 "files there to understand the code the diff touches." % (owner, repo, at))
    shell = sandbox_shell(d, workdir)
    if shell is None:
        tell("bwrap or bash is not installed: opencode will not run commands")
        tools = ("You can only read files. You cannot run commands, change files or "
                 "reach the network: do not try.")
    else:
        tools = ("You can also run shell commands, for example git log, git blame or "
                 "git show to see the history of the code the diff touches. They run "
                 "in a sandbox: nothing can be written but in /tmp, there is no "
                 "network, and the home directory is hidden but for the working "
                 "directory. So do not try to build, test or install anything.")
    prompt = PROMPT.format(
        ref=ref, title=pr["title"], author=(pr.get("author") or {}).get("login", "?"),
        head=pr["headRefName"], base=pr["baseRefName"], files=pr["changedFiles"],
        additions=pr["additions"], deletions=pr["deletions"],
        draft=" It is a draft." if pr.get("isDraft") else "",
        cut=cut,
        label=" smashtb's classifier labelled it %s." % label,
        where=where,
        tools=tools,
        body=pr.get("body", "").strip() or "(none)",
    )

    cmd = [opencode, "run", "--standalone", "--archived", "--agent", AGENT,
           "--format", "json", "--title", "smashtb review of " + ref,
           "--file", diff_path]
    model = os.environ.get("OPENCODE_REVIEWER_MODEL")
    if model:
        cmd += ["--model", model]
    cmd.append(prompt)
    config = {"agents": {AGENT: {
        "description": "Reviews a pull request for smashtb, without changing anything",
        "mode": "primary",
        "hidden": True,
        "permissions": permissions(shell),
    }}}
    env = dict(os.environ)
    if shell is not None:
        # This config comes last, so its shell wins over yours and the clone's.
        config["shell"] = shell
        env["SHELL"] = shell
    env["OPENCODE_CONFIG_CONTENT"] = json.dumps(config)
    tell("asking opencode to review %s, in %s" % (ref, workdir))
    texts, cost = ask_opencode(cmd, workdir, env, d)
    if not texts:
        raise Failure("opencode gave no review; see %s" % d)

    moved = ""
    if pr["headRefOid"] != sha:
        moved = ("> This reviews commit %s: the pull request moved on to it from %s "
                 "since smashtb asked.\n\n" % (pr["headRefOid"][:7], sha[:7]))
    path = os.path.join(d, "review.md")
    write(path, "<!-- opencode's review of %s at %s -->\n\n%s%s\n"
          % (url, pr["headRefOid"], moved, texts))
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
                # Say what it reads or looks for: {"path": ...}, {"pattern": ...}.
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
        with open(os.path.join(d, "meta.json"), encoding="utf-8") as f:
            pid = json.load(f)["pid"]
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
