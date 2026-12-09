open Ade

(* One ordered log of everything that happens, host effects and runtime calls
   alike, so the tests can assert sequence: agent before boot, credentials
   after it, and undo in reverse. *)
type world = {
  mutable log : string list;
  mutable start_env : (string * string) list;
  mutable fail_start : bool;
  mutable fail_credentials : bool;
  mutable agent_mode : Ssh_agent.mode option;
  mutable agent_identity : string option;
  mutable fail_refresher : bool;
  mutable refresher_stops : int;
}

let fresh () =
  {
    log = [];
    start_env = [];
    fail_start = false;
    fail_credentials = false;
    agent_mode = None;
    agent_identity = None;
    fail_refresher = false;
    refresher_stops = 0;
  }

let note world entry = world.log <- entry :: world.log
let events world = List.rev world.log

let ok = Ok { Process_runner.status = 0; stdout = ""; stderr = "" }

let runner world request =
  match request.Process_runner.argv with
  | "machine" :: "start" :: _ ->
      note world "machine start";
      world.start_env <- request.Process_runner.env;
      if world.fail_start then
        Ok { Process_runner.status = 1; stdout = ""; stderr = "boot failed" }
      else ok
  | "machine" :: verb :: _ ->
      note world ("machine " ^ verb);
      ok
  | _ -> ok

(* The agent's socket is a real file, so release sees a live agent and stops
   it, the way it would on a host. *)
let socket_file () =
  let path = Filename.temp_file "ade-agent-" ".sock" in
  path

let services world =
  {
    Boot.start_agent =
      (fun ~name:_ ~mode ->
        world.agent_mode <- Some mode;
        world.agent_identity <- (match mode with Ssh_agent.Empty -> None
          | Ssh_agent.With_identity identity -> Some (Secret.describe identity));
        note world "agent start";
        Ok
          (Ssh_agent.of_record ~socket:(socket_file ()) ~pid:"4242"
             ~populated:(match mode with Ssh_agent.Empty -> false | Ssh_agent.With_identity _ -> true)));
    stop_agent =
      (fun _ ->
        note world "agent stop";
        Ok ());
    install_credentials =
      (fun ~smolvm:_ ~name:_ _ ->
        note world "credentials";
        if world.fail_credentials then
          Error (Ade_error.Operation_refused { operation = "credentials"; reason = "boom" })
        else Ok ());
    sync_repos =
      (fun ~smolvm:_ _ ->
        note world "repos";
        Ok ());
    (* Only a proxied declaration starts a proxy, so only that is noted; the
       release at every start and stop is silent. *)
    start_proxy =
      (fun declaration ->
        match Declaration.network declaration with
        | Declaration.Proxied { proxy; _ } ->
            note world "proxy start";
            (match Egress_guard.listen ~proxy () with
             | Ok (binding, socket) -> Unix.close socket; Ok (Some binding)
             | Error reason -> Alcotest.fail reason)
        | _ -> Ok None);
    ensure_proxy = (fun _ -> Ok ());
    stop_proxy = (fun _ -> Ok ());
    (* Like the proxy, only a declaration with a GitHub App runs one. *)
    ensure_refresher =
      (fun declaration ->
        match Declaration.github_credential declaration with
        | None -> Ok ()
        | Some _ ->
            note world "refresher";
            if world.fail_refresher then
              Error (Ade_error.Operation_refused { operation = "start refresher"; reason = "boom" })
            else Ok ());
    stop_refresher = (fun _ -> world.refresher_stops <- world.refresher_stops + 1; Ok ());
  }

let temp_root () =
  let path = Filename.temp_file "ade-boot-" "" in
  Sys.remove path;
  path

let declaration_with ?(network = "posture = \"sealed\"") ~ssh () =
  let path = Filename.temp_file "ade-boot-" ".toml" in
  let channel = open_out path in
  output_string channel
    (Printf.sprintf
       {|name = "work"
image = "docker.io/library/ade@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

[resources]
cpus = 2
memory_mib = 2048
overlay_gib = 8
workspace_gib = 16

[network]
%s

%s

|}
       network ssh);
  close_out channel;
  match Declaration.load path with
  | Ok declaration -> declaration
  | Error error -> Alcotest.failf "declaration: %s" (Ade_error.to_string error)

