#!/usr/bin/env bash
# Build the app and serve it on the first free port at or after $PORT (8080 by
# default), scanning 32 ports in all.
#
# The sources are watched: dune rebuilds on every edit, and the browser reloads
# itself once the new build lands.
#
# GITHUB_TOKEN must be set: it is baked into _site/config.js so the page can
# authenticate against api.github.com. _site is gitignored; the token never
# leaves this machine except in the Authorization header sent to GitHub.
#
# SMASHTB_PR_CLASSIFIER, optional, names a program that prints a label for the
# pull request whose address it is given, https://github.com/owner/repo/pull/12.
# The server runs it for the page. SMASHTB_PR_TRUE_LABEL_COLORS=1 shows a label
# named like one of the repository's labels on GitHub in that label's colour.
#
# SMASHTB_REVIEWER, optional, names a program that starts an AI review of a
# pull request given its label, and later says where the review is, as a
# Markdown file the page shows. SMASHTB_REVIEWER_TTL is how many minutes a
# review may take before it is stopped, 10 by default. See the README.
set -euo pipefail
# Where we were started from: a relative SMASHTB_PR_CLASSIFIER means from
# there, and the classifier runs there, like any command typed in that shell.
# The same goes for SMASHTB_REVIEWER.
INVOKED_FROM="$PWD"
cd "$(dirname "$0")"

BASE_PORT="${PORT:-8080}"
PORT_TRIES=32

usage() {
  cat <<'USAGE'
usage: ./run.sh [--port N]

  --port N     start looking for a free port at N (default 8080, 32 tried)
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --port)
      shift
      if [ $# -eq 0 ]; then
        echo "--port needs a number" >&2
        exit 2
      fi
      BASE_PORT="$1"
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

case "$BASE_PORT" in
  '' | *[!0-9]*)
    echo "port must be a number, got: $BASE_PORT" >&2
    exit 2
    ;;
esac

if [ -d _opam ]; then
  eval "$(opam env --switch="$PWD" --set-switch)"
fi

if [ -z "${GITHUB_TOKEN:-}" ]; then
  echo "GITHUB_TOKEN is not set." >&2
  echo "  export GITHUB_TOKEN=ghp_...   (or put it in a .env file, picked up by direnv)" >&2
  echo "The app still starts, but every call to GitHub will be refused." >&2
fi

dune build

rm -rf _site
mkdir -p _site
cp web/index.html web/style.css web/favicon.svg _site/
cp _build/default/src/main/main.bc.js _site/smashtb.js

# Slack is optional, and needs both tokens: the user token reads as you, the
# app-level one opens the Socket Mode connection. Neither goes into config.js:
# the server below makes every Slack call, so the page only learns whether
# Slack is on.
if [ -n "${SLACK_APP_OAUTH_TOKEN:-}" ] && [ -n "${SLACK_APP_APP_LEVEL_TOKEN:-}" ]; then
  SLACK_ON=true
else
  SLACK_ON=false
  if [ -n "${SLACK_APP_OAUTH_TOKEN:-}${SLACK_APP_APP_LEVEL_TOKEN:-}" ]; then
    echo "Only one of SLACK_APP_OAUTH_TOKEN and SLACK_APP_APP_LEVEL_TOKEN is set;" >&2
    echo "Slack needs both, so it stays off." >&2
  fi
fi

# The program [$1] names, as an absolute path without any ../ on the way, as it
# is shown at startup; nothing when that is not an executable file. A bare name
# is looked up in PATH; anything with a slash is a path, from where run.sh was
# started when it is relative.
resolve_program() {
  local candidate
  case "$1" in
    /*) candidate="$1" ;;
    */*) candidate="$INVOKED_FROM/$1" ;;
    *) candidate="$(type -P -- "$1" || true)" ;;
  esac
  if [ -n "$candidate" ] && [ -f "$candidate" ] && [ -x "$candidate" ]; then
    echo "$(cd "$(dirname "$candidate")" && pwd -P)/$(basename "$candidate")"
  fi
}

# The pull request classifier is optional too. The page cannot run programs,
# so the server below runs it, and the page only learns whether there is one.
CLASSIFIER=""
if [ -n "${SMASHTB_PR_CLASSIFIER:-}" ]; then
  CLASSIFIER="$(resolve_program "$SMASHTB_PR_CLASSIFIER")"
  if [ -z "$CLASSIFIER" ]; then
    echo "SMASHTB_PR_CLASSIFIER=$SMASHTB_PR_CLASSIFIER is not an executable file;" >&2
    echo "pull requests will not be labelled." >&2
  fi
fi
if [ -n "$CLASSIFIER" ]; then CLASSIFIER_ON=true; else CLASSIFIER_ON=false; fi

# With SMASHTB_PR_TRUE_LABEL_COLORS=1, a label named like one of the
# repository's labels on GitHub is shown in that label's colour. Only 1 turns
# it on; any other value but 0 is likely a typo, so it is pointed out.
case "${SMASHTB_PR_TRUE_LABEL_COLORS:-}" in
  1) TRUE_COLORS_ON=true ;;
  '' | 0) TRUE_COLORS_ON=false ;;
  *)
    TRUE_COLORS_ON=false
    echo "SMASHTB_PR_TRUE_LABEL_COLORS=$SMASHTB_PR_TRUE_LABEL_COLORS is not 1;" >&2
    echo "labels keep the page's own colour." >&2
    ;;
