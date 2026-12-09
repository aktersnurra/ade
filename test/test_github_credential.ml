open Ade

let now = 1_756_500_000.0

(* Fixture values are assembled at runtime so nothing in this file resembles a
   real credential. *)
let fake_token = "FAKE" ^ "-installation-token"

let fake_pem = "-----BEGIN " ^ "PRIVATE KEY-----\nfixture\n-----END " ^ "PRIVATE KEY-----\n"

let key_path () =
  (* Configuration parsing keeps the locator; it never resolves the key. *)
  let path = Filename.temp_file "ade-app-key-" ".pem" in
  let channel = open_out path in
  output_string channel "placeholder fixture\n";
  close_out channel;
  path

let input ?(repositories = [ "owner/repo" ]) ?(permissions = [ ("contents", "write") ])
    ?private_key_path () =
  {
    Github_credential.app_id = "123456";
    installation_id = "78901234";
    private_key =
      Secret.file ~path:(match private_key_path with Some p -> p | None -> key_path ());
    repositories;
    permissions;
  }

let config ?repositories ?permissions ?private_key_path () =
  match Github_credential.validate (input ?repositories ?permissions ?private_key_path ()) with
  | Ok config -> config
  | Error error -> Alcotest.fail (Github_credential.describe_error error)

let contains haystack needle =
  let hl = String.length haystack and nl = String.length needle in
  let rec scan i = i + nl <= hl && (String.sub haystack i nl = needle || scan (i + 1)) in
  nl = 0 || scan 0

let expect_invalid label result =
  match result with
  | Ok _ -> Alcotest.failf "%s: expected a refusal" label
  | Error _ -> ()

(* An unscoped token reaches every repository the App is installed on. *)
let a_config_without_repositories_is_refused () =
  expect_invalid "no repositories"
    (Github_credential.validate (input ~repositories:[] ()))

let a_config_without_permissions_is_refused () =
  expect_invalid "no permissions"
    (Github_credential.validate (input ~permissions:[] ()))

(* A key reference names a location; whether it resolves is a read-time
   concern. Validation accepts it, and an unreadable key surfaces at signing
   with the path named. *)
let a_key_reference_is_not_resolved_at_validation () =
  match
    Github_credential.validate (input ~private_key_path:"/nonexistent/key.pem" ())
  with
  | Ok _ -> ()
  | Error e -> Alcotest.failf "unexpected: %s" (Github_credential.describe_error e)

let a_complete_config_is_accepted () =
  match Github_credential.validate (input ()) with
  | Ok _ -> ()
  | Error e -> Alcotest.failf "unexpected: %s" (Github_credential.describe_error e)

(* GitHub rejects a JWT whose iat is ahead of its own clock, and requires the
   window to stay within ten minutes. *)
let the_jwt_window_satisfies_github () =
  let claims = Github_credential.jwt_claims (Github_credential.app (config ())) ~now in
  Alcotest.(check bool) "names the app" true (contains claims {|"iss":"123456"|});
  Alcotest.(check bool) "backdates iat" true (contains claims {|"iat":1756499940|});
  Alcotest.(check bool) "expires within ten minutes" true
    (contains claims {|"exp":1756500540|})

let the_token_url_names_the_installation () =
  Alcotest.(check string) "url"
    "https://api.github.com/app/installations/78901234/access_tokens"
    (Github_credential.token_url (config ()))

let ok_post body ~url:_ ~bearer:_ ~body:_ = Ok (201, body)

let a_successful_exchange_yields_a_token_and_expiry () =
  let body =
    Printf.sprintf {|{"token":"%s","expires_at":"2025-08-29T21:40:00Z","repository_selection":"selected","repositories":[{"name":"repo"}],"permissions":{"contents":"write","metadata":"read"}}|} fake_token
  in
  match Github_credential.exchange ~post:(ok_post body) (config ()) ~jwt:"jwt" ~now with
  | Error e -> Alcotest.failf "exchange: %s" (Github_credential.describe_error e)
  | Ok minted ->
      Alcotest.(check string) "token" fake_token minted.Github_credential.value;
      Alcotest.(check bool) "expiry parsed as a real time" true
        (minted.Github_credential.expires_at > 1_756_000_000.0)

