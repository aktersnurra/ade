# ADE

Run coding agents inside named local Linux workbench VMs.

A workbench is one [SmolVM](https://github.com/smol-machines/smolvm) machine that
the agents of one identity share. It sees only the host directories you mount
into it and has none of your privileges. SmolVM stays authoritative for machine
existence and state; ADE is the policy around it.

## What is here

- `bin/`, `lib/` — the `ade` CLI, one small OCaml binary
- `workbenches/` — example declarations, one per workbench
- `provision/arch.sh` — installs the guest's tooling after creation
- `docs/smolvm-workbenches.md` — the trust model and credential details
- `docs/smoke-run.md` — what to check on the first real run
- `docs/allowlist-workbench-sketch.md` — where this is going next

## Install

SmolVM, the upstream way:

```sh
brew install smol-machines/tap/smolvm                 # macOS
curl -sSL https://smolmachines.com/install.sh | bash  # Linux
```

On Linux the user needs access to `/dev/kvm`. ADE finds `smolvm` on `PATH`;
`ADE_SMOLVM_BIN` overrides that.

ADE itself needs OCaml 5.4 or later:

```sh
opam install . --deps-only --with-test
dune build --release
install -m 755 _build/default/bin/main.exe ~/.local/bin/ade
```

Install a copy, not a symlink into `_build`: the proxy re-executes ADE's own
binary, so a link would hand every rebuild to running workbenches. Re-run the
`install` line after updating; a workbench's proxy keeps the old binary until
the workbench next starts.

Declarations are read from `~/.config/ade/workbenches/NAME.toml`
(`$XDG_CONFIG_HOME/ade/workbenches` when that is set; `ADE_WORKBENCHES_DIR`
overrides both), never from the current directory: a declaration is policy, and
running `ade` inside a checkout that ships its own `workbenches/` must not let
that checkout choose it. Start from the examples here:

```sh
mkdir -p ~/.config/ade
cp -r workbenches provision ~/.config/ade/
```

Copy `provision/` too: declarations name their script relative to themselves.

## Use

```sh
ade doctor               # check SmolVM, /dev/kvm, git are in place
ade doctor work          # ...and that work's declaration loads and its secrets are readable
ade create work          # create from the declaration, then provision it
ade start work           # ensure running
ade attach work          # start if needed, then attach (Herdr, if enabled)
ade exec work -- CMD
ade status work
ade stop work
ade pull work [REPO]     # bring the agents' branches back from the repositories
ade refresh work         # hand new commits and a fresh GitHub token to the running workbench
ade net pending work     # requests a proxied workbench's proxy refused
ade net allow work HOST  # let HOST through, until the next start or --always
ade net revoke work HOST # take back an allow made this session
ade net log work         # every decision, including the classifier's
ade provision work       # re-run the provision script (machine must be stopped)
ade rm work --yes        # delete the machine, its guest disk and ADE's state
```

Every command states an intended end state and is safe to repeat. Creating an
existing machine converges rather than recreating it.

## The guest

Workbenches run `docker.io/menci/archlinuxarm:base-devel`. It is a third-party
image, but the only one that is multi-arch (amd64 and arm64) and rebuilt daily
from Arch Linux ARM: the official `archlinux` image is amd64 only, and Artix has
no arm64 image. Because the guest runs `pacman -Syu`, pinning the image by digest
would not pin what the agents run, so the digest is optional; if you write one
(`name@sha256:...`) it is checked.

```toml
image = "docker.io/menci/archlinuxarm:base-devel"
provision = "../provision/arch.sh"   # relative to the declaration file
```

`provision` is optional. ADE runs the script once, right after creating the
machine, as root with `bash -s`, checks its exit status, and stops the machine.
The guest is booted without the SSH identity and without credentials for that
window, since it is installing software from the network. A failed script leaves
the machine created and stopped; fix it and run `ade provision NAME`. A `sealed`
workbench cannot declare `provision`, because installing packages needs a network.

`provision` can also be a list, run in order in the same boot, to add your own
setup after the shipped script without copying it. The first failure skips the
rest:

```toml
provision = ["../provision/arch.sh", "work.provision.sh"]
```

Mounts are already in place while it runs, so a read-only mount of your
dotfiles can be installed from:

```sh
# work.provision.sh, with ~/projects/dotagent mounted read-only at /opt/dotagent
/opt/dotagent/install-claude
ln -sfn /opt/nvim ~/.config/nvim
```

`provision/arch.sh` installs git, jujutsu, base-devel, openssh, ripgrep, fd,
nodejs, npm and python, then Herdr (`herdr.dev/install.sh`), Claude Code (its
native installer) and mise (`mise.run`). Agents run as root in the guest and may
`pacman -S` more, so the shipped allowlists include the Arch mirror hosts.
SmolVM's allowlist is DNS-level and the Arch mirrors redirect between hosts, so
expect to add one when a mirror changes.

## Toolchains

Language toolchains come from [mise](https://mise.jdx.dev), declared per
repository in its `mise.toml`:

```toml
[tools]
elixir = "1.18"
erlang = "27"
opam = "2"
```

Agents edit `mise.toml` like any other file and run `mise install`; tools land
in the guest's `~/.local/share/mise` and stay until `ade rm`. Commands find them
through mise's shims on `PATH`. The guest trusts every config under
`/workspace` (`/etc/mise/config.toml`), since anything there can already run
code in the guest.

The shipped allowlists add `mise.run` and `mise.jdx.dev` for the installer and
`mise-versions.jdx.dev` for version lists; tools download from their own
hosts, most from GitHub releases. Elixir comes from `builds.hex.pm`. On Arch,
Erlang compiles from source; `pacman -S erlang` is faster if any version will
do. For OCaml, mise installs only `opam`; compilers still come from opam
switches and `opam.ocaml.org`.

A `mise.toml` comes back with the agents' branches, and on the host it runs:
an `[env]` or `[hooks]` section executes when mise loads the file, and by
default `mise install`, `mise exec` and `mise run` trust their config without
asking. If you use mise on the host, turn on paranoid mode in
`~/.config/mise/config.toml`, so each project config needs `mise trust` again
after every change:

```toml
[settings]
paranoid = true
```

Then review a changed `mise.toml` before trusting it, as you would a build
script.

## Mounts

Nothing on the host is visible in a workbench unless its declaration mounts it:

```toml
[[mount]]
host = "~/reference/specs"
guest = "/ref/specs"            # read-only unless mode = "rw"

[[mount]]
host = "~/scratch/data"
guest = "/work/data"
mode = "rw"
```

Each host path is resolved, symlinks included, on the host that creates the
machine. ADE refuses the home directory and its ancestors; credential and
configuration stores (`~/.ssh`, `~/.gnupg`, `~/.config`, `~/.local/share`,
`~/Library` and similar); and its own state and declarations. It also refuses
a writable mount containing `.git` or `.jj`, because hooks, VCS config and
the jj operation log all act on the host the next time you run git or jj
there. Guest paths may not overlap each other or `/workspace`, `/run` and
the other system paths.

A workbench takes at most six mounts. SmolVM boots eight, and ADE takes two,
the inbox and outbox below; a seventh is refused when the declaration loads.

## Repositories

A mounted repository is a way out of the VM: git hooks, `.git/config`
(`core.fsmonitor`, filters, aliases) and jj's operation log all run on the host
the next time you use that tree. So repositories are not mounted at all:

```toml
[[repo]]
host = "~/code/project-a"
```

At every start ADE bundles the repository's `HEAD` and branches into the
workbench's inbox, which the guest sees read-only at `/inbox`. The first start
clones it into `/workspace/project-a`; each later start, and `ade refresh`,
fetches it into `refs/remotes/host/*`, pruned so it mirrors your branches, and
the agents rebase onto `host/main` when they want your new commits. Their own
branches and working tree are never touched. A bundle is only rebuilt when the repository's refs changed. The guest
sees committed history only: no working tree, untracked files or anything
else on the host. In a colocated jj repository `HEAD` is `@-` and bookmarks are
branches, so the agents see what you committed and bookmarked.

`ade pull work` then has the guest write `git bundle create
/outbox/project-a.bundle --branches`, copies the regular-file export into private
host staging, verifies that stable copy, and fetches it into your repository as
`refs/remotes/agents/*` with object checking on. Your branches, working tree and
config are never touched; review and merge agent branches like a colleague's. In
a colocated jj repository, jj imports the refs on its next command. Only the
bundle crosses: fetching straight from the guest's clone would run `upload-pack`
inside a repository the guest controls.

A repository must be a git repository (a non-colocated jj repository is not),
it is checked by the same rules as a mount, since its history is exposure even
without one, and its name (the last part of the host path) may use only letters,
digits, `.`, `_` and `-` and must be unique. `/inbox` and `/outbox` are backed
by ADE's own state for the workbench and are reserved. `git` must be on the
host's `PATH`. Repositories apply at every start, so adding or removing one
needs no recreation; a removed one keeps its clone in `/workspace`, since it
may hold work you have not pulled.

Mounts, resources, the network and whether an SSH agent is forwarded are fixed
when the machine is created; changing them takes effect after `ade rm` and
`ade create`. ADE records what each machine was created with, so after such an
edit `ade status` reports the drift, `start`, `attach`, `exec` and `pull` warn,
and `create` refuses instead of claiming the machine matches. Creation manifests
are versioned and record resolved host paths; `pull` uses the repository paths
recorded at the last start, even if the declaration or a symlink has changed
since. The SSH key, credentials, repositories and Herdr apply at every start
and are not drift.

Missing, unreadable, legacy or unsupported creation records are reported as
**unknown**, not as a match. `create` and `pull` refuse to claim a match or infer
repository targets from unknown records. There is no automatic adoption of legacy
records: preserve any guest work before deliberately recreating a machine.

When upgrading from the old state format, finish all operations using the old ADE
binary first. Locks now live under `STATE_ROOT/locks/`, outside deletable workbench
state, so removing a machine cannot invalidate another operation's lock.

## What start does

`ade start`, and `attach` and `exec` when the workbench is stopped, bring it up
in this order. If a step fails, ADE attempts to undo acquired resources. If cleanup
also fails, it reports both failures and retains the SSH-agent recovery record
rather than claiming that everything stopped:

1. With `[ssh] mode = "dedicated_agent"`, start a host `ssh-agent` holding only
   the key named by `key_ref`. The VM gets this agent's socket, never yours,
   and never the key. The key must have no passphrase.
2. With `posture = "proxied"`, start the workbench's egress proxy on the host.
3. Boot the VM, and tell a proxied guest where its proxy is.
4. With `[credentials.github]`, mint an installation token scoped to the
   GitHub repositories named by the `[[repo]]` entries' `origin` remotes and
   to the declared permissions, verify GitHub granted no more, and install it
   into guest tmpfs. The origin is read as git resolves it, so
   `url.*.insteadOf` applies. A repository whose origin is not on github.com,
   including one behind an SSH host alias, gets no GitHub access and a
   warning; with none at all, the start is refused rather than minting a token
   for every repository the App is installed on. One token covers one
   account: when the origins span several owners, ADE asks GitHub which
   account the installation belongs to, keeps that account's repositories and
   warns about the rest.

5. With `[credentials.anthropic]`, install the API key into guest tmpfs.
6. With `[credentials.github]`, start the token refresher.

`ade stop` stops the VM, then its agent, proxy and token refresher. Booting, stopping and failed
runtime observations remain explicit: lifecycle commands refuse them instead of
reporting false convergence.

GitHub tokens last an hour. Beside a workbench with `[credentials.github]`,
`ade start` runs a token refresher: ADE in the background, like the proxy, until
the workbench stops. It reads the App key once, when it starts, right after the
first token was minted, so a `pass:` key needs no second unlock; it keeps the key
in memory and never reads its source again. Every minute it checks the
recorded expiry and mints the next token once less than a quarter hour is
left, so a laptop that slept catches up within a minute of waking. It is a
process of its own, not the proxy, because the proxy parses the guest's traffic
and must not hold a key that can mint tokens for every repository the App is
installed on.

`ade status NAME` shows when the token expires, the last refresh's error, if
any, and a refresher that is not running; `ade start` on a running workbench
starts it again, and only warns if it cannot. A refresh holds the workbench
lock for the few seconds it takes; a command arriving then waits for it, up
to 30 seconds, rather than being refused. `ade refresh NAME` mints a token straight away too, but its
purpose is handing the host's new commits to the guest: the refresher never
does that, so commits do not change under an agent mid-task.

In the guest, `provision/arch.sh` points git at the token for
`https://github.com` (a credential helper reading
`/run/ade/secrets/current/github`) and exports `ANTHROPIC_API_KEY` from
`/run/ade/secrets/anthropic` in login and interactive shells:

```toml
[credentials.anthropic]
api_key_ref = "pass:ade/work-anthropic"   # a reference, never the key
```

Without it, log in to Claude Code inside the guest instead; that login is
stored on the guest disk.

Secret references (`key_ref`, `private_key_path`, `api_key_ref`) take `keychain:ITEM` (macOS
Keychain), `pass:ENTRY` (password-store, the whole entry) or `file:PATH`.

## Egress proxy

A `proxied` workbench uses SmolVM's **virtio-net backend and mediated-egress
v2 protocol** on Linux or macOS. The runtime must support `machine create
--net-backend virtio-net` and `machine start --mediated-egress
--egress-interceptor ADDR`, with `SMOLVM_INTERCEPTOR_TOKEN`. Older runtimes
fail rather than falling back to IP-only filtering.

The IP allowlist alone is not isolation: it permits every port on that IP.
ADE also runs an authenticated, host-only flow guard that allows TCP only to
this workbench's exact proxy IP and port. Another workbench's proxy on the same
host is denied. The token never enters the guest or command-line arguments;
it is kept in ADE's private host state and passed to SmolVM's environment.
SmolVM denies other datagrams in mediated mode except its own DNS handling.
See [SmolVM's protocol and platform requirements](https://github.com/smol-machines/smolvm/blob/main/docs/mediated-egress.md).

Choose a host IPv4 address the guest can reach and the host can bind:

```toml
[network]
posture = "proxied"
proxy = "192.0.2.10:3128"    # REPLACE with your reachable host IPv4; one port per workbench
hosts = ["github.com", "*.githubusercontent.com", "registry.npmjs.org:443"]
```

The example IP is a placeholder, not a usable default. Guest `127.0.0.1`
refers to the guest, not the host, on virtio-net. Verify the chosen address
with [the real-VM smoke checks](docs/smoke-run.md).

An already-running workbench from before this guard must be explicitly
restarted. Older machines created with a different network backend need to
be recreated (preserve any wanted guest data first). Proxy recovery reuses
the running VM's binding; a new workbench start rotates it. A missing or
corrupt binding fails closed and requires a restart.

The proxy handles `CONNECT` and plain `http://` requests, one destination per
connection, and resolves names itself, refusing any that resolve to loopback
or link-local addresses. A host on the list goes through. Anything else gets a
403 that says how to allow it, and nothing in the guest can allow anything:

```sh
ade net pending work                         # what was refused, and why
ade net allow work registry.yarnpkg.com      # until the workbench next starts
ade net allow work registry.yarnpkg.com --always   # appended to work.allow
```

`ade net log` and `ade net pending` read the proxy's log, which is bounded:
at 1 MiB it moves to `log.1`, replacing the one before, so about the last
2 MiB of decisions are kept.

A refused host that needs you also raises a desktop notification
(`notify-send` on Linux, `osascript` on macOS), once per host until the
workbench next starts, with the `ade net allow` line to run. A host the
classifier denied does not notify, and nor does anything when no notifier or
desktop session is available: the request is refused either way.

`work.allow` sits next to `work.toml`, one pattern a line, so ADE never rewrites
a file you wrote. The hosts, `work.allow` and the session approvals are read for
every request, so all three apply to a running workbench; only `proxy` is fixed
when the machine is created. A pattern is `HOST` (ports 443 and 80),
`HOST:PORT`, or `*.SUFFIX` (names below the suffix, not the suffix itself).
A revocation overrides session wildcards as well as exact session grants.
Persistent grants in the declaration or `NAME.allow` remain authoritative;
`net revoke` warns if one still permits the host.

ADE writes `HTTPS_PROXY` and friends into the guest's shell profile (and
passes them to `ade exec` and provisioning, which read no profile) and a
Claude Code managed memory (`/etc/claude-code/CLAUDE.md`) telling agents that a
403 from the proxy means asking you, not working around it. Tools that ignore
the proxy variables have no route out at all. Git over SSH is not proxied; use
HTTPS remotes, which the guest's credential helper authenticates.

The proxy does not terminate TLS: it decides on names and ports, never on what
is sent. Operation-level limits come from the credentials' own scopes.

### Classifier

With a classifier, a host no pattern allows is put to a decision model on
OpenRouter's Decisions API (`/api/alpha/decisions`), which picks allow, ask or
deny. Chat models are not supported:

```toml
[network.classifier]
model = "typesafe/jev-1.14"
api_key_ref = "pass:ade/openrouter"
```

- **allow**: the request goes through, and that exact `host:port` stays
  allowed until the workbench next starts. Registries, source hosts,
  toolchains, mirrors and documentation sites should land here, so most new
  hosts cost you nothing. An allow with a confidence below 0.80 is treated as
  ask: `typesafe/jev-1.14` allowed a log-intake host at 0.25.
- **ask**: refused with the "ade net allow" message. Hosts the model does not
  recognise, paste and file-sharing services, and a model that is down, slow
  (more than 10 seconds) or answers nonsense all land here.
- **deny**: refused, and listed in `ade net pending` in case it is wrong.

Decision models give no explanation; the log and `ade net pending` show the
model's confidence instead.

The request waits for the answer, once per host per run; later requests for
the same host reuse it. `ade net log` shows every automatic allow
(`auto`), and `ade net revoke work HOST` takes one back for the rest of the
session.

The host name is written by the agent, so it is the one input that can be
shaped to talk the model round. Two things limit that. Names shaped to carry
data rather than name a service (raw IP addresses, punycode, a label over 40
characters, more than six labels) go to you without the model seeing them,
because once allowed, even looking a name up delivers it to that domain's DNS
server. And an automatic allow is never a wildcard, never another port, and
never written to `work.allow`; making it permanent stays your call.

An allowed, well-known host can still carry data out (publishing a package,
creating a gist): the proxy sees names, not requests. Keep the classifier off,
and the allowlist short, for workbenches holding data that must not leave. The
classifier sends OpenRouter the requested host and the allowlist, so leave it
out where those names are confidential.

The proxy runs in the background and cannot ask for a passphrase, so a `pass:`
key needs a gpg-agent that is already unlocked; otherwise every verdict is
"ask", with the reason.

## Trust model

A workbench VM is one security principal. Agents and tools inside one workbench
are mutually trusted at VM level: any process may read the workbench filesystem
and use the capabilities that workbench holds. Use different workbenches when
identities, data or authority must not mix.

Guest root is untrusted. The host, ADE, SmolVM and the hypervisor are inside
the trusted computing base. Credentials are written only to guest tmpfs under
`/run/ade/secrets`, but ADE cannot stop guest code copying one into persistent
state, so treat the guest disk as potentially secret-bearing.

## Testing

```sh
dune runtest                               # unit suites + Hegel properties
python3 -m unittest discover -s test -t .  # CLI end-to-end against a fake SmolVM
```

The property suites exercise arbitrary decoder input, credential evidence and
transport, declaration identity, resource cleanup and lifecycle command sequences.
Pull tests use real git, and activation tests execute the actual shell commands in
a relocated temporary filesystem. Hegel 0.25.0 or newer is a test-only dependency.

## Status

Run for real on Artix x86_64 with SmolVM 1.32.4: `create` with provisioning
from `provision/arch.sh`, `start`, `exec`, `attach` with a command, `stop`,
`provision` re-run, `pull` (jj imports the refs in a colocated repository),
and `rm`. The allowlist is enforced by IP, not only by
DNS: unlisted names and raw IPs are refused.

The proxied posture has run for real too: provisioning through the proxy, a
listed host through, an unlisted one refused with a 403 and listed by `ade net
pending`, then allowed by `ade net allow`. Bypassing the proxy, raw IPs and every
other port on the proxy's host address are refused. With the proxy daemon
killed the guest has no network, and `ade start` brings the proxy back without
rebooting the VM. `restart` rotates the guard binding and drops session allows;
`stop` closes the proxy.

The classifier has run for real with `typesafe/jev-1.14`: `pypi.org` and
`files.pythonhosted.org` were allowed automatically, `pastebin.com` was put to
the user, and a data-shaped name was denied, each in about a second. A
dedicated SSH agent with a `pass:` key has run too: the guest sees only that
key, provisioning gets an empty agent, a clone and push over SSH to a repo
holding that key as a deploy key works, and `stop` ends the agent. A GitHub
App token scoped to one repository has been minted at start, verified, used by
git over HTTPS through the guest's credential helper to clone and push, and
replaced by `ade refresh` with a second generation the running guest picked
up; GitHub listed only that repository for the token. The token refresher has run
for real against a running workbench: started by `ade start`, it read a `pass:`
key once, and when the recorded expiry was moved to five minutes away it
minted and activated the next generation within a minute, which git in the
guest then used against a private repository.

Not yet run for real:

- macOS arm64.
- The proxy log (`net/log` in the workbench's state) records every
  connection and is never rotated.
