(* Minimal GitHub REST client, built on the browser's fetch.

   api.github.com sends permissive CORS headers, so the page can talk to it
   directly with an "Authorization: Bearer <token>" header; no proxy needed. *)

open Brr
open Brr_io
module J = Jread

let ( let* ) = Task.( let* )
let return = Task.return

(* {1 Pull request references} *)

(* The parsing itself lives in the browser-free library, so it can be tested. *)
type pr_ref = Smashtb.Pr_url.t = { owner : string; repo : string; number : int }

let ref_to_string = Smashtb.Pr_url.to_string
let ref_url = Smashtb.Pr_url.to_url
let parse_ref = Smashtb.Pr_url.parse
let extract_refs = Smashtb.Pr_url.extract

(* {1 HTTP} *)

let api = "https://api.github.com"

let headers token =
  Fetch.Headers.of_assoc
    [
      (Jstr.v "Authorization", Jstr.v ("Bearer " ^ token));
      (Jstr.v "Accept", Jstr.v "application/vnd.github+json");
      (Jstr.v "X-GitHub-Api-Version", Jstr.v "2022-11-28");
    ]

let err_msg = Task.error_message

(* GitHub error bodies look like {"message": "...", "errors": [...]}.  Surface
   the message when there is one, the raw status otherwise. *)
let error_of_body ~status (body : string) =
  let fallback = Printf.sprintf "HTTP %d" status in
  match Json.decode (Jstr.v body) with
  | Error _ ->
      if body = "" then fallback else Printf.sprintf "%s: %s" fallback body
  | Ok j -> (
      match J.str_opt j "message" with
      | None -> fallback
      | Some m -> Printf.sprintf "%s (HTTP %d)" m status)

let request ~token ~meth ?body url : Jv.t Task.t =
  let body = Option.map (fun b -> Fetch.Body.of_jstr (Jstr.v b)) body in
  let init =
    Fetch.Request.init ~method':(Jstr.v meth) ~headers:(headers token) ?body ()
  in
  Fut.bind (Fetch.url ~init (Jstr.v url)) @@ function
  | Error e -> Fut.return (Error (err_msg e))
  | Ok resp -> (
      let status = Fetch.Response.status resp in
      Fut.bind (Fetch.Body.text (Fetch.Response.as_body resp)) @@ function
      | Error e -> Fut.return (Error (err_msg e))
      | Ok text -> (
          let text = Jstr.to_string text in
          if status < 200 || status >= 300 then
            Fut.return (Error (error_of_body ~status text))
          else if String.trim text = "" then return Jv.null
          else
            match Json.decode (Jstr.v text) with
            | Ok j -> return j
            | Error e ->
                Fut.return (Error ("malformed JSON from GitHub: " ^ err_msg e)))
      )

let get ~token url = request ~token ~meth:"GET" url
let post ~token ~body url = request ~token ~meth:"POST" ~body url

(* {1 Domain types} *)

type file = {
  filename : string;
  previous_filename : string option;
  status : string;
      (** added, removed, modified, renamed, copied, changed, unchanged *)
  additions : int;
  deletions : int;
  patch : string option;  (** absent for binary files and very large diffs *)
  blob_url : string;
}

type pr = {
  pr_ref : pr_ref;
  title : string;
  author : string;
  state : string;
  draft : bool;
  merged : bool;
  html_url : string;
  base : string;
  head : string;
  head_sha : string;
  default_branch : string;
      (** the repository's default branch: a pull request whose [base] is that
          branch lands directly rather than onto another one *)
  additions : int;
  deletions : int;
  changed_files : int;
  files : file list;
  truncated : bool;  (** [true] when the PR has more files than we fetched *)
  approved_by : string list;
      (** logins whose most recent verdict on this PR is an approval *)
}

let file_of_json j =
  {
    filename = J.str j "filename";
    previous_filename = J.str_opt j "previous_filename";
    status = J.str ~default:"modified" j "status";
    additions = J.int j "additions";
    deletions = J.int j "deletions";
    patch = J.str_opt j "patch";
    blob_url = J.str j "blob_url";
  }

let max_pages = 10
let per_page = 100

let fetch_files ~token (r : pr_ref) : (file list * bool) Task.t =
  let rec page n acc =
    let url =
      Printf.sprintf "%s/repos/%s/%s/pulls/%d/files?per_page=%d&page=%d" api
        r.owner r.repo r.number per_page n
    in
    let* j = get ~token url in
    let batch = J.list file_of_json j in
    let acc = acc @ batch in
    if List.length batch < per_page then return (acc, false)
    else if n >= max_pages then return (acc, true)
    else page (n + 1) acc
  in
  page 1 []

(* Reviews, oldest first. GitHub keeps every review event, so a reviewer who
   approved and later asked for changes still has an APPROVED entry in here. *)
