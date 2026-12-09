let refused operation reason = Ade_error.Operation_refused { operation; reason }

let running_pid ~pid_file =
  match Unix.openfile pid_file [ Unix.O_RDWR; Unix.O_CLOEXEC ] 0o600 with
  | exception Unix.Unix_error _ -> None
  | fd ->
      Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
          match Unix.lockf fd Unix.F_TEST 0 with
          | () -> None
          | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EACCES), _, _) ->
              Option.bind
                (In_channel.with_open_bin pid_file In_channel.input_line)
                (fun line -> int_of_string_opt (String.trim line))
          | exception Unix.Unix_error _ -> None)

let wait_until ~seconds condition =
  let deadline = Unix.gettimeofday () +. seconds in
  let rec loop () =
    if condition () then true
    else if Unix.gettimeofday () > deadline then false
    else (
      Unix.sleepf 0.05;
      loop ())
  in
  loop ()

let stop ~pid_file ~operation ~what =
  match running_pid ~pid_file with
  | None -> Ok ()
  | Some pid ->
      (try Unix.kill pid Sys.sigterm with Unix.Unix_error _ -> ());
      if wait_until ~seconds:3.0 (fun () -> running_pid ~pid_file = None) then Ok ()
      else (
        (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
        if wait_until ~seconds:2.0 (fun () -> running_pid ~pid_file = None) then Ok ()
        else Error (refused operation (Printf.sprintf "%s (pid %d) did not exit" what pid)))

let tail path =
  match In_channel.with_open_bin path In_channel.input_all with
  | exception Sys_error _ -> ""
  | text ->
      let lines = List.filter (( <> ) "") (String.split_on_char '\n' (String.trim text)) in
      Egress.sanitize (Option.value (List.nth_opt (List.rev lines) 0) ~default:"")

let launch ~ready_within ~pid_file ~output ~args ~operation =
  let executable = Sys.executable_name in
  let argv = Array.of_list (executable :: args) in
  let out = Unix.openfile output [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC; Unix.O_CLOEXEC ] 0o600 in
  let null = Unix.openfile "/dev/null" [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 in
  let child =
    match Unix.fork () with
    | 0 -> (
        try
          ignore (Unix.setsid ());
          Unix.dup2 ~cloexec:false null Unix.stdin;
          Unix.dup2 ~cloexec:false out Unix.stdout;
          Unix.dup2 ~cloexec:false out Unix.stderr;
          Unix.execv executable argv
        with _ -> Unix._exit 127)
    | pid -> pid
  in
  Unix.close out;
  Unix.close null;
  let exited () =
    match Unix.waitpid [ Unix.WNOHANG ] child with
    | 0, _ -> false
    | _ -> true
    | exception Unix.Unix_error _ -> true
  in
  let ready = wait_until ~seconds:ready_within (fun () -> running_pid ~pid_file <> None || exited ()) in
  if ready && running_pid ~pid_file <> None then Ok ()
  else (
    (try Unix.kill child Sys.sigkill with Unix.Unix_error _ -> ());
    let reason = match tail output with "" -> "it did not start" | line -> line in
    Error (refused operation reason))

let hold ~pid_file =
  let fd = Unix.openfile pid_file [ Unix.O_RDWR; Unix.O_CREAT; Unix.O_CLOEXEC ] 0o600 in
  match Unix.lockf fd Unix.F_TLOCK 0 with
  | exception Unix.Unix_error _ ->
      Unix.close fd;
      None
  | () ->
      Unix.ftruncate fd 0;
      Some fd

let ready fd =
  let pid = Printf.sprintf "%d\n" (Unix.getpid ()) in
  ignore (Unix.write_substring fd pid 0 (String.length pid))
