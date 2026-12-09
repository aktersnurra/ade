# Changelog

## 2026-12-09

- **The GitHub token refreshes itself**: `ade start` runs `ade credentials
  serve` beside a workbench with `[credentials.github]`, and `stop`, `restart`
  and `rm` end it. It reads the App key once, then mints the next token when
  less than 15 minutes of the current one remain, checking every minute
  against the expiry every rotation now records. `ade status` shows the
  expiry, the last refresh's error, and a refresher that is not running;
  `ade start` on a running workbench starts a missing one. The cron entry the
  README suggested is no longer needed.
- The proxy's background-process code moved to `Daemon`, shared with the
  refresher.
- **Review fixes**: an exception during a refresh is recorded as a failure
  instead of ending the refresher; a failure is saved under the lock against
  the record as it stands, so it never hides a newer token, and is saved even
  with no earlier record; removing `[credentials.github]` from a running
  workbench is reported as an error rather than as endless "refreshed" lines.
  On a running workbench, `start`, `attach` and `pull` warn when the
  refresher cannot start instead of failing. Lifecycle commands wait up to 30
  seconds for another process's workbench lock rather than refusing at once.
- **GitHub origins**: remotes are read as git resolves them (`insteadOf`
  applies) and recognised in more forms (ports, user names, trailing slashes,
  `git://`, `http://`, scp-like without a user). An origin that is not on
  github.com, such as an SSH host alias, gets a warning. Origins under several
  owners no longer refuse the start: the installation's account is asked of
  GitHub, its repositories kept and the others named in a warning.

## 2026-12-08

- **mise for toolchains**: `provision/arch.sh` installs mise from `mise.run`,
  puts its shims on `PATH`, and trusts mise config under `/workspace` in the
  guest. Repositories declare toolchains in `mise.toml`. The shipped allowlists
  add mise's installer and version hosts. A declaration of your own with a
  proxied network must add `mise.run`, `mise.jdx.dev` and
  `mise-versions.jdx.dev` to its hosts, or provisioning now fails. The README's "Toolchains" section
  explains why a host that uses mise should run in paranoid mode.
- **`/nix` is no longer a reserved guest path**, so a declaration may mount
  there.
- **The GitHub token's repositories come from `[[repo]]`**: at each start ADE
  reads every `[[repo]]`'s `origin` and scopes the token to the github.com
  repositories they name. `[credentials.github] repositories` is refused with
  a message saying to remove it. A repository with no GitHub origin gets no
  GitHub access, and a start with none is refused. When GitHub refuses the
  token, the error names the repositories that were requested.

## 2026-11-01

- **Repositories as bundles** (#17): `[[repo]] host = "..."` replaces clone
  mounts. Each Work start bundles the host's `HEAD` and branches into a
  read-only `/inbox`; the guest clones them into `/workspace/NAME` or fetches
  them into `host/*`, pruning deleted branches. `ade refresh` does the same on a
  running workbench, and `ade pull` reads the record of what was handed over.
  Every workbench has two fixed mounts, `/inbox` and `/outbox`, so a declaration
  may have at most 6 `[[mount]]` entries. Creation manifests are version 2; a
  machine made by an older ADE has to be recreated. Design:
  `design/repo-bundles.md`.
- **Attach opens Herdr from a login shell** (#18), so Herdr, its panes and
  Claude Code find `~/.local/bin` and the proxy settings.
- **Classifier confidence floor** (#19): an allow below 0.80, or without a
  confidence, is put to the user as ask.
- **Claude Code's non-essential traffic is off in provisioned guests** (#19):
  no telemetry, error reports or auto-updates.
- **`provision` takes a list of scripts** (#20), run in order in one
  maintenance boot, so a workbench can add its own setup after the shipped
  script.
- **Desktop notification when a host needs approval** (#14), the install docs
  for putting `ade` on `PATH` (#15), and a named error when a GitHub App key
  reference does not hold a PEM key (#16).
