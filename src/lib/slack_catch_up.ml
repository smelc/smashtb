(* See slack_catch_up.mli. *)

module Smap = Map.Make (String)
module Sset = Set.Make (String)

type t = {
  cursors : string Smap.t;  (** by channel id *)
  gaps : string option Smap.t;
      (** the channels with a gap to read, and the newest message heard live
          from each since the gap was opened *)
  heard : Sset.t;  (** every message heard or read, as [channel/ts] *)
}

let empty = { cursors = Smap.empty; gaps = Smap.empty; heard = Sset.empty }

(* A ts is seconds, a dot, then six digits of microseconds. Compared as
   numbers, so that 999999999.000000 comes before 1000000000.000000; floats
   would lose the last digits. *)
let compare_ts a b =
  let parts s =
    match String.split_on_char '.' s with
    | [ secs; micros ] when String.length micros <= 6 -> (
        let micros = micros ^ String.make (6 - String.length micros) '0' in
        match (int_of_string_opt secs, int_of_string_opt micros) with
        | Some s, Some us -> Some (s, us)
        | _ -> None)
    | [ secs ] -> Option.map (fun s -> (s, 0)) (int_of_string_opt secs)
    | _ -> None
  in
  match (parts a, parts b) with
  | Some x, Some y -> compare x y
  | _ -> compare a b

let newest a b = if compare_ts a b >= 0 then a else b
let ts_of_seconds s = Printf.sprintf "%.6f" s
let of_list l = List.fold_left (fun m (k, v) -> Smap.add k v m) Smap.empty l
let cursors t = Smap.bindings t.cursors
let with_cursors t l = { t with cursors = of_list l }
let only watched m = Smap.filter (fun ch _ -> List.mem ch watched) m

let watching t ~watched ~now =
  let start acc ch = if Smap.mem ch acc then acc else Smap.add ch now acc in
  {
    t with
    cursors = List.fold_left start (only watched t.cursors) watched;
    gaps = only watched t.gaps;
  }

let connected t ~watched ~now =
  (* A gap already open keeps what was held for it: its read failed. *)
  let open_gap acc ch =
    if Smap.mem ch t.cursors && not (Smap.mem ch acc) then Smap.add ch None acc
    else acc
  in
  let t' = watching t ~watched ~now in
  { t' with gaps = List.fold_left open_gap t'.gaps watched }

let gaps t =
  List.filter_map
    (fun (ch, _) -> Option.map (fun c -> (ch, c)) (Smap.find_opt ch t.cursors))
    (Smap.bindings t.gaps)

let key channel ts = channel ^ "/" ^ ts

let heard t ~channel ts =
  let fresh = not (Sset.mem (key channel ts) t.heard) in
  let t = { t with heard = Sset.add (key channel ts) t.heard } in
  let t =
    match Smap.find_opt channel t.gaps with
    | Some held ->
        let held = Some (Option.fold ~none:ts ~some:(newest ts) held) in
        { t with gaps = Smap.add channel held t.gaps }
    | None ->
        let cursor = Option.fold ~none:ts ~some:(newest ts) in
        {
          t with
          cursors = Smap.update channel (fun c -> Some (cursor c)) t.cursors;
        }
  in
  (t, fresh)

let read t ~channel tss =
  let fresh =
    List.filter (fun ts -> not (Sset.mem (key channel ts) t.heard)) tss
  in
  let heard =
    List.fold_left (fun s ts -> Sset.add (key channel ts) s) t.heard tss
  in
  let held =
    match Smap.find_opt channel t.gaps with Some (Some h) -> [ h ] | _ -> []
  in
  (* A channel forgotten while its gap was read stays forgotten. *)
  let cursors =
    match Smap.find_opt channel t.cursors with
    | None -> t.cursors
    | Some c ->
        Smap.add channel (List.fold_left newest c (held @ tss)) t.cursors
  in
  ({ cursors; gaps = Smap.remove channel t.gaps; heard }, fresh)
