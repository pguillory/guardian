# elixir-1-20-5: Elixir 1.20.5

## Problem and change

The image built Guardian with Elixir 1.19.7. Elixir 1.20 was held back as a deliberate
change of its own; dependency passes now take new minors and majors once they have
been public for a week or two. Elixir 1.20.5 was released on October 29, 2026, and
Guardian's own source already compiled warning-free on 1.20.4
([elixir-120-compatibility](elixir-120-compatibility.md)).

- `Dockerfile`: Elixir 1.19.7 to 1.20.5. The builder is
  `hexpm/elixir:1.20.5-erlang-28.5.0.9-debian-trixie-20261123-slim` (pushed November
  24, amd64 and arm64). OTP stays at 28.5.0.9 and the Debian base is unchanged.
- One test called `Guardian.Rendezvous.owner/2` with an empty candidate list to check
  that it raises. Elixir 1.20.5's type checker newly warns about that call at compile
  time, which fails `mix test --warnings-as-errors`, so the test calls it through
  `apply/3`, as other deliberately invalid calls in the suite do.
- The local Homebrew toolchain moves from Elixir 1.19.3 to 1.20.5, still on
  `erlang@28` (OTP 28.5.0.9). `AGENTS.md`, `docs/guides/development.md` and
  `docs/architecture/system.md` (sections 1, 10.1 and 10.4) name the new versions.

## Compatibility

Elixir 1.20's language changes were covered by the compatibility change. Beyond that:

- The release script Mix generates still passes the cookie as the same
  `--cookie "$RELEASE_COOKIE"` argument in each of its command paths (`start`, `eval`,
  `rpc`, `remote`), which the `remove_cookie_args` release step strips (it fails the
  build otherwise). A local `MIX_ENV=prod mix release` on 1.20.5
  succeeded, and the built `bin/guardian` contains neither `--cookie` nor
  `-setcookie`.
- Dependencies still emit compiler warnings on a fresh build (`superlist`, `uuid`,
  `hypex`, `exsync`); they don't fail Guardian's checks.
- `Guardian.Query.URL` already matches the port handling of Elixir 1.20.5's
  `URI.parse/1` ([elixir-1-19-7](elixir-1-19-7.md)).
- `Regex` functions now raise `SystemLimitError` when a match reaches the regex
  engine's match limit, instead of returning no match. `Guardian.Query.Regex` calls
  `:re` directly with its own limits, so `RLIKE` and `replace` are unaffected. The URL
  functions split an authority with `Regex.run`; on 1.20.5, URLs with 8 MB authorities
  (one `@` before 8 million characters, and two million `@a` pairs) parse without
  reaching the limit.

Recompiling with a new Elixir changes every module's build, so a rolling deploy of a
cluster behaves like any release change: work that crosses nodes on different builds
can fail until the roll finishes, which is why a cluster runs one build. A single node
is unaffected.

## Product spec impact

None. No statements in `docs/product/overview.md` or `docs/product/spec.md` change.

## Validation

- On local Elixir 1.20.5 with OTP 28.5.0.9: formatting, Credo, compiling with
  warnings as errors, and
  `mix test --include cluster --include lifecycle --warnings-as-errors` passed,
  and so did the pre-commit gate.
- No local Docker build: the development machine has no container runtime. Fly's
  builder builds the image at deploy.

## Deploy notes

Nothing beyond the standard deploy. After deploying, check that the build log shows
the `hexpm/elixir:1.20.5-erlang-28.5.0.9` builder.