esac
if [ "$TRUE_COLORS_ON" = true ] && [ "$CLASSIFIER_ON" = false ]; then
  echo "SMASHTB_PR_TRUE_LABEL_COLORS=1 does nothing without a classifier." >&2
fi

# The AI reviewer is optional as well, and run by the server like the
# classifier. It is given the classifier's label, so without a classifier no
# review can start; the ones already done are still shown.
REVIEWER=""
if [ -n "${SMASHTB_REVIEWER:-}" ]; then
  REVIEWER="$(resolve_program "$SMASHTB_REVIEWER")"
  if [ -z "$REVIEWER" ]; then
    echo "SMASHTB_REVIEWER=$SMASHTB_REVIEWER is not an executable file;" >&2
    echo "pull requests will not be reviewed." >&2
  elif [ "$CLASSIFIER_ON" = false ]; then
    echo "SMASHTB_REVIEWER cannot start reviews without a classifier: it is given its label." >&2
  fi
fi
if [ -n "$REVIEWER" ]; then REVIEWER_ON=true; else REVIEWER_ON=false; fi

# How many minutes a review may take: past that, the server stops it.
case "${SMASHTB_REVIEWER_TTL:-}" in
  '') REVIEWER_TTL=10 ;;
  [1-9] | [1-9][0-9] | [1-9][0-9][0-9] | [1-9][0-9][0-9][0-9])
    REVIEWER_TTL="$SMASHTB_REVIEWER_TTL"
    ;;
  *)
    REVIEWER_TTL=10
    echo "SMASHTB_REVIEWER_TTL=$SMASHTB_REVIEWER_TTL is not a number of minutes from 1 to 9999;" >&2
    echo "reviews are stopped after $REVIEWER_TTL minutes." >&2
    ;;
esac
if [ -n "${SMASHTB_REVIEWER_TTL:-}" ] && [ "$REVIEWER_ON" = false ]; then
  echo "SMASHTB_REVIEWER_TTL does nothing without SMASHTB_REVIEWER." >&2
fi

# JSON-encode the token so quotes and backslashes cannot break out of the string.
GITHUB_TOKEN="${GITHUB_TOKEN:-}" SLACK_ON="$SLACK_ON" CLASSIFIER_ON="$CLASSIFIER_ON" \
  TRUE_COLORS_ON="$TRUE_COLORS_ON" REVIEWER_ON="$REVIEWER_ON" \
  python3 - > _site/config.js <<'TOKEN_PY'
import json, os
print("window.SMASHTB_GITHUB_TOKEN = %s;" % json.dumps(os.environ.get("GITHUB_TOKEN", "")))
print("window.SMASHTB_SLACK = %s;" % os.environ["SLACK_ON"])
print("window.SMASHTB_PR_CLASSIFIER = %s;" % os.environ["CLASSIFIER_ON"])
print("window.SMASHTB_PR_TRUE_LABEL_COLORS = %s;" % os.environ["TRUE_COLORS_ON"])
print("window.SMASHTB_REVIEWER = %s;" % os.environ["REVIEWER_ON"])
TOKEN_PY
chmod 600 _site/config.js

# The server gets the classifier and the reviewer as found above: an absolute
# path, or nothing when there is none it can run. It keeps the reviews it
# started in the file below, so that they outlive it.
export SMASHTB_PR_CLASSIFIER="$CLASSIFIER"
export SMASHTB_REVIEWER="$REVIEWER"
export SMASHTB_REVIEWER_TTL="$REVIEWER_TTL"
export SMASHTB_REVIEWS_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/smashtb/reviews.json"
export SMASHTB_INVOKED_FROM="$INVOKED_FROM"

# Bind inside python rather than probing ports from the shell first: claiming
# the port and serving on it are then a single step, so nobody else can take it
# between the check and the bind.
exec python3 - "$BASE_PORT" "$PORT_TRIES" _site <<'SERVE_PY'
import errno
import http.server
import json
import os
import queue
import re
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

base, tries, directory = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
last = base + tries - 1

# Built file -> name under _site. config.js is deliberately absent: it holds the
# token and is written once, by run.sh.
SOURCES = [
    ("_build/default/src/main/main.bc.js", "smashtb.js"),
    ("web/index.html", "index.html"),
    ("web/style.css", "style.css"),
    ("web/favicon.svg", "favicon.svg"),
]

version = 0
url = ""
port = 0

SLACK_USER_TOKEN = os.environ.get("SLACK_APP_OAUTH_TOKEN", "")
SLACK_APP_TOKEN = os.environ.get("SLACK_APP_APP_LEVEL_TOKEN", "")
# The Web API methods the page may call with the user token. All of them only
# read, so even a request that got past the checks in do_POST could not post
# or change anything as you.
SLACK_METHODS = {
    "auth.test",
    "bots.info",
    "conversations.history",
    "conversations.info",
    "conversations.list",
    "conversations.replies",
    "users.conversations",
    "users.info",
}

