(** Calls to the server run.sh starts, which serves the page and does on its
    behalf what a browser cannot: call Slack's Web API, run the classifier and
    the AI reviewer.

    Every answer is JSON with an ["ok"] field; when it is false, ["error"] says
    why. Each request carries a custom header, which is what keeps other web
    sites out: they cannot set it on a request to localhost without a CORS
    preflight, and run.sh answers none. *)

val post : string -> (string * string) list -> Jv.t Task.t
(** [post path params] posts [params], form-encoded, to [path], and is the
    answer when it says ["ok"]. *)

val flag : string -> bool
(** [flag name] is the boolean run.sh writes into config.js as [name]; [false]
    when it is absent, as in a page served without it. *)

val in_turn : wanted:(unit -> bool) -> (unit -> 'a Task.t) -> 'a Task.t
(** [in_turn ~wanted f] is [f ()], once fewer than three slow requests are
    going, first come first served. [wanted] is asked when the turn comes: if it
    says [false], [f] is not called, and the result is an error.

    Browsers open about six connections to a server at once, and run.sh's
    live-reload stream holds one for good. So the requests that can take a
    while, running the classifier or starting a review, go through here, which
    leaves the other connections for Slack and for everything quick. *)
