(** Catching up with Slack: which messages of the watched channels to read on
    connecting, those sent while no page listened, and which of the messages the
    page gets are new.

    Each watched channel has a cursor: the newest message heard from it, which
    the page stores so that it outlives the page. On connecting, every channel
    with a cursor has a gap to read, the messages after its cursor. Messages
    heard live meanwhile do not move the cursor, which would skip the gap: the
    newest is held until the gap is read, and the cursor then moves past both. A
    channel never heard from has no gap: listening to it starts now.

    Every message, heard live or read in a gap, is new once only. The values are
    immutable: every change makes a new one. *)

type t

val empty : t
(** [empty] is no cursor, no gap, no message heard. *)

(** {1 Cursors} *)

val cursors : t -> (string * string) list
(** [cursors t] is each channel's cursor, the channel's id and a message's [ts],
    for storing. *)

val with_cursors : t -> (string * string) list -> t
(** [with_cursors t l] is [t] with [l]'s cursors instead of its own, as stored
    by a page that held the connection before this one. *)

(** {1 Connecting} *)

val connected : t -> watched:string list -> now:string -> t
(** [connected t ~watched ~now] is [t] on connecting, [watched] being the ids of
    the watched channels and [now] the current time as a [ts]. The other
    channels are forgotten. A watched channel with a cursor has a gap to read,
    as it may have since a failed read; one without starts at [now]. *)

val watching : t -> watched:string list -> now:string -> t
(** [watching t ~watched ~now] is [t] after the watched channels changed: a
    channel no longer watched is forgotten, a newly watched one starts at [now],
    and no gap is opened. *)

val gaps : t -> (string * string) list
(** [gaps t] is each channel with a gap to read, and its cursor: the gap is its
    messages after that one. *)

(** {1 Messages} *)

val heard : t -> channel:string -> string -> t * bool
(** [heard t ~channel ts] is [t] once message [ts] of [channel] has arrived
    live, and whether the message is new. The channel's cursor moves to it, or
    if the channel has a gap to read, it is held until then. *)

val read : t -> channel:string -> string list -> t * string list
(** [read t ~channel tss] is [t] once [channel]'s gap was read, [tss] being the
    messages read in it, and those of them that are new, in the same order. The
    channel's cursor moves to the newest of them and of the messages heard live
    while the gap was being read. *)

(** {1 Times} *)

val compare_ts : string -> string -> int
(** [compare_ts a b] orders messages [a] and [b] by when they were sent. *)

val ts_of_seconds : float -> string
(** [ts_of_seconds s] is the time [s], in seconds since the epoch, as a [ts]
    like Slack's: [1702650000.500000]. *)