# The program that labels a pull request, given its address; "" when there is
# none. It runs in the directory run.sh was started from, as the reviewer does.
CLASSIFIER = os.environ.get("SMASHTB_PR_CLASSIFIER", "")
# The only address the classifier and the reviewer are ever given: a pull
# request's page on github.com, with the owner, repository and number
# captured. Starting with https:, it cannot pass for one of their options
# either. The names allow what GitHub does: letters, digits and - in an owner,
# and . _ too in a repository.
PR_URL = re.compile(
    r"https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/pull/([1-9][0-9]{0,9})"
)
PROGRAM_CWD = os.environ.get("SMASHTB_INVOKED_FROM") or os.getcwd()
# How long the classifier, and each answer of the reviewer, may take.
ANSWER_TIMEOUT = 120  # seconds
# The programs running now for a request, so that stopping the server stops
# them too. The reviews' own processes are in review_procs, below.
children = set()
children_lock = threading.Lock()

# The program that starts AI reviews, see Handler.review; "" when there is
# none. REVIEWER_TTL bounds how long a review may take, in seconds.
REVIEWER = os.environ.get("SMASHTB_REVIEWER", "")
REVIEWER_TTL = 60 * int(os.environ.get("SMASHTB_REVIEWER_TTL") or "10")
REVIEWS_FILE = os.environ.get("SMASHTB_REVIEWS_FILE", "")
CHECK_EVERY = 10  # seconds between two `status` questions about one review
# A pull request's head commit, which the reviewer is told; 64 digits in a
# repository that uses SHA-256.
SHA = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
MARKDOWN_MAX = 2 * 1024 * 1024  # bytes of a review the page is sent at most

# Pull request address, lower-cased -> its review, a dict:
#   state     "starting" until `start` says it reviews, then "running", then
#             "done" or "failed"; or "stopped", from either of the first two,
#             when the page approved or dismissed the pull request
#   url, sha, label    what it was started for
#   started   when, in seconds since the epoch
#   id        what the reviewer calls it, once running
#   link      the absolute path of the review's Markdown file, once done
#   error     why it failed, once failed
#   why       "approved" or "dismissed", once stopped
#   finished  when it ended, once done, failed or stopped
# Keys starting with _ are for the server alone, never saved or sent. A pull
# request the reviewer chose not to review has no entry, so that the next load
# asks again. Everything but "starting" entries is saved in REVIEWS_FILE.
reviews = {}
# The `start` processes of reviews, each a dict: key, the pull request's;
# proc; started; and kill_at, None until it is asked to stop, then when it is
# killed if it has not stopped by then. One is kept until its whole process
# group is gone, as whatever it left running in the background is stopped too
# once it has run for longer than REVIEWER_TTL.
review_procs = []
# Keys of the reviews a `status` is being asked about right now.
checking = set()
reviews_lock = threading.Lock()
# Set once the server is going down, when the reviews still running fail.
stopping = False

RELOAD_JS = b"""<script>
(function () {
  var seen = null;
  var es = new EventSource("/__reload");
  es.onmessage = function (e) {
    if (seen === null) { seen = e.data; return; }
    if (e.data !== seen) { location.reload(); }
  };
})();
</script>
"""


def stamp():
    out = []
    for src, _ in SOURCES:
        try:
            st = os.stat(src)
            out.append((st.st_mtime_ns, st.st_size))
        except OSError:
            out.append(None)
    return tuple(out)


def sync():
    """Copy anything that changed into _site. Returns True if something did."""
    changed = False
    for src, name in SOURCES:
        dst = os.path.join(directory, name)
        try:
            with open(src, "rb") as f:
                data = f.read()
        except OSError:
            continue
        try:
            with open(dst, "rb") as f:
                if f.read() == data:
                    continue
        except OSError:
            pass
        # dune leaves its output read-only, so write a new file and rename over
        # the old one rather than opening the destination for writing.
        tmp = dst + ".new"
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, dst)
        changed = True
    return changed


def watcher():
    global version
    seen = stamp()
    settling = None
    while True:
        time.sleep(0.25)
        now = stamp()
        if now == seen:
            continue
        # Only copy once the files have stopped changing, so a rebuild that is
        # still running is never served half written.
        if now != settling:
            settling = now
            continue
        seen, settling = now, None
        if sync():
            version += 1
            # Repeat the address, so it stays in view however much dune prints.
            print("rebuilt, reloading %s" % url, flush=True)


def kill_group(proc, sig):
    """Send [sig] to [proc] and to everything it started."""
    try:
        os.killpg(proc.pid, sig)
    except OSError:
        pass  # already gone


def spawn(argv):
    """Start [argv] in the directory run.sh was started from, with pipes for
    its output, or raise OSError."""
    return subprocess.Popen(
        argv,
        cwd=PROGRAM_CWD,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        # A process group of its own, so that whatever it starts in turn can be
        # stopped along with it.
        start_new_session=True,
    )


