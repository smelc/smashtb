(** The label an external classifier gives a pull request.

    The classifier is the program named by [$SMASHTB_PR_CLASSIFIER]. run.sh's
    server runs it with a pull request's page on github.com as its only
    argument, and what it prints on its standard output is the label, shown on
    that pull request's card. *)

val of_output : string -> string option
(** [of_output out] is the label in [out], the classifier's standard output,
    tidied up to sit on one line: ANSI escape sequences, such as colours, are
    dropped, and every run of whitespace or other control characters, line
    breaks included, becomes a single space, with none at either end. It is
    [None] when nothing is left: the classifier had no label to give. *)
