(* The AI reviewer, run by run.sh's server. *)

module J = Jread

type stop_reason = Approved | Dismissed

type state =
  | Starting
  | Running of { id : string }
  | Done of { file : string; finished : float }
  | Failed of { error : string; finished : float }
  | Stopped of { why : stop_reason; finished : float }

type review = {
  sha : string;
  label : string;
  started : float;
  deadline : float;
  state : state;
}

type note = Skipped of string | Not_started of string

let configured () = Local_server.flag "SMASHTB_REVIEWER"

let review_of_json j =
  let time n =
    let v = Jv.get j n in
    if Jv.is_none v then 0. else Jv.to_float v
  in
  let state =
    match J.str j "state" with
    | "starting" -> Starting
    | "running" -> Running { id = J.str j "id" }
    | "done" -> Done { file = J.str j "link"; finished = time "finished" }
    | "failed" ->
        Failed
          {
            error = J.str ~default:"no reason given" j "error";
            finished = time "finished";
          }
    | "stopped" -> (
        match J.str j "why" with
        | "approved" -> Stopped { why = Approved; finished = time "finished" }
        | "dismissed" -> Stopped { why = Dismissed; finished = time "finished" }
        | s ->
            Failed
              {
                error =
                  Printf.sprintf
                    "run.sh says it was stopped because of %S, which is unknown"
                    s;
                finished = time "finished";
              })
    | s ->
        Failed
          {
            error = Printf.sprintf "run.sh says it is %S, which is unknown" s;
            finished = time "started";
          }
  in
  {
    sha = J.str j "sha";
    label = J.str j "label";
    started = time "started";
    deadline = time "deadline";
    state;
  }

(* The "review" field of an answer from /review: null when there is none. *)
let review_field j =
  let r = Jv.get j "review" in
  if Jv.is_none r then None else Some (review_of_json r)

let note_field j =
  let n = Jv.get j "note" in
  if Jv.is_none n then None
  else
    let text = J.str n "text" in
    Some (if J.str n "kind" = "skip" then Skipped text else Not_started text)

let review ~wanted ?(again = false) ~url ~sha ~label () =
  let params =
    [ ("url", url); ("sha", sha); ("label", label) ]
    @ if again then [ ("again", "1") ] else []
  in
  Local_server.in_turn ~wanted (fun () ->
      Fut.map
        (Result.map (fun j -> (review_field j, note_field j)))
        (Local_server.post "/review" params))

let lookup ~url =
  Fut.map (Result.map review_field)
    (Local_server.post "/review" [ ("url", url) ])

let stop ~url ~why =
  let why =
    match why with Approved -> "approved" | Dismissed -> "dismissed"
  in
  Fut.map (Result.map ignore)
    (Local_server.post "/review/stop" [ ("url", url); ("why", why) ])

let markdown ~url =
  Fut.map
    (Result.map (fun j -> J.str j "markdown"))
    (Local_server.post "/review/markdown" [ ("url", url) ])