def exit_failure(name, code, said):
    """Why [name] failed, given its exit [code], not 0, and the last thing it
    [said] that is not blank: that is usually what went wrong."""
    if code < 0:
        how = "was stopped by signal %d" % -code
    else:
        how = "exited with code %d" % code
    return "%s %s%s" % (name, how, ": " + said if said else "")


def last_line(data):
    lines = [s.strip() for s in data.decode("utf-8", "replace").splitlines()]
    return next((s for s in reversed(lines) if s), "")


def run_program(argv, short, who, timeout, name=None):
    """Run [argv] to its end, for the pull request whose owner/repo#12 form is
    [short], and [who] runs it in the terminal's words; [name] is what it is
    called in an error, its file name by default. Returns (True, what it
    printed) when it succeeds, else (False, why)."""
    name = name or os.path.basename(argv[0])
    try:
        proc = spawn(argv)
    except OSError as e:
        return False, "could not run %s: %s" % (argv[0], e.strerror or e)
    with children_lock:
        children.add(proc)
    try:
        try:
            out, err = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            kill_group(proc, signal.SIGKILL)
            try:
                out, err = proc.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                # Something it started left its group and holds the pipes.
                out, err = b"", b""
            log_lines(who, short, err)
            return False, "%s gave no answer within %d s" % (name, timeout)
    finally:
        with children_lock:
            children.discard(proc)
    if proc.returncode != 0:
        # All its words go to the terminal; the last ones to the page.
        log_lines(who, short, err)
        return False, exit_failure(name, proc.returncode, last_line(err or out))
    return True, out.decode("utf-8", "replace")


def log_lines(who, short, data):
    """Print what [who] said, as bytes, a line at a time."""
    for line in data.decode("utf-8", "replace").splitlines():
        print("%s %s | %s" % (who, short, line), flush=True)


# {1 AI reviews}
#
# The reviewer is run in two ways:
#   reviewer start <label> <url> <sha>  prints "skip <reason>" or "started <id>"
#   reviewer status <id>                prints "running" or "done <file>"
# Its first line of output is its answer. `start` may go on running after it,
# doing the review itself: it is stopped once the review has taken longer than
# REVIEWER_TTL, or when the page approves or dismisses the pull request, as is
# every process it started. Any exit but 0 is a failure.


def short_of(url):
    m = PR_URL.fullmatch(url)
    return "%s/%s#%s" % m.groups() if m else url


def public(r):
    """What the page is told of review [r]."""
    out = {k: v for k, v in r.items() if not k.startswith("_")}
    out["deadline"] = r["started"] + REVIEWER_TTL
    return out


def fail(r, why):
    """Mark review [r] as failed. Called with reviews_lock held."""
    r.update(state="failed", error=why, finished=time.time())


def ask_to_stop(p, now):
    """Ask the process group of review process [p] to stop, unless it was
    already: review_watchdog kills it ten seconds later. Called with
    reviews_lock held."""
    if p["kill_at"] is None:
        kill_group(p["proc"], signal.SIGTERM)
        p["kill_at"] = now + 10


def stop_review_procs(key):
    """Stop what the reviews of [key] run, if anything. Called with
    reviews_lock held."""
    now = time.time()
    for p in review_procs:
        if p["key"] == key:
            ask_to_stop(p, now)


def group_gone(proc):
    """Whether [proc] and everything in its process group has exited."""
    if proc.poll() is None:
        return False
    try:
        os.killpg(proc.pid, 0)
    except OSError:
        return True
    return False


def load_reviews():
    """Read back the reviews saved by an earlier run."""
    try:
        with open(REVIEWS_FILE, encoding="utf-8") as f:
            saved = json.load(f)["reviews"]
        if not isinstance(saved, dict):
            raise ValueError("no reviews in it")
    except FileNotFoundError:
        return
    except (OSError, ValueError, KeyError, TypeError) as e:
        print("could not read the reviews in %s (%s); it is kept as %s.bad"
              % (REVIEWS_FILE, e, REVIEWS_FILE), flush=True)
        try:
            os.replace(REVIEWS_FILE, REVIEWS_FILE + ".bad")
        except OSError:
            pass
        return
    for key, r in saved.items():
        if (isinstance(r, dict) and r.get("state") in ("running", "done", "failed", "stopped")
                and isinstance(r.get("started"), (int, float))
                and isinstance(r.get("url"), str)
                and (r["state"] != "running" or isinstance(r.get("id"), str))):
            reviews[key] = r


def save_reviews():
    """Write the reviews to REVIEWS_FILE. Called with reviews_lock held."""
    saved = {
        k: {f: v for f, v in r.items() if not f.startswith("_")}
        for k, r in reviews.items()
        if r["state"] != "starting"
    }
    tmp = REVIEWS_FILE + ".new"
    try:
        os.makedirs(os.path.dirname(REVIEWS_FILE), exist_ok=True)
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"version": 1, "reviews": saved}, f, indent=1)
        os.replace(tmp, REVIEWS_FILE)
    except OSError as e:
        print("could not save the reviews in %s: %s" % (REVIEWS_FILE, e), flush=True)


