(* The AI reviews' Markdown, as HTML for the page. *)

open Cmarkit

type t = { html : string; findings : Finding.t list }

(* {1 Finding the findings} *)

let first_byte meta = Textloc.first_byte (Meta.textloc meta)
let last_byte meta = Textloc.last_byte (Meta.textloc meta)

(* The first of the words of [s] that is a location, without the punctuation
   around it. *)
let location_in_text s =
  let rec trim s =
    let n = String.length s in
    if n = 0 then s
    else if String.contains "([" s.[0] then trim (String.sub s 1 (n - 1))
    else if String.contains ")].,;:" s.[n - 1] then
      trim (String.sub s 0 (n - 1))
    else s
  in
  String.split_on_char ' ' s
  |> List.find_map (fun w -> Finding.location_of_string (trim w))

let location_in_inline =
  let inline _ acc i =
    match (acc, i) with
    | Some _, _ -> Folder.ret acc
    | None, Inline.Code_span (c, _) ->
        Folder.ret (Finding.location_of_string (Inline.Code_span.code c))
    | None, Inline.Text (s, _) -> Folder.ret (location_in_text s)
    | None, _ -> Folder.default
  in
  Folder.fold_inline (Folder.make ~inline ()) None

let plain_text i =
  Inline.to_plain_text ~break_on_soft:false i
  |> List.map (String.concat "")
  |> String.concat "\n"

(* The first inline of a paragraph. *)
let rec head = function Inline.Inlines (i :: _, _) -> head i | i -> i

(* [s] without the blanks and dashes that separate a location from what is said
   of it. *)
let rec drop_separators s =
  match
    List.find_opt
      (fun prefix -> String.starts_with ~prefix s)
      [ " "; "\t"; "\n"; ":"; "- "; "\xe2\x80\x94"; "\xe2\x80\x93" ]
  with
  | Some p ->
      let n = String.length p in
      drop_separators (String.sub s n (String.length s - n))
  | None -> s

(* The lines after the first of a list item are indented to be in it: remove
   what they all have. *)
let dedent s =
  let indent l =
    let rec go i =
      if i < String.length l && l.[i] = ' ' then go (i + 1) else i
    in
    go 0
  in
  match String.split_on_char '\n' s with
  | [] | [ _ ] -> s
  | first :: rest ->
      let common =
        List.filter (fun l -> String.trim l <> "") rest
        |> List.fold_left (fun acc l -> min acc (indent l)) max_int
      in
      let cut l =
        let n = min common (indent l) in
        String.sub l n (String.length l - n)
      in
      String.concat "\n" (first :: List.map cut rest)

let rec first_paragraph = function
  | Block.Paragraph (p, meta) -> Some (Block.Paragraph.inline p, meta)
  | Block.Blocks (b :: _, _) -> first_paragraph b
  | _ -> None

let finding_of_item md (item, meta) =
  Option.bind (first_paragraph (Block.List_item.block item))
  @@ fun (inline, para) ->
  Option.map
    (fun location ->
      let from byte =
        String.sub md byte (last_byte meta + 1 - byte) |> dedent |> String.trim
      in
      let text = from (first_byte para) in
      let head = head inline in
      let rest =
        if Finding.location_of_string (plain_text head) = Some location then
          let after = last_byte (Inline.meta head) + 1 in
          let in_paragraph = String.sub md after (last_byte para + 1 - after) in
          (* Alone in its paragraph, the location stays: what follows may be a
             code block or a list, which no text can be put in front of. *)
          if drop_separators in_paragraph = "" then ""
          else drop_separators (from after)
        else ""
      in
      {
        Finding.id = first_byte para;
        location;
        text;
        rest = (if rest = "" then text else rest);
      })
    (location_in_inline inline)

let findings md doc =
  let block f acc = function
    | Block.List (l, _) ->
        Folder.ret
          (List.fold_left
             (fun acc ((item, _) as node) ->
               let acc =
                 match finding_of_item md node with
                 | Some finding -> finding :: acc
                 | None -> acc
               in
               Folder.fold_block f acc (Block.List_item.block item))
             acc (Block.List'.items l))
    | _ -> Folder.default
  in
  List.rev (Folder.fold_doc (Folder.make ~block ()) [] doc)

(* {1 Rendering} *)

(* Where the button of the finding with that id goes. *)
type Inline.t += Finding_mark of int

(* Images become links, and the paragraphs that start at one of [ids] get their
   finding's mark. *)
let prepare ids =
  let inline _ = function
    | Inline.Image (link, meta) -> Mapper.ret (Inline.Link (link, meta))
    | _ -> Mapper.default
  in
  let block m = function
    | Block.Paragraph (p, meta) when List.mem (first_byte meta) ids ->
        let mark = Finding_mark (first_byte meta) in
        let inline =
          match Mapper.map_inline m (Block.Paragraph.inline p) with
          | Some i -> Inline.Inlines ([ mark; i ], Meta.none)
          | None -> mark
        in
        Mapper.ret (Block.Paragraph (Block.Paragraph.make inline, meta))
    | _ -> Mapper.default
  in
  Mapper.make ~inline ~block ()

let renderer =
  let inline c = function
    | Finding_mark id ->
        Cmarkit_renderer.Context.string c
          (Printf.sprintf "<span class=\"finding\" data-finding=\"%d\"></span>"
             id);
        true
    | _ -> false
  in
  Cmarkit_renderer.compose
    (Cmarkit_html.renderer ~safe:true ())
    (Cmarkit_renderer.make ~inline ())

let render md =
  let doc = Doc.of_string ~strict:false ~locs:true md in
  let findings = findings md doc in
  let ids = List.map (fun (f : Finding.t) -> f.id) findings in
  {
    html =
      Cmarkit_renderer.doc_to_string renderer (Mapper.map_doc (prepare ids) doc);
    findings;
  }
