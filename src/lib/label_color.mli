(** The colour of a label on GitHub, and how GitHub draws it.

    Each label of a repository has a colour, which the API gives as six
    hexadecimal digits. GitHub's pages do not show that colour as it is: their
    CSS works out a background, a text colour and a border from it, differently
    in light and dark themes, so that the text stays readable. Those rules read
    six custom properties set on the label, the colour's channels and its hue,
    saturation and lightness: {!css_properties} is what goes in them, so that
    the same rules give the same result here. *)

type t = { r : int; g : int; b : int }
(** A colour, each channel from 0 to 255. *)

val of_hex : string -> t option
(** [of_hex s] reads a colour written as GitHub writes them, six hexadecimal
    digits such as [d73a4a], in either case, with or without a leading [#].
    Anything else is [None]. *)

val css_properties : t -> (string * string) list
(** [css_properties c] is the custom properties GitHub sets on a label of colour
    [c], in this order: [--label-r], [--label-g] and [--label-b], the channels
    from 0 to 255; [--label-h], the hue in degrees from 0 to 359; [--label-s]
    and [--label-l], the saturation and lightness in percent. All are whole
    numbers, rounded to the nearest, halves up, as GitHub rounds them. *)
