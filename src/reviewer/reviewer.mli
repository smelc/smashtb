(** The AI reviewer, run by run.sh's server.

    [$SMASHTB_REVIEWER], when set, names a program that starts an AI review of a
    pull request, given the label {!Classifier} gives it, and later says where
    the review is: a Markdown file. run.sh's server runs it, remembers the
    reviews it started, at most one per pull request and across restarts, and
    stops one that takes longer than [$SMASHTB_REVIEWER_TTL] minutes, or that
    the page asks it to stop. The page only learns whether there is a reviewer,
    and asks the server about reviews. *)

(** Why a review was stopped before it was done: the page approved the pull
    request, or dismissed it from its list. *)
type stop_reason = Approved | Dismissed

type state =
  | Starting  (** the reviewer has not said yet whether it reviews *)
  | Running of { id : string }  (** what the reviewer calls the review *)
  | Done of { file : string; finished : float }
      (** the review, an absolute path on the machine run.sh runs on, and when
          it was done *)
  | Failed of { error : string; finished : float }
  | Stopped of { why : stop_reason; finished : float }

type review = {
  sha : string;  (** the commit reviewed *)
  label : string;  (** the label it was started for *)
  started : float;
  deadline : float;  (** when it is stopped, unless done by then *)
  state : state;
}
(** A review, its times in seconds since the epoch. *)

(** Why no review was started when one was asked for. *)
type note =
  | Skipped of string
      (** the reviewer chose not to review, for the reason it gave, maybe [""]
      *)
  | Not_started of string  (** asking the reviewer failed, for that reason *)

val configured : unit -> bool
(** [configured ()] is whether run.sh found a reviewer it can run. When it did
    not, every request fails. *)

val review :
  wanted:(unit -> bool) ->
  ?again:bool ->
  url:string ->
  sha:string ->
  label:string ->
  unit ->
  (review option * note option) Task.t
(** [review ~wanted ~url ~sha ~label ()] is the review of the pull request whose
    page on github.com is [url]. When it has none, one is started for its head
    commit [sha] and its [label], and the result is only known once the reviewer
    has said whether it reviews, or failed to: the note says why there is no
    review then. With [~again:true], a new review is started even if there is
    one, unless it is still going; when the new one does not start, the old one
    stays.

    Starting a review can take as long as running the classifier, so requests
    take turns with the classifier's, and [wanted] is asked when the turn comes,
    as for {!Classifier.classify}. *)

val lookup : url:string -> review option Task.t
(** [lookup ~url] is the review of the pull request at [url], if there is one.
    It never starts one, and answers at once. *)

val stop : url:string -> why:stop_reason -> unit Task.t
(** [stop ~url ~why] stops the review of the pull request at [url] if it is
    starting or running, and keeps it as stopped [why]. Everything the review
    runs under run.sh is stopped, but work it handed to a service elsewhere goes
    on. It does nothing to a review that is over, or when there is none. *)

val markdown : url:string -> string Task.t
(** [markdown ~url] is the Markdown of the finished review of the pull request
    at [url], read afresh from its file. *)
