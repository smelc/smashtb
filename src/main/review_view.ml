(* The AI review of a pull request on its card. *)

open Brr
open Ui

type parts = {
  badge : El.t;
  pane : El.t;
  start : string option -> unit;
  stop : Reviewer.stop_reason -> unit Task.t;
}

let short_sha s = if String.length s > 7 then String.sub s 0 7 else s

(* A time of day, as the browser writes them where it runs: 14:02. *)
let clock seconds =
  let date =
    Jv.new' (Jv.get Jv.global "Date") [| Jv.of_float (seconds *. 1000.) |]
  in
  let opts =
    Jv.obj
      [| ("hour", Jv.of_string "2-digit"); ("minute", Jv.of_string "2-digit") |]
  in
  Jv.to_string (Jv.call date "toLocaleTimeString" [| Jv.undefined; opts |])

(* How often a review in progress is asked after, in milliseconds. The
   server asks the reviewer itself every ten seconds. *)
let poll_ms = 5000
let is_open el = Jv.to_bool (Jv.get (El.to_jv el) "open")

(* ": why", or "." when there is no why. *)
let because why = if why = "" then "." else ": " ^ why

(* {1 Posted findings}

   The findings posted on GitHub, with the address of their review there, so
   that reloading the page does not offer to post them again. The oldest are
   forgotten. *)

let posted_key = "smashtb.posted-findings"
let max_posted = 200

let load_posted () =
  match Option.map (fun s -> Json.decode (Jstr.v s)) (Store.get posted_key) with
  | Some (Ok j) ->
      Jread.list (fun v -> (Jread.str v "finding", Jread.str v "url")) j
  | Some (Error _) | None -> []

(* Read again each time, as another tab may have posted since. *)
let save_posted finding url =
  let to_jv (finding, url) =
    Jv.obj [| ("finding", Jv.of_string finding); ("url", Jv.of_string url) |]
  in
  (finding, url) :: List.remove_assoc finding (load_posted ())
  |> List.filteri (fun i _ -> i < max_posted)
  |> Jv.of_list to_jv |> Json.encode |> Jstr.to_string |> Store.set posted_key

