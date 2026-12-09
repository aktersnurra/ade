(** ADE's own background processes for a workbench, such as the egress proxy
    and the token refresher.

    Each is ADE re-executed in its own session, so it outlives the command that
    started it. It holds a lock on its pid file for as long as it runs, and is
    ready once it has written its pid there. A pid is only ever signalled while
    that lock is held, so a stale file whose pid now belongs to some other
    process is never acted on. *)

val launch :
  ready_within:float ->
  pid_file:string -> output:string -> args:string list -> operation:string ->
  (unit, Ade_error.t) result
(** Run this executable with [args] in the background, its output to
    [output], and wait up to [ready_within] seconds for it to be ready. A process that
    exits or is not ready in time is refused under [operation], with the last
    line it printed. *)

val running_pid : pid_file:string -> int option

val stop :
  pid_file:string -> operation:string -> what:string -> (unit, Ade_error.t) result
(** Terminate the process if it runs, then kill it if it has not exited after
    three seconds. [what] names it in the refusal when it survives both. *)

val hold : pid_file:string -> Unix.file_descr option
(** The running side: lock the pid file for the life of this process. [None]
    when another process holds it. *)

val ready : Unix.file_descr -> unit
(** Publish this process's pid in the file {!hold} locked. *)
