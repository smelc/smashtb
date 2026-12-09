(* [s] without its ANSI escape sequences. A control sequence is ESC [ ... ended
   by a byte in @-~, as in the colours some programs print even when their
   output is not a terminal. A lone ESC, or one followed by anything else, only
   loses the ESC. *)
let without_escapes s =
  let n = String.length s in
  let rec csi_end j =
    if j >= n then n
    else match s.[j] with '@' .. '~' -> j + 1 | _ -> csi_end (j + 1)
  in
  (* The text from [i] on, [kept] being the pieces before it, last first. *)
  let rec go i kept =
    match String.index_from_opt s i '\027' with
    | None -> String.concat "" (List.rev (String.sub s i (n - i) :: kept))
    | Some e ->
        let resume =
          if e + 1 < n && s.[e + 1] = '[' then csi_end (e + 2) else e + 1
        in
        go resume (String.sub s i (e - i) :: kept)
  in
  go 0 []

(* Spaces, tabs, line breaks and the other control characters all separate
   words: none of them would show as anything in the page. Bytes from 0x80 up
   are left alone, being parts of UTF-8 characters. *)
let is_blank c = c <= ' ' || c = '\127'

let of_output out =
  let spaced =
    String.map (fun c -> if is_blank c then ' ' else c) (without_escapes out)
  in
  match List.filter (( <> ) "") (String.split_on_char ' ' spaced) with
  | [] -> None
  | words -> Some (String.concat " " words)
