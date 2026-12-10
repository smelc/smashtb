(** The external pull request classifier, run by run.sh's server.

    [$SMASHTB_PR_CLASSIFIER], when set, names a program that takes a pull
    request's page on github.com as its only argument, as in
    [https://github.com/owner/repo/pull/12], and prints a label for it, see
    {!Smashtb.Pr_label}. The page cannot run programs, so run.sh's server runs
    it, and the page only learns whether there is one. *)

val configured : unit -> bool
(** [configured ()] is whether run.sh found a classifier it can run. When it did
    not, {!classify} fails every time. *)

val true_label_colors : unit -> bool
(** [true_label_colors ()] is whether run.sh was started with
    [SMASHTB_PR_TRUE_LABEL_COLORS=1], asking for a label named like one of the
    repository's labels on GitHub to be shown in that label's colour. *)

val classify : wanted:(unit -> bool) -> string -> string option Task.t
(** [classify ~wanted url] is the label the classifier gives the pull request
    whose page on github.com is [url], or [None] when it printed nothing. It
    fails with what went wrong: [url] is not of the form
    [https://github.com/owner/repo/pull/12], or the classifier exited with an
    error, took too long, or could not be run.

    A classifier can take a while, and each run holds one of the few connections
    a browser opens to a server at a time, which the page needs for everything
    else it asks run.sh. So at most three run at once, and the rest wait their
    turn, first come first served. [wanted] is asked when the turn comes: if it
    says [false], say because the pull request left the page in the meantime,
    the classifier is not run, and the result is an error. *)
