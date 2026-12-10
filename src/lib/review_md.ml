(* The AI reviews' Markdown, as HTML for the page. *)

let images_as_links =
  let inline _ = function
    | Cmarkit.Inline.Image (link, meta) ->
        Cmarkit.Mapper.ret (Cmarkit.Inline.Link (link, meta))
    | _ -> Cmarkit.Mapper.default
  in
  Cmarkit.Mapper.make ~inline ()

let to_html md =
  Cmarkit.Doc.of_string ~strict:false md
  |> Cmarkit.Mapper.map_doc images_as_links
  |> Cmarkit_html.of_doc ~safe:true
