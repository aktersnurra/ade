type input = {
  app_id : string;
  installation_id : string;
  private_key : Secret.t;
  repositories : string list;
  permissions : (string * string) list;
}

type app = {
  app_id : string;
  installation_id : string;
  private_key : Secret.t;
  permissions : (string * string) list;
}

type config = {
  app_id : string;
  installation_id : string;
  private_key : Secret.t;
  repositories : string list;
  permissions : (string * string) list;
  names : string list;
}

type error = Github_error.t =
  | Missing_private_key of string
  | Invalid_config of string
  | Exchange_failed of { status : int; body : string; requested : string list }
  | Account_lookup_failed of { status : int; body : string }
  | Malformed_response of string
  | Signing_failed of string
  | Scope_exceeded of string

let describe_error = Github_error.to_string

let ( let* ) = Result.bind

let json_member name = function
  | `Assoc fields -> Option.value (List.assoc_opt name fields) ~default:`Null
  | _ -> `Null

let string_field table key =
  match table with
  | Otoml.TomlTable pairs | Otoml.TomlInlineTable pairs -> (
      match List.assoc_opt key pairs with
      | Some (Otoml.TomlString value) -> Ok value
      | Some _ -> Error (Invalid_config (key ^ " must be a string"))
      | None -> Error (Invalid_config ("missing " ^ key)))
  | _ -> Error (Invalid_config "expected a table")

let pairs_field table key =
  match table with
  | Otoml.TomlTable pairs | Otoml.TomlInlineTable pairs -> (
      match List.assoc_opt key pairs with
      | Some (Otoml.TomlTable inner) | Some (Otoml.TomlInlineTable inner) ->
          List.fold_left
            (fun acc (name, value) ->
              let* acc = acc in
              match value with
              | Otoml.TomlString level -> Ok ((name, level) :: acc)
              | _ -> Error (Invalid_config ("permission " ^ name ^ " must be a string")))
            (Ok []) inner
          |> Result.map List.rev
      | Some _ -> Error (Invalid_config (key ^ " must be a table"))
      | None -> Ok [])
  | _ -> Error (Invalid_config "expected a table")

let parse_app table =
  let* app_id = string_field table "app_id" in
  let* installation_id = string_field table "installation_id" in
  let* key_reference = string_field table "private_key_path" in
  let* private_key =
    Result.map_error (fun reason -> Invalid_config reason)
      (Secret.of_reference key_reference)
  in
  let* permissions = pairs_field table "permissions" in
  Ok ({ app_id; installation_id; private_key; permissions } : app)

(* The token request names repositories without their owner: an installation
   belongs to one account, so every declared repository must be under it. *)
let repository_names repositories =
  let split full =
    match String.split_on_char '/' full with
    | [ owner; name ] when owner <> "" && name <> "" -> Ok (Some owner, name)
    | [ name ] when name <> "" -> Ok (None, name)
    | _ -> Error (Invalid_config ("malformed repository " ^ Filename.quote full))
  in
  let* parsed =
    List.fold_left
      (fun acc full ->
        let* acc = acc in
        let* entry = split full in
        Ok (entry :: acc))
      (Ok []) repositories
    |> Result.map List.rev
  in
  match List.sort_uniq String.compare (List.filter_map fst parsed) with
  | [] | [ _ ] -> Ok (List.map snd parsed)
  | owners ->
      Error
        (Invalid_config
           ("repositories span several owners (" ^ String.concat ", " owners
          ^ "); one installation covers one account"))

(* Write is the broadest level ADE will request. admin would let the token
   change the repository's own settings, which is not an agent's job. *)
let level_rank = function "read" -> Some 1 | "write" -> Some 2 | _ -> None

let valid_permission_name name =
  name <> "" && String.for_all (function 'a' .. 'z' | '_' -> true | _ -> false) name

let validate_app (app : app) =
  if app.app_id = "" then Error (Invalid_config "app_id is empty")
  else if app.installation_id = "" then
    Error (Invalid_config "installation_id is empty")
  else if app.permissions = [] then
    Error
      (Invalid_config
         "no permissions declared; the token would carry the App's full \
          installation authority")
  else
    match
      List.find_opt
        (fun (name, level) -> not (valid_permission_name name && level_rank level <> None))
        app.permissions
    with
    | Some (name, level) ->
        Error
          (Invalid_config
             (Printf.sprintf "permission %s = %s; expected read or write" name
                (Filename.quote level)))
    | None -> Ok app

(* A token with no repositories reaches every repository the App is installed
   on, which is exactly the blast radius the design tries to avoid. *)
let scope (app : app) ~repositories =
  if repositories = [] then
    Error
      (Invalid_config
         "no repositories to scope the token to; it would reach every repository \
          the App is installed on")
  else
    let* names = repository_names repositories in
    Ok { app_id = app.app_id; installation_id = app.installation_id;
         private_key = app.private_key; repositories; permissions = app.permissions; names }

let validate (input : input) =
  let* app =
    validate_app { app_id = input.app_id; installation_id = input.installation_id;
                   private_key = input.private_key; permissions = input.permissions }
  in
  scope app ~repositories:input.repositories

let load_config table =
  let* () = match table with
    | Otoml.TomlTable fields | Otoml.TomlInlineTable fields -> (
        match List.find_opt (fun (key, _) ->
            not (List.mem key [ "app_id"; "installation_id"; "private_key_path";
                               "permissions" ])) fields with
        | None -> Ok ()
        | Some ("repositories", _) ->
            Error
              (Invalid_config
                 "repositories is no longer declared: the token reaches the GitHub \
                  origins of the [[repo]] entries; remove it")
        | Some (key, _) -> Error (Invalid_config ("unknown key " ^ key)))
    | _ -> Error (Invalid_config "expected a table") in
  let* app = parse_app table in
  validate_app app

(* A remote is a URL, [scheme://[user@]host[:port]/path], or scp-like,
   [[user@]host:path]. Only the host decides whether it is GitHub: a host that
   merely starts with github.com, or github.com elsewhere in the URL, is
   someone else's. An SSH host alias names no host here, so it is not GitHub
   either; the caller reports it. *)
let repository_of_remote remote =
  let after prefix text =
    if String.starts_with ~prefix text then
      Some (String.sub text (String.length prefix) (String.length text - String.length prefix))
    else None
  in
  let split_at text index =
    (String.sub text 0 index, String.sub text (index + 1) (String.length text - index - 1))
  in
  let without_user authority =
    match String.rindex_opt authority '@' with
    | Some at -> snd (split_at authority at)
    | None -> authority
  in
  let host_and_path =
    match List.find_map (fun scheme -> after scheme remote)
            [ "ssh://"; "git+ssh://"; "https://"; "http://"; "git://" ] with
    | Some rest -> (
        match String.index_opt rest '/' with
        | None -> None
        | Some slash ->
            let authority, path = split_at rest slash in
            let host_port = without_user authority in
            let host =
              match String.index_opt host_port ':' with
              | Some colon -> fst (split_at host_port colon)
              | None -> host_port
            in
            Some (host, path))
    | None -> (
        match String.index_opt remote ':' with
        | Some colon ->
            let user_host, path = split_at remote colon in
            (* A slash before the colon makes it a local path. *)
            if String.contains user_host '/' then None else Some (without_user user_host, path)
        | None -> None)
  in
  match host_and_path with
  | Some (host, path) when String.lowercase_ascii host = "github.com" -> (
      let drop suffix text =
        if String.ends_with ~suffix text then String.sub text 0 (String.length text - String.length suffix)
        else text
      in
      match String.split_on_char '/' (drop ".git" (drop "/" path)) with
      | [ owner; name ] when owner <> "" && name <> "" -> Some (owner ^ "/" ^ name)
      | _ -> None)
  | Some _ | None -> None

type http_post =
  url:string -> bearer:string -> body:string -> (int * string, string) result

(* The scope travels in the request body. Without it GitHub issues a token
   with the installation's full authority, whatever the declaration says. *)
let request_body config =
  Yojson.Safe.to_string
    (`Assoc [ "repositories", `List (List.map (fun name -> `String name) config.names);
              "permissions", `Assoc (List.map (fun (name, level) -> name, `String level) config.permissions) ])