def start_review(key, url, sha, label):
    """Run the reviewer's `start` on a pull request until it answers. Returns
    ("started", id, (proc, err)), the process going on in the background and
    err being what watch_start needs of its standard error; or ("skip",
    reason, None); or ("error", why, None)."""
    short = short_of(url)
    name = os.path.basename(REVIEWER) + " start"
    try:
        proc = spawn([REVIEWER, "start", label, url, sha])
    except OSError as e:
        return "error", "could not run %s: %s" % (REVIEWER, e.strerror or e), None
    with reviews_lock:
        review_procs.append({"key": key, "proc": proc, "started": time.time(), "kill_at": None})
    # Everything it says goes to the terminal as it says it, but for its
    # answer, which goes to [answers]; the last line on its standard error is
    # kept, to say why it failed.
    answers = queue.Queue()
    err_tail = [b""]

    def read_out():
        first = True
        for line in proc.stdout:
            if first:
                answers.put(line)
                first = False
            else:
                log_lines("reviewer", short, line)
        if first:
            answers.put(None)

    def read_err():
        for line in proc.stderr:
            log_lines("reviewer", short, line)
            if line.strip():
                err_tail[0] = line

    threading.Thread(target=read_out, daemon=True).start()
    err_reader = threading.Thread(target=read_err, daemon=True)
    err_reader.start()

    def give_up(why):
        kill_group(proc, signal.SIGKILL)
        return "error", why, None

    def exit_code():
        """Its exit code, given ten seconds to exit; None if it did not."""
        try:
            return proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            return None

    timeout = min(ANSWER_TIMEOUT, REVIEWER_TTL)
    try:
        line = answers.get(timeout=timeout)
    except queue.Empty:
        return give_up("%s gave no answer within %d s" % (name, timeout))
    if line is None:
        # It closed its output without a word: once it is over, say why.
        code = exit_code()
        if code is None:
            return give_up("%s closed its output without an answer" % name)
        if code != 0:
            return "error", exit_failure(name, code, last_line(err_tail[0])), None
        return "error", "%s printed nothing" % name, None
    answer = line.decode("utf-8", "replace").strip()
    word, _, rest = answer.partition(" ")
    rest = rest.strip()
    if word == "started" and rest:
        return "started", rest, (proc, (err_reader, err_tail))
    if word == "skip":
        # There is nothing left for it to do.
        code = exit_code()
        if code is None:
            return give_up("%s said skip, but went on running" % name)
        if code != 0:
            return "error", exit_failure(name, code, last_line(err_tail[0])), None
        return "skip", rest, None
    return give_up("%s answered %r, not skip or started" % (name, answer[:200]))


def watch_start(key, proc, err):
    """Wait for the `start` process of a running review to exit. Exiting with 0
    may mean the review is done, so its status is asked at once; any other exit
    fails the review, unless it is over already."""
    code = proc.wait()
    err_reader, err_tail = err
    # Its last words, unless something it started still holds its stderr.
    err_reader.join(timeout=1)
    with reviews_lock:
        r = reviews.get(key)
        if stopping or r is None or r.get("_proc") is not proc or r["state"] != "running":
            return
        if code == 0:
            r["_next_check"] = 0
        else:
            fail(r, exit_failure(os.path.basename(REVIEWER) + " start", code,
                                 last_line(err_tail[0])))
            save_reviews()


def review_file(link):
    """The absolute path of the file [link] names, a path or a file:// URL, or
    None when it names none. A relative path is from where run.sh was started."""
    if link.startswith("file://"):
        link = urllib.parse.unquote(link[len("file://"):])
    elif "://" in link:
        return None
    if not link:
        return None
    return os.path.normpath(os.path.join(PROGRAM_CWD, os.path.expanduser(link)))


def check_review(key, r):
    """Ask the reviewer about running review [r], and take in its answer."""
    left = r["started"] + REVIEWER_TTL - time.time()
    timeout = max(1, min(ANSWER_TIMEOUT, int(left) + 1))
    name = os.path.basename(REVIEWER) + " status"
    ok, said = run_program([REVIEWER, "status", r["id"]], short_of(r["url"]),
                           "reviewer", timeout, name)
    with reviews_lock:
        checking.discard(key)
        # It may have failed or been started again in the meantime.
        if reviews.get(key) is not r or r["state"] != "running":
            return
        if not ok:
            fail(r, said)
        else:
            answer = said.strip().split("\n", 1)[0].strip()
            word, _, rest = answer.partition(" ")
            if answer == "running":
                r["_next_check"] = time.time() + CHECK_EVERY
                return
            if word == "done":
                path = review_file(rest.strip())
                if path is None:
                    fail(r, "%s said done, but names no file: %r" % (name, answer[:200]))
                elif not os.path.isfile(path):
                    fail(r, "%s said done, but %s is not a file" % (name, path))
                else:
                    r.update(state="done", link=path, finished=time.time())
            else:
                fail(r, "%s answered %r, not running or done" % (name, answer[:200]))
        if r["state"] == "failed":
            stop_review_procs(key)
        save_reviews()