(* A refusal must be reported as such, not silently treated as a token. *)
let a_refused_exchange_is_reported () =
  let post ~url:_ ~bearer:_ ~body:_ = Ok (401, {|{"message":"unauthorized"}|}) in
  match Github_credential.exchange ~post (config ()) ~jwt:"jwt" ~now with
  | Error (Github_credential.Exchange_failed { status; _ }) ->
      Alcotest.(check int) "status" 401 status
  | Error e -> Alcotest.failf "unexpected: %s" (Github_credential.describe_error e)
  | Ok _ -> Alcotest.fail "expected a 401 to be reported as a failure"

(* The repositories are not written in the declaration any more, so when
   GitHub refuses one of them the error has to say which were asked for. *)
let a_refusal_names_the_requested_repositories () =
  let post ~url:_ ~bearer:_ ~body:_ =
    Ok (422, {|{"message":"There is at least one repository that does not exist"}|}) in
  match
    Github_credential.exchange ~post
      (config ~repositories:[ "owner/kept"; "owner/gone" ] ()) ~jwt:"jwt" ~now
  with
  | Ok _ -> Alcotest.fail "expected a 422 to be reported as a failure"
  | Error error ->
      let message = Github_credential.describe_error error in
      Alcotest.(check bool) "names owner/kept" true (contains message "owner/kept");
      Alcotest.(check bool) "names owner/gone" true (contains message "owner/gone")

let a_malformed_response_is_reported () =
  match
    Github_credential.exchange ~post:(ok_post "{not json") (config ()) ~jwt:"jwt" ~now
  with
  | Error (Github_credential.Malformed_response _) -> ()
  | Error e -> Alcotest.failf "unexpected: %s" (Github_credential.describe_error e)
  | Ok _ -> Alcotest.fail "expected malformed JSON to be reported"

let an_unreadable_expiry_is_refused () =
  let body =
    Printf.sprintf {|{"token":"%s","expires_at":"not-a-timestamp","repository_selection":"selected","repositories":[{"name":"repo"}],"permissions":{"contents":"write","metadata":"read"}}|} fake_token
  in
  match Github_credential.exchange ~post:(ok_post body) (config ()) ~jwt:"jwt" ~now with
  | Error (Github_credential.Malformed_response _) -> ()
  | Error e -> Alcotest.failf "exchange: %s" (Github_credential.describe_error e)
  | Ok _ -> Alcotest.fail "accepted unknown expiry"


