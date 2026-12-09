(** Keeping a running workbench's GitHub token valid.

    A GitHub App installation token lasts an hour. The refresher is ADE run in
    the background beside a workbench with [[credentials.github]], from start
    until stop: it reads the App's key once, when launched, and mints the next
    token whenever the active one is close to expiring. It is a process of its
    own, never the egress proxy, so a bug in what parses the guest's traffic
    cannot reach the key. *)

val threshold : float
(** Seconds before expiry at which the token is replaced: a quarter hour. *)

val due : now:float -> expires_at:float -> bool
(** Less than {!threshold} remains, or the token has expired. *)

type token = {
  expires_at : float;  (** when the active token expires, Unix time *)
  refreshed_at : float;  (** when it was minted *)
}

type record = {
  token : token option;  (** [None] until a token is recorded *)
  last_error : string option;  (** why the latest attempt since then failed *)
}
(** Written by every rotation, and by the refresher when one fails. It holds no
    token, only when one expires. *)

val load : paths:State_paths.t -> Workbench_name.t -> (record option, Ade_error.t) result
(** [None] before the first token. *)

val save : paths:State_paths.t -> Workbench_name.t -> record -> (unit, Ade_error.t) result
(** Replace the record whole, mode 0600. *)

type outcome =
  | Not_due
  | Refreshed
  | Busy  (** another ADE operation holds the workbench; try at the next tick *)
  | Failed of Ade_error.t  (** recorded; the previous token stays active *)
  | Machine_gone  (** the machine no longer runs: the refresher's work is over *)

val tick :
  paths:State_paths.t ->
  name:Workbench_name.t ->
  now:float ->
  machine:(unit -> (Smolvm.state, Ade_error.t) result) ->
  rotate:(unit -> (unit, Ade_error.t) result) ->
  outcome
(** One check. A machine that is stopped, stopping or gone ends the refresher;
    one smolvm could not report on is treated as still running. When the
    recorded token is {!due}, or none is recorded, [rotate] runs under the
    workbench lock and writes the new record. When it fails or raises, its
    error joins the record as it stands, still under the lock. A lock another
    ADE operation holds skips the tick. *)

val ensure : paths:State_paths.t -> Declaration.t -> (unit, Ade_error.t) result
(** Run [ade credentials serve] for the declaration in the background unless
    it already runs, and wait until it holds the key. Nothing without
    [[credentials.github]]. *)

val stop : paths:State_paths.t -> Workbench_name.t -> (unit, Ade_error.t) result

val running : paths:State_paths.t -> Workbench_name.t -> bool

val serve :
  paths:State_paths.t ->
  declaration_path:string ->
  machine:(Workbench_name.t -> unit -> (Smolvm.state, Ade_error.t) result) ->
  rotate:(reader:Secret.reader -> Declaration.t -> (unit, Ade_error.t) result) ->
  (unit, Ade_error.t) result
(** Read the App key, then {!tick} every minute until the machine stops.
    [rotate] gets the declaration as it is on disk at that moment, and a reader
    that returns the key read at the start. [ade credentials serve] is the only
    caller. *)

val describe : now:float -> clock:(float -> string) -> running:bool -> record option -> string
(** The [github] line of [ade status] for a running workbench. *)

val clock : float -> string
(** Local time to the minute. *)
