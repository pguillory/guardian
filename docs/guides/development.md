# Building and development

## Prerequisites

- Elixir and Erlang/OTP: the versions the image pins as `ELIXIR_VERSION` and
  `OTP_VERSION` in the [`Dockerfile`](../../Dockerfile), their one home. The local
  Homebrew setup uses the same versions.
- a C toolchain
- `epmd`, which ships with Erlang, for the multi-node tests

Some dependencies emit compiler warnings on a fresh build; they don't fail Guardian's
warnings-as-errors checks.

## Local Homebrew runtime

Use Homebrew's `elixir` and the unversioned `erlang` formula it depends on, which
tracks OTP 29. When the image moves to a new Elixir or OTP release, move the local
formulae with it, so tests run on the image's versions. With Homebrew on Apple
Silicon, `erlang` links into `/opt/homebrew/bin`, where ordinary `mix` commands and
the pre-commit hook find it. If a versioned formula such as `erlang@28` is linked
instead, switch:

```sh
brew unlink erlang@28
brew link erlang
elixir --version
erl -noshell -eval '{ok, V} = file:read_file(filename:join([code:root_dir(), "releases", erlang:system_info(otp_release), "OTP_VERSION"])), io:put_chars(V), halt().'
```

The `erlang` formula pulls in wxWidgets as well. When installing
Homebrew runtimes, inspect dependency changes first; keep
`HOMEBREW_NO_AUTO_UPDATE=1` and `HOMEBREW_NO_INSTALL_CLEANUP=1` set during a
targeted switch. Do not run an unqualified `brew upgrade`: it can move `elixir` or
`erlang` past the image's versions.

Existing BEAM processes retain their original runtime until restarted. Use a
scratch checkout for isolated builds: Guardian's native compilation writes to
`priv/` even with a separate `MIX_BUILD_PATH`.

## Setup

```sh
mix deps.get
bin/install-git-hooks
```

`mix deps.get` fetches the dev dependencies too, and the hook's checks need them
(the formatter's `freedom_formatter` plugin and `credo` are dev-only), so run it
without `--only`. Run it again after merging a change that adds one: the hook comes
from the main checkout, so a worktree whose dependencies predate it fails `mix credo`.
`bin/install-git-hooks` links `bin/pre-commit` as the repository's pre-commit hook.
It works from linked worktrees and honors a repository-local `core.hooksPath`,
including relative paths. It refuses a hooks path configured outside the repository's
local/worktree configuration, so it cannot replace a shared global hook. The link
targets the main checkout's `bin/pre-commit` and checks whichever worktree is being
committed. With the default or an absolute hooks path, it survives removal of the
installing worktree; a relative hooksPath lives inside each worktree. Changes to the hook on
a branch therefore need to be run directly to test that branch's version. A layout
without an executable `bin/pre-commit` beside the common Git directory is refused.

## Checks

These are Guardian's only checks: there is no hosted CI, and none may be added. The
pre-commit hook checks staged whitespace (`git diff-index --check --cached`) and then
runs, on the working tree:

```sh
mix format --check-formatted
mix credo
MIX_ENV=test mix compile --warnings-as-errors
mix test --warnings-as-errors
```

Run `mix format` to fix formatting, including when passing explicit file paths or
stdin (`mix format -`). The build-only `Guardian.Formatter` plugin in
`.formatter.exs` applies FreedomFormatter twice per input to handle its
[newly wrapped trailing-comma bug](https://github.com/marcandre/freedom_formatter/issues/9).
This retains Guardian's existing style and makes one invocation pass the check.
`mix credo` runs exactly one Credo check, `Credo.Check.Readability.MultiAlias`
(one alias per line, see CONTRIBUTING.md); `.credo.exs` enables nothing else.
Run the default suite after every change. Tests tagged `:cluster` start peer VMs, and
tests tagged `:lifecycle` stop and start a server; both are excluded by default, so the
pre-commit hook doesn't run them. Run `mix test --include cluster --include lifecycle`
before every deploy: with no CI, that is what keeps them from rotting unseen. They need `epmd`; the tests start it themselves
when it isn't running, and in a sandbox that blocks that, run `epmd -daemon` first.
Tests need no external services (no PostgreSQL, Memcached or GeoIP files) and no API
key of your own: they use their own fixed configuration. Tests tagged `:large`
allocate gigabytes and are excluded; run them by hand with `mix test --only large`.

## Running locally

`iex -S mix`, `mix run --no-halt` and `make console` serve HTTP on port 8080. They
need no key: without `GUARDIAN_ADMIN_API_KEY` in the environment, each run generates
a random full-access key and prints it to stderr
(`GUARDIAN_ADMIN_API_KEY is not set; this dev run uses a generated admin key: ...`).
To keep one key across restarts, set it yourself, at least 32 bytes, for example
`export GUARDIAN_ADMIN_API_KEY="$(openssl rand -hex 32)"`. Set
`GUARDIAN_INGEST_API_KEY` too, to a different value, to try the insert-only key; it
is never generated. Only dev Mix runs generate a key: a release refuses to start
without one.

## Docker image architectures

The image's architecture support is stated once, in
[system.md section 10.1](../architecture/system.md#101-build).
