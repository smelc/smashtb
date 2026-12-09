type t = { r : int; g : int; b : int }

let of_hex s =
  let s =
    if String.length s > 0 && s.[0] = '#' then
      String.sub s 1 (String.length s - 1)
    else s
  in
  let digit = function
    | '0' .. '9' as c -> Some (Char.code c - Char.code '0')
    | 'a' .. 'f' as c -> Some (Char.code c - Char.code 'a' + 10)
    | 'A' .. 'F' as c -> Some (Char.code c - Char.code 'A' + 10)
    | _ -> None
  in
  let byte i =
    match (digit s.[i], digit s.[i + 1]) with
    | Some hi, Some lo -> Some ((16 * hi) + lo)
    | _ -> None
  in
  if String.length s <> 6 then None
  else
    match (byte 0, byte 2, byte 4) with
    | Some r, Some g, Some b -> Some { r; g; b }
    | _ -> None

(* [n / d] rounded to the nearest whole number, halves up, for [n >= 0] and
   [d > 0]. *)
let round_div n d = ((2 * n) + d) / (2 * d)

(* Hue, saturation and lightness, the usual way, but in whole numbers
   throughout: in floating point a hue that is exactly 136.5 can come out a
   hair below and round to 136, where GitHub says 137. *)
let hsl { r; g; b } =
  let hi = max r (max g b) and lo = min r (min g b) in
  let d = hi - lo in
  let l = round_div (100 * (hi + lo)) 510 in
  if d = 0 then (0, 0, l)
  else
    let s = round_div (100 * d) (255 - abs (hi + lo - 255)) in
    (* The hue is 60 degrees times a position in [0, 6), as a fraction over
       [d], kept non-negative so that [round_div] applies. *)
    let n =
      if hi = r then (60 * (g - b)) + if g < b then 360 * d else 0
      else if hi = g then (60 * (b - r)) + (120 * d)
      else (60 * (r - g)) + (240 * d)
    in
    (round_div n d mod 360, s, l)

let css_properties c =
  let h, s, l = hsl c in
  List.map
    (fun (name, v) -> (name, string_of_int v))
    [
      ("--label-r", c.r);
      ("--label-g", c.g);
      ("--label-b", c.b);
      ("--label-h", h);
      ("--label-s", s);
      ("--label-l", l);
    ]
