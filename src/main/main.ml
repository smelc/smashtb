(* smashtb: paste a list of GitHub pull request links, read the diffs, approve
   or dismiss.  Approving posts a review through the API; dismissing only drops
   the pull request from this page. *)

open Brr
module Diff = Smashtb.Diff
module Pr_order = Smashtb.Pr_order
open Ui

let no_token_msg =
  "No GITHUB_TOKEN. Start the app with ./run.sh so a token is passed in."

module Urls = Map.Make (String)

let history_key = "smashtb.history"

(* How many entries the history keeps, most recent first. *)
let history_limit = 8
let keep_recent entries = List.filteri (fun i _ -> i < history_limit) entries

(* {1 History}

   The pull request list itself is deliberately not restored: a new session
   starts empty. What is kept is the last few pastes that yielded something,
   and the Slack messages that matched the pattern, so a batch can be put back
   with one click. *)

(* Where a Slack message came from, for an entry made from one. *)
type slack_origin = {
  channel : string;  (** the channel's name *)
  author : string;
  link : string;  (** the message's address in Slack *)
}

type entry = {
  source : string;
      (** the text that was pasted, or the Slack message, kept for recognising
          the entry *)
  refs : Gh.pr_ref list;  (** what was extracted from it *)
  slack : slack_origin option;
  received : float option;
      (** when the Slack message was sent, or when the paste was last loaded, in
          milliseconds since the epoch; [None] for a paste saved before entries
          kept a date *)
}

(* {2 Dates} *)

(* Milliseconds since the epoch, now. *)
let now_ms () = Jv.to_float (Jv.call (Jv.get Jv.global "Date") "now" [||])

(* A Slack timestamp, such as 1702650000.123456, in milliseconds. *)
let slack_ms ts = Option.map (fun s -> s *. 1000.) (float_of_string_opt ts)
let js_date ms = Jv.new' (Jv.get Jv.global "Date") [| Jv.of_float ms |]

let local_day d : Smashtb.Recency.day =
  let get m = Jv.to_int (Jv.call d m [||]) in
  { year = get "getFullYear"; month = get "getMonth" + 1; day = get "getDate" }

let today () = local_day (js_date (now_ms ()))

(* [d] as the browser writes dates where it runs, [opts] picking the parts,
   like the app's other dates. *)
let locale_string d opts =
  let opts = Array.map (fun (k, v) -> (k, Jv.of_string v)) opts in
  Jv.to_string (Jv.call d "toLocaleString" [| Jv.undefined; Jv.obj opts |])

(* An entry's date, as short as its age allows: 14:32 today, Mon 14:32 in the
   past week, 3 Dec earlier, 3 Dec 2025 in another year (in British English;
   the order, names and clock follow the browser's language). *)
let short_date ~today ms =
  let d = js_date ms in
  let time = [| ("hour", "2-digit"); ("minute", "2-digit") |] in
  let day = [| ("day", "numeric"); ("month", "short") |] in
  locale_string d
    (match Smashtb.Recency.of_day ~today (local_day d) with
    | Today -> time
    | Past_week -> Array.append [| ("weekday", "short") |] time
    | This_year -> day
    | Other_year -> Array.append day [| ("year", "numeric") |])

(* In full, for a hover: Tuesday 15 December 2026 at 14:32. *)
let long_date ms =
  locale_string (js_date ms) [| ("dateStyle", "full"); ("timeStyle", "short") |]

let entry_to_jv e =
  Jv.obj
    [|
      ("source", Jv.of_string e.source);
      ("refs", Jv.of_list Jv.of_string (List.map Gh.ref_url e.refs));
      ( "slack",
        match e.slack with
        | None -> Jv.null
        | Some o ->
            Jv.obj
              [|
                ("channel", Jv.of_string o.channel);
                ("author", Jv.of_string o.author);
                ("link", Jv.of_string o.link);
              |] );
      ( "received",
        match e.received with None -> Jv.null | Some ms -> Jv.of_float ms );
    |]

let entry_of_jv j =
  let str v = if Jv.is_none v then "" else Jstr.to_string (Jv.to_jstr v) in
  let refs = Jv.get j "refs" in
  let slack = Jv.get j "slack" in
  let received = Jv.get j "received" in
  let slack =
    if Jv.is_none slack then None
    else
      Some
        {
          channel = str (Jv.get slack "channel");
          author = str (Jv.get slack "author");
          link = str (Jv.get slack "link");
        }
  in
  {
    source = str (Jv.get j "source");
    refs =
      (if Jv.is_none refs then []
       else
         List.filter_map
           (fun v -> Gh.parse_ref (str v))
           (Jv.to_list Fun.id refs));
    slack;
    received =
      (if not (Jv.is_none received) then Some (Jv.to_float received)
       else
         (* Saved before entries kept a date: a Slack message's is in its
            address. *)
         Option.bind slack (fun o ->
             Option.bind (Smashtb.Slack_text.of_permalink o.link)
               (fun (_, ts) -> slack_ms ts)));
  }

(* An entry's text must load its pull requests, since a click puts the text
   in the box. Slack entries saved before the history kept link addresses
   lack them: they get the addresses back, one per line, at the end. *)
let with_its_links e =
  let urls = List.map Gh.ref_url in
  if urls (Gh.extract_refs e.source) = urls e.refs then e
  else { e with source = String.concat "\n" (e.source :: urls e.refs) }

let load_history () =
  match
    Option.map (fun s -> Json.decode (Jstr.v s)) (Store.get history_key)
  with
  | None | Some (Error _) -> []
  | Some (Ok j) ->
      if Jv.is_none j then []
      else
        (* Trimmed too, for a history saved when the limit was higher. *)
        keep_recent
          (List.filter_map
             (fun e ->
               if e.refs = [] && e.slack = None then None
               else Some (with_its_links e))
             (Jv.to_list entry_of_jv j))

let save_history entries =
  Store.set history_key
    (Jstr.to_string (Json.encode (Jv.of_list entry_to_jv entries)))

(* How many references a hover lists before it stops. *)
let hover_limit = 16

let hover_text refs =
  let shown = List.filteri (fun i _ -> i < hover_limit) refs in
  let hidden = List.length refs - List.length shown in
  let lines = List.map Gh.ref_to_string shown in
  let lines =
    if hidden = 0 then lines
    else lines @ [ Printf.sprintf "and %d more" hidden ]
  in
  String.concat "\n" lines

(* A one-line gist of the pasted text, for telling entries apart. *)
let excerpt text =
  let flat =
    String.map
      (fun c -> if c = '\n' || c = '\r' || c = '\t' then ' ' else c)
      text
  in
  let rec squeeze acc prev_space i =
    if i >= String.length flat then acc
    else
      let c = flat.[i] in
      if c = ' ' then
        squeeze (if prev_space then acc else acc ^ " ") true (i + 1)
      else squeeze (acc ^ String.make 1 c) false (i + 1)
  in
  let one_line = String.trim (squeeze "" true 0) in
  if String.length one_line <= 90 then one_line
  else String.sub one_line 0 89 ^ "\xe2\x80\xa6"

(* {1 Token} *)

(* The token arrives one way only: ./run.sh writes the value of $GITHUB_TOKEN
   into config.js as window.SMASHTB_GITHUB_TOKEN.  There is nowhere to type one
   in, so a page served without that file can do nothing until it is restarted
   with a token. *)
let token_from_page () =
  let v = Jv.get Jv.global "SMASHTB_GITHUB_TOKEN" in
  if Jv.is_none v then "" else String.trim (Jstr.to_string (Jv.to_jstr v))

(* {1 Token badge}

   The badge in the top right says whether the token has been shown to work.
   Nothing here trusts the token because it looks well formed: it says [Works]
   only once GitHub has answered a real request, and flips to [Broken] as soon
   as GitHub turns one down for authentication. *)

type token_state =
  | Untested of string  (** why we cannot say yet *)
  | Works of string option
      (** the login GitHub reported, when we asked for it *)
  | Broken of string  (** what went wrong *)

(* [works_tip who] is the tooltip once the token is known to work, [who]
   being the account it belongs to when we asked. *)
let token_badge ~label ~works_tip () =
  let label = El.span ~at:[ cls "tok-label" ] [ txt label ] in
  let glyph = El.span ~at:[ cls "tok-glyph" ] [] in
  let el = El.div ~at:[ cls "token-badge" ] [ label; glyph ] in
  let state = ref (Untested "") in
  let set s =
    state := s;
    let mark, style, tip =
      match s with
      | Untested why -> ("\xe2\x9d\x93", "tok-untested", why)
      | Works who -> ("\xe2\x9c\x85", "tok-works", works_tip who)
      | Broken why -> ("\xe2\x9d\x8c", "tok-broken", why)
    in
    El.set_children glyph [ txt mark ];
    El.set_at (Jstr.v "class") (Some (Jstr.v ("token-badge " ^ style))) el;
    El.set_at (Jstr.v "title") (Some (Jstr.v tip)) el
  in
  (el, set, state)

(* {1 Status icons}

   Brr creates elements in the HTML namespace, and an <svg> only renders in the
   SVG one, so the markup is set as innerHTML. Both strings are constants
   written here, never anything that came back from GitHub. *)

let merged_svg =
  "<svg viewBox=\"0 0 16 16\" width=\"15\" height=\"15\" \
   aria-hidden=\"true\"><path d=\"M4.5 5.5 V10.5 M4.5 6.4 C4.5 8.4 6.7 8 9.6 \
   8\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.7\" \
   stroke-linecap=\"round\"/><circle cx=\"4.5\" cy=\"3.5\" r=\"1.9\" \
   fill=\"currentColor\"/><circle cx=\"4.5\" cy=\"12.5\" r=\"1.9\" \
   fill=\"currentColor\"/><circle cx=\"11.5\" cy=\"8\" r=\"1.9\" \
   fill=\"currentColor\"/></svg>"

let approved_svg =
  "<svg viewBox=\"0 0 16 16\" width=\"15\" height=\"15\" \
   aria-hidden=\"true\"><circle cx=\"8\" cy=\"8\" r=\"6.6\" fill=\"none\" \
   stroke=\"currentColor\" stroke-width=\"1.6\"/><path d=\"M4.9 8.2 6.9 10.3 \
   11.1 5.9\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\" \
   stroke-linecap=\"round\" stroke-linejoin=\"round\"/></svg>"

let set_svg el markup = Jv.set (El.to_jv el) "innerHTML" (Jv.of_string markup)

let icon ~kind ~tip markup =
  let el =
    El.span ~at:[ cls ("pr-status " ^ kind); At.title (Jstr.v tip) ] []
  in
  set_svg el markup;
  el

(* {1 Copying a branch name}

   The two sheets of paper everything uses for "copy": this is GitHub's own
   copy icon, and the tick that replaces it for a moment afterwards. *)

let copy_svg =
  "<svg viewBox=\"0 0 16 16\" width=\"13\" height=\"13\" \
   aria-hidden=\"true\"><path fill=\"currentColor\" d=\"M0 6.75C0 5.784.784 5 \
   1.75 5h1.5a.75.75 0 0 1 0 1.5h-1.5a.25.25 0 0 0-.25.25v7.5c0 \
   .138.112.25.25.25h7.5a.25.25 0 0 0 .25-.25v-1.5a.75.75 0 0 1 1.5 0v1.5A1.75 \
   1.75 0 0 1 9.25 16h-7.5A1.75 1.75 0 0 1 0 14.25Z\"/><path \
   fill=\"currentColor\" d=\"M5 1.75C5 .784 5.784 0 6.75 0h7.5C15.216 0 16 \
   .784 16 1.75v7.5A1.75 1.75 0 0 1 14.25 11h-7.5A1.75 1.75 0 0 1 5 \
   9.25Zm1.75-.25a.25.25 0 0 0-.25.25v7.5c0 .138.112.25.25.25h7.5a.25.25 0 0 0 \
   .25-.25v-7.5a.25.25 0 0 0-.25-.25Z\"/></svg>"

let copied_svg =
  "<svg viewBox=\"0 0 16 16\" width=\"13\" height=\"13\" \
   aria-hidden=\"true\"><path d=\"M3.4 8.6 6.4 11.6 12.6 4.7\" fill=\"none\" \
   stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" \
   stroke-linejoin=\"round\"/></svg>"

(* navigator.clipboard only exists in a secure context, which http://localhost
   is; a page served any other way over http has none, and the button says so
   rather than failing silently. *)
let clipboard () =
  let c = Jv.get (Navigator.to_jv G.navigator) "clipboard" in
  if Jv.is_none c then None
  else Some (Brr_io.Clipboard.of_navigator G.navigator)

(* Publish [el]'s height as --top-h on the root element, and keep it current
   as it changes (the input can be resized, the status line can wrap). The pull
   request headers stick right below it. *)
let track_height el =
  let set () =
    El.set_inline_style (Jstr.v "--top-h")
      (Jstr.v (Printf.sprintf "%gpx" (El.bound_h el)))
      (Document.root G.document)
  in
  set ();
  let ro = Jv.get Jv.global "ResizeObserver" in
  if not (Jv.is_none ro) then
    let obs = Jv.new' ro [| Jv.callback ~arity:1 (fun _ -> set ()) |] in
    ignore (Jv.call obs "observe" [| El.to_jv el |])

let copy_button text =
  let tip = Printf.sprintf "Copy %s to the clipboard" text in
  let b =
    El.button
      ~at:[ cls "copy-btn"; attr "type" "button"; At.title (Jstr.v tip) ]
      []
  in
  set_svg b copy_svg;
  let timer = ref None in
  let reset () =
    set_svg b copy_svg;
    El.set_class (Jstr.v "copied") false b;
    El.set_class (Jstr.v "failed") false b;
    El.set_at (Jstr.v "title") (Some (Jstr.v tip)) b
  in
  (* The button says what happened for a moment, then goes back to offering
     the copy again. *)
  let flash outcome said =
    Option.iter G.stop_timer !timer;
    El.set_class (Jstr.v outcome) true b;
    El.set_at (Jstr.v "title") (Some (Jstr.v said)) b;
    if outcome = "copied" then set_svg b copied_svg;
    timer := Some (G.set_timeout ~ms:1400 reset)
  in
  on_click b (fun ev ->
      Ev.stop_propagation ev;
      Ev.prevent_default ev;
      match clipboard () with
      | None ->
          flash "failed" "This browser will not give the page a clipboard."
      | Some clip ->
          Fut.await
            (Brr_io.Clipboard.write_text clip (Jstr.v text))
            (function
              | Ok () -> flash "copied" (Printf.sprintf "Copied %s" text)
              | Error e ->
                  flash "failed"
                    ("Could not copy: " ^ Jstr.to_string (Jv.Error.message e))));
  b

(* A branch name as it appears in a card's second line. The default branch is
   the one nobody needs to copy: it is where everything lands anyway. *)
let branch_els ~default_branch name =
  txt name
  :: (if name = "" || name = default_branch then [] else [ copy_button name ])

(* {1 Diff view} *)

let render_diff (f : Gh.file) =
  match f.patch with
  | None ->
      let why =
        match f.status with
        | "removed" ->
            "File deleted. GitHub does not send a patch for deletions of large \
             files."
        | "renamed" -> "Renamed with no content change."
        | _ ->
            "No diff available: the file is binary, or its diff is too large \
             for the API."
      in
      El.div ~at:[ cls "diff-empty" ] [ txt why ]
  | Some patch ->
      let num = function None -> "" | Some n -> string_of_int n in
      let row (l : Diff.line) =
        let kind_cls, marker =
          match l.kind with
          | Diff.Added -> ("l-add", "+")
          | Diff.Removed -> ("l-del", "-")
          | Diff.Context -> ("l-ctx", " ")
          | Diff.Hunk -> ("l-hunk", "")
          | Diff.Meta -> ("l-meta", "")
        in
        El.div
          ~at:[ cls ("dl " ^ kind_cls) ]
          [
            El.span ~at:[ cls "ln" ] [ txt (num l.old_no) ];
            El.span ~at:[ cls "ln" ] [ txt (num l.new_no) ];
            El.span ~at:[ cls "mk" ] [ txt marker ];
            El.span ~at:[ cls "lc" ] [ txt l.text ];
          ]
      in
      El.div ~at:[ cls "diff" ] (List.map row (Diff.parse patch))

(* {1 One file, foldable} *)

let render_file (f : Gh.file) =
  let body = El.div ~at:[ cls "file-body" ] [] in
  (* Diffs are only built when the file is first expanded: a pull request can
     carry hundreds of files and rendering them all up front is slow. *)
  let built = ref false in
  let build () =
    if not !built then begin
      built := true;
      El.set_children body [ render_diff f ]
    end
  in
  let name =
    match f.previous_filename with
    | Some old when old <> f.filename -> old ^ " \xe2\x86\x92 " ^ f.filename
    | _ -> f.filename
  in
  let head =
    summary
      ~at:[ cls "file-head" ]
      [
        El.span ~at:[ cls "chev" ] [ txt "\xe2\x96\xb8" ];
        El.span ~at:[ cls ("fstatus s-" ^ f.status) ] [ txt f.status ];
        El.span ~at:[ cls "fname" ] [ txt name ];
        El.span
          ~at:[ cls "stat add" ]
          [ txt (Printf.sprintf "+%d" f.additions) ];
        El.span
          ~at:[ cls "stat del" ]
          [ txt (Printf.sprintf "-%d" f.deletions) ];
        El.a
          ~at:
            [
              cls "blob";
              At.href (Jstr.v f.blob_url);
              attr "target" "_blank";
              attr "rel" "noreferrer";
              At.title (Jstr.v "Open this file on GitHub");
            ]
          [ txt "view" ];
      ]
  in
  on_click head (fun _ -> build ());
  let el = details ~at:[ cls "file" ] [ head; body ] in
  (el, build)

(* {1 One pull request, foldable} *)

(* The branch a pull request lands on. When that branch is carried by another
   pull request on the page, its number is shown next to it, so that a stack
   can be read off the line: [set_parent] is called again every time the page
   learns of another pull request. *)
let render_base (pr : Gh.pr) =
  let name () = branch_els ~default_branch:pr.default_branch pr.base in
  let el = El.span ~at:[ cls "pr-base" ] (name ()) in
  let set_parent (p : Pr_order.t option) =
    El.set_children el
      (name ()
      @
      match p with
      | None -> []
      | Some p ->
          [
            El.span
              ~at:
                [
                  cls "pr-parent";
                  At.title
                    (Jstr.v
                       (Printf.sprintf
                          "%s is the branch of %s/%s#%d, which is on this page \
                           too: this pull request only lands once that one \
                           does."
                          pr.base p.owner p.repo p.number));
                ]
              [ txt (Printf.sprintf " (PR #%d)" p.number) ];
          ])
  in
  (el, set_parent)

let render_pr ~token ~(on_api : (unit, string) result -> unit)
    ~(on_gone : Gh.pr_ref -> unit Task.t -> unit)
    ~(repo_labels : owner:string -> repo:string -> Gh.label list Task.t)
    (pr : Gh.pr) =
  let files = List.map render_file pr.files in
  let file_els = List.map fst files in
  let n = List.length pr.files in
  let error_box = El.div ~at:[ cls "error hidden" ] [] in
  let card = details ~at:[ cls "pr"; attr "open" "" ] [] in
  let review = Review_view.make ~token ~on_api ~card pr in

  let set_all_files b =
    List.iter
      (fun (el, build) ->
        if b then build ();
        set_open el b)
      files
  in
  let files_block =
    details
      ~at:[ cls "files"; attr "open" "" ]
      [
        summary
          ~at:[ cls "files-head" ]
          [
            El.span ~at:[ cls "chev" ] [ txt "\xe2\x96\xb8" ];
            El.span
              ~at:[ cls "files-title" ]
              [
                txt (Printf.sprintf "%d %s changed" n (plural n "file" "files"));
              ];
            button ~classes:"btn tiny" "expand diffs" (fun () ->
                set_all_files true);
            button ~classes:"btn tiny" "collapse diffs" (fun () ->
                set_all_files false);
          ];
        El.div ~at:[ cls "file-list" ] file_els;
      ]
  in

  let show_error msg =
    El.set_children error_box [ txt msg ];
    El.set_class (Jstr.v "hidden") false error_box
  in
  let clear_error () = El.set_class (Jstr.v "hidden") true error_box in
  (* Gone, approved or dismissed: its AI review is of no use any more. *)
  let gone why =
    let stopping = review.stop why in
    El.remove card;
    on_gone pr.pr_ref stopping
  in

  (* Nothing left to approve: either it is already in, or someone's approval
     already stands. *)
  let settled =
    if pr.merged then Some ("merged", "This pull request is already merged.")
    else
      match pr.approved_by with
      | [] -> None
      | who ->
          Some
            ( "approved",
              Printf.sprintf "Already approved by %s." (String.concat ", " who)
            )
  in
  let approve_btn = ref (El.div []) in
  let dismiss_btn = ref (El.div []) in
  let busy b =
    set_disabled !approve_btn b;
    set_disabled !dismiss_btn b
  in
  approve_btn :=
    button ~classes:"btn primary"
      ~title:
        "Post an approving review on GitHub, then remove this PR from the list"
      "Approve" (fun () ->
        clear_error ();
        busy true;
        El.set_children !approve_btn [ txt "Approving\xe2\x80\xa6" ];
        Fut.await (Gh.approve ~token pr.pr_ref) (function
          | Ok () ->
              on_api (Ok ());
              gone Reviewer.Approved
          | Error e ->
              on_api (Error e);
              busy false;
              El.set_children !approve_btn [ txt "Approve" ];
              show_error ("Could not approve: " ^ e)));
  (match settled with
  | None -> ()
  | Some (_, tip) ->
      set_disabled !approve_btn true;
      El.set_at (Jstr.v "title") (Some (Jstr.v tip)) !approve_btn);
  dismiss_btn :=
    button ~classes:"btn"
      ~title:
        "Remove this PR from the list without approving it. Nothing is sent to \
         GitHub." "Dismiss" (fun () -> gone Reviewer.Dismissed);

  let base_el, set_parent = render_base pr in
  let badges =
    List.filter_map
      (fun (b, label, c) ->
        if b then Some (El.span ~at:[ cls ("badge " ^ c) ] [ txt label ])
        else None)
      [
        (pr.draft, "draft", "b-draft");
        (pr.state = "closed" && not pr.merged, "closed", "b-closed");
        (pr.truncated, "file list truncated", "b-warn");
      ]
  in
  (* The classifier's label, after the badges. [classify] asks for it, and is
     only called once the card is on the page: the classifier is skipped for a
     card that is not, by the time its turn comes. *)
  let label_el = El.span ~at:[ cls "badge b-label hidden" ] [] in
  (* The label, then the AI review, which needs it. *)
  let classify () =
    if not (Classifier.configured ()) then review.start None
    else begin
      let show ~style ~tip text =
        El.set_children label_el [ txt text ];
        El.set_at (Jstr.v "class")
          (Some (Jstr.v ("badge b-label " ^ style)))
          label_el;
        El.set_at (Jstr.v "title") (Some (Jstr.v tip)) label_el
      in
      show ~style:"b-pending"
        ~tip:"Waiting for $SMASHTB_PR_CLASSIFIER to label this pull request."
        "classifying\xe2\x80\xa6";
      (* Only when GitHub's colours are wanted, and asked for alongside the
         classifier, so that they are usually in by the time the label is. *)
      let labels =
        if Classifier.true_label_colors () then
          Some (repo_labels ~owner:pr.pr_ref.owner ~repo:pr.pr_ref.repo)
        else None
      in
      let repo = pr.pr_ref.owner ^ "/" ^ pr.pr_ref.repo in
      let gives =
        Printf.sprintf "The label $SMASHTB_PR_CLASSIFIER gives %s"
          (Gh.ref_to_string pr.pr_ref)
      in
      (* The label in the page's own colour, [why] saying why it is not in
         GitHub's, when that was wanted. The label can be cut short on screen;
         the hover has it all. *)
      let plain ?why label =
        show ~style:"b-labelled"
          ~tip:
            (Printf.sprintf "%s\n\n%s.%s" label gives
               (match why with None -> "" | Some why -> " " ^ why))
          label
      in
      (* A label that is also one of the repository's labels on GitHub, case
         ignored as GitHub ignores it, takes that label's colour, drawn as
         GitHub draws it. Any other keeps the page's own colour. *)
      let show_label label labels =
        let plain why = plain ~why label in
        let same_name (l : Gh.label) =
          String.lowercase_ascii l.name = String.lowercase_ascii label
        in
        match Result.map (List.find_opt same_name) labels with
        | Error e ->
            plain
              (Printf.sprintf
                 "Its colour is unknown: %s's labels on GitHub could not be \
                  read: %s"
                 repo e)
        | Ok None ->
            plain
              (Printf.sprintf
                 "%s has no label of that name on GitHub, so no colour for it."
                 repo)
        | Ok (Some l) -> (
            match Smashtb.Label_color.of_hex l.color with
            | None ->
                plain
                  (Printf.sprintf
                     "%s has a label of that name on GitHub, but its colour, \
                      %S, cannot be read."
                     repo l.color)
            | Some c ->
                let described =
                  match l.description with None -> "" | Some d -> "\n" ^ d
                in
                show ~style:"b-gh"
                  ~tip:
                    (Printf.sprintf
                       "%s%s\n\n\
                        %s, in the colour of %s's label of that name on GitHub."
                       label described gives repo)
                  label;
                List.iter
                  (fun (p, v) ->
                    El.set_inline_style (Jstr.v p) (Jstr.v v) label_el)
                  (Smashtb.Label_color.css_properties c))
      in
      (* GitHub's own address for it rather than the reference as pasted: the
         owner and repository as GitHub spells them, even after a rename. *)
      Fut.await
        (Classifier.classify ~wanted:(fun () -> on_page card) pr.html_url)
        (function
          | Ok (Some label) ->
              (match labels with
              | None -> plain label
              | Some labels -> Fut.await labels (show_label label));
              review.start (Some label)
          | Ok None ->
              El.set_class (Jstr.v "hidden") true label_el;
              review.start None
          | Error e ->
              show ~style:"b-warn"
                ~tip:
                  (Printf.sprintf
                     "$SMASHTB_PR_CLASSIFIER could not label %s: %s"
                     (Gh.ref_to_string pr.pr_ref)
                     e)
                "classifier failed";
              review.start None)
    end
  in
  let head =
    summary
      ~at:[ cls "pr-head" ]
      [
        El.span ~at:[ cls "chev" ] [ txt "\xe2\x96\xb8" ];
        El.div
          ~at:[ cls "pr-ident" ]
          [
            El.div
              ~at:[ cls "pr-line1" ]
              (El.a
                 ~at:
                   [
                     cls "pr-num";
                     At.href (Jstr.v pr.html_url);
                     attr "target" "_blank";
                     attr "rel" "noreferrer";
                   ]
                 [ txt (Gh.ref_to_string pr.pr_ref) ]
              :: El.span ~at:[ cls "pr-title" ] [ txt pr.title ]
              :: (badges @ [ label_el; review.badge ]));
            El.div
              ~at:[ cls "pr-line2" ]
              [
                txt (Printf.sprintf "by %s \xc2\xb7 " pr.author);
                base_el;
                txt " \xe2\x86\x90 ";
                El.span
                  ~at:[ cls "pr-branch" ]
                  (branch_els ~default_branch:pr.default_branch pr.head);
                txt " \xc2\xb7 ";
                El.span
                  ~at:[ cls "stat add" ]
                  [ txt (Printf.sprintf "+%d" pr.additions) ];
                El.span
                  ~at:[ cls "stat del" ]
                  [ txt (Printf.sprintf "-%d" pr.deletions) ];
              ];
          ];
        (match settled with
        | None -> El.span ~at:[ cls "pr-status empty" ] []
        | Some ("merged", tip) -> icon ~kind:"merged" ~tip merged_svg
        | Some (_, tip) -> icon ~kind:"approved" ~tip approved_svg);
        El.div ~at:[ cls "actions" ] [ !dismiss_btn; !approve_btn ];
      ]
  in
  El.set_children card
    [ head; El.div ~at:[ cls "pr-body" ] [ error_box; files_block ] ];
  (* The review, once done, to the right of the card. *)
  (El.div ~at:[ cls "pr-row" ] [ card; review.pane ], set_parent, classify)

(* {1 Shell} *)

let loading_card (r : Gh.pr_ref) =
  El.div
    ~at:[ cls "pr placeholder" ]
    [ txt (Printf.sprintf "Loading %s\xe2\x80\xa6" (Gh.ref_to_string r)) ]

(* One pull request's place in the list: the element it lives in, where it
   belongs in the merge order, and how to tell it which pull request carries
   the branch it targets. Everything but the element is provisional until
   GitHub has answered. *)
type slot = {
  el : El.t;
  order : Pr_order.t;
  set_parent : Pr_order.t option -> unit;
}

let order_of_pr (pr : Gh.pr) =
  {
    Pr_order.owner = pr.pr_ref.owner;
    repo = pr.pr_ref.repo;
    number = pr.pr_ref.number;
    base = pr.base;
    head = pr.head;
    base_is_default = String.equal pr.base pr.default_branch;
  }

(* {1 Slack}

   Connects, and counts the messages from watched channels that match the
   pattern, logging each to the console. Both are set on the Slack page. *)

(* Slack's mark, roughly: Brr makes HTML elements, and an <svg> only renders in
   the SVG namespace, hence the markup string. A constant, never anything that
   came from Slack. *)
let slack_svg =
  "<svg viewBox=\"0 0 16 16\" width=\"13\" height=\"13\" \
   aria-hidden=\"true\"><rect x=\"4.3\" y=\"1\" width=\"2.6\" height=\"14\" \
   rx=\"1.3\" fill=\"#36C5F0\"/><rect x=\"9.1\" y=\"1\" width=\"2.6\" \
   height=\"14\" rx=\"1.3\" fill=\"#2EB67D\"/><rect x=\"1\" y=\"4.3\" \
   width=\"14\" height=\"2.6\" rx=\"1.3\" fill=\"#E01E5A\" \
   fill-opacity=\".9\"/><rect x=\"1\" y=\"9.1\" width=\"14\" height=\"2.6\" \
   rx=\"1.3\" fill=\"#ECB22E\" fill-opacity=\".9\"/></svg>"

(* {2 Catching up with Slack} *)

module Catch_up = Smashtb.Slack_catch_up

(* Where each watched channel's cursor is stored: the newest message heard
   from it, as a JSON object from channel id to ts. *)
let cursors_key = "smashtb.slack.cursors"

(* [None] when no cursor was ever stored: the first time catching up. *)
let load_cursors () =
  match
    Option.map (fun s -> Json.decode (Jstr.v s)) (Store.get cursors_key)
  with
  | None -> None
  | Some (Ok j) when not (Jv.is_none j) ->
      let keys = Jv.call (Jv.get Jv.global "Object") "keys" [| j |] in
      Some
        (List.filter_map
           (fun k -> match Jread.str j k with "" -> None | ts -> Some (k, ts))
           (Jv.to_list Jv.to_string keys))
  | Some _ -> Some []

let save_cursors l =
  Store.set cursors_key
    (Jstr.to_string
       (Json.encode
          (Jv.obj
             (Array.of_list (List.map (fun (k, v) -> (k, Jv.of_string v)) l)))))

(* Where to start reading each channel the first time: its newest message in
   the history [entries]. A matching message heard after that one would be in
   the history too, above it, so what came after it was never heard. *)
let history_cursors entries =
  List.fold_left
    (fun acc e ->
      match
        Option.bind e.slack (fun o -> Smashtb.Slack_text.of_permalink o.link)
      with
      | None -> acc
      | Some (channel, ts) -> (
          match List.assoc_opt channel acc with
          | Some newer when Catch_up.compare_ts newer ts >= 0 -> acc
          | _ -> (channel, ts) :: List.remove_assoc channel acc))
    [] entries

(* The most messages read per channel on connecting: the newest ones, if more
   were sent while no page listened. The history keeps fewer anyway. *)
let catch_up_limit = 100

(* [on_match me ms] is told about every message, not written by the user, from
   a watched channel that matches the pattern, each with its channel's name:
   one at a time as they arrive, or, on connecting, those sent while no page
   listened, oldest first. The result redraws the badge, whose text says what
   [config] watches: call it after changing [config]. [first_cursors ()] is
   where to start reading each channel when no cursor was ever stored. *)
let start_slack ~me ~config ~on_match ~first_cursors set_state badge =
  if not (Slack.configured ()) then begin
    El.set_class (Jstr.v "hidden") true badge;
    ignore
  end
  else begin
    (* What auth.test said about the user token: unknown until it answers.
       A refusal outranks a working socket, which only proves the app-level
       token. *)
    let who = ref None in
    let matched = ref 0 in
    (* What is known of the messages sent while no page listened, see
       Smashtb.Slack_catch_up. Its cursors are stored, and read back before
       every change: another tab may have held the connection since. *)
    let missed = ref Catch_up.empty in
    let update f =
      let stored =
        match load_cursors () with Some l -> l | None -> first_cursors ()
      in
      let t, x = f (Catch_up.with_cursors !missed stored) in
      missed := t;
      save_cursors (Catch_up.cursors t);
      x
    in
    let now_ts () = Catch_up.ts_of_seconds (now_ms () /. 1000.) in
    let watched_ids () =
      List.map
        (fun (ch : Slack_config.channel) -> ch.id)
        (Slack_config.watched_anywhere !config)
    in
    let channel_name id =
      match
        List.find_opt
          (fun (ch : Slack_config.channel) -> ch.id = id)
          (Slack_config.watched_anywhere !config)
      with
      | Some ch -> ch.name
      | None -> id
    in
    (* Why the last reading of missed messages failed, for the badge. *)
    let missed_error = ref None in
    let connected () =
      match !who with
      | Some (Error e) -> Broken ("Slack turned the user token down: " ^ e)
      | _ ->
          let as_ =
            match !who with
            | Some (Ok (me : Slack.me)) when me.user <> "" -> " as " ^ me.user
            | _ -> ""
          in
          let c = !config in
          let n = List.length (Slack_config.watched_anywhere c) in
          let watching =
            if n = 0 then "No channel is watched yet."
            else if String.trim (Slack_config.pattern c) = "" then
              "No pattern is set yet."
            else
              Printf.sprintf "%d %s matched so far in %d watched %s." !matched
                (plural !matched "message" "messages")
                n
                (plural n "channel" "channels")
          in
          let missed =
            match !missed_error with
            | None -> ""
            | Some why ->
                Printf.sprintf
                  " Could not read the messages sent while away (%s); trying \
                   again on the next connection."
                  why
          in
          let notifications =
            match Notify.permission () with
            | Granted -> ""
            | Ask -> " Notifications are off: press Enable notifications."
            | Denied ->
                " Notifications are blocked for this page: allow them in the \
                 browser's settings for this site."
            | Unsupported -> " This browser cannot show notifications."
          in
          Works
            (Some
               (Printf.sprintf "Connected to Slack%s. %s%s%s" as_ watching
                  missed notifications))
    in
    let take_over = ref ignore in
    let here =
      button ~classes:"btn tiny"
        ~title:
          "Move the Slack connection to this tab. The tab that has it now \
           waits instead." "Use Slack here" (fun () -> !take_over ())
    in
    let configure =
      button ~classes:"btn tiny"
        ~title:"Choose the channels to watch and the pattern to look for"
        "Configure Slack \xe2\x9a\x99\xef\xb8\x8f" (fun () ->
          Slack_page.go_to Channels)
    in
    let state = ref Slack.Connecting in
    let show_ref = ref (fun _ -> ()) in
    let enable =
      button ~classes:"btn tiny"
        ~title:"Let this page notify you of the Slack messages that match"
        "Enable notifications \xf0\x9f\x94\x94" (fun () ->
          Notify.request (fun _ -> !show_ref !state))
    in
    El.set_class (Jstr.v "hidden") true here;
    El.set_class (Jstr.v "hidden") true configure;
    El.set_class (Jstr.v "hidden") true enable;
    El.insert_siblings `After badge [ here; enable; configure ];
    let show s =
      state := s;
      El.set_class (Jstr.v "hidden")
        (not (s = Slack.Connected && Notify.permission () = Ask))
        enable;
      El.set_class (Jstr.v "hidden") (s <> Slack.Other_tab) here;
      El.set_class (Jstr.v "hidden")
        (match (s, !who) with
        | Slack.Connected, Some (Ok _) -> false
        | _ -> true)
        configure;
      set_state
        (match s with
        | Slack.Other_tab ->
            Untested
              "Slack is connected in another tab. This one takes over when \
               that tab closes."
        | Connecting -> Untested "Connecting to Slack\xe2\x80\xa6"
        | Connected -> connected ()
        | Retrying { why; seconds } ->
            Broken
              (Printf.sprintf "Slack: %s. Trying again in %d s." why seconds))
    in
    show_ref := show;
    (* Whether [m] is for [on_match]: the same test for messages heard live
       and for those read on connecting. *)
    let wanted (me : Slack.me option) (m : Slack.message) =
      let c = !config in
      let mine =
        match me with Some me -> me.user_id = m.user | None -> false
      in
      (not mine)
      && Slack_config.is_watched c ~team:m.team m.channel
      && Slack_config.matches c m.text
    in
    (* Read the gaps of the workspace's channels: the messages sent while no
       page listened. Once the socket says hello and auth.test has answered,
       whichever comes last. A failed read leaves its gap for the next
       connection, which Slack makes at least every hour or so. *)
    let catch_up () =
      match (!who, !state) with
      | Some (Ok (me : Slack.me)), Slack.Connected ->
          let ours =
            List.map
              (fun (ch : Slack_config.channel) -> ch.id)
              (Slack_config.watched !config ~team:me.team_id)
          in
          let gaps =
            List.filter
              (fun (ch, _) -> List.mem ch ours)
              (Catch_up.gaps !missed)
          in
          let read (channel, since) =
            Fut.map
              (fun r -> (channel, r))
              (Slack.since ~team:me.team_id ~limit:catch_up_limit channel since)
          in
          if gaps <> [] then (
            Fut.await (Fut.of_list (List.map read gaps)) @@ fun results ->
            let fresh, failed =
              List.fold_left
                (fun (fresh, failed) (channel, r) ->
                  match r with
                  | Ok (ms : Slack.message list) ->
                      let tss =
                        update (fun t ->
                            Catch_up.read t ~channel
                              (List.map (fun (m : Slack.message) -> m.ts) ms))
                      in
                      ( List.filter
                          (fun (m : Slack.message) -> List.mem m.ts tss)
                          ms
                        @ fresh,
                        failed )
                  | Error e ->
                      (fresh, ("#" ^ channel_name channel ^ ": " ^ e) :: failed))
                ([], []) results
            in
            (missed_error :=
               match failed with
               | [] -> None
               | _ -> Some (String.concat ", " (List.rev failed)));
            let matches =
              List.sort
                (fun (a : Slack.message) (b : Slack.message) ->
                  Catch_up.compare_ts a.ts b.ts)
                (List.filter (wanted (Some me)) fresh)
            in
            matched := !matched + List.length matches;
            show !state;
            if matches <> [] then
              on_match (Some me)
                (List.map
                   (fun (m : Slack.message) -> (m, channel_name m.channel))
                   matches))
      | _ -> ()
    in
    (* On hello, before any message: every watched channel heard from before
       has a gap, which live messages must not move its cursor past. *)
    let on_state s =
      if s = Slack.Connected then
        update (fun t ->
            (Catch_up.connected t ~watched:(watched_ids ()) ~now:(now_ts ()), ()));
      show s;
      if s = Slack.Connected then catch_up ()
    in
    Fut.await me (fun r ->
        who := Some r;
        show !state;
        catch_up ());
    let slack =
      Slack.start ~on_state ~on_message:(fun (m : Slack.message) ->
          let me = match !who with Some (Ok me) -> Some me | _ -> None in
          let fresh =
            if Slack_config.is_watched !config ~team:m.team m.channel then
              update (fun t -> Catch_up.heard t ~channel:m.channel m.ts)
            else true
          in
          if fresh && wanted me m then begin
            incr matched;
            show !state;
            on_match me [ (m, channel_name m.channel) ]
          end)
    in
    take_over := slack.take_over;
    fun () ->
      (* The watched channels may have changed: listening to a new one starts
         now, and one no longer watched is forgotten. *)
      update (fun t ->
          (Catch_up.watching t ~watched:(watched_ids ()) ~now:(now_ts ()), ()));
      show !state
  end

let () =
  let doc_body = Document.body G.document in

  (* --- state --- *)
  let token = token_from_page () in
  let badge, set_token_state, token_status =
    token_badge ~label:"github"
      ~works_tip:(function
        | None -> "GitHub accepted this token."
        | Some login ->
            Printf.sprintf
              "GitHub accepted this token. Approvals are posted as %s." login)
      ()
  in
  let slack_badge, set_slack_state, _ =
    token_badge ~label:"slack"
      ~works_tip:(function None -> "Connected to Slack." | Some who -> who)
      ()
  in
  (* url -> the slot showing that pull request, so a card can be found again to
     replace or remove it. *)
  let loaded : slot Urls.t ref = ref Urls.empty in
  (* owner/repo, lower-cased as GitHub ignores case there -> its labels, asked
     of GitHub once a session, for the colours of the classifier's labels. A
     failed request is forgotten, so that the next card tries again. *)
  let labels_by_repo = ref Urls.empty in
  let repo_labels ~owner ~repo =
    let key = String.lowercase_ascii (owner ^ "/" ^ repo) in
    match Urls.find_opt key !labels_by_repo with
    | Some labels -> labels
    | None ->
        let labels = Gh.repo_labels ~token ~owner ~repo in
        labels_by_repo := Urls.add key labels !labels_by_repo;
        Fut.await labels (function
          | Ok _ -> ()
          | Error _ -> labels_by_repo := Urls.remove key !labels_by_repo);
        labels
  in
  (* Fetches in flight, so the "Loading..." line can clear once they settle. *)
  let pending = ref 0 in
  let list_el = El.div ~at:[ cls "list" ] [] in
  let history_el = El.div ~at:[ cls "history" ] [] in
  let history = ref (load_history ()) in
  let status = El.div ~at:[ cls "status" ] [] in
  let empty_hint =
    El.div
      ~at:[ cls "hint" ]
      [
        txt "Paste anything holding pull request links above, then press Load.";
      ]
  in

  let say ?(bad = false) msg =
    El.set_children status [ txt msg ];
    El.set_class (Jstr.v "bad") bad status
  in

  let hist_head = El.div ~at:[ cls "hist-head" ] [] in
  let refresh_list () =
    El.set_class (Jstr.v "hidden") (not (Urls.is_empty !loaded)) empty_hint
  in

  (* Lay the list out in merge order, and tell each pull request which loaded
     one, if any, carries the branch it targets. Both answers depend on the
     whole list, so this runs again every time a pull request arrives. *)
  let reorder () =
    let slots = List.map snd (Urls.bindings !loaded) in
    let orders = List.map (fun s -> s.order) slots in
    List.iter (fun s -> s.set_parent (Pr_order.parent orders s.order)) slots;
    El.set_children list_el
      (List.map (fun s -> s.el) (Pr_order.sort (fun s -> s.order) slots))
  in

  (* Dropping a pull request leaves the others where they are: re-deriving the
     order here would shuffle anything stacked on the one that just went. *)
  let forget ?stopping r =
    let key = Gh.ref_url r in
    (match Urls.find_opt key !loaded with
    | Some slot -> El.remove slot.el
    | None -> ());
    loaded := Urls.remove key !loaded;
    refresh_list ();
    say (Printf.sprintf "%s removed from the list." (Gh.ref_to_string r));
    (* [stopping] stops its AI review, which goes on if that fails. *)
    Option.iter
      (fun stopping ->
        Fut.await stopping (function
          | Ok () -> ()
          | Error e ->
              say ~bad:true
                (Printf.sprintf
                   "%s removed from the list, but its AI review could not be \
                    stopped: %s"
                   (Gh.ref_to_string r) e)))
      stopping
  in

  (* Every answer from GitHub is evidence about the token: any success proves
     it, any authentication failure disproves it.  A success does not overwrite
     a login we already learned from /user. *)
  let on_api = function
    | Ok () -> (
        match !token_status with
        | Works _ -> ()
        | _ -> set_token_state (Works None))
    | Error e ->
        if Gh.is_auth_error e then
          set_token_state (Broken ("GitHub turned this token down: " ^ e))
  in

  (* --- input --- *)
  let input =
    El.textarea
      ~at:
        [
          cls "input";
          At.rows 4;
          At.placeholder
            (Jstr.v
               "Paste links, or a whole Slack message. Anything that is not a \
                pull request is ignored.");
        ]
      []
  in
  let rec add_ref ?(force = false) (r : Gh.pr_ref) =
    let key = Gh.ref_url r in
    if Urls.mem key !loaded && not force then ()
    else begin
      let slot =
        match Urls.find_opt key !loaded with
        (* A reload keeps the place the pull request already holds, rather
           than sending it to the bottom for as long as the fetch takes. *)
        | Some slot -> { slot with set_parent = ignore }
        | None ->
            {
              el = El.div ~at:[ cls "slot" ] [];
              order = Pr_order.pending r;
              set_parent = ignore;
            }
      in
      loaded := Urls.add key slot !loaded;
      El.set_children slot.el [ loading_card r ];
      refresh_list ();
      reorder ();
      incr pending;
      let settled () =
        decr pending;
        if !pending = 0 then say ""
      in
      (* A pull request dismissed while its fetch was in flight stays gone. *)
      let listed () = Urls.mem key !loaded in
      Fut.await (Gh.fetch_pr ~token r) (function
        | Ok pr ->
            settled ();
            on_api (Ok ());
            if listed () then begin
              let row, set_parent, classify =
                render_pr ~token ~on_api
                  ~on_gone:(fun r stopping -> forget ~stopping r)
                  ~repo_labels pr
              in
              El.set_children slot.el [ row ];
              (* Now, rather than in [render_pr]: a card the classifier or
                 the reviewer gets to must be on the page, or its turn is
                 skipped. A reload replaces the card, which skips the old
                 one's turn too. *)
              classify ();
              loaded :=
                Urls.add key
                  { slot with order = order_of_pr pr; set_parent }
                  !loaded;
              reorder ()
            end
        | Error e ->
            settled ();
            on_api (Error e);
            if listed () then begin
              let retry = button "Retry" (fun () -> add_ref ~force:true r) in
              let drop = button "Remove" (fun () -> forget r) in
              El.set_children slot.el
                [
                  El.div
                    ~at:[ cls "pr failed" ]
                    [
                      El.div
                        ~at:[ cls "pr-line1" ]
                        [
                          El.span
                            ~at:[ cls "pr-num" ]
                            [ txt (Gh.ref_to_string r) ];
                        ];
                      El.div ~at:[ cls "error" ] [ txt e ];
                      El.div ~at:[ cls "actions" ] [ retry; drop ];
                    ];
                ]
            end)
    end
  in

  (* What clicking an entry does; set once the buttons exist, below. *)
  let replay = ref (fun (_ : entry) -> ()) in
  (* The day the dates were written for: they change at midnight. *)
  let rendered_on = ref (today ()) in
  let rec render_history () =
    let today = today () in
    rendered_on := today;
    let entry_el e =
      let chips =
        List.map
          (fun r -> El.span ~at:[ cls "chip" ] [ txt (Gh.ref_to_string r) ])
          e.refs
      in
      let icon =
        match e.slack with
        | None -> []
        | Some _ ->
            let i = El.span ~at:[ cls "entry-icon" ] [] in
            set_svg i slack_svg;
            [ i ]
      in
      let src =
        match e.slack with
        | None -> excerpt e.source
        | Some o ->
            Printf.sprintf "#%s \xc2\xb7 %s: %s" o.channel o.author
              (excerpt e.source)
      in
      let hover =
        match e.slack with
        | None -> hover_text e.refs
        | Some o ->
            let what =
              if e.refs = [] then
                "No pull request in this message: click to open it in Slack."
              else hover_text e.refs
            in
            Printf.sprintf "%s\n\nIn #%s, from %s:\n%s" what o.channel o.author
              (Smashtb.Slack_text.excerpt 400 e.source)
      in
      (* Empty when there is no date, so the rest still lines up. *)
      let date =
        match e.received with
        | None -> El.span ~at:[ cls "entry-date" ] []
        | Some ms ->
            let what = if e.slack = None then "Loaded" else "Received" in
            El.span
              ~at:
                [
                  cls "entry-date";
                  At.title (Jstr.v (what ^ " " ^ long_date ms));
                ]
              [ txt (short_date ~today ms) ]
      in
      (* The whole row is the button: the column is too narrow to spare width
         for a separate target. Everything sits on one line, cut off at the
         edge rather than wrapping, so every entry is the same height and the
         list stays scannable; the hover names the pull requests instead. The
         dates make a column of their own, as wide as the widest. *)
      let el =
        El.button
          ~at:[ cls "entry"; attr "type" "button"; At.title (Jstr.v hover) ]
          [
            date;
            El.span
              ~at:[ cls "entry-line" ]
              (icon @ chips @ [ El.span ~at:[ cls "entry-src" ] [ txt src ] ]);
          ]
      in
      on_click el (fun _ ->
          match (e.refs, e.slack) with
          | [], Some o when o.link <> "" ->
              ignore
                (Jv.call (Window.to_jv G.window) "open"
                   [| Jv.of_string o.link; Jv.of_string "_blank" |])
          | _ -> !replay e);
      el
    in
    let n = List.length !history in
    El.set_children hist_head
      (El.span
         ~at:[ cls "hist-title" ]
         [ txt (Printf.sprintf "History (%d)" n) ]
      ::
      (if n = 0 then []
       else
         [
           button ~classes:"btn tiny"
             ~title:"Forget every remembered paste and Slack message"
             "Clear history" (fun () ->
               history := [];
               save_history [];
               render_history ());
         ]));
    El.set_children history_el
      (if !history = [] then
         [
           El.div
             ~at:[ cls "hist-empty" ]
             [ txt "Pastes that yield a pull request are kept here." ];
         ]
       else List.map entry_el !history)
  in

  (* Remembering a paste rather than the pull request list: the list starts
     empty every session, and this is what puts a batch back. *)
  let remember source refs =
    let urls = List.map Gh.ref_url in
    let same, kept =
      List.partition (fun e -> urls e.refs = urls refs) !history
    in
    (* The text of a Slack message, loaded again from the history, is still
       that message: it keeps its icon, its link and its date. A paste is dated
       by its last load, which is what the order of the list follows. *)
    let slack, received =
      match
        List.find_opt (fun e -> e.source = source && e.slack <> None) same
      with
      | Some e -> (e.slack, e.received)
      | None -> (None, Some (now_ms ()))
    in
    history := { source; refs; slack; received } :: kept;
    history := keep_recent !history;
    save_history !history;
    render_history ()
  in

  let load () =
    let raw = Jstr.to_string (El.prop El.Prop.value input) in
    if token = "" then say ~bad:true no_token_msg
    else
      match Gh.extract_refs raw with
      | [] ->
          say ~bad:true
            "No pull request links in that text. Paste a github.com link, or \
             owner/repo#12."
      | refs ->
          let n = List.length refs in
          say
            (Printf.sprintf "Found %d %s\xe2\x80\xa6" n
               (plural n "pull request" "pull requests"));
          List.iter (fun r -> add_ref r) refs;
          remember raw refs
  in

  (* Ctrl+Enter (Cmd+Enter on a Mac) anywhere on the page presses Load, so a
     paste can be sent without reaching for the mouse. *)
  ignore
    (Ev.listen Ev.keydown
       (fun ev ->
         let k = Ev.as_type ev in
         if
           (Ev.Keyboard.ctrl_key k || Ev.Keyboard.meta_key k)
           && Jstr.equal (Ev.Keyboard.key k) (Jstr.v "Enter")
         then begin
           Ev.prevent_default ev;
           load ()
         end)
       (Document.as_target G.document));

  let set_all_prs b =
    ignore
      (El.fold_find_by_selector
         (fun el () -> set_open el b)
         (Jstr.v "details.pr") ())
  in

  let clear_list () =
    El.set_children list_el [];
    loaded := Urls.empty;
    refresh_list ()
  in
  let clear () =
    clear_list ();
    say "List cleared."
  in
  (* An entry plays out as if typed: Clear, its text in the box, then Load. *)
  (replay :=
     fun e ->
       clear ();
       El.set_prop El.Prop.value (Jstr.v e.source) input;
       load ());

  let controls =
    El.div
      ~at:[ cls "controls" ]
      [
        button ~classes:"btn primary"
          ~title:"Load the pull requests found above (Ctrl+Enter)" "Load" load;
        button ~classes:"btn danger"
          ~title:
            "Empty the pull request list, then load the pull requests found \
             above"
          "Clear & Load" (fun () ->
            clear_list ();
            load ());
        button "Expand all" (fun () -> set_all_prs true);
        button "Collapse all" (fun () -> set_all_prs false);
        button ~title:"Re-fetch every pull request currently shown" "Reload all"
          (fun () ->
            Urls.iter
              (fun k _ ->
                match Gh.parse_ref k with
                | Some r -> add_ref ~force:true r
                | None -> ())
              !loaded);
        button ~classes:"btn danger"
          ~title:
            "Remove every pull request from the list. Nothing is sent to \
             GitHub."
          "Clear \xf0\x9f\x91\x87" clear;
      ]
  in

  let header =
    El.header
      ~at:[ cls "top" ]
      [
        El.div
          ~at:[ cls "brand" ]
          [
            El.h1 [ txt "smashtb" ];
            El.span ~at:[ cls "tag" ] [ txt "review, approve, move on" ];
            El.div ~at:[ cls "badges" ] [ badge; slack_badge ];
          ];
        El.div
          ~at:[ cls "compose" ]
          [
            input;
            El.v
              ~at:[ cls "history-col" ]
              (Jstr.v "aside") [ hist_head; history_el ];
          ];
        controls;
        status;
      ]
  in
  let slack_me =
    if Slack.configured () then Slack.whoami ()
    else Fut.return (Error "Slack is off")
  in
  let slack_config = ref (Slack_config.load ()) in
  let slack_page = Slack_page.create ~me:slack_me ~config:slack_config in
  El.set_children doc_body [ header; empty_hint; list_el; slack_page.el ];
  track_height header;

  (* Redraws the Slack badge, once Slack is started below. *)
  let refresh_slack = ref ignore in
  (* The Slack page replaces the rest while the address ends in #slack... *)
  let route () =
    let hash =
      match Jstr.to_string (Uri.fragment (Window.location G.window)) with
      | "" -> ""
      | f -> "#" ^ f
    in
    let step =
      if Slack.configured () then Slack_page.step_of_hash hash else None
    in
    El.set_class (Jstr.v "on-slack") (Option.is_some step) doc_body;
    (* ...where the configuration may have changed. *)
    if Option.is_none step then !refresh_slack ();
    Option.iter
      (fun step ->
        slack_page.show step;
        ignore
          (Jv.call (Window.to_jv G.window) "scrollTo"
             [| Jv.of_int 0; Jv.of_int 0 |]))
      step
  in
  ignore
    (Ev.listen Ev.hashchange (fun _ -> route ()) (Window.as_target G.window));
  route ();
  render_history ();
  (* A page left open past midnight: "14:32" was today's, it needs its
     weekday now. *)
  ignore
    (G.set_interval ~ms:60_000 (fun () ->
         if today () <> !rendered_on then render_history ()));

  if token = "" then begin
    set_token_state (Broken no_token_msg);
    say ~bad:true no_token_msg
  end
  else begin
    (* Ask GitHub who the token belongs to, so the badge is settled before the
       first pull request is even loaded. *)
    set_token_state (Untested "Checking this token with GitHub\xe2\x80\xa6");
    say "";
    Fut.await (Gh.whoami ~token) (function
      | Ok login -> set_token_state (Works (Some login))
      | Error e ->
          set_token_state (Broken ("GitHub turned this token down: " ^ e)))
  end;

  (* Matching Slack messages, each with its channel's name, oldest first: one
     heard live, or those read on connecting. Say so, and keep them in the
     history so their pull requests can be loaded later. Names come from
     Slack, at most once each. *)
  let slack_names = ref Urls.empty in
  let name_of id =
    match Urls.find_opt id !slack_names with
    | Some n -> Fut.return n
    | None ->
        Fut.map
          (fun r ->
            let n = Result.value r ~default:id in
            slack_names := Urls.add id n !slack_names;
            n)
          (Slack.author_name id)
  in
  let on_slack_match (me : Slack.me option) (ms : (Slack.message * string) list)
      =
    let ids =
      List.sort_uniq compare
        (List.concat_map
           (fun ((m : Slack.message), _) ->
             m.user :: Smashtb.Slack_text.user_mentions m.text)
           ms)
    in
    Fut.await (Fut.of_list (List.map name_of ids)) @@ fun named ->
    let names = List.combine ids named in
    let user id = List.assoc_opt id names in
    let made =
      List.map
        (fun ((m : Slack.message), channel) ->
          let author = Option.value (user m.user) ~default:m.user in
          let text = Smashtb.Slack_text.plain ~user m.text in
          (* What the history keeps, and puts in the box: the message with
             its links' addresses, so it loads the same pull requests as the
             message. *)
          let source = Smashtb.Slack_text.plain ~addresses:true ~user m.text in
          let link =
            match me with
            | Some me when me.url <> "" ->
                Smashtb.Slack_text.permalink ~workspace:me.url
                  ~channel:m.channel ~ts:m.ts ~thread_ts:m.thread_ts
            | _ -> ""
          in
          let refs = Gh.extract_refs m.text in
          let received =
            Some (Option.value (slack_ms m.ts) ~default:(now_ms ()))
          in
          ( { source; refs; slack = Some { channel; author; link }; received },
            (m, channel, author, text) ))
        ms
    in
    (* Oldest first, each on top of the last, so the newest ends up first. A
       message already in the history moves up rather than showing twice. *)
    List.iter
      (fun (entry, _) ->
        let link = match entry.slack with Some o -> o.link | None -> "" in
        history :=
          entry
          :: List.filter
               (fun e ->
                 match e.slack with
                 | Some o -> link = "" || o.link <> link
                 | None -> true)
               !history)
      made;
    history := keep_recent !history;
    save_history !history;
    render_history ();
    (* A click brings this tab forward (Notify does that) on the pull
       requests, with the messages' own ones loaded. The messages themselves
       stay one click away, in the history. *)
    let show_here ~none ~loaded refs =
      if El.class' (Jstr.v "on-slack") doc_body then
        Jv.set (Jv.get Jv.global "location") "hash" (Jv.of_string "");
      let urls = List.sort_uniq compare (List.map Gh.ref_url refs) in
      match refs with
      | [] -> say none
      | refs ->
          let n = List.length urls in
          List.iter (fun r -> add_ref r) refs;
          say (loaded n (plural n "pull request" "pull requests"))
    in
    (* The ball tells smashtb's notifications apart from others. *)
    match made with
    | [] -> ()
    | [ (_, (m, channel, author, text)) ] ->
        Notify.show ~title:("🎾 #" ^ channel)
          ~body:(author ^ ": " ^ Smashtb.Slack_text.excerpt 240 text)
          ~tag:m.channel
          ~on_click:(fun () ->
            show_here (Gh.extract_refs m.text)
              ~none:
                (Printf.sprintf
                   "That message in #%s links no pull request; it is in the \
                    history, which opens it in Slack."
                   channel) ~loaded:(fun n what ->
                Printf.sprintf "Loaded %d %s from #%s." n what channel))
    | several ->
        (* Messages read on connecting: one notification for them all. *)
        let n = List.length several in
        let shown = 4 in
        let lines =
          List.filteri (fun i _ -> i < shown) (List.rev several)
          |> List.map (fun (_, (_, channel, author, text)) ->
              Printf.sprintf "#%s \xc2\xb7 %s: %s" channel author
                (Smashtb.Slack_text.excerpt 60 text))
        in
        let more =
          if n > shown then [ Printf.sprintf "and %d more" (n - shown) ] else []
        in
        Notify.show
          ~title:(Printf.sprintf "🎾 %d messages while you were away" n)
          ~body:(String.concat "\n" (lines @ more))
          ~tag:"smashtb-missed"
          ~on_click:(fun () ->
            show_here
              (List.concat_map (fun (e, _) -> e.refs) made)
              ~none:
                (Printf.sprintf
                   "None of those %d messages links a pull request; they are \
                    in the history, which opens them in Slack."
                   n)
              ~loaded:(fun k what ->
                Printf.sprintf
                  "Loaded %d %s from %d messages sent while you were away." k
                  what n))
  in
  refresh_slack :=
    start_slack ~me:slack_me ~config:slack_config ~on_match:on_slack_match
      ~first_cursors:(fun () -> history_cursors !history)
      set_slack_state slack_badge;

  (* The list deliberately starts empty; the history column is what brings a
     previous batch back. *)
  refresh_list ()