(* The scope is what the request body carries; without it GitHub grants the
   installation's full authority. *)
let the_request_body_carries_the_scope () =
  let config =
    config ~repositories:[ "owner/repo"; "owner/other" ]
      ~permissions:[ ("contents", "write"); ("pull_requests", "read") ] ()
  in
  let body = Github_credential.request_body config in
  let json = Yojson.Safe.from_string body in
      Alcotest.(check string) "repositories by name" {|["repo","other"]|}
        (Yojson.Safe.to_string (Yojson.Safe.Util.member "repositories" json));
      Alcotest.(check string) "permissions" {|{"contents":"write","pull_requests":"read"}|}
        (Yojson.Safe.to_string (Yojson.Safe.Util.member "permissions" json))

let the_exchange_sends_the_scope () =
  let sent = ref "" in
  let post ~url:_ ~bearer:_ ~body =
    sent := body;
    Ok
      ( 201,
        Printf.sprintf
          {|{"token":"%s","expires_at":"2025-08-29T21:40:00Z","repository_selection":"selected","repositories":[{"name":"repo"}],"permissions":{"contents":"write","metadata":"read"}}|}
          fake_token )
  in
  match Github_credential.exchange ~post (config ()) ~jwt:"jwt" ~now with
  | Error e -> Alcotest.failf "exchange: %s" (Github_credential.describe_error e)
  | Ok _ -> Alcotest.(check bool) "scoped" true (contains !sent {|"repositories":["repo"]|})

(* GitHub's echo of the grant is checked, not trusted. *)
let a_broader_grant_is_discarded granted () =
  let body =
    Printf.sprintf {|{"token":"%s","expires_at":"2025-08-29T21:40:00Z",%s}|} fake_token granted
  in
  match Github_credential.exchange ~post:(ok_post body) (config ()) ~jwt:"jwt" ~now with
  | Error (Github_credential.Scope_exceeded _) -> ()
  | Error e -> Alcotest.failf "unexpected: %s" (Github_credential.describe_error e)
  | Ok _ -> Alcotest.fail "expected the token to be discarded"

let a_narrower_grant_is_accepted () =
  let body =
    Printf.sprintf
      {|{"token":"%s","expires_at":"2025-08-29T21:40:00Z","repository_selection":"selected","repositories":[{"name":"repo"}],"permissions":{"contents":"read","metadata":"read"}}|}
      fake_token
  in
  match Github_credential.exchange ~post:(ok_post body) (config ()) ~jwt:"jwt" ~now with
  | Ok _ -> ()
  | Error e -> Alcotest.failf "exchange: %s" (Github_credential.describe_error e)

(* base64url, not standard base64: GitHub rejects a JWT containing '+', '/' or
   '='. Vectors from RFC 4648, plus a case that exercises the substituted
   alphabet. *)
let base64url_matches_the_spec () =
  List.iter
    (fun (input, expected) ->
      Alcotest.(check string) (Printf.sprintf "%S" input) expected
        (Github_credential.base64url input))
    [
      ("", "");
      ("f", "Zg");
      ("fo", "Zm8");
      ("foo", "Zm9v");
      ("foob", "Zm9vYg");
      ("fooba", "Zm9vYmE");
      ("foobar", "Zm9vYmFy");
      (* 0xfb 0xff encodes to '+' and '/' under standard base64. *)
      ("\251\255", "-_8");
    ]

let base64url_never_emits_padding_or_unsafe_characters () =
  for length = 0 to 32 do
    let input = String.init length (fun i -> Char.chr ((i * 37) land 0xff)) in
    let encoded = Github_credential.base64url input in
    String.iter
      (fun c ->
        if c = '=' || c = '+' || c = '/' then
          Alcotest.failf "encoded output contains %c for length %d" c length)
      encoded
  done

let the_signing_input_has_two_dot_separated_segments () =
  let input = Github_credential.signing_input (Github_credential.app (config ())) ~now in
  match String.split_on_char '.' input with
  | [ header; payload ] ->
      Alcotest.(check bool) "header present" true (String.length header > 0);
      Alcotest.(check bool) "payload present" true (String.length payload > 0)
  | parts -> Alcotest.failf "expected two segments, got %d" (List.length parts)

let a_signed_jwt_has_three_segments () =
  let signer _ = Ok "raw-signature-bytes" in
  match Github_credential.sign_jwt ~signer (Github_credential.app (config ())) ~now with
  | Error e -> Alcotest.failf "sign: %s" (Github_credential.describe_error e)
  | Ok jwt ->
      Alcotest.(check int) "segments" 3 (List.length (String.split_on_char '.' jwt))

(* A signing failure must surface rather than produce a malformed token that
   GitHub would reject with a less useful error. *)
let a_signing_failure_is_reported () =
  let signer _ = Error "no such key" in
  match Github_credential.sign_jwt ~signer (Github_credential.app (config ())) ~now with
  | Error (Github_credential.Signing_failed reason) ->
      Alcotest.(check bool) "keeps the cause" true (contains reason "no such key")
  | Error e -> Alcotest.failf "unexpected: %s" (Github_credential.describe_error e)
  | Ok _ -> Alcotest.fail "expected a signing failure to be reported"

(* The expiry must be read as UTC regardless of the host timezone. An earlier
   implementation went through Unix.mktime, which interprets the fields
   locally; it produced a time hours off and, in one direction, an expiry
   already in the past, so a freshly minted token was refused as expired. The
   exact epochs are pinned here because that bug is invisible on a UTC host. *)
let expiries_are_parsed_as_utc () =
  List.iter
    (fun (timestamp, expected) ->
      let body = Printf.sprintf {|{"token":"t","expires_at":"%s","repository_selection":"selected","repositories":[{"name":"repo"}],"permissions":{"contents":"write","metadata":"read"}}|} timestamp in
      match Github_credential.exchange ~post:(ok_post body) (config ()) ~jwt:"j" ~now:(expected -. 60.) with
      | Error e -> Alcotest.failf "%s: %s" timestamp (Github_credential.describe_error e)
      | Ok minted ->
          Alcotest.(check (float 0.5)) timestamp expected minted.Github_credential.expires_at)
    [
      ("1970-01-01T00:00:00Z", 0.0);
      ("2000-01-01T00:00:00Z", 946684800.0);
      ("2025-08-29T21:40:00Z", 1756503600.0);
      (* A leap day, which naive month arithmetic gets wrong. *)
      ("2024-02-29T12:00:00Z", 1709208000.0);
    ]

let non_object_responses_are_errors () =
  List.iter (fun body ->
      match Github_credential.exchange ~post:(ok_post body) (config ()) ~jwt:"j" ~now with
      | Error _ -> () | Ok _ -> Alcotest.fail "accepted non-object")
    [ "null"; "[]"; "42"; "true"; "\"text\"" ]

let malformed_repository_entries_are_errors () =
  let body = {|{"token":"t","expires_at":"2025-08-29T21:40:00Z","repository_selection":"selected","repositories":[{}],"permissions":{"contents":"write"}}|} in
  match Github_credential.exchange ~post:(ok_post body) (config ()) ~jwt:"j" ~now with
  | Error _ -> () | Ok _ -> Alcotest.fail "accepted repository without identity"

let response_decoding_is_total () =
  Hegel.run_hegel_test ~database_key:"github-json-total" (fun tc ->
      let text = Hegel.draw ~label:"text" tc (Hegel.Generators.text ()) in
      let fields = Hegel.draw ~label:"fields" tc
          (Hegel.Generators.assoc_lists (Hegel.Generators.text ()) (Hegel.Generators.text ()) ()) in
      let json = Hegel.draw_silent tc (Hegel.Generators.sampled_from
          [ `Null; `String text; `List [ `String text ];
            `Assoc (List.map (fun (key, value) -> key, `String value) fields);
            `Assoc [ "token", `String text; "repository_selection", `String "selected";
                     "repositories", `List [ `String text ] ] ]) in
      let body = if Hegel.draw tc (Hegel.Generators.booleans ()) then text else Yojson.Safe.to_string json in
      ignore (Github_credential.exchange ~post:(ok_post body) (config ()) ~jwt:"j" ~now))

let accepted_responses_have_scope_and_expiry_evidence () =
  Hegel.run_hegel_test ~database_key:"github-evidence" (fun tc ->
      let has_name = Hegel.draw ~label:"has_name" tc (Hegel.Generators.booleans ()) in
      let has_expiry = Hegel.draw ~label:"has_expiry" tc (Hegel.Generators.booleans ()) in
      let repository = if Hegel.draw tc (Hegel.Generators.booleans ()) then "repo"
        else Hegel.draw ~label:"repository" tc (Hegel.Generators.text ()) in
      let permission = Hegel.draw_silent tc (Hegel.Generators.sampled_from [ "read"; "write"; "admin" ]) in
      let fields = [ "token", `String "t"; "repository_selection", `String "selected";
        "repositories", `List [ `Assoc (if has_name then [ "name", `String repository ] else []) ];
        "permissions", `Assoc [ "contents", `String permission ] ] in
      let fields = if has_expiry then ("expires_at", `String "2025-08-29T21:40:00Z") :: fields else fields in
      let result = Github_credential.exchange ~post:(ok_post (Yojson.Safe.to_string (`Assoc fields)))
          (config ()) ~jwt:"j" ~now in
      Hegel.require tc (Result.is_ok result =
        (has_name && has_expiry && repository = "repo" && permission <> "admin")))

