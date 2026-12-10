(* Calls to the server run.sh starts, which serves the page and does on its
   behalf what a browser cannot: call Slack's Web API, run the classifier.

   Every answer is JSON with an "ok" field; when it is false, "error" says
   why. The custom header is what keeps other web sites out: they cannot set it
   on a request to localhost without a CORS preflight, and run.sh answers none.
*)

open Brr
open Brr_io
module J = Jread

let return = Task.return

(* [post path params] posts [params], form-encoded, to [path], and is the
   answer when it says "ok". *)
let post path params : Jv.t Task.t =
  let headers =
    Fetch.Headers.of_assoc
      [
        (Jstr.v "Content-Type", Jstr.v "application/x-www-form-urlencoded");
        (Jstr.v "X-Smashtb", Jstr.v "1");
      ]
  in
  let body =
    Fetch.Body.of_jstr
      (Uri.Params.to_jstr
         (Uri.Params.of_assoc
            (List.map (fun (k, v) -> (Jstr.v k, Jstr.v v)) params)))
  in
  let init = Fetch.Request.init ~method':(Jstr.v "POST") ~headers ~body () in
  Fut.bind (Fetch.url ~init (Jstr.v path)) @@ function
  | Error e -> Fut.return (Error (Task.error_message e))
  | Ok resp -> (
      let status = Fetch.Response.status resp in
      Fut.bind (Fetch.Body.text (Fetch.Response.as_body resp)) @@ function
      | Error e -> Fut.return (Error (Task.error_message e))
      | Ok text -> (
          match Json.decode text with
          | Error _ ->
              Fut.return
                (Error
                   (Printf.sprintf "HTTP %d from the local server: %s" status
                      (Jstr.to_string text)))
          | Ok j ->
              if J.bool j "ok" then return j
              else Fut.return (Error (J.str ~default:"unknown error" j "error"))
          ))

(* A boolean run.sh writes into config.js; [false] when it is absent, as in a
   page served without it. *)
let flag name =
  let v = Jv.get Jv.global name in
  (not (Jv.is_none v)) && Jv.to_bool v

(* {1 Taking turns}

   Browsers open about six connections to a server at once, and run.sh's
   live-reload stream already holds one for good. The requests that can take a
   while, running the classifier or starting a review, are kept to three at
   once between them, which leaves the rest for Slack and for everything
   quick. *)

let at_once = 3

(* A request waiting for its turn: given what to call once it is over, it
   starts. *)
type job = (unit -> unit) -> unit

let running = ref 0

(* Oldest first. A list rather than a Queue: it holds a few dozen jobs at
   most, so appending to it costs nothing worth saving. *)
let waiting : job list ref = ref []

(* Starts waiting jobs for as long as there is room. *)
let rec next () =
  match !waiting with
  | job :: rest when !running < at_once ->
      waiting := rest;
      incr running;
      job (fun () ->
          decr running;
          next ());
      next ()
  | _ -> ()

(* [in_turn ~wanted f] is [f ()], once fewer than [at_once] slow requests are
   going, first come first served. [wanted] is asked when the turn comes: if
   it says [false], [f] is not called, and the result is an error. *)
let in_turn ~wanted (f : unit -> 'a Task.t) : 'a Task.t =
  let result, set = Fut.create () in
  let job over =
    if not (wanted ()) then begin
      set (Error "no longer wanted");
      over ()
    end
    else
      Fut.await (f ()) (fun r ->
          over ();
          set r)
  in
  waiting := !waiting @ [ job ];
  next ();
  result
