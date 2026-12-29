(* The findings of an AI review that name a place in the code. *)

type location = { path : string; first : int; last : int }

let contains ~sub s =
  let n = String.length sub and m = String.length s in
  let rec go i = i + n <= m && (String.sub s i n = sub || go (i + 1)) in
  go 0

(* A line number, maybe with GitHub's L before it: 12 or L12. *)
let line_of_string s =
  let s =
    if String.starts_with ~prefix:"L" s then String.sub s 1 (String.length s - 1)
    else s
  in
  if s <> "" && String.for_all (fun c -> c >= '0' && c <= '9') s then
    match int_of_string_opt s with Some n when n > 0 -> Some n | _ -> None
  else None

(* 12 or 12-34. *)
let lines_of_string s =
  match String.split_on_char '-' s with
  | [ a ] -> Option.map (fun n -> (n, n)) (line_of_string a)
  | [ a; b ] -> (
      match (line_of_string a, line_of_string b) with
      | Some a, Some b when a <= b -> Some (a, b)
      | _ -> None)
  | _ -> None

let split_last c s =
  Option.map
    (fun i ->
      (String.sub s 0 i, String.sub s (i + 1) (String.length s - i - 1)))
    (String.rindex_opt s c)

let location_of_string s =
  let make path (first, last) =
    let blank c = c = ' ' || c = '\t' || c = '\n' in
    if
      (String.contains path '.' || String.contains path '/')
      && (not (String.exists blank path))
      && not (contains ~sub:"://" path)
    then
      let path =
        if String.starts_with ~prefix:"./" path then
          String.sub path 2 (String.length path - 2)
        else path
      in
      Some { path; first; last }
    else None
  in
  let read c s =
    match split_last c s with
    | None -> None
    | Some (path, lines) ->
        Option.map (fun lines -> (path, lines)) (lines_of_string lines)
  in
  match read '#' s with
  | Some (path, lines) -> make path lines
  | None -> (
      match read ':' s with
      | None -> None
      | Some (path, lines) -> (
          (* In a.ml:12:5, what was just read is the column. *)
          match read ':' path with
          | Some (path, lines) -> make path lines
          | None -> make path lines))

type t = { id : int; location : location; text : string; rest : string }
type comment = { inline : location option; body : string }

(* The new file's line numbers that each hunk of a patch shows. *)
let hunks patch =
  List.fold_left
    (fun acc (l : Diff.line) ->
      match (l.kind, l.new_no, acc) with
      | Diff.Hunk, _, _ -> [] :: acc
      | _, Some n, hunk :: rest -> (n :: hunk) :: rest
      | _, Some n, [] -> [ [ n ] ]
      | _, None, _ -> acc)
    [] (Diff.parse patch)
  |> List.rev_map List.rev

(* The part of [l] that a single hunk shows, the longest there is. The lines a
   hunk shows follow each other, so the part has no holes. *)
let shown patch l =
  List.fold_left
    (fun best hunk ->
      match List.filter (fun n -> n >= l.first && n <= l.last) hunk with
      | [] -> best
      | first :: _ as lines -> (
          let last = first + List.length lines - 1 in
          match best with
          | Some b when b.last - b.first >= last - first -> best
          | _ -> Some { l with first; last }))
    None (hunks patch)

let percent_encode path =
  String.to_seq path
  |> Seq.map (function
    | ('a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' | '.' | '~' | '/') as c
      ->
        String.make 1 c
    | c -> Printf.sprintf "%%%02X" (Char.code c))
  |> List.of_seq |> String.concat ""

let permalink ~repo_url ~sha l =
  Printf.sprintf "%s/blob/%s/%s#L%d%s" repo_url sha (percent_encode l.path)
    l.first
    (if l.last > l.first then Printf.sprintf "-L%d" l.last else "")

(* Tells the reviewers on GitHub that a comment comes from smashtb. *)
let signed body = "\xf0\x9f\x8e\xbe " ^ body

let comment ~repo_url ~sha ~patch f =
  match Option.bind patch (fun p -> shown p f.location) with
  | Some l when l = f.location -> { inline = Some l; body = signed f.rest }
  | Some l -> { inline = Some l; body = signed f.text }
  | None ->
      {
        inline = None;
        body = signed f.rest ^ "\n\n" ^ permalink ~repo_url ~sha f.location;
      }
