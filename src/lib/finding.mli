(** The findings of an AI review that name a place in the code, and how each is
    posted on GitHub. *)

type location = {
  path : string;  (** from the root of the repository *)
  first : int;
  last : int;  (** at least [first], and equal to it for a single line *)
}
(** Lines of a file, numbered from 1. *)

val location_of_string : string -> location option
(** [location_of_string s] reads [s], as a whole, as a file and its lines:
    [src/a.ml:12], [src/a.ml:12-34], [src/a.ml#L12-L34], or [src/a.ml:12:5],
    whose column is dropped. The file must have a [.] or a [/] in its name, so
    that a time of day is not one, and an address such as [http://host:80] is
    not one either. *)

type t = {
  id : int;  (** unique within its review *)
  location : location;
  text : string;  (** the finding, as Markdown, without its list marker *)
  rest : string;
      (** [text] without the location it starts with; [text] itself when it does
          not start with it, or its first paragraph has nothing else *)
}
(** A finding of a review. *)

type comment = {
  inline : location option;
      (** the lines of the diff to attach it to; [None] when it can only be the
          text of the review *)
  body : string;  (** Markdown *)
}
(** What to post on GitHub for a finding. *)

val comment :
  repo_url:string -> sha:string -> patch:string option -> t -> comment
(** [comment ~repo_url ~sha ~patch finding] is what to post for [finding], made
    about commit [sha] of the repository at [repo_url].

    [patch] is the diff of the finding's file at [sha], [None] when there is
    none. GitHub only takes comments on lines a hunk of the diff shows, so the
    comment is on the finding's lines that the diff does show: those of the hunk
    showing the most of them. When some are left out, the body still names them
    all. When the diff shows none, the comment is not inline, and its body ends
    with a link to the lines, which GitHub shows as a snippet.

    The body always starts with 🎾, which tells the reviewers on GitHub that it
    comes from smashtb. *)