let signing_io_failure_removes_temporary_key () =
  let key_file = ref None in
  let runner request =
    key_file := Some (List.hd (List.rev request.Process_runner.argv));
    raise (Sys_error "signer I/O failure") in
  Fun.protect ~finally:(fun () -> Option.iter (fun path ->
      try Sys.remove path with Sys_error _ -> ()) !key_file) (fun () ->
      let result = Github_credential.openssl_signer ~runner ~openssl:"unused"
          ~reader:(fun _ -> Ok fake_pem) (Github_credential.app (config ())) "input" in
      Alcotest.(check bool) "structured failure" true (Result.is_error result);
      match !key_file with
      | None -> Alcotest.fail "signer not reached"
      | Some path -> Alcotest.(check bool) "key removed" false (Sys.file_exists path))

(* A client secret or a path stored where the key belongs is refused before
   openssl sees it, by naming the reference, never by echoing the value. *)
let a_key_that_is_not_pem_is_refused_by_reference () =
  let reached = ref false in
  let runner _ = reached := true; Ok { Process_runner.status = 0; stdout = "sig"; stderr = "" } in
  let value = "0123456789abcdef0123456789abcdef01234567" in
  let path = key_path () in
  let config = config ~private_key_path:path () in
  match Github_credential.openssl_signer ~runner ~openssl:"unused"
          ~reader:(fun _ -> Ok (value ^ "\n")) (Github_credential.app config) "input" with
  | Ok _ -> Alcotest.fail "expected a refusal"
  | Error reason ->
      Alcotest.(check bool) "openssl not run" false !reached;
      Alcotest.(check bool) "says PEM" true (contains reason "PEM private key");
      Alcotest.(check bool) "names the reference" true
        (contains reason (Secret.describe (Secret.file ~path)));
      Alcotest.(check bool) "never echoes the value" false (contains reason value)

