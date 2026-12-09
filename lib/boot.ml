type purpose = Work | Maintenance

type services = {
  start_agent :
    name:Workbench_name.t ->
    mode:Ssh_agent.mode ->
    (Ssh_agent.t, Ade_error.t) result;
  stop_agent : Ssh_agent.t -> (unit, Ade_error.t) result;
  install_credentials :
    smolvm:Smolvm.t -> name:Workbench_name.t -> Declaration.t -> (unit, Ade_error.t) result;
  sync_repos : smolvm:Smolvm.t -> Declaration.t -> (unit, Ade_error.t) result;
  start_proxy : Declaration.t -> (Egress_guard.binding option, Ade_error.t) result;
  ensure_proxy : Declaration.t -> (unit, Ade_error.t) result;
  stop_proxy : Workbench_name.t -> (unit, Ade_error.t) result;
  ensure_refresher : Declaration.t -> (unit, Ade_error.t) result;
  stop_refresher : Workbench_name.t -> (unit, Ade_error.t) result;
}

let ( let* ) = Result.bind

let refused reason = Ade_error.Operation_refused { operation = "start"; reason }
let warning message = prerr_endline ("ade: warning: " ^ message)

(* git config exits 1 for a key that is not set, so a repository without an
   origin is one the token need not reach; any other failure is an error. The
   URL is then asked of git as it will use it, with url.*.insteadOf applied. *)
let github_repositories ~runner ~git ~warn sources =
  let read directory args =
    let* output = Host_git.output ~runner ~git ~directory args in
    match output.Process_runner.status with
    | 0 -> Ok (Some (String.trim output.stdout))
    | 1 -> Ok None
    | status ->
        Error
          (Ade_error.Runtime_failed
             { argv = git :: "-C" :: directory :: args; status; stderr = output.stderr })
  in
  let origin directory =
    let* configured = read directory [ "config"; "--get"; "remote.origin.url" ] in
    match configured with
    | None -> Ok None
    | Some _ -> (
        let* url = read directory [ "ls-remote"; "--get-url"; "origin" ] in
        let url = Option.value url ~default:"" in
        match Github_credential.repository_of_remote url with
        | Some repository -> Ok (Some repository)
        | None ->
            warn
              (Printf.sprintf
                 "%s: origin %s is not a github.com remote; the GitHub token does not reach it"
                 directory url);
            Ok None)
  in
  let* repositories =
    List.fold_left
      (fun acc directory ->
        let* acc = acc in
        let* repository = origin directory in
        Ok (Option.to_list repository @ acc))
      (Ok []) sources
  in
  Ok (List.sort_uniq String.compare repositories)

let github_config ?reader ~paths declaration app =
  let* repos = Host_mount.repos_for_declaration ~paths declaration in
  let* git =
    match Process_runner.find_executable "git" with
    | Some git -> Ok git
    | None -> Error (Ade_error.Runtime_unavailable { executable = "git" })
  in
  let* repositories =
    github_repositories ~runner:Process_runner.run ~git ~warn:warning
      (List.map (fun (repo : Host_mount.repo) -> repo.source) repos)
  in
  (* One token covers one account. When the origins span several, the
     installation's own account is asked for and only its repositories kept;
     the rest are named rather than silently left out. *)
  let owners =
    List.sort_uniq String.compare
      (List.map (fun r -> String.lowercase_ascii (List.hd (String.split_on_char '/' r))) repositories)
  in
  let* repositories =
    match owners with
    | [] | [ _ ] -> Ok repositories
    | _ :: _ :: _ ->
        let* account =
          Credential_flow.installation_account ?reader app ~now:(Unix.gettimeofday ()) ()
        in
        let kept, others = Github_credential.within_account ~account repositories in
        List.iter
          (fun repository ->
            warning
              (Printf.sprintf
                 "%s is not under %s, the account the GitHub App is installed on; the token does not reach it"
                 repository account))
          others;
        Ok kept
  in
  Result.map_error (fun error -> Ade_error.Github_failed error)
    (Github_credential.scope app ~repositories)