def review_watchdog():
    """Fail the reviews that take too long, stop the processes of reviews that
    ran longer than REVIEWER_TTL, and ask about the running ones in turn."""
    while True:
        time.sleep(1)
        now = time.time()
        due = []
        with reviews_lock:
            changed = False
            for key, r in reviews.items():
                if r["state"] != "running":
                    continue
                if now >= r["started"] + REVIEWER_TTL:
                    minutes = REVIEWER_TTL // 60
                    fail(r, "not done within %d %s, $SMASHTB_REVIEWER_TTL"
                         % (minutes, "minute" if minutes == 1 else "minutes"))
                    changed = True
                elif key not in checking and now >= r.get("_next_check", 0):
                    checking.add(key)
                    due.append((key, r))
            # Asked nicely first, then not: ten seconds to tidy up.
            review_procs[:] = [p for p in review_procs if not group_gone(p["proc"])]
            for p in review_procs:
                if p["kill_at"] is not None and now >= p["kill_at"]:
                    kill_group(p["proc"], signal.SIGKILL)
                elif now >= p["started"] + REVIEWER_TTL:
                    ask_to_stop(p, now)
            if changed:
                save_reviews()
        for key, r in due:
            threading.Thread(target=check_review, args=(key, r), daemon=True).start()


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=directory, **kwargs)

    def log_message(self, fmt, *args):
        if "__reload" not in self.path:
            super().log_message(fmt, *args)

    def log_request(self, code="-", size="-"):
        # The page asks after a running review every few seconds: a line each
        # time would bury everything else.
        if not getattr(self, "quiet", False):
            super().log_request(code, size)

    def end_headers(self):
        # Without this the browser serves the old bundle from cache after a
        # reload, which defeats the whole exercise.
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/__reload":
            self.reload_events()
        elif path in ("/", "/index.html"):
            self.index_with_reload()
        else:
            super().do_GET()

    def do_POST(self):
        path = self.path.split("?")[0]
        if not self.from_our_page():
            self.send_error(403)
            return
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length > 0 else b""
        if path == "/slack/connect":
            self.slack("apps.connections.open", SLACK_APP_TOKEN, b"")
        elif path.startswith("/slack/api/"):
            method = path[len("/slack/api/"):]
            if method in SLACK_METHODS:
                self.slack(method, SLACK_USER_TOKEN, body)
            else:
                self.send_error(404)
        elif path == "/classify":
            self.classify(body)
        elif path == "/review":
            self.review(body)
        elif path == "/review/markdown":
            self.review_markdown(body)
        elif path == "/review/stop":
            self.review_stop(body)
        else:
            self.send_error(404)

    def from_our_page(self):
        """Whether a request comes from this app's own page.

        Any web site open in the browser can send requests to localhost. The
        Host check turns away DNS rebinding. The custom header turns away the
        rest: a cross-origin page can only set it after a CORS preflight, and
        this server answers none."""
        hosts = {"localhost:%d" % port, "127.0.0.1:%d" % port}
        if self.headers.get("Host") not in hosts:
            return False
        origin = self.headers.get("Origin")
        if origin is not None and origin not in {"http://" + h for h in hosts}:
            return False
        return self.headers.get("X-Smashtb") == "1"

    def slack(self, method, token, body):
        """Forward a Web API call to Slack with [token], and Slack's answer
        back to the page."""
        if not token:
            self.send_json(200, b'{"ok": false, "error": "token_not_set"}')
            return
        req = urllib.request.Request(
            "https://slack.com/api/" + method,
            data=body,
            method="POST",
            headers={
                "Authorization": "Bearer " + token,
                "Content-Type": "application/x-www-form-urlencoded",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=20) as resp:
                self.send_json(resp.status, resp.read())
        except urllib.error.HTTPError as e:
            self.send_json(e.code, e.read())
        except (urllib.error.URLError, OSError) as e:
            msg = "could not reach slack.com: %s" % getattr(e, "reason", e)
            self.send_json(502, json.dumps({"ok": False, "error": msg}).encode())

    def classify(self, body):
        """Run the classifier on the pull request address in [body], form
        encoded, and send back what it printed."""
        if not CLASSIFIER:
            self.send_json(200, b'{"ok": false, "error": "no classifier is set"}')
            return
        fields = urllib.parse.parse_qs(body.decode("utf-8", "replace"))
        url = fields.get("url", [""])[0]
        m = PR_URL.fullmatch(url)
        if not m:
            msg = "not a pull request on github.com: %r" % url
            self.send_json(400, json.dumps({"ok": False, "error": msg}).encode())
            return
        ok, said = run_program([CLASSIFIER, url], short_of(url), "classifier", ANSWER_TIMEOUT)
        if ok:
            self.send_json(200, json.dumps({"ok": True, "output": said}).encode())
        else:
            self.send_json(502, json.dumps({"ok": False, "error": said}).encode())

    def bad_request(self, msg):
        self.send_json(400, json.dumps({"ok": False, "error": msg}).encode())

    def review(self, body):
        """The review of the pull request at the address in [body], form
        encoded. Given its label and head commit too, starts one if there is
        none yet; with again=1 as well, starts a new one even if there is.
        Answers {"ok": true, "review": the review or null, "note": null or
        {"kind": "skip" or "error", "text": why it did not start}}. A new
        review is only answered once `start` has, so a request can take as
        long as ANSWER_TIMEOUT."""
        if not REVIEWER:
            self.send_json(200, b'{"ok": false, "error": "no reviewer is set"}')
            return
        fields = urllib.parse.parse_qs(body.decode("utf-8", "replace"))
        url = fields.get("url", [""])[0]
        label = fields.get("label", [""])[0]
        sha = fields.get("sha", [""])[0]
        again = fields.get("again", [""])[0] == "1"
        if not PR_URL.fullmatch(url):
            self.bad_request("not a pull request on github.com: %r" % url)
            return
        if label or again:
            # Both go on the reviewer's command line.
            if not label or len(label) > 200 or not label.isprintable() or label.startswith("-"):
                self.bad_request("not a label the reviewer can be given: %r" % label)
                return
            if not SHA.fullmatch(sha):
                self.bad_request("not a commit: %r" % sha)
                return
        else:
            self.quiet = True
        key = url.lower()

        def answer(r, note=None):
            self.send_json(200, json.dumps({
                "ok": True,
                "review": public(r) if r is not None else None,
                "note": note,
            }).encode())

        with reviews_lock:
            prev = reviews.get(key)
            known = prev is not None and (not again or prev["state"] in ("starting", "running"))
            if known or not label:
                now = prev and dict(prev)
            else:
                reviews[key] = r = {"state": "starting", "url": url, "sha": sha,
                                    "label": label, "started": time.time()}
                # What the review it replaces left running is of no use any more.
                stop_review_procs(key)
        if known or not label:
            answer(now)
            return
        outcome, said, started = start_review(key, url, sha, label)
        with reviews_lock:
            stopped = r["state"] == "stopped"
            if stopped:
                # Stopped while `start` ran, see review_stop: so is whatever
                # `start` left running, which may have begun after the stop.
                stop_review_procs(key)
            if outcome == "started" and not stopped:
                r.update(state="running", id=said, _proc=started[0],
                         _next_check=time.time() + CHECK_EVERY)
                save_reviews()
                now, note = dict(r), None
            elif stopped and outcome != "skip":
                now, note = dict(r), None
            else:
                # Nothing started, so nothing to remember: the review it was to
                # replace, if any, stays. That holds for one stopped as it
                # started, if the reviewer chose not to review after all.
                if prev is None:
                    reviews.pop(key, None)
                else:
                    reviews[key] = prev
                if stopped:
                    save_reviews()
                now, note = prev and dict(prev), {"kind": outcome, "text": said}
        if outcome == "started" and not stopped:
            threading.Thread(target=watch_start, args=(key, *started), daemon=True).start()
        answer(now, note)

    def review_stop(self, body):
        """Stop the review of the pull request at the address in [body], form
        encoded, if it is starting or running, because the page approved or
        dismissed the pull request: why=approved or why=dismissed. Everything
        the review runs here is asked to stop, then killed ten seconds later,
        and the review is kept as stopped. Answers {"ok": true, "review": the
        review or null}."""
        if not REVIEWER:
            self.send_json(200, b'{"ok": false, "error": "no reviewer is set"}')
            return
        fields = urllib.parse.parse_qs(body.decode("utf-8", "replace"))
        url = fields.get("url", [""])[0]
        why = fields.get("why", [""])[0]
        if not PR_URL.fullmatch(url):
            self.bad_request("not a pull request on github.com: %r" % url)
            return
        if why not in ("approved", "dismissed"):
            self.bad_request("not a reason to stop a review: %r" % why)
            return
        key = url.lower()
        with reviews_lock:
            r = reviews.get(key)
            stopped = r is not None and r["state"] in ("starting", "running")
            if stopped:
                r.update(state="stopped", why=why, finished=time.time())
                stop_review_procs(key)
                save_reviews()
            now = r and dict(r)
        if stopped:
            print("stopped the AI review of %s, as it was %s in smashtb"
                  % (short_of(url), why), flush=True)
        self.send_json(200, json.dumps({
            "ok": True,
            "review": public(now) if now is not None else None,
        }).encode())

    def review_markdown(self, body):
        """The Markdown of the finished review of the pull request at the
        address in [body], form encoded, read afresh from its file."""
        fields = urllib.parse.parse_qs(body.decode("utf-8", "replace"))
        url = fields.get("url", [""])[0]
        with reviews_lock:
            r = reviews.get(url.lower())
            link = r.get("link") if r is not None and r["state"] == "done" else None
        if link is None:
            self.bad_request("no finished review of %s" % url)
            return
        try:
            with open(link, "rb") as f:
                data = f.read(MARKDOWN_MAX + 1)
        except OSError as e:
            msg = "could not read %s: %s" % (link, e.strerror or e)
            self.send_json(502, json.dumps({"ok": False, "error": msg}).encode())
            return
        if len(data) > MARKDOWN_MAX:
            msg = "%s is over %d MiB" % (link, MARKDOWN_MAX // (1024 * 1024))
            self.send_json(502, json.dumps({"ok": False, "error": msg}).encode())
            return
        self.send_json(200, json.dumps({
            "ok": True,
            "markdown": data.decode("utf-8", "replace"),
        }).encode())

    def send_json(self, status, data):
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            # The page went away while we worked, as it does when it reloads
            # during a slow classifier: nobody is left to answer.
            pass

    def index_with_reload(self):
        try:
            with open(os.path.join(directory, "index.html"), "rb") as f:
                page = f.read()
        except OSError:
            self.send_error(404)
            return
        page = page.replace(b"</body>", RELOAD_JS + b"</body>", 1)
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(page)))
        self.end_headers()
        self.wfile.write(page)

    def reload_events(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        sent, ticks = None, 0
        try:
            while True:
                if version != sent:
                    sent = version
                    self.wfile.write(b"data: %d\n\n" % sent)
                    self.wfile.flush()
                ticks += 1
                if ticks % 60 == 0:  # keep proxies and idle timeouts at bay
                    self.wfile.write(b": ping\n\n")
                    self.wfile.flush()
                time.sleep(0.25)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass


for port in range(base, last + 1):
    try:
        httpd = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    except OSError as e:
        # Already listening, or a port we are not allowed to bind. Try the next.
        if e.errno in (errno.EADDRINUSE, errno.EACCES):
            continue
        raise
    break
else:
    sys.exit("no free port between %d and %d" % (base, last))

if port != base:
    print("ports %d-%d are busy" % (base, port - 1))

# The rebuild loop is a child of this process rather than of run.sh, because
# the shell cannot run a trap while a foreground child is going: owning it here
# means it is always torn down with the server. Its output goes to the terminal
# so that compile errors are visible.
def dune_preexec():
    """Ask Linux to signal the rebuild loop if this server is killed outright,
    so that even a SIGKILL cannot leave it behind holding the dune lock."""
    try:
        import ctypes

        PR_SET_PDEATHSIG = 1
        ctypes.CDLL("libc.so.6", use_errno=True).prctl(PR_SET_PDEATHSIG, signal.SIGTERM)
    except Exception:
        pass  # not Linux, or no prctl: the handlers below still cover the rest


def stop(signum, frame):
    raise KeyboardInterrupt


# Python only unwinds on SIGINT, so without these a plain `kill` would stop the
# server without ever reaching the cleanup below.
signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGHUP, stop)