(* The token's repositories come from the [[repo]] origins, so whatever form
   git stores a GitHub remote in, it must name the same repository. *)
let github_remotes_name_their_repository () =
  Hegel.run_hegel_test ~database_key:"github-remote" (fun tc ->
      let owner = Hegel.draw ~label:"owner" tc
          (Hegel.Generators.text ~alphabet:"abcdefghijklmnopqrstuvwxyz0123456789-" ~min_size:1 ()) in
      let name = Hegel.draw ~label:"name" tc
          (Hegel.Generators.text ~alphabet:"abcdefghijklmnopqrstuvwxyz0123456789-_." ~min_size:1 ()) in
      Hegel.assume tc (name <> "." && name <> ".." && not (String.ends_with ~suffix:".git" name));
      let prefix = Hegel.draw_silent tc (Hegel.Generators.sampled_from
          [ "git@github.com:"; "ssh://git@github.com/"; "https://github.com/";
            "ssh://git@github.com:22/"; "https://user@github.com/"; "https://GitHub.com/";
            "github.com:"; "ssh://github.com/"; "git+ssh://git@github.com/";
            "git://github.com/"; "http://github.com/"; "https://github.com:443/" ]) in
      let suffix = Hegel.draw_silent tc (Hegel.Generators.sampled_from [ ""; ".git"; "/"; ".git/" ]) in
      let remote = prefix ^ owner ^ "/" ^ name ^ suffix in
      Hegel.require tc ~msg:"names owner/name"
        (Github_credential.repository_of_remote remote = Some (owner ^ "/" ^ name)))

let other_remotes_name_no_repository () =
  List.iter
    (fun remote ->
      Alcotest.(check (option string)) remote None (Github_credential.repository_of_remote remote))
    [ "git@gitlab.com:owner/repo.git"; "https://github.com.evil.example/owner/repo";
      "https://github.com/owner"; "https://github.com/owner/repo/extra";
      "/home/user/code/repo"; ""; "git@github-work:owner/repo.git";
      "https://evil.example/github.com/owner/repo"; "file:///github.com/owner/repo";
      "https://github.com@evil.example/owner/repo" ]

(* A token covers one account's repositories: the installation's. The rest
   are set aside for the caller to report, never silently renamed under it. *)
let repositories_split_by_account () =
  Hegel.run_hegel_test ~database_key:"github-account" (fun tc ->
      let owners = [| "me"; "Me"; "org"; "other" |] in
      let all =
        Array.of_list
          (List.concat_map (fun o -> List.map (fun n -> o ^ "/" ^ n) [ "a"; "b"; "c" ])
             (Array.to_list owners))
      in
      let picks =
        Hegel.draw ~label:"repositories" tc
          (Hegel.Generators.lists
             (Hegel.Generators.integers ~min_value:0 ~max_value:(Array.length all - 1) ())
             ~max_size:8 ())
      in
      let repositories = List.map (fun i -> all.(i)) picks in
      let account =
        owners.(Hegel.draw ~label:"account" tc
                  (Hegel.Generators.integers ~min_value:0 ~max_value:3 ()))
      in
      let kept, others = Github_credential.within_account ~account repositories in
      let owner_of r = String.lowercase_ascii (List.hd (String.split_on_char '/' r)) in
      Hegel.require tc ~msg:"partition"
        (List.sort compare (kept @ others) = List.sort compare repositories);
      Hegel.require tc ~msg:"kept are the account's"
        (List.for_all (fun r -> owner_of r = String.lowercase_ascii account) kept);
      Hegel.require tc ~msg:"others are not"
        (List.for_all (fun r -> owner_of r <> String.lowercase_ascii account) others))

