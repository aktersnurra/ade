open Ade

let name = Result.get_ok (Workbench_name.of_string "work")

let temp_paths () =
  let path = Filename.temp_file "ade-refresher-" "" in
  Sys.remove path;
  State_paths.make ~root:path ()

let due_exactly_when_less_than_the_threshold_remains () =
  Hegel.run_hegel_test ~database_key:"refresher-due" (fun tc ->
      let finite = Hegel.Generators.floats ~min_value:0. ~max_value:4e9 () in
      let now = Hegel.draw ~label:"now" tc finite in
      let expires_at = Hegel.draw ~label:"expires_at" tc finite in
      Hegel.require tc
        (Token_refresher.due ~now ~expires_at = (expires_at -. now < Token_refresher.threshold)))

let threshold_is_a_quarter_hour () =
  Alcotest.(check (float 0.)) "threshold" 900. Token_refresher.threshold;
  Alcotest.(check bool) "expired is due" true (Token_refresher.due ~now:100. ~expires_at:50.);
  Alcotest.(check bool) "fresh is not" false (Token_refresher.due ~now:0. ~expires_at:3600.)

let record_round_trips () =
  Hegel.run_hegel_test ~database_key:"refresher-record" (fun tc ->
      let time = Hegel.Generators.floats ~min_value:0. ~max_value:4e9 () in
      let expires_at = Hegel.draw ~label:"expires_at" tc time in
      let refreshed_at = Hegel.draw ~label:"refreshed_at" tc time in
      let failed = Hegel.draw ~label:"failed" tc (Hegel.Generators.booleans ()) in
      let last_error =
        if failed then Some (Hegel.draw ~label:"error" tc (Hegel.Generators.text ~max_size:200 ()))
        else None
      in
      let minted = Hegel.draw ~label:"minted" tc (Hegel.Generators.booleans ()) in
      let paths = temp_paths () in
      let token = if minted then Some { Token_refresher.expires_at; refreshed_at } else None in
      let record = { Token_refresher.token; last_error } in
      Hegel.require tc (Token_refresher.save ~paths name record = Ok ());
      Hegel.require tc (Token_refresher.load ~paths name = Ok (Some record)))

let no_record_before_the_first_token () =
  let paths = temp_paths () in
  Alcotest.(check bool) "none" true (Token_refresher.load ~paths name = Ok None)

let record_is_private () =
  let paths = temp_paths () in
  let record = { Token_refresher.token = None; last_error = None } in
  Alcotest.(check bool) "saved" true (Token_refresher.save ~paths name record = Ok ());
  let mode = (Unix.stat (State_paths.github_token_file paths name)).Unix.st_perm in
  Alcotest.(check int) "0600" 0o600 mode

let record ?last_error expires_at =
  { Token_refresher.token = Some { expires_at; refreshed_at = expires_at -. 3600. }; last_error }

let expiry paths =
  match Token_refresher.load ~paths name with
  | Ok (Some { token = Some t; _ }) -> Some t.expires_at
  | _ -> None

let running () = Ok Smolvm.Running

(* A rotation as Boot.install_github does it: a new token and a clean record. *)
let rotation paths ~calls ~expires_at () =
  incr calls;
  Token_refresher.save ~paths name (record expires_at)

let outcome =
  Alcotest.testable
    (fun f -> function
      | Token_refresher.Not_due -> Format.pp_print_string f "not due"
      | Refreshed -> Format.pp_print_string f "refreshed"
      | Busy -> Format.pp_print_string f "busy"
      | Machine_gone -> Format.pp_print_string f "machine gone"
      | Failed e -> Format.fprintf f "failed: %s" (Ade_error.to_string e))
    ( = )

let a_fresh_token_is_left_alone () =
  let paths = temp_paths () in
  ignore (Token_refresher.save ~paths name (record 10_000.));
  let calls = ref 0 in
  let result =
    Token_refresher.tick ~paths ~name ~now:5_000. ~machine:running
      ~rotate:(rotation paths ~calls ~expires_at:20_000.)
  in
  Alcotest.check outcome "outcome" Token_refresher.Not_due result;
  Alcotest.(check int) "no rotation" 0 !calls

