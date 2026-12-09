(** Per-workbench advisory lock.

    ADE serializes lifecycle and maintenance operations per workbench. The lock
    is deliberately not held for the duration of an interactive attachment. *)

type t

val acquire : ?wait:float -> State_paths.t -> Workbench_name.t -> (t, Ade_error.t) result
(** Refused when another operation holds the lock. A lock held by another
    process is waited for, up to [wait] seconds (none by default). *)
val release : t -> unit

val with_lock :
  ?wait:float -> State_paths.t -> Workbench_name.t -> (unit -> ('a, Ade_error.t) result) ->
  ('a, Ade_error.t) result