let install_github ?reader ~paths ~smolvm ~name declaration =
  match Declaration.github_credential declaration with
  | None -> Ok ()
  | Some app ->
      let* config = github_config ?reader ~paths declaration app in
      (* Right after boot tmpfs is empty and this is the first generation; on
         a refresh of a running workbench it is the one after the active one.
         Only the number of the previous generation is used. *)
      let* active = Credential_installer.active_generation ~smolvm ~name in
      let previous =
        Option.map
          (fun number ->
            { Credential.number; provider = Credential.Github; expires_at = 0.0;
              installed_at = 0.0 })
          active
      in
      let now = Unix.gettimeofday () in
      let* rotation = Credential_flow.rotate_github ?reader ~smolvm ~name ~config ~now ~previous () in
      (* What the refresher and ade status go by: the guest keeps only the
         generation number. *)
      Token_refresher.save ~paths name
        { Token_refresher.token =
            Some { expires_at = rotation.Credential_flow.generation.Credential.expires_at;
                   refreshed_at = now };
          last_error = None }

(* pass returns the whole entry, trailing newline included, and a key is one
   line; the guest reads the file verbatim, so the newline is dropped here. *)
let install_anthropic ~smolvm ~name declaration =
  match Declaration.anthropic_api_key_ref declaration with
  | None -> Ok ()
  | Some reference ->
      let* key =
        Result.map_error
          (fun reason -> refused ("credentials.anthropic.api_key_ref: " ^ reason))
          (Secret.of_reference reference)
      in
      Secret.with_value key ~f:(fun value ->
          Credential_installer.install_key ~smolvm ~name ~file:"anthropic"
            ~value:(String.trim value))

let install_credentials ~paths ~smolvm ~name declaration =
  let* () = install_github ~paths ~smolvm ~name declaration in
  install_anthropic ~smolvm ~name declaration

(* git is looked up only when there is something to bundle; with no
   repositories the sync just clears the inbox and the record. *)
let sync_repos ~paths ~smolvm declaration =
  let* repos = Host_mount.repos_for_declaration ~paths declaration in
  let* git =
    match repos, Process_runner.find_executable "git" with
    | [], _ -> Ok "git"
    | _, Some git -> Ok git
    | _, None -> Error (Ade_error.Runtime_unavailable { executable = "git" })
  in
  Repo_sync.sync ~smolvm ~runner:Process_runner.run ~git ~paths
    ~name:(Declaration.name declaration) repos

let default_services ~paths =
  {
    start_agent =
      (fun ~name ~mode -> Ssh_agent.start ~paths ~name ~mode ());
    stop_agent = (fun agent -> Ssh_agent.stop agent);
    install_credentials = install_credentials ~paths;
    sync_repos = sync_repos ~paths;
    start_proxy = (fun declaration -> Net.start ~paths declaration);
    ensure_proxy = (fun declaration -> Net.ensure ~paths declaration);
    stop_proxy = (fun name -> Net.stop ~paths name);
    ensure_refresher = (fun declaration -> Token_refresher.ensure ~paths declaration);
    stop_refresher = (fun name -> Token_refresher.stop ~paths name);
  }

(* The record is three lines: socket, pid, and whether an identity is loaded.
   It holds no secret; the socket path is a capability, so the file is 0600
   inside the 0700 state directory. *)
let write_record path agent =
  let* () = State_paths.ensure_dir (Filename.dirname path) in
  let payload =
    Printf.sprintf "%s\n%s\n%b\n" (Ssh_agent.socket_path agent) (Ssh_agent.pid agent)
      (Ssh_agent.is_populated agent)
  in
  try
    let temporary = path ^ ".tmp" in
    let fd = Unix.openfile temporary [ Unix.O_CREAT; Unix.O_TRUNC; Unix.O_WRONLY ] 0o600 in
    let written = Unix.write_substring fd payload 0 (String.length payload) in
    Unix.close fd;
    if written <> String.length payload then Error (refused "short write of the agent record")
    else (
      Unix.rename temporary path;
      Ok ())
  with Unix.Unix_error (error, _, _) -> Error (refused (Unix.error_message error))