let a_token_near_expiry_is_replaced () =
  let paths = temp_paths () in
  ignore (Token_refresher.save ~paths name (record 10_000.));
  let calls = ref 0 in
  let result =
    Token_refresher.tick ~paths ~name ~now:9_500. ~machine:running
      ~rotate:(rotation paths ~calls ~expires_at:13_100.)
  in
  Alcotest.check outcome "outcome" Token_refresher.Refreshed result;
  Alcotest.(check int) "one rotation" 1 !calls;
  Alcotest.(check bool) "lock released" true
    (match Workbench_lock.acquire paths name with
     | Ok lock -> Workbench_lock.release lock; true
     | Error _ -> false)

let a_held_lock_skips_the_tick () =
  let paths = temp_paths () in
  ignore (Token_refresher.save ~paths name (record 10_000.));
  let calls = ref 0 in
  let lock = Result.get_ok (Workbench_lock.acquire paths name) in
  let result =
    Token_refresher.tick ~paths ~name ~now:9_500. ~machine:running
      ~rotate:(rotation paths ~calls ~expires_at:13_100.)
  in
  Workbench_lock.release lock;
  Alcotest.check outcome "outcome" Token_refresher.Busy result;
  Alcotest.(check int) "no rotation" 0 !calls

let a_failed_rotation_is_recorded () =
  let paths = temp_paths () in
  ignore (Token_refresher.save ~paths name (record 10_000.));
  let error = Ade_error.Operation_refused { operation = "mint"; reason = "GitHub said no" } in
  let result =
    Token_refresher.tick ~paths ~name ~now:9_500. ~machine:running
      ~rotate:(fun () -> Error error)
  in
  Alcotest.check outcome "outcome" (Token_refresher.Failed error) result;
  Alcotest.(check (option (float 0.))) "expiry kept" (Some 10_000.) (expiry paths);
  match Token_refresher.load ~paths name with
  | Ok (Some saved) ->
      Alcotest.(check (option string)) "error" (Some (Ade_error.to_string error)) saved.last_error
  | _ -> Alcotest.fail "no record"

(* An exception from signing or spawning must not end the refresher: the token
   would lapse with nothing left to renew it. *)
let a_raising_rotation_is_a_failure () =
  let paths = temp_paths () in
  ignore (Token_refresher.save ~paths name (record 10_000.));
  let result =
    Token_refresher.tick ~paths ~name ~now:9_500. ~machine:running
      ~rotate:(fun () -> raise (Sys_error "/tmp: No space left on device"))
  in
  (match result with
   | Token_refresher.Failed _ -> ()
   | _ -> Alcotest.fail "expected a failure");
  (match Token_refresher.load ~paths name with
   | Ok (Some { last_error = Some _; _ }) -> ()
   | _ -> Alcotest.fail "error not recorded");
  Alcotest.(check bool) "lock released" true
    (match Workbench_lock.acquire paths name with
     | Ok lock -> Workbench_lock.release lock; true
     | Error _ -> false)

(* The error joins the record as it is when the rotation gave up, read under
   the lock, never an older copy that would hide a newer token. *)
let a_failure_keeps_the_newest_expiry () =
  let paths = temp_paths () in
  ignore (Token_refresher.save ~paths name (record 10_000.));
  let error = Ade_error.Operation_refused { operation = "install"; reason = "guest gone" } in
  let result =
    Token_refresher.tick ~paths ~name ~now:9_500. ~machine:running
      ~rotate:(fun () ->
        ignore (Token_refresher.save ~paths name (record 20_000.));
        Error error)
  in
  Alcotest.check outcome "outcome" (Token_refresher.Failed error) result;
  Alcotest.(check (option (float 0.))) "newest expiry" (Some 20_000.) (expiry paths)

(* A workbench started before the record existed still shows why refreshing
   fails. *)
let a_failure_without_a_record_is_recorded () =
  let paths = temp_paths () in
  let error = Ade_error.Operation_refused { operation = "mint"; reason = "not installed" } in
  ignore
    (Token_refresher.tick ~paths ~name ~now:0. ~machine:running ~rotate:(fun () -> Error error));
  match Token_refresher.load ~paths name with
  | Ok (Some { token = None; last_error = Some _ }) -> ()
  | _ -> Alcotest.fail "failure not recorded"