let digest_hex (config : app) =
  let json = `Assoc [ "app_id", `String config.app_id;
      "installation_id", `String config.installation_id;
      "key", `String (Secret.describe config.private_key);
      "permissions", `Assoc (List.map (fun (key, value) -> key, `String value)
        (List.sort (fun (a, _) (b, _) -> String.compare a b) config.permissions)) ] in
  Digestif.SHA256.(digest_string (Yojson.Safe.to_string json) |> to_hex)

(* GitHub echoes the scope it actually granted. It is checked rather than
   trusted, so a request that was silently widened (an App or API change, a
   proxy rewriting the body) never reaches the guest. metadata:read is granted
   to every installation token and cannot be declined. *)
let check_granted_scope config json =
  let member name = json_member name json in
  let* () =
    match member "repository_selection" with
    | `String "selected" -> Ok ()
    | `String other -> Error (Scope_exceeded ("repository_selection is " ^ other))
    | _ -> Error (Scope_exceeded "the response does not state its repository selection")
  in
  let names = config.names in
  let* () =
    match member "repositories" with
    | `List repositories -> (
        let* granted =
          List.fold_left (fun acc repository ->
              let* acc = acc in
              match json_member "name" repository with
              | `String name when name <> "" -> Ok (name :: acc)
              | _ -> Error (Malformed_response "repository has no string name"))
            (Ok []) repositories
        in
        match List.find_opt (fun name -> not (List.mem name names)) granted with
        | Some extra -> Error (Scope_exceeded ("granted undeclared repository " ^ extra))
        | None -> Ok ())
    | _ -> Error (Scope_exceeded "the response does not list its repositories")
  in
  match member "permissions" with
  | `Assoc granted -> (
      let exceeds (name, level) =
        match (level, List.assoc_opt name config.permissions) with
        | `String "read", _ when name = "metadata" -> false
        | `String level, Some requested -> (
            match (level_rank level, level_rank requested) with
            | Some got, Some asked -> got > asked
            | _ -> true)
        | _ -> true
      in
      match List.find_opt exceeds granted with
      | Some (name, level) ->
          Error
            (Scope_exceeded
               (Printf.sprintf "permission %s = %s was not requested" name
                  (Yojson.Safe.to_string level)))
      | None -> Ok ())
  | _ -> Error (Scope_exceeded "the response does not state its permissions")

let private_key (app : app) = app.private_key

let app (config : config) : app =
  { app_id = config.app_id; installation_id = config.installation_id;
    private_key = config.private_key; permissions = config.permissions }

type http_get = url:string -> bearer:string -> (int * string, string) result

let installation_url (app : app) =
  "https://api.github.com/app/installations/" ^ app.installation_id

let installation_account ~get app ~jwt =
  match get ~url:(installation_url app) ~bearer:jwt with
  | Error reason -> Error (Malformed_response reason)
  | Ok (status, body) when status < 200 || status >= 300 ->
      Error (Account_lookup_failed { status; body })
  | Ok (_, body) -> (
      match Yojson.Safe.from_string body with
      | exception Yojson.Json_error reason -> Error (Malformed_response reason)
      | json -> (
          match json_member "login" (json_member "account" json) with
          | `String login when login <> "" -> Ok login
          | _ -> Error (Malformed_response "the installation names no account login")))