let with_agent () = declaration_with ~ssh:"[ssh]\nmode = \"dedicated_agent\"\nkey_ref = \"pass:ade/work-ssh\"" ()
let without_agent () = declaration_with ~ssh:"[ssh]\nmode = \"disabled\"" ()
let with_github () =
  declaration_with
    ~ssh:"[ssh]\nmode = \"disabled\"\n\n[credentials.github]\napp_id = \"1\"\n\
          installation_id = \"2\"\nprivate_key_path = \"file:/unused\"\n\
          permissions = { contents = \"read\" }" ()
let proxied () =
  declaration_with
    ~network:"posture = \"proxied\"\nhosts = [\"github.com\"]\nproxy = \"127.0.0.1:3128\""
    ~ssh:"[ssh]\nmode = \"disabled\"" ()

let setup () =
  let world = fresh () in
  let smolvm = Smolvm.make ~executable:"/usr/bin/true" ~runner:(runner world) in
  let paths = State_paths.make ~root:(temp_root ()) () in
  (world, smolvm, paths)

let contains haystack needle =
  let hl = String.length haystack and nl = String.length needle in
  let rec scan i = i + nl <= hl && (String.sub haystack i nl = needle || scan (i + 1)) in
  nl = 0 || scan 0

let name declaration = Declaration.name declaration

let start ?(purpose = Boot.Work) world smolvm paths declaration =
  Boot.start ~services:(services world) ~smolvm ~paths ~purpose
    declaration

let record_exists paths declaration =
  Sys.file_exists (State_paths.ssh_agent_file paths (name declaration))

let expect_ok label = function
  | Ok () -> ()
  | Error error -> Alcotest.failf "%s: %s" label (Ade_error.to_string error)

let expect_error label = function
  | Ok () -> Alcotest.failf "%s: expected failure" label
  | Error _ -> ()

let log = Alcotest.(list string)

(* The agent must exist before boot, since the runtime forwards its socket at
   start; credentials need a running guest. *)
let work_start_orders_agent_boot_credentials () =
  let world, smolvm, paths = setup () in
  let declaration = with_agent () in
  expect_ok "start" (start world smolvm paths declaration);
  Alcotest.check log "order" [ "agent start"; "machine start"; "repos"; "credentials" ] (events world);
  Alcotest.(check bool) "populated" true (match world.agent_mode with Some (Ssh_agent.With_identity _) -> true | _ -> false);
  Alcotest.(check (option string)) "declared identity" (Some "pass entry ade/work-ssh")
    world.agent_identity;
  Alcotest.(check bool) "socket forwarded" true (List.mem_assoc "SSH_AUTH_SOCK" world.start_env);
  Alcotest.(check bool) "recorded" true (record_exists paths declaration)

(* The token reaches the GitHub origins of the declared repositories: not a
   repository whose origin is elsewhere, and nothing for one with no origin. *)
let token_scope_follows_repo_origins () =
  let git = Option.get (Process_runner.find_executable "git") in
  let repo origin =
    let directory = Filename.temp_dir "ade-origin-" "" in
    let run args =
      Result.get_ok (Host_git.run ~runner:Process_runner.run ~git ~directory args) in
    run [ "init"; "-q" ];
    Option.iter (fun url -> run [ "remote"; "add"; "origin"; url ]) origin;
    directory
  in
  let shorthand = repo (Some "gh:owner/d") in
  ignore
    (Host_git.run ~runner:Process_runner.run ~git ~directory:shorthand
       [ "config"; "url.https://github.com/.insteadOf"; "gh:" ]);
  let elsewhere = repo (Some "git@gitlab.com:owner/c.git") in
  let alias = repo (Some "git@github-work:owner/e.git") in
  let sources =
    [ repo (Some "https://github.com/owner/b"); repo (Some "git@github.com:owner/a.git");
      repo None; elsewhere; alias; shorthand; repo (Some "ssh://git@github.com/owner/a") ]
  in
  let warnings = ref [] in
  let warn message = warnings := message :: !warnings in
  match Boot.github_repositories ~runner:Process_runner.run ~git ~warn sources with
  | Error error -> Alcotest.fail (Ade_error.to_string error)
  | Ok names ->
      Alcotest.(check (list string)) "github origins" [ "owner/a"; "owner/b"; "owner/d" ] names;
      (* A repository with no origin needs no GitHub; one whose origin cannot
         be read as GitHub is named, since it may have been meant to. *)
      Alcotest.(check int) "warned twice" 2 (List.length !warnings);
      List.iter
        (fun directory ->
          Alcotest.(check bool) directory true
            (List.exists (fun w -> contains w directory) !warnings))
        [ elsewhere; alias ]