let a_machine_that_stopped_ends_the_refresher () =
  List.iter
    (fun state ->
      let paths = temp_paths () in
      ignore (Token_refresher.save ~paths name (record 10_000.));
      let calls = ref 0 in
      let result =
        Token_refresher.tick ~paths ~name ~now:9_500. ~machine:(fun () -> Ok state)
          ~rotate:(rotation paths ~calls ~expires_at:13_100.)
      in
      Alcotest.check outcome "outcome" Token_refresher.Machine_gone result;
      Alcotest.(check int) "no rotation" 0 !calls)
    [ Smolvm.Stopped; Smolvm.Stopping; Smolvm.Created; Smolvm.Absent ]

(* A smolvm that failed to answer says nothing about the machine: try again. *)
let an_unknown_machine_state_keeps_it_running () =
  let paths = temp_paths () in
  ignore (Token_refresher.save ~paths name (record 10_000.));
  let calls = ref 0 in
  let result =
    Token_refresher.tick ~paths ~name ~now:5_000.
      ~machine:(fun () -> Error (Ade_error.Runtime_unavailable { executable = "smolvm" }))
      ~rotate:(rotation paths ~calls ~expires_at:13_100.)
  in
  Alcotest.check outcome "outcome" Token_refresher.Not_due result

let status_names_expiry_and_failure () =
  let describe = Token_refresher.describe ~now:0. ~clock:(fun t -> Printf.sprintf "T%.0f" t) in
  Alcotest.(check string) "healthy" "token valid until T3600"
    (describe ~running:true (Some (record 3600.)));
  Alcotest.(check string) "failed" "token valid until T3600; last refresh failed: no"
    (describe ~running:true (Some (record ~last_error:"no" 3600.)));
  Alcotest.(check string) "no refresher" "token valid until T3600; refresher not running"
    (describe ~running:false (Some (record 3600.)));
  Alcotest.(check string) "no token" "no token minted yet" (describe ~running:true None);
  Alcotest.(check string) "no token, failing" "no token minted yet; last refresh failed: no"
    (describe ~running:true (Some { Token_refresher.token = None; last_error = Some "no" }));
  Alcotest.(check string) "expired" "token expired at T3600; last refresh failed: no"
    (Token_refresher.describe ~now:4000. ~clock:(fun t -> Printf.sprintf "T%.0f" t) ~running:true
       (Some (record ~last_error:"no" 3600.)))

let () =
  Alcotest.run "token_refresher"
    [ ( "due",
        [ Alcotest.test_case "property" `Quick due_exactly_when_less_than_the_threshold_remains;
          Alcotest.test_case "threshold" `Quick threshold_is_a_quarter_hour ] );
      ( "record",
        [ Alcotest.test_case "round trip" `Quick record_round_trips;
          Alcotest.test_case "absent" `Quick no_record_before_the_first_token;
          Alcotest.test_case "private" `Quick record_is_private ] );
      ( "tick",
        [ Alcotest.test_case "fresh" `Quick a_fresh_token_is_left_alone;
          Alcotest.test_case "near expiry" `Quick a_token_near_expiry_is_replaced;
          Alcotest.test_case "lock held" `Quick a_held_lock_skips_the_tick;
          Alcotest.test_case "failure" `Quick a_failed_rotation_is_recorded;
          Alcotest.test_case "exception" `Quick a_raising_rotation_is_a_failure;
          Alcotest.test_case "newest expiry" `Quick a_failure_keeps_the_newest_expiry;
          Alcotest.test_case "no record" `Quick a_failure_without_a_record_is_recorded;
          Alcotest.test_case "machine stopped" `Quick a_machine_that_stopped_ends_the_refresher;
          Alcotest.test_case "unknown state" `Quick an_unknown_machine_state_keeps_it_running ] );
      ( "status", [ Alcotest.test_case "describe" `Quick status_names_expiry_and_failure ] ) ]
