(* See local_server.mli. *)

open Brr
open Brr_io
module J = Jread

let return = Task.return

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

let flag name =
  let v = Jv.get Jv.global name in
  (not (Jv.is_none v)) && Jv.to_bool v

(* {1 Taking turns} *)

(* Slow requests going at once, at most, as local_server.mli says. *)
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