(* GitHub logins are case-insensitive, and a remote may spell one either way. *)
let within_account ~account repositories =
  let account = String.lowercase_ascii account in
  List.partition
    (fun repository ->
      match String.split_on_char '/' repository with
      | owner :: _ -> String.lowercase_ascii owner = account
      | [] -> false)
    repositories

let token_url config =
  "https://api.github.com/app/installations/" ^ config.installation_id
  ^ "/access_tokens"

(* GitHub requires iat/exp inside a ten-minute window and iss set to the App ID.
   The clock is backdated slightly because GitHub rejects a JWT whose iat is in
   the future relative to its own clock. *)
let jwt_claims (app : app) ~now =
  Yojson.Safe.to_string
    (`Assoc [ "iat", `Int (int_of_float (now -. 60.0));
              "exp", `Int (int_of_float (now +. 540.0));
              "iss", `String app.app_id ])

(* JWT uses base64url without padding: '+' and '/' become '-' and '_', and the
   '=' padding is dropped. Standard base64 would be rejected. *)
let base64url raw =
  let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_" in
  let buffer = Buffer.create ((String.length raw * 4 / 3) + 4) in
  let length = String.length raw in
  let rec encode i =
    if i >= length then ()
    else begin
      let b0 = Char.code raw.[i] in
      let b1 = if i + 1 < length then Char.code raw.[i + 1] else 0 in
      let b2 = if i + 2 < length then Char.code raw.[i + 2] else 0 in
      Buffer.add_char buffer alphabet.[b0 lsr 2];
      Buffer.add_char buffer alphabet.[((b0 land 0x03) lsl 4) lor (b1 lsr 4)];
      if i + 1 < length then
        Buffer.add_char buffer alphabet.[((b1 land 0x0f) lsl 2) lor (b2 lsr 6)];
      if i + 2 < length then Buffer.add_char buffer alphabet.[b2 land 0x3f];
      encode (i + 3)
    end
  in
  encode 0;
  Buffer.contents buffer

