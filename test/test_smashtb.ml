(* Unit tests for the parts that do not need a browser: pull request URL
   recognition, unified-diff parsing, Slack's message markup, the classifier's
   labels and their colours, the AI reviews' Markdown and findings, how far back the
   history's dates are, and catching up with Slack.  Run with
   `dune test`. *)

open Smashtb

let failures = ref 0

let check name ok =
  if not ok then begin
    incr failures;
    Printf.printf "FAIL %s\n" name
  end

let occurrences ~sub s =
  let n = String.length sub in
  List.init (max 0 (String.length s - n + 1)) (fun i -> String.sub s i n)
  |> List.filter (String.equal sub)
  |> List.length

let show = function None -> "none" | Some r -> Pr_url.to_string r

let url name input expected =
  let got = show (Pr_url.parse input) in
  if got <> expected then begin
    incr failures;
    Printf.printf "FAIL %s: %S -> %s, expected %s\n" name input got expected
  end

let () =
  url "repo url with an anchor is not a pr" "https://github.com/smelc/smelc#1"
    "none";
  url "pull url" "https://github.com/smelc/smelc/pull/42" "smelc/smelc#42";
  url "files tab" "https://github.com/smelc/smelc/pull/42/files"
    "smelc/smelc#42";
  url "comment anchor" "https://github.com/o/r/pull/7#issuecomment-12345"
    "o/r#7";
  url "query string" "https://github.com/o/r/pull/7?w=1" "o/r#7";
  url "no scheme" "github.com/o/r/pull/7" "o/r#7";
  url "api url" "https://api.github.com/repos/o/r/pulls/7" "o/r#7";
  url "short form" "o/r#7" "o/r#7";
  url "surrounding space" "   o/r#7\t" "o/r#7";
  url "trailing slash" "https://github.com/o/r/pull/7/" "o/r#7";
  url "dotted repo" "https://github.com/o/r.js/pull/7" "o/r.js#7";
  url "issue, not a pr" "https://github.com/o/r/issues/7" "none";
  url "repo only" "https://github.com/o/r" "none";
  url "not a number" "https://github.com/o/r/pull/abc" "none";
  url "zero" "o/r#0" "none";
  url "junk" "hello" "none";
  url "empty" "" "none";

  (* Extraction from free-form text: everything that is not a pull request
     reference is ignored, and each one is kept once, in order of appearance. *)
  let extracted text = List.map Pr_url.to_string (Pr_url.extract text) in
  let same name text expected =
    let got = extracted text in
    if got <> expected then begin
      incr failures;
      Printf.printf "FAIL %s: %S -> [%s], expected [%s]\n" name text
        (String.concat "; " got)
        (String.concat "; " expected)
    end
  in
  same "one per line" "o/r#1\nhttps://github.com/o/r/pull/2\no/r#3"
    [ "o/r#1"; "o/r#2"; "o/r#3" ];
  same "duplicates collapse"
    "https://github.com/o/r/pull/2 and again https://github.com/o/r/pull/2"
    [ "o/r#2" ];
  same "same pr in two spellings" "o/r#2 https://github.com/o/r/pull/2"
    [ "o/r#2" ];
  same "prose is ignored" "nothing to see here" [];
  same "trailing full stop" "please review https://github.com/o/r/pull/9."
    [ "o/r#9" ];
  same "wrapped in a sentence"
    "Can someone look at https://github.com/o/r/pull/9, it blocks the release?"
    [ "o/r#9" ];
  same "slack angle brackets" "<https://github.com/o/r/pull/9>" [ "o/r#9" ];
  same "slack link with a label" "<https://github.com/o/r/pull/9|PR 9 here>"
    [ "o/r#9" ];
  same "markdown link" "[the fix](https://github.com/o/r/pull/9)" [ "o/r#9" ];
  same "parenthesised" "(https://github.com/o/r/pull/9)" [ "o/r#9" ];
  same "backticks" "`https://github.com/o/r/pull/9`" [ "o/r#9" ];
  same "files tab and anchor keep working"
    "https://github.com/o/r/pull/9/files#diff-abc123" [ "o/r#9" ];
  same "issues are not pull requests" "https://github.com/o/r/issues/9" [];
  same "other links are ignored"
    "see https://example.com/a/b/pull/1x and https://github.com/o/r" [];

  (* The shape this is really for: a pasted Slack message. *)
  let slack =
    "Alice  10:32\n\
     hey team, can I get eyes on \
     <https://github.com/acme/widgets/pull/12|widgets#12>?\n\
     it depends on acme/core#88, and the deploy notes are at\n\
     https://wiki.example.com/deploys (nothing to review there)\n\
     Bob  10:35\n\
     looking. also https://github.com/acme/widgets/pull/12/files is easier to \
     read"
  in
  same "slack message" slack [ "acme/widgets#12"; "acme/core#88" ];

  (* A two-hunk patch: line numbers must restart at each hunk header, additions
     must only advance the new-side counter, deletions only the old side. *)
  let patch =
    String.concat "\n"
      [
        "@@ -1,3 +1,4 @@";
        " let a = 1";
        "-let b = 2";
        "+let b = 3";
        "+let c = 4";
        " let d = 5";
        "@@ -20,2 +21,1 @@ let f x =";
        "-  gone";
        " kept";
        "\\ No newline at end of file";
      ]
  in
  let lines = Diff.parse patch in
  let kinds = List.map (fun (l : Diff.line) -> l.kind) lines in
  check "line count" (List.length lines = 10);
  check "kinds"
    (kinds
    = Diff.
        [
          Hunk;
          Context;
          Removed;
          Added;
          Added;
          Context;
          Hunk;
          Removed;
          Context;
          Meta;
        ]);
  let numbers = List.map (fun (l : Diff.line) -> (l.old_no, l.new_no)) lines in
  check "numbering"
    (numbers
    = [
        (None, None);
        (Some 1, Some 1);
        (Some 2, None);
        (None, Some 2);
        (None, Some 3);
        (Some 3, Some 4);
        (None, None);
        (Some 20, None);
        (Some 21, Some 21);
        (None, None);
      ]);
  let texts = List.map (fun (l : Diff.line) -> l.text) lines in
  check "markers stripped from content"
    (List.nth texts 2 = "let b = 2" && List.nth texts 3 = "let b = 3");
  check "hunk header kept verbatim" (List.nth texts 0 = "@@ -1,3 +1,4 @@");

  (* Hunks may omit the count when it is 1. *)
  let short = Diff.parse "@@ -5 +6 @@\n+x" in
  check "short hunk header"
    (match short with [ _; { Diff.new_no = Some 6; _ } ] -> true | _ -> false);

  check "empty patch" (Diff.parse "" = []);

  (* Merge order: a pull request aimed at the default branch comes first, one
     stacked on it next, and ties go to the smaller number. *)
  let pr ?(base = "main") ?(head = "") ?(default = true) number =
    {
      Pr_order.owner = "o";
      repo = "r";
      number;
      base;
      head = (if head = "" then Printf.sprintf "b%d" number else head);
      base_is_default = default;
    }
  in
  let order name prs expected =
    let got =
      List.map (fun (p : Pr_order.t) -> p.number) (Pr_order.sort Fun.id prs)
    in
    if got <> expected then begin
      incr failures;
      Printf.printf "FAIL %s: [%s], expected [%s]\n" name
        (String.concat "; " (List.map string_of_int got))
        (String.concat "; " (List.map string_of_int expected))
    end
  in
  let stacked number ~on =
    pr ~base:(Printf.sprintf "b%d" on) ~default:false number
  in
  order "a stack reads in merge order"
    [ stacked 4 ~on:3; pr 2; stacked 3 ~on:2 ]
    [ 2; 3; 4 ];
  order "ties go to the smaller number" [ pr 4; pr 3 ] [ 3; 4 ];
  order "stacks interleave by depth"
    [ stacked 5 ~on:1; pr 6; pr 1; stacked 2 ~on:6 ]
    [ 1; 6; 2; 5 ];
  order "an untraceable base goes last"
    [ pr ~base:"someone-elses-branch" ~default:false 1; pr 9 ]
    [ 9; 1 ];
  order "a pull request still loading goes last"
    [ Pr_order.pending { Pr_url.owner = "o"; repo = "r"; number = 1 }; pr 9 ]
    [ 9; 1 ];
  order "branches of another repository do not match"
    [ { (stacked 5 ~on:1) with owner = "other" }; pr 1 ]
    [ 1; 5 ];
  order "a cycle lands nowhere"
    [
      pr ~base:"b2" ~head:"b1" ~default:false 1;
      pr ~base:"b1" ~head:"b2" ~default:false 2;
    ]
    [ 1; 2 ];
  check "parent of a stacked pull request"
    (match Pr_order.parent [ pr 2; stacked 3 ~on:2 ] (stacked 3 ~on:2) with
    | Some p -> p.number = 2
    | None -> false);
  check "no parent when the base is the default branch"
    (Pr_order.parent [ pr 2; pr 3 ] (pr 3) = None);
  check "no parent when the base is nobody's branch"
    (Pr_order.parent [ pr 2 ] (stacked 3 ~on:7) = None);

  (* Reviews *)
  let approvers name reviews expected =
    let got = Reviews.approvers reviews in
    if got <> expected then begin
      incr failures;
      Printf.printf "FAIL %s: [%s], expected [%s]\n" name
        (String.concat "; " got)
        (String.concat "; " expected)
    end
  in
  approvers "no reviews" [] [];
  approvers "one approval" [ ("a", "APPROVED") ] [ "a" ];
  approvers "sorted" [ ("b", "APPROVED"); ("a", "APPROVED") ] [ "a"; "b" ];
  approvers "approved twice counts once"
    [ ("a", "APPROVED"); ("a", "APPROVED") ]
    [ "a" ];
  approvers "changes requested after approving"
    [ ("a", "APPROVED"); ("a", "CHANGES_REQUESTED") ]
    [];
  approvers "approved after requesting changes"
    [ ("a", "CHANGES_REQUESTED"); ("a", "APPROVED") ]
    [ "a" ];
  approvers "a comment keeps the approval"
    [ ("a", "APPROVED"); ("a", "COMMENTED") ]
    [ "a" ];
  approvers "dismissed" [ ("a", "APPROVED"); ("a", "DISMISSED") ] [];
  approvers "pending is not a verdict"
    [ ("a", "APPROVED"); ("a", "PENDING") ]
    [ "a" ];
  approvers "each reviewer on their own"
    [ ("a", "APPROVED"); ("b", "CHANGES_REQUESTED"); ("b", "COMMENTED") ]
    [ "a" ];

  (* Slack message markup *)
  let plain name ?user ?addresses input expected =
    let got = Slack_text.plain ?user ?addresses input in
    if got <> expected then begin
      incr failures;
      Printf.printf "FAIL %s: %S -> %S, expected %S\n" name input got expected
    end
  in
  let names = function "U1" -> Some "alice" | _ -> None in
  plain "plain text" "hello" "hello";
  plain "labelled link" "see <https://x.dev/a|the doc>" "see the doc";
  plain "bare link" "see <https://x.dev/a>" "see https://x.dev/a";
  plain "mailto" "<mailto:a@b.c>" "a@b.c";
  plain "known user" ~user:names "hi <@U1>" "hi @alice";
  plain "unknown user" ~user:names "hi <@U2>" "hi @U2";
  plain "user with label" "hi <@U2|bob>" "hi @bob";
  plain "channel" "in <#C1|general>" "in #general";
  plain "here" "<!here> ping" "@here ping";
  plain "user group" "<!subteam^S1|@devs> look" "@devs look";
  plain "user group without name" "<!subteam^S1>" "@subteam";
  plain "entities" "a &lt;b&gt; &amp;amp;" "a <b> &amp;";
  plain "unclosed bracket" "a <b" "a <b";
  plain "labelled link, with addresses" ~addresses:true
    "see <https://x.dev/a|the doc>" "see the doc (https://x.dev/a)";
  plain "link labelled by its address, with addresses" ~addresses:true
    "see <https://x.dev/a|x.dev/a>" "see https://x.dev/a";
  plain "bare link, with addresses" ~addresses:true "see <https://x.dev/a>"
    "see https://x.dev/a";
  plain "labelled mailto, with addresses" ~addresses:true
    "<mailto:a@b.c|write> me" "write me";
  plain "mention, with addresses" ~addresses:true "hi <@U2|bob>" "hi @bob";
  check "user mentions"
    (Slack_text.user_mentions "<@U1> and <@U2|bob> and <@U3> and <@U1>"
    = [ "U1"; "U3" ]);
  check "no mentions" (Slack_text.user_mentions "" = []);
  check "short excerpt untouched" (Slack_text.excerpt 10 "abc" = "abc");
  check "excerpt cut" (Slack_text.excerpt 3 "abcdef" = "abc\xe2\x80\xa6");
  check "excerpt on a character boundary"
    (Slack_text.excerpt 2 "a\xc3\xa9b" = "a\xe2\x80\xa6");
  check "permalink"
    (Slack_text.permalink ~workspace:"https://w.slack.com/" ~channel:"C1"
       ~ts:"1700000000.000100" ~thread_ts:None
    = "https://w.slack.com/archives/C1/p1700000000000100");
  check "permalink of a thread's first message"
    (Slack_text.permalink ~workspace:"https://w.slack.com" ~channel:"C1"
       ~ts:"1.2" ~thread_ts:(Some "1.2")
    = "https://w.slack.com/archives/C1/p12");
  check "permalink of a reply"
    (Slack_text.permalink ~workspace:"https://w.slack.com/" ~channel:"C1"
       ~ts:"1.3" ~thread_ts:(Some "1.2")
    = "https://w.slack.com/archives/C1/p13?thread_ts=1.2&cid=C1");

  (* What the classifier prints, as the label shown on a card. *)
  let label name output expected =
    let got = Pr_label.of_output output in
    if got <> expected then begin
      incr failures;
      let show = function None -> "none" | Some l -> Printf.sprintf "%S" l in
      Printf.printf "FAIL %s: %S -> %s, expected %s\n" name output (show got)
        (show expected)
    end
  in
  label "plain" "bugfix" (Some "bugfix");
  label "trailing newline" "bugfix\n" (Some "bugfix");
  label "windows line ending" "bugfix\r\n" (Some "bugfix");
  label "surrounding blanks" " \t bugfix \n\n" (Some "bugfix");
  label "inner spaces kept, squeezed" "needs  a   look" (Some "needs a look");
  label "lines joined" "risky\nbackend\n" (Some "risky backend");
  label "empty" "" None;
  label "blank" " \n\t\r\n" None;
  label "colours dropped" "\027[1;32mbugfix\027[0m\n" (Some "bugfix");
  label "escape inside a word" "bug\027[0mfix" (Some "bugfix");
  label "only escapes" "\027[0m\027[K\n" None;
  label "lone escape" "a\027b" (Some "ab");
  label "escape at the end" "bugfix\027" (Some "bugfix");
  label "unfinished sequence" "bugfix\027[1;3" (Some "bugfix");
  label "other control characters" "a\000b\007c\127d" (Some "a b c d");
  label "utf-8 untouched" "s\xc3\xbbr \xe2\x9c\x85"
    (Some "s\xc3\xbbr \xe2\x9c\x85");

  (* Label colours. *)
  check "hex" (Label_color.of_hex "d73a4a" = Some { r = 215; g = 58; b = 74 });
  check "hex upper case, with #"
    (Label_color.of_hex "#0366D6" = Some { r = 3; g = 102; b = 214 });
  check "hex black" (Label_color.of_hex "000000" = Some { r = 0; g = 0; b = 0 });
  check "hex too short" (Label_color.of_hex "fff" = None);
  check "hex too long" (Label_color.of_hex "d73a4a0" = None);
  check "hex not hex" (Label_color.of_hex "d73g4a" = None);
  check "hex empty" (Label_color.of_hex "" = None);
  check "hex only #" (Label_color.of_hex "#" = None);
  check "hex with spaces" (Label_color.of_hex " d73a4a" = None);
  (* Hue, saturation and lightness as GitHub's own pages set them, read off
     github.com, then a few by hand. *)
  let hsl name (r, g, b) expected =
    let props = Label_color.css_properties { r; g; b } in
    let got =
      List.map
        (fun n -> int_of_string (List.assoc n props))
        [ "--label-h"; "--label-s"; "--label-l" ]
    in
    if got <> expected then begin
      incr failures;
      Printf.printf "FAIL %s: (%d, %d, %d) -> [%s], expected [%s]\n" name r g b
        (String.concat "; " (List.map string_of_int got))
        (String.concat "; " (List.map string_of_int expected))
    end
  in
  hsl "github, pale blue" (197, 222, 245) [ 209; 71; 87 ];
  hsl "github, cyan" (22, 226, 226) [ 180; 82; 49 ];
  hsl "github, indigo" (39, 0, 175) [ 253; 100; 34 ];
  hsl "github, blue" (3, 102, 214) [ 212; 97; 43 ];
  hsl "github, green, hue on a half" (57, 217, 101) [ 137; 68; 54 ];
  hsl "bug red" (215, 58, 74) [ 354; 66; 54 ];
  hsl "pure red" (255, 0, 0) [ 0; 100; 50 ];
  hsl "pure blue" (0, 0, 255) [ 240; 100; 50 ];
  hsl "grey" (153, 153, 153) [ 0; 0; 60 ];
  hsl "black" (0, 0, 0) [ 0; 0; 0 ];
  hsl "white" (255, 255, 255) [ 0; 0; 100 ];
  hsl "hue rounding up to 360 is 0" (255, 0, 1) [ 0; 100; 50 ];
  check "css properties, names and order"
    (Label_color.css_properties { r = 215; g = 58; b = 74 }
    = [
        ("--label-r", "215");
        ("--label-g", "58");
        ("--label-b", "74");
        ("--label-h", "354");
        ("--label-s", "66");
        ("--label-l", "54");
      ]);

  (* AI reviews, rendered from untrusted Markdown. *)
  let html name md ~has ~lacks =
    let out = (Review_md.render md).html in
    let contains sub =
      let n = String.length sub and m = String.length out in
      let rec go i = i + n <= m && (String.sub out i n = sub || go (i + 1)) in
      go 0
    in
    List.iter
      (fun s ->
        check (Printf.sprintf "%s: has %S in %S" name s out) (contains s))
      has;
    List.iter
      (fun s ->
        check
          (Printf.sprintf "%s: lacks %S in %S" name s out)
          (not (contains s)))
      lacks
  in
  html "markdown" "# Verdict\n\n**Approve**, with `nits`."
    ~has:[ "<h1>Verdict</h1>"; "<strong>Approve</strong>"; "<code>nits</code>" ]
    ~lacks:[];
  html "text is escaped" "a < b & c" ~has:[ "a &lt; b &amp; c" ]
    ~lacks:[ "a < b" ];
  html "raw html is dropped" "<script>alert(1)</script>\n\nhi <b>there</b>"
    ~has:[ "hi " ]
    ~lacks:[ "<script"; "alert"; "<b>" ];
  html "code links lose their address" "[click](javascript:alert(1))"
    ~has:[ ">click</a>" ] ~lacks:[ "javascript" ];
  html "images become links" "![pixel](https://example.com/p.png)"
    ~has:[ "<a href=\"https://example.com/p.png\">pixel</a>" ]
    ~lacks:[ "<img" ];
  html "tables" "| file | note |\n|---|---|\n| a.ml | fine |"
    ~has:[ "<table>"; "<td>a.ml</td>" ]
    ~lacks:[];
  html "task lists and strikethrough" "- [x] done\n- ~~gone~~"
    ~has:[ "checked"; "<del>gone</del>" ]
    ~lacks:[];

  (* Findings: the places reviews name, and what is posted for them. *)
  let loc path first last = Some { Finding.path; first; last } in
  let location s expected =
    check
      (Printf.sprintf "location %S" s)
      (Finding.location_of_string s = expected)
  in
  location "src/a.ml:12" (loc "src/a.ml" 12 12);
  location "src/a.ml:12-34" (loc "src/a.ml" 12 34);
  location "src/a.ml#L12-L34" (loc "src/a.ml" 12 34);
  location "src/a.ml:12:5" (loc "src/a.ml" 12 12);
  location "./Makefile:3" (loc "Makefile" 3 3);
  location "app/(console)/[id]/page.tsx:9"
    (loc "app/(console)/[id]/page.tsx" 9 9);
  List.iter
    (fun s -> location s None)
    [
      "src/a.ml";
      "14:02";
      "http://localhost:8080";
      "a.ml:0";
      "a.ml:9-3";
      "a.ml:";
      "a.ml:x";
      "f x.y:3";
      "";
    ];
  let review =
    "## Blocking\n\n\
     1. [ ] `src/a.ml:2-3` \xe2\x80\x94 Off by one.\n\
    \   Fix:\n\n\
    \   ```\n\
    \     x\n\
    \   ```\n\n\
     2. No place here.\n\
     3. See **b.ml:7**, wrong.\n\
    \   - [`c.ml:1`](c.ml#L1): nested\n\n\
     `d.ml:4` is not in a list.\n"
  in
  let { Review_md.html = out; findings } = Review_md.render review in
  let paths = List.map (fun (f : Finding.t) -> f.location.path) findings in
  check "findings" (paths = [ "src/a.ml"; "b.ml"; "c.ml" ]);
  let texts = List.map (fun (f : Finding.t) -> (f.text, f.rest)) findings in
  let a_rest = "Off by one.\nFix:\n\n```\n  x\n```" in
  let b = "See **b.ml:7**, wrong.\n- [`c.ml:1`](c.ml#L1): nested" in
  check "findings: texts"
    (texts
    = [
        ("`src/a.ml:2-3` \xe2\x80\x94 " ^ a_rest, a_rest);
        (b, b);
        ("[`c.ml:1`](c.ml#L1): nested", "nested");
      ]);
  List.iter
    (fun (f : Finding.t) ->
      let mark = Printf.sprintf "data-finding=\"%d\"" f.id in
      check
        (Printf.sprintf "findings: %s is marked once" f.location.path)
        (occurrences ~sub:mark out = 1))
    findings;
  check "findings: a location alone in its paragraph stays"
    (let md = "- `a.ml:1`:\n\n  ```\n  x\n  ```\n" in
     List.map (fun (f : Finding.t) -> f.rest) (Review_md.render md).findings
     = [ "`a.ml:1`:\n\n```\nx\n```" ]);
  let patch = "@@ -1,2 +1,3 @@\n a\n+b\n c\n@@ -10,2 +11,2 @@\n-x\n+y\n z" in
  let post ?(patch = Some patch) first last =
    Finding.comment ~repo_url:"https://github.com/o/r" ~sha:"abc" ~patch
      {
        id = 0;
        location = { path = "a (b).ml"; first; last };
        text = "text";
        rest = "rest";
      }
  in
  let inline first last = loc "a (b).ml" first last in
  check "comment: lines in the diff"
    (post 2 3 = { inline = inline 2 3; body = "\xf0\x9f\x8e\xbe rest" });
  check "comment: cut to what the diff shows"
    (post 3 8 = { inline = inline 3 3; body = "\xf0\x9f\x8e\xbe text" });
  check "comment: the hunk that shows the most"
    (post 3 20 = { inline = inline 11 12; body = "\xf0\x9f\x8e\xbe text" });
  let link lines = "https://github.com/o/r/blob/abc/a%20%28b%29.ml#" ^ lines in
  check "comment: lines out of the diff"
    (post 5 6
    = { inline = None; body = "\xf0\x9f\x8e\xbe rest\n\n" ^ link "L5-L6" });
  check "comment: no diff"
    (post ~patch:None 2 2
    = { inline = None; body = "\xf0\x9f\x8e\xbe rest\n\n" ^ link "L2" });

  (* How far back a day is: across month, year and leap-day boundaries. *)
  let recency name ~today d expected =
    let day (year, month, day) = { Recency.year; month; day } in
    check name (Recency.of_day ~today:(day today) (day d) = expected)
  in
  recency "same day" ~today:(2026, 12, 15) (2026, 12, 15) Recency.Today;
  recency "yesterday" ~today:(2026, 12, 15) (2026, 12, 14) Recency.Past_week;
  recency "six days ago" ~today:(2026, 12, 15) (2026, 12, 9) Recency.Past_week;
  recency "seven days ago" ~today:(2026, 12, 15) (2026, 12, 8) Recency.This_year;
  recency "week across a month" ~today:(2026, 3, 2) (2026, 2, 25)
    Recency.Past_week;
  recency "leap day counts" ~today:(2028, 3, 2) (2028, 2, 24) Recency.This_year;
  recency "no leap day" ~today:(2027, 3, 2) (2027, 2, 24) Recency.Past_week;
  recency "week across a year" ~today:(2027, 1, 2) (2026, 12, 28)
    Recency.Past_week;
  recency "last year" ~today:(2027, 1, 2) (2026, 12, 20) Recency.Other_year;
  recency "tomorrow" ~today:(2026, 12, 15) (2026, 12, 16) Recency.This_year;
  recency "next year" ~today:(2026, 12, 31) (2027, 1, 1) Recency.Other_year;
  recency "same day, years apart" ~today:(2026, 12, 15) (2025, 12, 15)
    Recency.Other_year;

  (* The message a Slack address points at, for history entries saved before
     they kept their date. *)
  let ts name link expected =
    let got = Slack_text.of_permalink link in
    check
      (Printf.sprintf "%s: %S -> %s" name link
         (match got with None -> "none" | Some (c, ts) -> c ^ " " ^ ts))
      (got = expected)
  in
  let workspace = "https://acme.slack.com/" in
  ts "message"
    (Slack_text.permalink ~workspace ~channel:"C1" ~ts:"1702650000.123456"
       ~thread_ts:None)
    (Some ("C1", "1702650000.123456"));
  ts "reply in a thread"
    (Slack_text.permalink ~workspace ~channel:"C1" ~ts:"1702650000.123456"
       ~thread_ts:(Some "1702649000.000100"))
    (Some ("C1", "1702650000.123456"));
  ts "empty" "" None;
  ts "not a message" "https://acme.slack.com/archives/C1" None;
  ts "not digits" "https://acme.slack.com/archives/C1/pabc" None;
  ts "no channel" "https://acme.slack.com/p1702650000123456" None;

  (* Catching up with Slack. Times are short ts: 1.0 is a message sent before
     2.0. *)
  let module C = Slack_catch_up in
  let cursors t = C.cursors t in
  let w = [ "C1"; "C2" ] in
  let first = C.connected C.empty ~watched:w ~now:"5.0" in
  check "first connection: no gap" (C.gaps first = []);
  check "first connection: listening starts now"
    (cursors first = [ ("C1", "5.0"); ("C2", "5.0") ]);
  let t, fresh = C.heard first ~channel:"C1" "6.0" in
  check "a live message is new" fresh;
  check "a live message moves the cursor"
    (cursors t = [ ("C1", "6.0"); ("C2", "5.0") ]);
  let t, again = C.heard t ~channel:"C1" "6.0" in
  check "a message heard twice is new once" (not again);
  (* The page closes, and opens again later. *)
  let back =
    C.connected (C.with_cursors C.empty (cursors t)) ~watched:w ~now:"20.0"
  in
  check "reconnecting opens a gap per channel"
    (C.gaps back = [ ("C1", "6.0"); ("C2", "5.0") ]);
  let t, fresh = C.heard back ~channel:"C1" "21.0" in
  check "live during a gap: new" fresh;
  check "live during a gap: the cursor waits" (C.gaps t = C.gaps back);
  let t, fresh = C.read t ~channel:"C1" [ "21.0"; "9.0"; "7.0" ] in
  check "read: what was heard live is not new" (fresh = [ "9.0"; "7.0" ]);
  check "read: the gap is closed" (C.gaps t = [ ("C2", "5.0") ]);
  check "read: the cursor moves to the newest"
    (List.assoc "C1" (cursors t) = "21.0");
  let t, fresh = C.read t ~channel:"C1" [ "9.0" ] in
  check "read twice: nothing new" (fresh = []);
  check "read twice: the cursor stays" (List.assoc "C1" (cursors t) = "21.0");
  let t, _ = C.heard t ~channel:"C2" "30.0" in
  let t, fresh = C.read t ~channel:"C2" [] in
  check "empty gap: nothing new" (fresh = []);
  check "empty gap: the cursor moves to what was held"
    (List.assoc "C2" (cursors t) = "30.0");
  (* A read that fails leaves the gap open, with what was held. *)
  let t, _ = C.heard back ~channel:"C2" "25.0" in
  let retry = C.connected t ~watched:w ~now:"40.0" in
  check "failed read: the gap stays"
    (C.gaps retry = [ ("C1", "6.0"); ("C2", "5.0") ]);
  let _, fresh = C.read retry ~channel:"C2" [ "25.0"; "8.0" ] in
  check "failed read: held messages stay heard" (fresh = [ "8.0" ]);
  (* Watching changes. *)
  let t = C.watching back ~watched:[ "C2"; "C3" ] ~now:"50.0" in
  check "unwatched channels are forgotten, new ones start now"
    (cursors t = [ ("C2", "5.0"); ("C3", "50.0") ]);
  check "watching opens no gap, and keeps open ones"
    (C.gaps t = [ ("C2", "5.0") ]);
  let t, _ = C.read t ~channel:"C1" [ "60.0" ] in
  check "a forgotten channel stays forgotten"
    (List.assoc_opt "C1" (cursors t) = None);
  check "ts order is numeric"
    (C.compare_ts "999999999.900000" "1000000000.000000" < 0
    && C.compare_ts "1702650000.000100" "1702650000.000099" > 0
    && C.compare_ts "5.0" "5.000000" = 0);
  check "ts of seconds" (C.ts_of_seconds 1702650000.5 = "1702650000.500000");

  if !failures = 0 then print_endline "all tests passed"
  else begin
    Printf.printf "%d test(s) failed\n" !failures;
    exit 1
  end
