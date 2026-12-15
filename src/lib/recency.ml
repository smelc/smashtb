(* See recency.mli. *)

type day = { year : int; month : int; day : int }
type t = Today | Past_week | This_year | Other_year

(* Days since 1970-01-01 of a day of the proleptic Gregorian calendar, after
   Howard Hinnant's days_from_civil. Years start in March, so that February,
   the month of variable length, comes last. *)
let days_from_civil { year; month; day } =
  let y = if month <= 2 then year - 1 else year in
  let era = (if y >= 0 then y else y - 399) / 400 in
  let yoe = y - (era * 400) in
  let mp = (month + 9) mod 12 in
  let doy = (((153 * mp) + 2) / 5) + day - 1 in
  let doe = (yoe * 365) + (yoe / 4) - (yoe / 100) + doy in
  (era * 146097) + doe - 719468

let of_day ~today d =
  let ago = days_from_civil today - days_from_civil d in
  if ago = 0 then Today
  else if ago >= 1 && ago <= 6 then Past_week
  else if d.year = today.year then This_year
  else Other_year