(* GitHub requires RS256. *)
let jwt_header = {|{"alg":"RS256","typ":"JWT"}|}

let signing_input app ~now =
  base64url jwt_header ^ "." ^ base64url (jwt_claims app ~now)

type signer = string -> (string, string) result

let openssl_signer ~runner ~openssl ~reader (app : app) input =
  (* OpenSSL reads its key from a private temporary file; the signing input
     travels on stdin. The temporary key is removed even if execution raises. *)
  let signature = ref None in
  let outcome =
    try Secret.with_value ~reader app.private_key ~f:(fun key_bytes ->
        (* A client secret or a path stored where the key belongs would only
           get openssl's "could not find private key" about a temporary file.
           The reference is named, never the value. *)
        let pem = String.trim key_bytes in
        if not (String.starts_with ~prefix:"-----BEGIN " pem
                && String.ends_with ~suffix:"PRIVATE KEY-----" pem) then
          Error
            (Ade_error.Operation_refused
               { operation = "sign JWT";
                 reason =
                   Secret.describe app.private_key
                   ^ " does not hold a PEM private key; store the App's .pem file there" })
        else
        let key_file, channel = Filename.open_temp_file ~perms:0o600 "ade-jwt-" ".pem" in
        Fun.protect ~finally:(fun () -> close_out_noerr channel; Sys.remove key_file) (fun () ->
        output_string channel key_bytes;
        close_out channel;
        let request =
          {
            Process_runner.executable = openssl;
            argv = [ "dgst"; "-sha256"; "-sign"; key_file ];
            env = [ ("PATH", try Sys.getenv "PATH" with Not_found -> "/usr/bin:/bin") ];
            stdin = Some input;
            stdio = Process_runner.Capture;
          }
        in
        match runner request with
        | Error error -> Error error
        | Ok { Process_runner.status = 0; stdout; _ } when stdout <> "" ->
            signature := Some stdout;
            Ok ()
        | Ok { Process_runner.status; stderr; _ } ->
            Error
              (Ade_error.Operation_refused
                 {
                   operation = "sign JWT";
                   reason =
                     Printf.sprintf "openssl exited with %d: %s" status
                       (String.trim stderr);
                 })))
    with
    | Sys_error reason | Fun.Finally_raised (Sys_error reason) ->
        Error (Ade_error.Operation_refused { operation = "sign JWT"; reason })
    | Unix.Unix_error (error, _, _) | Fun.Finally_raised (Unix.Unix_error (error, _, _)) ->
        Error (Ade_error.Operation_refused { operation = "sign JWT"; reason = Unix.error_message error })
  in
  match (outcome, !signature) with
  | Ok (), Some value -> Ok value
  | Ok (), None -> Error "openssl produced no signature"
  | Error error, _ -> Error (Ade_error.to_string error)