let fetch_reviews ~token (r : pr_ref) : (string * string) list Task.t =
  let rec page n acc =
    let url =
      Printf.sprintf "%s/repos/%s/%s/pulls/%d/reviews?per_page=%d&page=%d" api
        r.owner r.repo r.number per_page n
    in
    let* j = get ~token url in
    let batch =
      J.list (fun v -> (J.str (Jv.get v "user") "login", J.str v "state")) j
    in
    let acc = acc @ batch in
    if List.length batch < per_page || n >= max_pages then return acc
    else page (n + 1) acc
  in
  page 1 []

let fetch_pr ~token (r : pr_ref) : pr Task.t =
  let url =
    Printf.sprintf "%s/repos/%s/%s/pulls/%d" api r.owner r.repo r.number
  in
  let* j = get ~token url in
  let* files, truncated = fetch_files ~token r in
  let* reviews = fetch_reviews ~token r in
  return
    {
      pr_ref = r;
      title = J.str j "title";
      author = J.str (Jv.get j "user") "login";
      state = J.str j "state";
      draft = J.bool j "draft";
      merged = J.bool j "merged";
      html_url =
        (match J.str_opt j "html_url" with Some u -> u | None -> ref_url r);
      base = J.str (Jv.get j "base") "ref";
      head = J.str (Jv.get j "head") "ref";
      head_sha = J.str (Jv.get j "head") "sha";
      default_branch = J.str_path j [ "base"; "repo"; "default_branch" ];
      additions = J.int j "additions";
      deletions = J.int j "deletions";
      changed_files = J.int j "changed_files";
      files;
      truncated;
      approved_by = Smashtb.Reviews.approvers reviews;
    }

type label = { name : string; color : string; description : string option }

let label_of_json j =
  {
    name = J.str j "name";
    color = J.str j "color";
    description =
      (match J.str_opt j "description" with
      | Some "" | None -> None
      | Some d -> Some d);
  }

let repo_labels ~token ~owner ~repo : label list Task.t =
  let rec page n acc =
    let url =
      Printf.sprintf "%s/repos/%s/%s/labels?per_page=%d&page=%d" api owner repo
        per_page n
    in
    let* j = get ~token url in
    let batch = J.list label_of_json j in
    let acc = acc @ batch in
    if List.length batch < per_page || n >= max_pages then return acc
    else page (n + 1) acc
  in
  page 1 []

let approve ~token ?(body = "") (r : pr_ref) : unit Task.t =
  let url =
    Printf.sprintf "%s/repos/%s/%s/pulls/%d/reviews" api r.owner r.repo r.number
  in
  let payload =
    Jv.obj
      (Array.of_list
         (("event", Jv.of_string "APPROVE")
         :: (if body = "" then [] else [ ("body", Jv.of_string body) ])))
  in
  let* _ = post ~token ~body:(Jstr.to_string (Json.encode payload)) url in
  return ()

let comment ~token ~sha (r : pr_ref) (c : Smashtb.Finding.comment) :
    string Task.t =
  let url =
    Printf.sprintf "%s/repos/%s/%s/pulls/%d/reviews" api r.owner r.repo r.number
  in
  let content =
    match c.inline with
    | None -> [ ("body", Jv.of_string c.body) ]
    | Some { path; first; last } ->
        (* GitHub refuses a start_line that is not before the line. *)
        let start =
          if first < last then
            [
              ("start_line", Jv.of_int first);
              ("start_side", Jv.of_string "RIGHT");
            ]
          else []
        in
        let comment =
          Jv.obj
            (Array.of_list
               ([
                  ("path", Jv.of_string path);
                  ("line", Jv.of_int last);
                  ("side", Jv.of_string "RIGHT");
                  ("body", Jv.of_string c.body);
                ]
               @ start))
        in
        [ ("comments", Jv.of_list Fun.id [ comment ]) ]
  in
  let payload =
    Jv.obj
      (Array.of_list
         (("event", Jv.of_string "COMMENT")
         :: ("commit_id", Jv.of_string sha)
         :: content))
  in
  let* j = post ~token ~body:(Jstr.to_string (Json.encode payload)) url in
  return (J.str ~default:(ref_url r) j "html_url")

(* The token's own login, used to show who reviews are attributed to. *)
let whoami ~token : string Task.t =
  let* j = get ~token (api ^ "/user") in
  return (J.str j "login")

(* Whether an error produced by this module reports a credentials problem
   rather than something about the pull request.  The strings come from
   [error_of_body] above, so the shapes matched here are ours. *)
let is_auth_error msg =
  let contains needle =
    let n = String.length needle and m = String.length msg in
    let rec go i = i + n <= m && (String.sub msg i n = needle || go (i + 1)) in
    go 0
  in
  (* 401 is a bad or expired token; 403 is a token without the needed scope. *)
  contains "HTTP 401" || contains "HTTP 403"
