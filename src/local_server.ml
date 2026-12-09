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