let make ~token ~on_api ~card (pr : Gh.pr) =
  let url = pr.html_url in
  let name = Gh.ref_to_string pr.pr_ref in
  (* The classifier's label, without which no review can start. *)
  let label = ref None in
  let current : Reviewer.review option ref = ref None in
  (* Whether the pane was hidden with its button. *)
  let hidden = ref false in
  (* The file and end time of the review in the pane, so that it is only read
     again when a new one is done. *)
  let shown = ref None in
  let polling = ref false in
  (* Why the card went, once it did, as its review is then stopped. *)
  let gone = ref None in

  let badge_el = El.span ~at:[ cls "badge b-review hidden" ] [] in
  let set_badge ~style ~tip text =
    El.set_children badge_el [ txt text ];
    El.set_at (Jstr.v "class")
      (Some (Jstr.v ("badge b-review " ^ style)))
      badge_el;
    El.set_at (Jstr.v "title") (Some (Jstr.v tip)) badge_el
  in
  let older (r : Reviewer.review) = r.sha <> pr.head_sha in
  (* Said of a review that a new one did not replace. *)
  let still (r : Reviewer.review) =
    match r.state with
    | Done _ ->
        Printf.sprintf "\n\nThe review shown is still the one of commit %s."
          (short_sha r.sha)
    | _ -> ""
  in
  let show_badge (r : Reviewer.review option) note =
    match (r, note) with
    | None, None -> El.set_class (Jstr.v "hidden") true badge_el
    | None, Some (Reviewer.Skipped why) ->
        set_badge ~style:"b-quiet"
          ~tip:
            (Printf.sprintf "$SMASHTB_REVIEWER chose not to review %s%s" name
               (because why))
          "No AI review"
    | None, Some (Not_started e) ->
        set_badge ~style:"b-warn"
          ~tip:(Printf.sprintf "No AI review of %s could be started: %s" name e)
          "AI review failed"
    | Some r, Some (Skipped why) ->
        set_badge ~style:"b-quiet"
          ~tip:
            (Printf.sprintf "$SMASHTB_REVIEWER chose not to review %s again%s%s"
               name (because why) (still r))
          "Not reviewed again"
    | Some r, Some (Not_started e) ->
        set_badge ~style:"b-warn"
          ~tip:
            (Printf.sprintf "No new AI review of %s could be started: %s%s" name
               e (still r))
          "Review again failed"
    | Some r, None -> (
        match r.state with
        | Starting ->
            set_badge ~style:"b-pending"
              ~tip:
                (Printf.sprintf
                   "Waiting for $SMASHTB_REVIEWER to say whether it reviews %s."
                   name)
              "AI review\xe2\x80\xa6"
        | Running { id } ->
            set_badge ~style:"b-pending"
              ~tip:
                (Printf.sprintf
                   "$SMASHTB_REVIEWER is reviewing %s at commit %s, since %s, \
                    as %s.\n\
                    It is stopped at %s if it is not done by then."
                   name (short_sha r.sha) (clock r.started) id
                   (clock r.deadline))
              "AI reviewing\xe2\x80\xa6"
        | Done { file; finished } ->
            set_badge ~style:"b-ai"
              ~tip:
                (Printf.sprintf
                   "Reviewed at commit %s, done at %s:\n\
                    %s%s\n\n\
                    Click to show or hide the review."
                   (short_sha r.sha) (clock finished) file
                   (if older r then
                      Printf.sprintf
                        "\n\nThe pull request has moved on to commit %s since."
                        (short_sha pr.head_sha)
                    else ""))
              (if older r then "AI reviewed, older commit" else "AI reviewed")
        | Failed { error; finished } ->
            set_badge ~style:"b-warn"
              ~tip:
                (Printf.sprintf
                   "The AI review of %s at commit %s failed at %s: %s" name
                   (short_sha r.sha) (clock finished) error)
              "AI review failed"
        | Stopped { why; finished } ->
            set_badge ~style:"b-quiet"
              ~tip:
                (Printf.sprintf
                   "The AI review of %s at commit %s was stopped at %s, when \
                    you %s."
                   name (short_sha r.sha) (clock finished)
                   (match why with
                   | Approved -> "approved the pull request"
                   | Dismissed -> "dismissed the pull request from the list"))
              "AI review stopped")
  in

  (* The pane is made empty first, as its Hide button needs to refresh it. *)
  let pane = El.v (Jstr.v "aside") ~at:[ cls "review-pane hidden" ] [] in
  let meta = El.span ~at:[ cls "rp-meta" ] [] in
  let path = El.div ~at:[ cls "rp-path" ] [] in
  let body = El.div ~at:[ cls "rp-body md" ] [] in
  let done_review () =
    match !current with Some { state = Done _; _ } -> true | _ -> false
  in
  let refresh_pane () =
    let visible = done_review () && (not !hidden) && is_open card in
    El.set_class (Jstr.v "hidden") (not visible) pane
  in
  let hide_btn =
    button ~classes:"btn tiny"
      ~title:
        "Hide this review. Its badge, next to the pull request's title, shows \
         it again." "Hide" (fun () ->
        hidden := true;
        refresh_pane ())
  in
  El.set_children pane
    [
      El.div
        ~at:[ cls "rp-head" ]
        [ El.span ~at:[ cls "rp-title" ] [ txt "AI review" ]; meta; hide_btn ];
      path;
      body;
    ];
  ignore
    (Ev.listen
       (Ev.Type.void (Jstr.v "toggle"))
       (fun _ -> refresh_pane ())
       (El.as_target card));
  on_click badge_el (fun ev ->
      (* The badge is in the card's header, where a click folds the card:
         this one shows or hides the review instead, when there is one. *)
      if done_review () then begin
        Ev.stop_propagation ev;
        Ev.prevent_default ev;
        hidden := not !hidden;
        if not !hidden then set_open card true;
        refresh_pane ()
      end);

  (* The button that posts [finding], of the review of commit [sha], and then
     the link to it. [key] tells the finding from any other. *)
  let post_finding ~sha ~key slot (finding : Smashtb.Finding.t) =
    let show_posted url =
      El.set_children slot
        [
          El.a
            ~at:
              [
                cls "finding-posted";
                At.href (Jstr.v url);
                At.title (Jstr.v "Posted on GitHub. Click to see it there.");
              ]
            [ txt "Posted" ];
        ]
    in
    match List.assoc_opt key (load_posted ()) with
    | Some url -> show_posted url
    | None ->
        let { Smashtb.Finding.path; first; last } = finding.location in
        let lines first last =
          if first = last then Printf.sprintf "line %d" first
          else Printf.sprintf "lines %d-%d" first last
        in
        let file =
          List.find_opt (fun (f : Gh.file) -> f.filename = path) pr.files
        in
        (* The files are those of the head commit: they say nothing of the
           lines of an older one. *)
        let current = sha = pr.head_sha in
        let patch =
          if current then Option.bind file (fun (f : Gh.file) -> f.patch)
          else None
        in
        let comment =
          Smashtb.Finding.comment
            ~repo_url:
              (Printf.sprintf "https://github.com/%s/%s" pr.pr_ref.owner
                 pr.pr_ref.repo)
            ~sha ~patch finding
        in
        let title =
          match comment.inline with
          | Some l ->
              Printf.sprintf
                "Post this finding on GitHub now, as a review with a comment \
                 on %s of %s."
                (lines l.first l.last) path
          | None ->
              Printf.sprintf
                "Post this finding on GitHub now, as the text of a review that \
                 links to %s of %s: %s."
                (lines first last) path
                (if current then "the diff does not show them"
                 else "the review is of an older commit")
        in
        let error = El.span ~at:[ cls "finding-error" ] [] in
        let btn = ref (El.div []) in
        btn :=
          button ~classes:"btn tiny" ~title "Post" (fun () ->
              set_disabled !btn true;
              El.set_children !btn [ txt "Posting\xe2\x80\xa6" ];
              El.set_children error [];
              Fut.await (Gh.comment ~token ~sha pr.pr_ref comment) (function
                | Ok url ->
                    on_api (Ok ());
                    save_posted key url;
                    show_posted url
                | Error e ->
                    on_api (Error e);
                    set_disabled !btn false;
                    El.set_children !btn [ txt "Post" ];
                    El.set_children error [ txt ("Could not post: " ^ e) ]));
        El.set_children slot [ !btn; error ]
  in
  (* Safe to set as HTML: see {!Smashtb.Review_md}. Its links open next to
     the page rather than in its place. *)
  let render ~sha ~finished md =
    let { Smashtb.Review_md.html; findings } = Smashtb.Review_md.render md in
    Jv.set (El.to_jv body) "innerHTML" (Jv.of_string html);
    List.iter
      (fun (f : Smashtb.Finding.t) ->
        let key = Printf.sprintf "%s %.0f %d" url finished f.id in
        Option.iter
          (fun slot -> post_finding ~sha ~key slot f)
          (El.find_first_by_selector ~root:body
             (Jstr.v (Printf.sprintf "[data-finding=\"%d\"]" f.id))))
      findings;
    El.fold_find_by_selector ~root:body
      (fun a () ->
        El.set_at (Jstr.v "target") (Some (Jstr.v "_blank")) a;
        El.set_at (Jstr.v "rel") (Some (Jstr.v "noreferrer")) a)
      (Jstr.v "a") ()
  in
  let load (r : Reviewer.review) file finished =
    El.set_children meta
      (txt
         (Printf.sprintf "commit %s \xc2\xb7 %s" (short_sha r.sha)
            (clock finished))
      ::
      (if older r then
         [
           El.span
             ~at:
               [
                 cls "rp-older";
                 At.title
                   (Jstr.v
                      (Printf.sprintf
                         "The pull request has moved on to commit %s since."
                         (short_sha pr.head_sha)));
               ]
             [ txt " \xc2\xb7 older commit" ];
         ]
       else []));
    El.set_children path [ txt file ];
    if !shown <> Some (file, finished) then begin
      shown := Some (file, finished);
      (* A new review is one to see. *)
      hidden := false;
      El.set_children body
        [
          El.div ~at:[ cls "rp-note" ] [ txt "Loading the review\xe2\x80\xa6" ];
        ];
      Fut.await (Reviewer.markdown ~url) (fun res ->
          if !shown = Some (file, finished) then
            match res with
            | Ok md -> render ~sha:r.sha ~finished md
            | Error e ->
                El.set_children body
                  [
                    El.div
                      ~at:[ cls "rp-error" ]
                      [ txt ("The review could not be read: " ^ e) ];
                  ])
    end
  in

  let on_again = ref ignore in
  let again_btn =
    button ~classes:"btn tiny"
      ~title:
        (Printf.sprintf
           "Ask $SMASHTB_REVIEWER for a new review of %s, at commit %s." name
           (short_sha pr.head_sha))
      "Review again"
      (fun () -> !on_again ())
  in
  let can_again note =
    pr.state = "open" && Option.is_some !label
    &&
    match (!current, note) with
    | Some { state = Done _ | Failed _ | Stopped _; _ }, _ -> true
    | None, Some (Reviewer.Not_started _) -> true
    | _ -> false
  in
  let rec apply (r, note) =
    current := r;
    show_badge r note;
    El.set_class (Jstr.v "hidden") (not (can_again note)) again_btn;
    (match r with
    | Some ({ state = Done { file; finished }; _ } as r) -> load r file finished
    | _ -> ());
    refresh_pane ();
    match r with Some { state = Starting | Running _; _ } -> poll () | _ -> ()
  and poll () =
    if not !polling then begin
      polling := true;
      ignore
        (G.set_timeout ~ms:poll_ms (fun () ->
             polling := false;
             if on_page card then
               Fut.await (Reviewer.lookup ~url) (function
                 | Ok r -> apply (r, None)
                 | Error _ -> poll ())))
    end
  in
  let ask ?again label =
    El.set_class (Jstr.v "hidden") true again_btn;
    set_badge ~style:"b-pending"
      ~tip:
        (Printf.sprintf
           "Waiting for $SMASHTB_REVIEWER to say whether it reviews %s." name)
      "AI review\xe2\x80\xa6";
    Fut.await
      (Reviewer.review
         ~wanted:(fun () -> on_page card)
         ?again ~url ~sha:pr.head_sha ~label ())
      (function
        | Ok ((r, _) as answer) ->
            (* The card went while the review was being started, maybe
               before run.sh heard of it, and so could not stop it then. *)
            (match (!gone, r) with
            | Some why, Some { state = Starting | Running _; _ } ->
                Fut.await (Reviewer.stop ~url ~why) (function
                  | Ok () -> ()
                  | Error e ->
                      Console.error
                        [
                          Jstr.v
                            (Printf.sprintf
                               "The AI review of %s could not be stopped: %s"
                               name e);
                        ])
            | _ -> ());
            apply answer
        | Error e -> apply (!current, Some (Reviewer.Not_started e)))
  in
  (on_again :=
     fun () -> match !label with Some l -> ask ~again:true l | None -> ());
  let start l =
    if Reviewer.configured () then begin
      label := l;
      match l with
      | Some l when pr.state = "open" -> ask l
      | _ ->
          Fut.await (Reviewer.lookup ~url) (function
            | Ok r -> apply (r, None)
            | Error e ->
                set_badge ~style:"b-warn"
                  ~tip:
                    (Printf.sprintf
                       "run.sh could not be asked about an AI review of %s: %s"
                       name e)
                  "AI review unknown")
    end
  in
  El.set_class (Jstr.v "hidden") true again_btn;
  {
    badge = El.span ~at:[ cls "review-badge" ] [ badge_el; again_btn ];
    pane;
    start;
    stop =
      (fun why ->
        gone := Some why;
        if Reviewer.configured () then Reviewer.stop ~url ~why
        else Task.return ());
  }
