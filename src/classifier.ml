(* The external pull request classifier, run by run.sh's server. *)

module J = Jread

(* A boolean run.sh writes into config.js; [false] when it is absent, as in a
   page served without it. *)
let flag name =
  let v = Jv.get Jv.global name in
  (not (Jv.is_none v)) && Jv.to_bool v

let configured () = flag "SMASHTB_PR_CLASSIFIER"
let true_label_colors () = flag "SMASHTB_PR_TRUE_LABEL_COLORS"

(* {1 Taking turns}

   Browsers open about six connections to a server at once, and run.sh's
   live-reload stream already holds one for good. Keeping the classifier to
   three leaves the rest for Slack, whatever the classifier's pace. *)

let at_once = 3

(* A run waiting for its turn: given what to call once it is over, it starts.
*)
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

let classify ~wanted url =
  let result, set = Fut.create () in
  let job over =
    if not (wanted ()) then begin
      set (Error "no longer wanted");
      over ()
    end
    else
      Fut.await
        (Local_server.post "/classify" [ ("url", url) ])
        (fun r ->
          over ();
          set
            (Result.map
               (fun j -> Smashtb.Pr_label.of_output (J.str j "output"))
               r))
  in
  waiting := !waiting @ [ job ];
  next ();
  result