url = "http://localhost:%d/" % port
print("smashtb serving on %s  (Ctrl-C to stop)" % url)
if CLASSIFIER:
    print("labelling pull requests with %s, run in %s" % (CLASSIFIER, PROGRAM_CWD))
    # The same test as run.sh's, which told the page.
    if os.environ.get("SMASHTB_PR_TRUE_LABEL_COLORS") == "1":
        print("labels named like a repository's labels take their colours on GitHub")
if REVIEWER:
    load_reviews()
    minutes = REVIEWER_TTL // 60
    print("reviewing pull requests with %s, run in %s; a review is stopped after %d %s"
          % (REVIEWER, PROGRAM_CWD, minutes, "minute" if minutes == 1 else "minutes"))
    print("reviews are kept in %s" % REVIEWS_FILE)
    threading.Thread(target=review_watchdog, daemon=True).start()
print("watching for edits; the browser reloads itself after each rebuild", flush=True)

# dune's output goes through a pipe rather than straight to the terminal. On a
# pipe it drops the progress display that redraws and would otherwise wipe the
# lines above, while still printing compile errors, which the relay below tags
# so it is clear who said what.
dune = subprocess.Popen(
    ["dune", "build", "--watch"],
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    preexec_fn=dune_preexec,
)


def relay():
    for line in dune.stdout:
        print("dune | " + line.decode("utf-8", "replace").rstrip("\n"), flush=True)
    # Reap it, so a dune that steps aside early does not linger as a zombie.
    code = dune.wait()
    if code != 0:
        print("dune | watch loop exited (%d); edits will not rebuild" % code, flush=True)


