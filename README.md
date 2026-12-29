[![ocaml](https://github.com/smelc/smashtb/actions/workflows/ocaml.yml/badge.svg)](https://github.com/smelc/smashtb/actions/workflows/ocaml.yml)
[![shellcheck](https://github.com/smelc/smashtb/actions/workflows/shellcheck.yml/badge.svg)](https://github.com/smelc/smashtb/actions/workflows/shellcheck.yml)

# smashtb - _smash that button_

A single-page app for working through a batch of GitHub pull requests. Paste
the links, read the diffs, approve or dismiss each one.

Written in OCaml 5.5.2 and compiled to JavaScript with js_of_ocaml, using
[brr](https://erratique.ch/software/brr) for the DOM and fetch bindings.

---

<div align="center">
  <img width="709" height="718" alt="image" src="https://github.com/user-attachments/assets/49122116-1904-41b5-b3e4-a817763ea537" />
</div>

---

## Getting started

```
./setup.sh          # creates ./_opam with OCaml 5.5.2 and the dependencies
direnv allow        # so the switch loads automatically from now on
export GITHUB_TOKEN=github_pat_...
./run.sh            # builds, then serves on http://localhost:8080
```

If port 8080 is taken, `run.sh` walks up to 8111 and uses the first free port,
printing the one it settled on. `./run.sh --port 9000`, or `PORT=9000 ./run.sh`,
starts the scan somewhere else instead.

`run.sh` writes the token into `_site/config.js`, which the page reads as
`window.SMASHTB_GITHUB_TOKEN`. `_site` is gitignored and the file is created
with mode 600. That is the only way in: there is no field to paste a token
into, so a page served without `config.js` can do nothing until it is
restarted with a token.

`direnv` also reads a `.env` file if you have one, so
`echo 'export GITHUB_TOKEN=...' > .env` saves exporting it every time. That file
is gitignored too.

## Using it

Paste one pull request per line into the top box and press **Load**. These all work:

```
https://github.com/owner/repo/pull/12
https://github.com/owner/repo/pull/12/files
https://github.com/owner/repo/pull/12#issuecomment-1234
owner/repo#12
```

Each pull request becomes a card that folds shut, and inside it the list of
changed files folds too, as does every individual file. Diffs are only built
when you open a file, so a pull request touching hundreds of files still opens
instantly.

Cards are ordered by how close they are to landing, not by the order you
pasted them: the ones targeting the default branch come first, then the ones
stacked on those, and so on down the stack. Pull requests at the same depth go
in number order, smallest first, and anything whose base is neither the default
branch nor a branch on the page goes last. A stacked pull request names what it
waits on, next to the branch it targets: `by alice · feature-a (PR #12) ←
feature-b`.

**Approve** posts an approving review through the API and then removes the card.
**Dismiss** only removes the card: nothing is sent to GitHub, and the pull
request keeps whatever review state it already had. Both leave the list shorter,
which is the point.

The list of pull requests survives a reload. **Clear** empties it.

**History**, next to the box, keeps the last 8 batches loaded, each with the
text it came from. Clicking one replays it as if typed: it clears the list,
puts that text back in the box, and presses **Load**. Each entry starts with
its date: when the Slack message was received, or when the paste was last
loaded. It shows the time alone today, the weekday too in the past week, and
the day otherwise, written the way your browser's language writes dates;
hovering it shows the full date.

## Labels from a classifier (optional)

Point `SMASHTB_PR_CLASSIFIER` at a program of your own, and every pull request
gets a label from it, next to its title:

```
export SMASHTB_PR_CLASSIFIER=/path/to/classify
./run.sh
```

For each pull request it loads, smashtb runs the program with the pull
request's address as its only argument:

```
classify https://github.com/org/repo/pull/4083
```

and the label is what it prints on its standard output.

- The address is the one GitHub gives, so the owner and repository are spelled as on GitHub, whatever was pasted.
- Labels are blue. With `SMASHTB_PR_TRUE_LABEL_COLORS=1`, a label named like
  one of the repository's labels on GitHub, case ignored, takes that label's
  colour instead, drawn as GitHub draws it in light and dark mode.
- A label says *classifying…* until the program answers. At most three run at
  once, the others waiting their turn, so a slow classifier leaves the server
  free for the rest; a pull request removed in the meantime is skipped.
  **Reload all** asks again.
- A program that exits with an error, or gives no answer within two minutes,
  leaves *classifier failed* on the card, the hover saying why.
- A bare name is looked up in `PATH`, and a relative path is taken from where
  `run.sh` was started. If that is not an executable file,
  `run.sh` says so and starts without labels.

The page cannot run programs, so the server started by `run.sh` runs it,
for requests from its own page only, as it does for the Slack calls below.

## AI reviews (optional)

Point `SMASHTB_REVIEWER` at a program of your own, and smashtb asks it to
review each open pull request it loads, then shows the review to the right of
its card. It needs the classifier above: the reviewer is given its label.

```
export SMASHTB_REVIEWER=/path/to/review
./run.sh
```

smashtb runs the program in two ways. Its first line of output is its answer,
and any exit code but 0 is a failure, shown on the card:

```
review start review-P1 https://github.com/org/repo/pull/4083 <head commit>
    skip <reason>      no review, and the card says No AI review
    started <id>       the review is under way
review status <id>
    running
    done <file>        the review is ready, as Markdown in <file>
```

- `start` may exit as soon as it has answered, the review going on elsewhere,
  or go on running and do the review itself. smashtb asks `status` every ten
  seconds until it says `done`. A relative `<file>` is taken from where
  `run.sh` was started, like a relative `SMASHTB_REVIEWER`.
- Each pull request is reviewed once. One the reviewer skipped, or that failed
  to start, is asked about again the next time it is loaded. **Review again**
  starts a new review at the pull request's current head commit; if that one
  does not start, the old review stays. A review of an older commit says so.
- `SMASHTB_REVIEWER_TTL`, in minutes, 10 by default, bounds a review. One not
  done by then fails, and everything `start` runs is stopped, including what it
  left running in the background: politely, then 10 seconds later not. `start`
  and `status` must each answer within two minutes.
- **Approve** and **Dismiss** stop the pull request's review if it is still
  going: everything `start` runs is stopped, politely then 10 seconds later
  not. Loaded again, the pull request says *AI review stopped*, and **Review
  again** starts a new one. A review running elsewhere is only forgotten:
  smashtb stops asking `status` about it, but the work goes on.
- Stopping `run.sh` stops the reviews it runs, which fail. A review running
  elsewhere goes on, and is asked about again once `run.sh` is back.
- The reviews are kept in `~/.local/state/smashtb/reviews.json` (under
  `$XDG_STATE_HOME` when it is set), so they outlive `run.sh`. Closed and
  merged pull requests are never sent for review, but a review they already
  have is shown.
- Click the *AI reviewed* badge, or **Hide**, to hide or show the review. It is
  read from its file each time the pull request is loaded. Raw HTML in it is
  dropped, and images are shown as links, so a review loads nothing.
- **Post**, next to a finding, posts it on GitHub straight away, as a review
  that neither approves nor requests changes. A finding is a list item that
  names a file and some lines in its first paragraph, such as
  `` 1. `src/a.ml:12-34` — ... ``. It goes on those lines when the diff shows
  them. Otherwise, or when the review is of an older commit, it is the text of
  the review, with a link to the lines. Once posted, the button is a link to it,
  also after a reload. What is posted starts with 🎾, so that reviewers know
  it comes from smashtb.

`examples/opencode_reviewer.py` is such a reviewer, asking [opencode](https://opencode.ai) for the review.
It checks the pull request out, with its base as `main`, and gives opencode the
instructions of the repository's reviewer agent,
`~/dev/opencode-mono-clone/.opencode/agents/reviewer.md`. The agent can read files and run
commands such as `git diff`, but only in a [bubblewrap](https://github.com/containers/bubblewrap) sandbox, with no network
and nothing writable, so it cannot post or change anything. The comment at its
top lists its settings, such as the labels to review, and how to point it at
another repository:

```
export SMASHTB_REVIEWER=examples/opencode_reviewer.py
export OPENCODE_REVIEWER_LABELS=review-P0,review-P1
```

## Slack (optional)

smashtb can listen to Slack over Socket Mode. The `slack` badge in the top
right says whether it is connected. Once it is, **Configure Slack** next to it
opens a two-step page:

1. **Channels**: every channel you are a member of, with a box to tick for
   each one to watch.
2. **Pattern**: a JavaScript regular expression. A new message in a watched
   channel is picked up when it matches. To help get it right, the page runs it
   on the last 16 messages of each watched channel, and on the replies in the
   latest 8 threads among them, and highlights what matches.

---

<div align="center">
  <img width="653" alt="slack-select-channel" src="https://github.com/user-attachments/assets/4a6da6f6-2c60-4f5f-9fc5-aa7fbac64c07" />
  <img width="640" alt="slack-pattern-selection" src="https://github.com/user-attachments/assets/9c72dee8-3759-4c62-90e0-3581613f15e1" />
</div>

---

Both are saved in the browser as you change them, so a restart keeps them, and
opening the page again shows what is in force.

When a new message matches, from anyone but you:

- **A browser notification** shows the channel then the author and the start of the message.
  Clicking it brings the smashtb tab that sent it to the front and loads the pull requests the message links to.
  Press **Enable notifications** next to the badge once to allow them.
  A new notification from a channel replaces the previous one from that channel rather than piling up.
- **An entry in History**, marked with the Slack icon, keeps the message, so
  nothing is lost if the notification goes unseen. Clicking it loads the pull
  requests the message links to, or opens it in Slack if it links to none.

Only the tab holding the Slack connection notifies, so keep one smashtb tab
open; it can be in the background.

Messages sent while no smashtb tab was connected, with the computer asleep or
`run.sh` stopped, are read when a tab connects again. smashtb remembers the
newest message it heard in each watched channel, and reads what came after it,
up to the newest 100 per channel. Those that match go to History, and a single
notification lists them; one message alone gets the usual notification. A
channel is followed from the moment you tick it, so nothing older is read. The
very first time, before smashtb has remembered anything, each channel is read
from its newest message in History, if it has one there.
Replies in threads are missed, unless they were also sent to the channel. If
reading fails, the badge says so, and smashtb tries again on the next
connection, which Slack renews at least every hour or so.

It needs a Slack app of your own. At https://api.slack.com/apps choose
**Create New App**, then **From a manifest**, and paste:

```yaml
display_information:
  name: smashtb
  description: Notifies me of Slack messages matching a pattern
oauth_config:
  scopes:
    user:
      - channels:read
      - channels:history
      - groups:read
      - groups:history
      - users:read
settings:
  event_subscriptions:
    user_events:
      - message.channels
      - message.groups
  socket_mode_enabled: true
  org_deploy_enabled: false
  token_rotation_enabled: false
```

Then:

1. **OAuth & Permissions**, **Install to Workspace**: copy the *User OAuth
   Token* (`xoxp-...`) into `SLACK_APP_OAUTH_TOKEN`.
2. **Basic Information**, **App-Level Tokens**, **Generate Token and Scopes**,
   with the `connections:write` scope: copy the token (`xapp-...`) into
   `SLACK_APP_APP_LEVEL_TOKEN`.

Neither token reaches the page. slack.com does not let a browser send it an
`Authorization` header, so the server started by `run.sh` makes the Slack Web
API calls itself, for a short list of read-only methods, and only answers
requests carrying the app's own header from its own origin. The page then opens
the Socket Mode WebSocket directly.

Slack hands each event to just one of an app's connections, so only one tab
connects at a time. The others say *Slack is connected in another tab*, and
one of them takes over when that tab closes. **Use Slack here**, next to the
badge, moves the connection to the current tab straight away.

## Notes and limits

- Diffs come from the pull request files endpoint, which sends a patch per
  file. Binary files and diffs GitHub considers too large arrive without a
  patch; the app says so instead of showing an empty diff.
- At most 1000 files are fetched per pull request, ten pages of a hundred.
  Beyond that the card is marked *file list truncated*.
- The token is held in the page and in local storage, and is sent only to
  `api.github.com`. Anyone who can open your browser profile can read it, so
  prefer a short-lived fine-grained token.