let read_record path =
  if not (Sys.file_exists path) then None
  else
    try
      let channel = open_in path in
      let socket = input_line channel in
      let pid = input_line channel in
      let populated = bool_of_string (input_line channel) in
      close_in channel;
      Some (Ssh_agent.of_record ~socket ~pid ~populated)
    with Sys_error _ | End_of_file | Invalid_argument _ -> None

let release_agent ~services ~paths name =
  let path = State_paths.ssh_agent_file paths name in
  let result =
    match read_record path with
    (* An agent whose socket is gone is already dead. Its pid may since have
       been reused by an unrelated process, so it is not signalled. *)
    | Some agent when Sys.file_exists (Ssh_agent.socket_path agent) ->
        services.stop_agent agent
    | Some _ | None -> Ok ()
  in
  let* () = result in
  (try Sys.remove path with Sys_error _ -> ());
  Ok ()

let start_agent ~services ~paths ~name ~purpose declaration =
  match Declaration.ssh declaration with
  | Declaration.Disabled -> Ok None
  | Declaration.Dedicated_agent { key_ref } ->
      let mode = match purpose with
        | Maintenance -> Ssh_agent.Empty
        | Work -> Ssh_agent.With_identity key_ref in
      let* agent = services.start_agent ~name ~mode in
      (match write_record (State_paths.ssh_agent_file paths name) agent with
       | Ok () -> Ok (Some agent)
       | Error cause -> (
           match services.stop_agent agent with
           | Ok () -> Error cause
           | Error cleanup -> Error (Ade_error.Rollback_failed { cause; cleanup = [ cleanup ] })))

(* Everything ADE runs on the host for a workbench, released together. *)
let release ~services ~paths name =
  let agent = release_agent ~services ~paths name in
  let proxy = services.stop_proxy name in
  let refresher = services.stop_refresher name in
  let* () = agent in
  let* () = proxy in
  refresher

let start ~services ~smolvm ~paths ~purpose declaration =
  let name = Declaration.name declaration in
  (* A leftover agent from a run that died is stopped, never reused: it may
     hold an identity this start should not have. *)
  let* () = release ~services ~paths name in
  let* agent = start_agent ~services ~paths ~name ~purpose declaration in
  let rollback cause results =
    match List.filter_map (function Ok () -> None | Error error -> Some error) results with
    | [] -> Error cause
    | cleanup -> Error (Ade_error.Rollback_failed { cause; cleanup })
  in
  (* The proxy is up before the machine boots, so the guest is never running
     without the only route it is allowed to use; provisioning needs it too. *)
  match services.start_proxy declaration with
  | Error error ->
      rollback error [ release ~services ~paths name ]
  | Ok egress_guard -> (
      let ssh_auth_sock = Option.map Ssh_agent.socket_path agent in
      match Smolvm.start ?ssh_auth_sock ?egress_guard smolvm name with
      | Error error ->
          (* A failed start command may have booted the VM before reporting failure. *)
          let stopped = Smolvm.stop smolvm name in
          let released = release ~services ~paths name in
          rollback error [ stopped; released ]
      | Ok () -> (
          let configured =
            let* () =
              match egress_guard with
              | None -> Ok ()
              | Some _ -> Net.mark_started ~paths name
            in
            let* () = Net.configure_guest ~smolvm ~name declaration in
            match purpose with
            | Maintenance -> Ok ()
            | Work ->
                let* () = services.sync_repos ~smolvm declaration in
                let* () = services.install_credentials ~smolvm ~name declaration in
                (* It reads the App key now, while the read that minted the
                   first token has left gpg-agent unlocked. *)
                services.ensure_refresher declaration
          in
          match configured with
          | Ok () -> Ok ()
          | Error error ->
              (* A workbench without its declared credentials is not what was
                 asked for; leave it stopped so a retry starts from scratch. *)
              let stopped = Smolvm.stop smolvm name in
              let released = release ~services ~paths name in
              rollback error [ stopped; released ]))

let stop ~services ~smolvm ~paths name =
  let* () = Smolvm.stop smolvm name in
  release ~services ~paths name