let sign_jwt ~signer app ~now =
  let input = signing_input app ~now in
  match signer input with
  | Error reason -> Error (Signing_failed reason)
  | Ok signature -> Ok (input ^ "." ^ base64url signature)

(* GitHub returns an RFC 3339 expiry. Parsing only the fields needed keeps this
   free of a date library. *)
(* GitHub returns an RFC 3339 UTC timestamp. The epoch is computed directly
   rather than through Unix.mktime, which interprets the fields in the host's
   local timezone; correcting for that afterwards is unreliable because mktime
   also normalizes tm_isdst. Days-since-epoch is exact and timezone-free. *)
let parse_expiry text =
  let days_from_civil year month day =
    (* Howard Hinnant's civil-from-days, inverted: shifts the year so leap-day
       handling falls at the end of the cycle. *)
    let year = if month <= 2 then year - 1 else year in
    let era = (if year >= 0 then year else year - 399) / 400 in
    let year_of_era = year - (era * 400) in
    let day_of_year =
      ((153 * (if month > 2 then month - 3 else month + 9)) + 2) / 5 + day - 1
    in
    let day_of_era =
      (year_of_era * 365) + (year_of_era / 4) - (year_of_era / 100) + day_of_year
    in
    (era * 146097) + day_of_era - 719468
  in
  try
    Scanf.sscanf text "%4d-%2d-%2dT%2d:%2d:%2dZ%!"
      (fun year month day hour minute second ->
        let leap = year mod 4 = 0 && (year mod 100 <> 0 || year mod 400 = 0) in
        let days_in_month = match month with
          | 2 -> if leap then 29 else 28
          | 4 | 6 | 9 | 11 -> 30
          | _ -> 31 in
        if String.length text <> 20 || month < 1 || month > 12 || day < 1
           || day > days_in_month || hour < 0 || hour > 23
           || minute < 0 || minute > 59 || second < 0 || second > 59
        then None
        else
          let days = days_from_civil year month day in
          Some (float_of_int (((days * 24 + hour) * 60 + minute) * 60 + second)))
  with Scanf.Scan_failure _ | End_of_file | Failure _ -> None

type minted = { value : string; expires_at : float }

let exchange ~post config ~jwt ~now =
  let body = request_body config in
  match post ~url:(token_url config) ~bearer:jwt ~body with
  | Error reason -> Error (Malformed_response reason)
  | Ok (status, body) when status < 200 || status >= 300 ->
      Error (Exchange_failed { status; body; requested = config.repositories })
  | Ok (_, body) -> (
      match Yojson.Safe.from_string body with
      | exception Yojson.Json_error reason -> Error (Malformed_response reason)
      | json -> (
          let member name = json_member name json in
          match member "token" with
          | `String value ->
              let* () = check_granted_scope config json in
              let* expires_at =
                match member "expires_at" with
                | `String text -> (
                    match parse_expiry text with
                    | Some epoch -> Ok epoch
                    | None -> Error (Malformed_response "invalid expires_at"))
                | _ -> Error (Malformed_response "missing string expires_at")
              in
              let* () = Result.map_error
                  (fun error -> Malformed_response (Credential.describe_validation_error error))
                  (Credential.validate ~now ~value ~expires_at) in
              Ok { value; expires_at }
          | _ -> Error (Malformed_response "response has no token field")))
