(** GitHub App installation tokens.

    ADE authenticates as a GitHub App, not as a user: an installation token is
    scoped to declared repositories and permissions and expires within an hour,
    which is what makes it safe to hand to a workbench.

    The flow is: sign a short-lived JWT with the App's private key, exchange it
    for an installation token, install that token into guest tmpfs. ADE never
    stores the installation token; it mints a fresh one when the current
    generation is replaced on restart. *)

type input = {
  app_id : string;
  installation_id : string;
  private_key : Secret.t;
      (** A reference to the App's private key, never the key itself. It stays
          on the host: only the derived, expiring installation token reaches the
          guest. *)
  repositories : string list;
      (** [owner/name] or [name]; all under the installation's one account. *)
  permissions : (string * string) list;  (** e.g. [("contents", "write")] *)
}

type app
(** The [[credentials.github]] table: which App, its key and the permissions to
    request. It names no repositories; {!scope} adds them. *)

type config
(** Parsed, scoped configuration. Only [validate] and [scope] construct it. *)

type error = Github_error.t =
  | Missing_private_key of string
  | Invalid_config of string
  | Exchange_failed of { status : int; body : string; requested : string list }
  | Account_lookup_failed of { status : int; body : string }
      (** GitHub would not say which account the installation belongs to. *)
  | Malformed_response of string
  | Signing_failed of string
  | Scope_exceeded of string
      (** GitHub granted more than was requested; the token is discarded. *)

val describe_error : error -> string

val load_config : Otoml.t -> (app, error) result
(** Read the [[credentials.github]] table of a workbench declaration. A
    [repositories] key is refused: the token reaches the GitHub origins of the
    workbench's [[repo]] entries instead. *)

val scope : app -> repositories:string list -> (config, error) result
(** Scope the App's token to these [owner/name] repositories. Refused when
    there are none, or when they span several owners. *)

val repository_of_remote : string -> string option
(** [owner/name] of a remote whose host is github.com, as a URL
    ([ssh://], [git+ssh://], [https://], [http://] or [git://], with or
    without a user and port) or scp-like ([[user@]github.com:owner/name]),
    with or without [.git] and a trailing slash; [None] for any other remote,
    including an SSH host alias. *)

type http_get = url:string -> bearer:string -> (int * string, string) result

val installation_url : app -> string

val installation_account : get:http_get -> app -> jwt:string -> (string, error) result
(** The login of the account the App installation belongs to, asked of
    GitHub with an App JWT. *)

val within_account : account:string -> string list -> string list * string list
(** [owner/name] repositories under [account], and the rest, comparing logins
    case-insensitively. One token covers one installation's account. *)

val validate : input -> (config, error) result
(** Refuse a configuration that would mint an over-broad credential: no
    repositories, no permissions, a level other than read or write, or
    repositories under more than one owner. *)

val request_body : config -> string
(** The JSON body of the token request, carrying the declared repositories (by
    name) and permissions. This is what scopes the token. *)

type http_post =
  url:string -> bearer:string -> body:string -> (int * string, string) result
(** The HTTP boundary, abstract so the exchange is testable without contacting
    GitHub. *)

val app : config -> app
(** The App a scoped configuration was made from. *)

val private_key : app -> Secret.t
(** The App key's locator, for checks that it resolves before a start. *)

val token_url : config -> string
val digest_hex : app -> string
(** Stable identity of the App table, including permissions and key locator,
    never the resolved private key. *)

type minted = private { value : string; expires_at : float }
(** A freshly minted installation token and when GitHub says it expires. *)

val exchange :
  post:http_post -> config -> jwt:string -> now:float ->
  (minted, error) result
(** Exchange a signed App JWT for an installation token scoped to the declared
    repositories and permissions, and refuse the token if GitHub's response
    shows a broader grant. *)

val base64url : string -> string
(** JWT uses base64url without padding, not standard base64. *)

val signing_input : app -> now:float -> string
(** The header and payload, joined and encoded. This is the exact byte string
    that gets signed; the signature is appended to it to form the JWT. *)

type signer = string -> (string, string) result
(** Sign the input with the App's RSA key, returning raw signature bytes.
    Abstract so the flow is testable without a real key. *)

val openssl_signer :
  runner:Process_runner.t -> openssl:string -> reader:Secret.reader -> app -> signer
(** Sign via openssl at the existing process boundary. ADE has no RSA
    implementation of its own, and this avoids adding a crypto dependency for
    one operation. The key is read by openssl from its path; it is never passed
    as an argument and never enters a log. *)

val sign_jwt : signer:signer -> app -> now:float -> (string, error) result

val jwt_claims : app -> now:float -> string
(** The JWT payload, exposed for tests. GitHub requires iat/exp within ten
    minutes and iss set to the App ID. *)