let the_installation_names_its_account () =
  let requested = ref "" in
  let get ~url ~bearer:_ =
    requested := url;
    Ok (200, {|{"id":78901234,"account":{"login":"OrgName","type":"Organization"}}|})
  in
  let app = Github_credential.app (config ()) in
  (match Github_credential.installation_account ~get app ~jwt:"jwt" with
   | Ok account -> Alcotest.(check string) "login" "OrgName" account
   | Error e -> Alcotest.failf "lookup: %s" (Github_credential.describe_error e));
  Alcotest.(check string) "url" "https://api.github.com/app/installations/78901234" !requested;
  let refused ~url:_ ~bearer:_ = Ok (404, {|{"message":"Not Found"}|}) in
  match Github_credential.installation_account ~get:refused app ~jwt:"jwt" with
  | Ok _ -> Alcotest.fail "expected a refusal"
  | Error e ->
      Alcotest.(check bool) "status" true (contains (Github_credential.describe_error e) "404")

let app_table ?(extra = "") () =
  Printf.sprintf
    "app_id = \"123456\"\ninstallation_id = \"78901234\"\nprivate_key_path = \"file:%s\"\n%s\
     [permissions]\ncontents = \"write\"\n" (key_path ()) extra
  |> Otoml.Parser.from_string

let load_app ?extra () =
  match Github_credential.load_config (app_table ?extra ()) with
  | Ok app -> app
  | Error error -> Alcotest.fail (Github_credential.describe_error error)

(* The table names the App; which repositories the token reaches is no longer
   declared beside it, so a leftover list is refused rather than ignored. *)
let a_declared_repository_list_is_refused () =
  match Github_credential.load_config (app_table ~extra:"repositories = [\"owner/repo\"]\n" ()) with
  | Ok _ -> Alcotest.fail "expected a refusal"
  | Error error ->
      Alcotest.(check bool) "points at [[repo]]" true
        (contains (Github_credential.describe_error error) "[[repo]]")

let scoping_requests_the_given_repositories () =
  match Github_credential.scope (load_app ()) ~repositories:[ "owner/a"; "owner/b" ] with
  | Error error -> Alcotest.fail (Github_credential.describe_error error)
  | Ok config ->
      Alcotest.(check bool) "names a and b" true
        (contains (Github_credential.request_body config) {|"repositories":["a","b"]|})

let scoping_to_nothing_is_refused () =
  expect_invalid "no repositories" (Github_credential.scope (load_app ()) ~repositories:[])

let scoping_across_owners_is_refused () =
  expect_invalid "two owners"
    (Github_credential.scope (load_app ()) ~repositories:[ "one/a"; "two/b" ])