(* A maintenance window boots an untrusted guest: no identity, no credentials. *)
let maintenance_start_is_unarmed () =
  let world, smolvm, paths = setup () in
  let declaration = with_agent () in
  expect_ok "start" (start ~purpose:Boot.Maintenance world smolvm paths declaration);
  Alcotest.check log "order" [ "agent start"; "machine start" ] (events world);
  Alcotest.(check bool) "empty" true (world.agent_mode = Some Ssh_agent.Empty);
  Alcotest.(check (option string)) "no identity" None world.agent_identity

let no_agent_without_ssh () =
  let world, smolvm, paths = setup () in
  let declaration = without_agent () in
  expect_ok "start" (start world smolvm paths declaration);
  Alcotest.check log "order" [ "machine start"; "repos"; "credentials" ] (events world);
  Alcotest.(check bool) "no socket" false (List.mem_assoc "SSH_AUTH_SOCK" world.start_env);
  Alcotest.(check bool) "no record" false (record_exists paths declaration)

let failed_boot_stops_the_agent () =
  let world, smolvm, paths = setup () in
  let declaration = with_agent () in
  world.fail_start <- true;
  expect_error "start" (start world smolvm paths declaration);
  Alcotest.check log "undone" [ "agent start"; "machine start"; "machine stop"; "agent stop" ] (events world);
  Alcotest.(check bool) "forgotten" false (record_exists paths declaration)

(* Without its credentials the workbench is not what was declared, so it is
   left stopped and a retry starts from scratch. *)
let failed_credentials_stop_machine_and_agent () =
  let world, smolvm, paths = setup () in
  let declaration = with_agent () in
  world.fail_credentials <- true;
  expect_error "start" (start world smolvm paths declaration);
  Alcotest.check log "undone"
    [ "agent start"; "machine start"; "repos"; "credentials"; "machine stop"; "agent stop" ]
    (events world);
  Alcotest.(check bool) "forgotten" false (record_exists paths declaration)

(* The refresher keeps the token valid from the first one on, so it starts
   once that token is in the guest. *)
let github_start_runs_the_refresher_last () =
  let world, smolvm, paths = setup () in
  expect_ok "start" (start world smolvm paths (with_github ()));
  Alcotest.check log "order" [ "machine start"; "repos"; "credentials"; "refresher" ]
    (events world)

(* A workbench whose token would lapse within the hour is not what was asked
   for either. *)
let failed_refresher_stops_the_machine () =
  let world, smolvm, paths = setup () in
  world.fail_refresher <- true;
  expect_error "start" (start world smolvm paths (with_github ()));
  Alcotest.check log "undone"
    [ "machine start"; "repos"; "credentials"; "refresher"; "machine stop" ] (events world)

let maintenance_runs_no_refresher () =
  let world, smolvm, paths = setup () in
  expect_ok "start" (start ~purpose:Boot.Maintenance world smolvm paths (with_github ()));
  Alcotest.check log "order" [ "machine start" ] (events world)

let stop_stops_the_refresher () =
  let world, smolvm, paths = setup () in
  let declaration = with_github () in
  expect_ok "start" (start world smolvm paths declaration);
  world.refresher_stops <- 0;
  expect_ok "stop" (Boot.stop ~services:(services world) ~smolvm ~paths (name declaration));
  Alcotest.(check int) "stopped" 1 world.refresher_stops

