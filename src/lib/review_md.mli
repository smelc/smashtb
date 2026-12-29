(** The AI reviews' Markdown, as HTML for the page.

    A review is written by an AI from a pull request that anybody may have
    written, so it is rendered as untrusted: raw HTML is dropped, a link whose
    address could run code ([javascript:] and the like) loses its address, and
    an image becomes a link to it, so that showing a review loads nothing from
    elsewhere. *)

type t = {
  html : string;
      (** the HTML for the Markdown: CommonMark, with the tables, strikethrough
          and task lists GitHub has too, made safe as above *)
  findings : Finding.t list;
      (** the review's findings that name a place in the code, in order *)
}

val render : string -> t
(** [render md] is the review [md].

    A finding is a list item whose first paragraph names a file and some of its
    lines, see {!Finding.location_of_string}, in a code span or as a word; the
    first such place is the finding's. Its paragraph starts with an empty
    [<span class="finding" data-finding="id">] in the HTML, [id] being the
    finding's, for the page to put its button in. *)