let () =
  Alcotest.run "github_credential"
    [ ( "repository scope",
        [ Alcotest.test_case "github remotes" `Quick github_remotes_name_their_repository;
          Alcotest.test_case "other remotes" `Quick other_remotes_name_no_repository;
          Alcotest.test_case "declared list" `Quick a_declared_repository_list_is_refused;
          Alcotest.test_case "requests them" `Quick scoping_requests_the_given_repositories;
          Alcotest.test_case "nothing" `Quick scoping_to_nothing_is_refused;
          Alcotest.test_case "two owners" `Quick scoping_across_owners_is_refused;
          Alcotest.test_case "by account" `Quick repositories_split_by_account;
          Alcotest.test_case "account" `Quick the_installation_names_its_account ] );
      ( "configuration",
        [ Alcotest.test_case "no repositories" `Quick a_config_without_repositories_is_refused;
          Alcotest.test_case "no permissions" `Quick a_config_without_permissions_is_refused;
          Alcotest.test_case "key reference" `Quick
            a_key_reference_is_not_resolved_at_validation;
          Alcotest.test_case "complete" `Quick a_complete_config_is_accepted;
          Alcotest.test_case "admin level" `Quick (fun () ->
              expect_invalid "admin"
                (Github_credential.validate
                   (input ~permissions:[ ("administration", "admin") ] ())));
          Alcotest.test_case "unknown level" `Quick (fun () ->
              expect_invalid "level"
                (Github_credential.validate (input ~permissions:[ ("contents", "all") ] ())));
          Alcotest.test_case "several owners" `Quick (fun () ->
              expect_invalid "owners"
                (Github_credential.validate
                   (input ~repositories:[ "alice/a"; "bob/b" ] ())));
          Alcotest.test_case "malformed repository" `Quick (fun () ->
              expect_invalid "repository"
                (Github_credential.validate (input ~repositories:[ "a/b/c" ] ()))) ] );
      ( "scope",
        [ Alcotest.test_case "request body" `Quick the_request_body_carries_the_scope;
          Alcotest.test_case "sent" `Quick the_exchange_sends_the_scope;
          Alcotest.test_case "narrower accepted" `Quick a_narrower_grant_is_accepted;
          Alcotest.test_case "all repositories" `Quick
            (a_broader_grant_is_discarded
               {|"repository_selection":"all","repositories":[],"permissions":{"contents":"write"}|});
          Alcotest.test_case "extra repository" `Quick
            (a_broader_grant_is_discarded
               {|"repository_selection":"selected","repositories":[{"name":"repo"},{"name":"secret"}],"permissions":{"contents":"write"}|});
          Alcotest.test_case "extra permission" `Quick
            (a_broader_grant_is_discarded
               {|"repository_selection":"selected","repositories":[{"name":"repo"}],"permissions":{"contents":"write","actions":"write"}|});
          Alcotest.test_case "higher level" `Quick
            (a_broader_grant_is_discarded
               {|"repository_selection":"selected","repositories":[{"name":"repo"}],"permissions":{"contents":"admin"}|});
          Alcotest.test_case "no scope echoed" `Quick
            (a_broader_grant_is_discarded {|"other":1|}) ] );
      ( "request",
        [ Alcotest.test_case "jwt window" `Quick the_jwt_window_satisfies_github;
          Alcotest.test_case "token url" `Quick the_token_url_names_the_installation ] );
      ( "exchange",
        [ Alcotest.test_case "total decoding property" `Quick response_decoding_is_total;
          Alcotest.test_case "evidence property" `Quick accepted_responses_have_scope_and_expiry_evidence;
          Alcotest.test_case "JSON shapes" `Quick non_object_responses_are_errors;
          Alcotest.test_case "repository shapes" `Quick malformed_repository_entries_are_errors;
          Alcotest.test_case "success" `Quick a_successful_exchange_yields_a_token_and_expiry;
          Alcotest.test_case "refusal" `Quick a_refused_exchange_is_reported;
          Alcotest.test_case "refusal names repositories" `Quick
            a_refusal_names_the_requested_repositories;
          Alcotest.test_case "malformed" `Quick a_malformed_response_is_reported;
          Alcotest.test_case "expiry required" `Quick
            an_unreadable_expiry_is_refused;
          Alcotest.test_case "utc" `Quick expiries_are_parsed_as_utc ] );
      ( "encoding",
        [ Alcotest.test_case "vectors" `Quick base64url_matches_the_spec;
          Alcotest.test_case "url safe" `Quick
            base64url_never_emits_padding_or_unsafe_characters ] );
      ( "signing",
        [ Alcotest.test_case "I/O cleanup" `Quick signing_io_failure_removes_temporary_key;
          Alcotest.test_case "not PEM" `Quick a_key_that_is_not_pem_is_refused_by_reference;
          Alcotest.test_case "input" `Quick the_signing_input_has_two_dot_separated_segments;
          Alcotest.test_case "three segments" `Quick a_signed_jwt_has_three_segments;
          Alcotest.test_case "failure" `Quick a_signing_failure_is_reported ] )
    ]
