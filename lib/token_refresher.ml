let ( let* ) = Result.bind

let threshold = 900.
let due ~now ~expires_at = expires_at -. now < threshold

type token = { expires_at : float; refreshed_at : float }
type record = { token : token option; last_error : string option }

let invalid path reason =
  Ade_error.Runtime_output_invalid { context = path; reason }

let nullable f = function None -> `Null | Some value -> f value

let to_json record =
  `Assoc
    [ ("expires_at", nullable (fun t -> `Float t.expires_at) record.token);
      ("refreshed_at", nullable (fun t -> `Float t.refreshed_at) record.token);
      ("last_error", nullable (fun e -> `String e) record.last_error) ]

let of_json file json =
  let module J = Yojson.Safe.Util in
  try
    let token =
      match J.member "expires_at" json, J.member "refreshed_at" json with
      | `Null, `Null -> None
      | expires_at, refreshed_at ->
          Some { expires_at = J.to_number expires_at; refreshed_at = J.to_number refreshed_at }
    in
    Ok { token; last_error = J.to_string_option (J.member "last_error" json) }
  with J.Type_error (reason, _) -> Error (invalid file reason)

let load ~paths name =
  let path = State_paths.github_token_file paths name in
  if not (Sys.file_exists path) then Ok None
  else
    match Yojson.Safe.from_file path with
    | exception Sys_error reason -> Error (invalid path reason)
    | exception Yojson.Json_error reason -> Error (invalid path reason)
    | json -> Result.map Option.some (of_json path json)

(* Written beside itself and renamed, so a reader sees the whole old record or
   the whole new one. Every writer holds the workbench lock. *)
let save ~paths name record =
  let path = State_paths.github_token_file paths name in
  let* () = State_paths.ensure_dir (Filename.dirname path) in
  let temporary = path ^ ".tmp" in
  try
    Out_channel.with_open_gen [ Open_wronly; Open_creat; Open_trunc; Open_binary ] 0o600 temporary
      (fun channel -> Yojson.Safe.to_channel channel (to_json record));
    Unix.chmod temporary 0o600;
    Unix.rename temporary path;
    Ok ()
  with
  | Sys_error reason -> Error (invalid path reason)
  | Unix.Unix_error (error, _, _) -> Error (invalid path (Unix.error_message error))

type outcome = Not_due | Refreshed | Busy | Failed of Ade_error.t | Machine_gone

(* The failure joins the record as it stands now, read under the lock, so a
   token another command minted meanwhile is never overwritten. *)
let record_failure ~paths name error =
  let token =
    match load ~paths name with Ok (Some r) -> r.token | Ok None | Error _ -> None
  in
  ignore (save ~paths name { token; last_error = Some (Ade_error.to_string error) })

let tick ~paths ~name ~now ~machine ~rotate =
  match machine () with
  | Ok (Smolvm.Absent | Created | Stopped | Stopping) -> Machine_gone
  | Ok (Running | Booting | Failed _) | Error _ -> (
      (* An unreadable record is not trusted to say the token is fresh. *)
      let is_due =
        match load ~paths name with
        | Ok (Some { token = Some t; _ }) -> due ~now ~expires_at:t.expires_at
        | Ok (Some { token = None; _ }) | Ok None | Error _ -> true
      in
      if not is_due then Not_due
      else
        match Workbench_lock.acquire paths name with
        | Error (Ade_error.Operation_refused _) -> Busy
        | Error error -> Failed error
        | Ok lock ->
            Fun.protect ~finally:(fun () -> Workbench_lock.release lock) (fun () ->
                (* Signing writes a temporary file and spawns processes; an
                   exception there must not end the refresher, or the token
                   lapses with nothing left to renew it. *)
                let rotated =
                  try rotate () with
                  | exn ->
                      Error
                        (Ade_error.Operation_refused
                           { operation = "refresh GitHub token"; reason = Printexc.to_string exn })
                in
                match rotated with
                | Ok () -> Refreshed
                | Error error ->
                    record_failure ~paths name error;
                    Failed error))

let refused operation reason = Ade_error.Operation_refused { operation; reason }
let pid_file paths name = State_paths.refresher_pid_file paths name
let running ~paths name = Daemon.running_pid ~pid_file:(pid_file paths name) <> None

let ensure ~paths declaration =
  match Declaration.github_credential declaration with
  | None -> Ok ()
  | Some _ ->
      let name = Declaration.name declaration in
      if running ~paths name then Ok ()
      else
        let* () = State_paths.ensure_dir (State_paths.credentials_dir paths name) in
        (* Its first read of the key may wait for a passphrase: on a running
           workbench nothing read the key just before. *)
        Daemon.launch ~ready_within:60.0 ~pid_file:(pid_file paths name)
          ~output:(State_paths.refresher_output_file paths name)
          ~args:[ "credentials"; "serve"; Declaration.path declaration ]
          ~operation:"start token refresher"

let stop ~paths name =
  Daemon.stop ~pid_file:(pid_file paths name) ~operation:"stop token refresher"
    ~what:"the token refresher"

let clock time =
  let tm = Unix.localtime time in
  Printf.sprintf "%04d-%02d-%02d %02d:%02d" (tm.Unix.tm_year + 1900) (tm.tm_mon + 1) tm.tm_mday
    tm.tm_hour tm.tm_min

let describe ~now ~clock ~running recorded =
  let token, last_error =
    match recorded with Some r -> (r.token, r.last_error) | None -> (None, None)
  in
  let validity =
    match token with
    | Some t when t.expires_at > now -> "token valid until " ^ clock t.expires_at
    | Some t -> "token expired at " ^ clock t.expires_at
    | None -> "no token minted yet"
  in
  String.concat "; "
    ((validity :: (if running then [] else [ "refresher not running" ]))
     @ Option.to_list (Option.map (fun e -> "last refresh failed: " ^ e) last_error))

let say message =
  Printf.printf "%s %s\n%!" (clock (Unix.gettimeofday ())) message

let serve ~paths ~declaration_path ~machine ~rotate =
  let operation = "credentials serve" in
  let* declaration = Declaration.load declaration_path in
  let name = Declaration.name declaration in
  let* app =
    Option.to_result ~none:(refused operation "the declaration has no [credentials.github]")
      (Declaration.github_credential declaration)
  in
  (* The only read of the key's source: every later signature uses this. Said
     first, so a launch that times out names what it was waiting for. *)
  say ("reading the App key from " ^ Secret.describe (Github_credential.private_key app));
  let key = ref "" in
  let* () = Secret.with_value (Github_credential.private_key app) ~f:(fun value -> key := value; Ok ()) in
  let reader _ = Ok !key in
  match Daemon.hold ~pid_file:(pid_file paths name) with
  | None -> Error (refused operation "a token refresher is already running")
  | Some fd ->
      Daemon.ready fd;
      say "holding the App key";
      let rotate () =
        let* current = Declaration.load declaration_path in
        (* Without the table a rotation would do nothing and still succeed. *)
        if Declaration.github_credential current = None then
          Error
            (refused "refresh GitHub token"
               "the declaration no longer has [credentials.github]; restart the workbench")
        else rotate ~reader current
      in
      let rec loop () =
        match tick ~paths ~name ~now:(Unix.gettimeofday ()) ~machine:(machine name) ~rotate with
        | Machine_gone ->
            say "the machine no longer runs; stopping";
            Ok ()
        | outcome ->
            (match outcome with
             | Refreshed -> (
                 match load ~paths name with
                 | Ok (Some { token = Some t; _ }) -> say ("refreshed; valid until " ^ clock t.expires_at)
                 | Ok _ | Error _ -> say "refreshed")
             | Failed error -> say ("refresh failed: " ^ Ade_error.to_string error)
             | Not_due | Busy | Machine_gone -> ());
            Unix.sleepf 60.;
            loop ()
      in
      loop ()
