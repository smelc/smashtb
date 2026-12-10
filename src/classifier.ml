(* The external pull request classifier, run by run.sh's server. *)

module J = Jread

let configured () = Local_server.flag "SMASHTB_PR_CLASSIFIER"
let true_label_colors () = Local_server.flag "SMASHTB_PR_TRUE_LABEL_COLORS"

let classify ~wanted url =
  Local_server.in_turn ~wanted (fun () ->
      Fut.map
        (Result.map (fun j -> Smashtb.Pr_label.of_output (J.str j "output")))
        (Local_server.post "/classify" [ ("url", url) ]))
