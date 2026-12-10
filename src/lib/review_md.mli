(** The AI reviews' Markdown, as HTML for the page.

    A review is written by an AI from a pull request that anybody may have
    written, so it is rendered as untrusted: raw HTML is dropped, a link whose
    address could run code ([javascript:] and the like) loses its address, and
    an image becomes a link to it, so that showing a review loads nothing from
    elsewhere. *)

val to_html : string -> string
(** [to_html md] is the HTML for [md]: CommonMark, with the tables,
    strikethrough and task lists GitHub has too, made safe as above. *)
