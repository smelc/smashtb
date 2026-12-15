(** How far back a day is from today, which decides how much of a date the
    history shows: the time alone today, the weekday within the week, the year
    only when it is not this one. *)

type day = { year : int; month : int;  (** 1 to 12 *) day : int }
(** A calendar day, in local time. *)

type t =
  | Today
  | Past_week  (** one to six days before today *)
  | This_year  (** any other day of today's year, later days included *)
  | Other_year

val of_day : today:day -> day -> t
(** [of_day ~today d] is how far [d] is from [today]. A day after [today], from
    a clock set wrong, counts as [This_year] or [Other_year]. *)