threading.Thread(target=relay, daemon=True).start()
threading.Thread(target=watcher, daemon=True).start()
try:
    httpd.serve_forever()
except KeyboardInterrupt:
    print()
finally:
    # Free the port first, so that run.sh can be started again on it at once.
    httpd.server_close()
    # A review this server runs cannot outlive it: nothing would stop it once
    # it took too long. One that runs elsewhere goes on, and is asked about
    # again next time.
    with reviews_lock:
        stopping = True
        changed = False
        for p in review_procs:
            r = reviews.get(p["key"])
            if r is not None and r.get("_proc") is p["proc"] and r["state"] == "running" \
                    and not group_gone(p["proc"]):
                fail(r, "smashtb was stopped while the review was running")
                changed = True
            kill_group(p["proc"], signal.SIGTERM)
        if changed:
            save_reviews()
        # Then not so nicely, as nothing will be left to stop them.
        deadline = time.time() + 3
        while time.time() < deadline and not all(group_gone(p["proc"]) for p in review_procs):
            time.sleep(0.1)
        for p in review_procs:
            if not group_gone(p["proc"]):
                kill_group(p["proc"], signal.SIGKILL)
    with children_lock:
        for proc in list(children):
            kill_group(proc, signal.SIGTERM)
    dune.terminate()
    try:
        dune.wait(timeout=5)
    except subprocess.TimeoutExpired:
        dune.kill()
SERVE_PY
