(** The AI review of a pull request on its card: a badge next to its title, with
    a button to review it again, and a pane to the right of the card that shows
    the review once it is done. Nothing shows when run.sh has no reviewer, see
    {!Reviewer}. *)

type parts = {
  badge : Brr.El.t;  (** for the card's title line *)
  pane : Brr.El.t;  (** for the right of the card *)
  start : string option -> unit;
      (** [start label] shows the pull request's review, starting one when there
          is none yet for its [label] from the classifier, unless the pull
          request is closed. [None], when the classifier failed or there is
          none, only shows a review there already is. Call it once, when the
          card is on the page. *)
  stop : Reviewer.stop_reason -> unit Task.t;
      (** [stop why] stops the pull request's review if it is starting or
          running, see {!Reviewer.stop}, as the card goes [why]. One the card
          asked for and that starts later is stopped as well. *)
}

val make :
  token:string ->
  on_api:((unit, string) result -> unit) ->
  card:Brr.El.t ->
  Gh.pr ->
  parts
(** [make ~token ~on_api ~card pr] is the review of [pr], whose card is [card].
    The pane only shows while the card is unfolded, and the review is only asked
    after while the card is on the page.

    Each finding of the review that names a file and some lines has a button
    that posts it on GitHub with [token], see {!Smashtb.Finding.comment}.
    [on_api] is told how each of these posts went. *)