(* A record left by a process that died is stopped, never reused. *)
let leftover_agent_is_stopped_first () =
  let world, smolvm, paths = setup () in
  let declaration = with_agent () in
  expect_ok "first" (start world smolvm paths declaration);
  world.log <- [];
  expect_ok "second" (start world smolvm paths declaration);
  Alcotest.check log "replaced"
    [ "agent stop"; "agent start"; "machine start"; "repos"; "credentials" ] (events world)

(* A dead agent's pid may belong to another process by now. *)
let dead_agent_is_not_signalled () =
  let world, smolvm, paths = setup () in
  let declaration = with_agent () in
  expect_ok "start" (start world smolvm paths declaration);
  (match Boot.release_agent ~services:(services world) ~paths (name declaration) with
   | _ -> ());
  world.log <- [];
  let path = State_paths.ssh_agent_file paths (name declaration) in
  let channel = open_out path in
  output_string channel "/nonexistent/agent.sock\n4242\ntrue\n";
  close_out channel;
  expect_ok "release" (Boot.release_agent ~services:(services world) ~paths (name declaration));
  Alcotest.check log "not signalled" [] (events world);
  Alcotest.(check bool) "forgotten" false (Sys.file_exists path)

let stop_halts_machine_then_agent () =
  let world, smolvm, paths = setup () in
  let declaration = with_agent () in
  expect_ok "start" (start world smolvm paths declaration);
  world.log <- [];
  expect_ok "stop" (Boot.stop ~services:(services world) ~smolvm ~paths (name declaration));
  Alcotest.check log "order" [ "machine stop"; "agent stop" ] (events world);
  Alcotest.(check bool) "forgotten" false (record_exists paths declaration)

(* The proxy is the machine's only route, so it is up before the machine
   boots, and the guest is told about it before any credential arrives. *)
let proxied_start_runs_the_proxy_first () =
  let world, smolvm, paths = setup () in
  expect_ok "start" (start world smolvm paths (proxied ()));
  Alcotest.check log "order"
    [ "proxy start"; "machine start"; "machine exec"; "machine exec"; "repos"; "credentials" ]
    (events world);
  Alcotest.(check bool) "host mediation token" true
    (List.mem_assoc "SMOLVM_INTERCEPTOR_TOKEN" world.start_env)

let unproxied_start_writes_no_proxy_config () =
  let world, smolvm, paths = setup () in
  expect_ok "start" (start world smolvm paths (without_agent ()));
  Alcotest.check log "order" [ "machine start"; "repos"; "credentials" ] (events world)

let failed_agent_release_keeps_recovery_record () =
  let world, smolvm, paths = setup () in
  let declaration = with_agent () in
  expect_ok "start" (start world smolvm paths declaration);
  let services = { (services world) with stop_agent = (fun _ ->
      Error (Ade_error.Operation_refused { operation = "stop agent"; reason = "busy" })) } in
  expect_error "release" (Boot.release_agent ~services ~paths (name declaration));
  Alcotest.(check bool) "record retained" true (record_exists paths declaration)

let failed_rollback_reports_both_causes () =
  let world, _, paths = setup () in
  let declaration = with_agent () in
  world.fail_credentials <- true;
  let smolvm = Smolvm.make ~executable:"fake" ~runner:(fun request ->
      match request.Process_runner.argv with
      | "machine" :: "stop" :: _ ->
          Ok { Process_runner.status = 1; stdout = ""; stderr = "stop failed" }
      | _ -> runner world request) in
  match start world smolvm paths declaration with
  | Ok () -> Alcotest.fail "expected failure"
  | Error error ->
      let message = Ade_error.to_string error in
      Alcotest.(check bool) "both causes" true
        (String.length message > String.length "credentials refused: boom"
         && String.contains message '1')

let failure_paths_preserve_recovery_evidence () =
  Hegel.run_hegel_test ~database_key:"boot-ownership" (fun tc ->
      let fail_start = Hegel.draw ~label:"fail_start" tc (Hegel.Generators.booleans ()) in
      let fail_credentials = Hegel.draw ~label:"fail_credentials" tc (Hegel.Generators.booleans ()) in
      let fail_vm_stop = Hegel.draw ~label:"fail_vm_stop" tc (Hegel.Generators.booleans ()) in
      let fail_agent_stop = Hegel.draw ~label:"fail_agent_stop" tc (Hegel.Generators.booleans ()) in
      let vm_live = ref false and agent_live = ref false in
      let socket = socket_file () in
      let paths = State_paths.make ~root:(temp_root ()) () in
      let declaration = with_agent () in
      let error reason = Error (Ade_error.Operation_refused { operation = "probe"; reason }) in
      let services = {
        Boot.start_agent = (fun ~name:_ ~mode:_ -> agent_live := true;
          Ok (Ssh_agent.of_record ~socket ~pid:"4242" ~populated:true));
        stop_agent = (fun _ -> if fail_agent_stop then error "agent stop"
          else (agent_live := false; Ok ()));
        install_credentials = (fun ~smolvm:_ ~name:_ _ ->
          if fail_credentials then error "credentials" else Ok ());
        sync_repos = (fun ~smolvm:_ _ -> Ok ());
        start_proxy = (fun _ -> Ok None);
        ensure_proxy = (fun _ -> Ok ());
        stop_proxy = (fun _ -> Ok ());
        ensure_refresher = (fun _ -> Ok ());
        stop_refresher = (fun _ -> Ok ()) } in
      let smolvm = Smolvm.make ~executable:"fake" ~runner:(fun request ->
          match request.Process_runner.argv with
          | "machine" :: "start" :: _ ->
              if fail_start then error "start" else (vm_live := true; ok)
          | "machine" :: "stop" :: _ ->
              if fail_vm_stop then error "vm stop" else (vm_live := false; ok)
          | _ -> ok) in
      Fun.protect ~finally:(fun () ->
          Sys.remove socket;
          ignore (Bos.OS.Dir.delete ~recurse:true (Fpath.v (State_paths.root paths)));
          Sys.remove (Declaration.path declaration)) (fun () ->
          let result = Boot.start ~services ~smolvm ~paths ~purpose:Boot.Work declaration in
          Hegel.require tc (Result.is_error result = (fail_start || fail_credentials));
          match result with
          | Ok () -> Hegel.require tc (!vm_live && !agent_live)
          | Error error ->
              if !agent_live then Hegel.require tc (record_exists paths declaration);
              if !agent_live || !vm_live then
                Hegel.require tc (match error with Ade_error.Rollback_failed _ -> true | _ -> false)))

let () =
  Alcotest.run "boot"
    [
      ( "start",
        [ Alcotest.test_case "work" `Quick work_start_orders_agent_boot_credentials;
          Alcotest.test_case "token scope" `Quick token_scope_follows_repo_origins;
          Alcotest.test_case "maintenance" `Quick maintenance_start_is_unarmed;
          Alcotest.test_case "no ssh" `Quick no_agent_without_ssh;
          Alcotest.test_case "leftover agent" `Quick leftover_agent_is_stopped_first;
          Alcotest.test_case "dead agent" `Quick dead_agent_is_not_signalled;
          Alcotest.test_case "proxied" `Quick proxied_start_runs_the_proxy_first;
          Alcotest.test_case "not proxied" `Quick unproxied_start_writes_no_proxy_config;
          Alcotest.test_case "refresher" `Quick github_start_runs_the_refresher_last;
          Alcotest.test_case "maintenance refresher" `Quick maintenance_runs_no_refresher ] );
      ( "rollback",
        [ Alcotest.test_case "ownership property" `Quick failure_paths_preserve_recovery_evidence;
          Alcotest.test_case "release keeps record" `Quick failed_agent_release_keeps_recovery_record;
          Alcotest.test_case "rollback failures" `Quick failed_rollback_reports_both_causes;
          Alcotest.test_case "boot fails" `Quick failed_boot_stops_the_agent;
          Alcotest.test_case "credentials fail" `Quick failed_credentials_stop_machine_and_agent;
          Alcotest.test_case "refresher fails" `Quick failed_refresher_stops_the_machine ] );
      ( "stop",
        [ Alcotest.test_case "order" `Quick stop_halts_machine_then_agent;
          Alcotest.test_case "refresher" `Quick stop_stops_the_refresher ] );
    ]
