let ( let* ) = Result.bind

let threshold = 900.
let due ~now ~expires_at = expires_at -. now < threshold

type record = { expires_at : float; refreshed_at : float; last_error : string option }

let invalid path reason =
  Ade_error.Runtime_output_invalid { context = path; reason }

let to_json record =
  `Assoc
    [ ("expires_at", `Float record.expires_at);
      ("refreshed_at", `Float record.refreshed_at);
      ("last_error", match record.last_error with None -> `Null | Some error -> `String error) ]

let of_json file json =
  let module J = Yojson.Safe.Util in
  try
    Ok
      { expires_at = J.to_number (J.member "expires_at" json);
        refreshed_at = J.to_number (J.member "refreshed_at" json);
        last_error = J.to_string_option (J.member "last_error" json) }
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
   the whole new one. *)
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

let tick ~paths ~name ~now ~machine ~rotate =
  match machine () with
  | Ok (Smolvm.Absent | Created | Stopped | Stopping) -> Machine_gone
  | Ok (Running | Booting | Failed _) | Error _ -> (
      (* An unreadable record is not trusted to say the token is fresh. *)
      let recorded = match load ~paths name with Ok recorded -> recorded | Error _ -> None in
      let is_due =
        match recorded with Some r -> due ~now ~expires_at:r.expires_at | None -> true
      in
      if not is_due then Not_due
      else
        match Workbench_lock.acquire paths name with
        | Error _ -> Busy
        | Ok lock -> (
            let rotated = Fun.protect ~finally:(fun () -> Workbench_lock.release lock) rotate in
            match rotated with
            | Ok () -> Refreshed
            | Error error ->
                Option.iter
                  (fun r ->
                    ignore (save ~paths name { r with last_error = Some (Ade_error.to_string error) }))
                  recorded;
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
  match recorded with
  | None -> "no token minted yet"
  | Some r ->
      let validity = if r.expires_at > now then "token valid until " else "token expired at " in
      String.concat "; "
        ((validity ^ clock r.expires_at)
         :: (if running then [] else [ "refresher not running" ])
         @ Option.to_list (Option.map (fun e -> "last refresh failed: " ^ e) r.last_error))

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
        rotate ~reader current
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
                 | Ok (Some r) -> say ("refreshed; valid until " ^ clock r.expires_at)
                 | Ok None | Error _ -> say "refreshed")
             | Failed error -> say ("refresh failed: " ^ Ade_error.to_string error)
             | Not_due | Busy | Machine_gone -> ());
            Unix.sleepf 60.;
            loop ()
      in
      loop ()
