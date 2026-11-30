# otp-29: Erlang/OTP 29.1.3

## Problem and change

The image ran Erlang/OTP 28.5.0.9. OTP 29 was held back as a deliberate change of its
own; dependency passes now take new majors once they have been public for a week or
two. OTP 29.0 was released on May 13, 2026, and its latest patch, 29.1.3, on November
24, 2026, carrying the same CVE fixes as 28.5.0.9. The TLS 1.2 client fix
behind [the November 30 pass](dep-pass-2026-11-30.md), CVE-2026-124286, has been in
the OTP 29 line since 29.0.3.

- `Dockerfile`: OTP 28.5.0.9 to 29.1.3. The builder is
  `hexpm/elixir:1.20.5-erlang-29.1.3-debian-trixie-20261123-slim` (pushed November
  24, amd64 and arm64). Elixir stays at 1.20.5 and the Debian base is unchanged.
- The local Homebrew toolchain moves from `erlang@28` to the unversioned `erlang`
  formula, at 29.1.3. `docs/guides/development.md` is rewritten for it (the OTP 28.2
  crash note no longer applies), and `AGENTS.md` and `docs/architecture/system.md`
  (sections 1, 10.1 and 10.4) name the new version.
- `docs/architecture/system.md` section 10.4 now states the dependency policy and
  separates the holds, each with its reason (`anubis_mcp`'s exact pin, `peri`
  because Anubis 2.2.0, still the latest, requires `~> 0.11.2`, and Elixir 1.21
  because only release candidates exist), the known gaps in taken versions (PCRE2,
  below) and the standing constraints.

No Guardian code changes.

## Compatibility

Every item OTP 29.0 through 29.1.3 marks as a potential incompatibility was checked
against Guardian's source, release scripts and Dockerfile. Most concern applications
Guardian doesn't use (SSH, mnesia, `array`, `socket`, `beam_lib`). The ones that
touch it:

- ETS (OTP-19975): `update_counter/4` rejects a default tuple shorter than the
  table's key position. The counter store passes a four-element default to a table
  keyed on the first element.
- epmd (29.0.4, OTP-20136): a denial-of-service fix there stopped epmd binding to
  localhost on hosts without `::1`, which `ERL_EPMD_ADDRESS=127.0.0.1` in
  `rel/env.sh.eex` relies on in single-node mode (not on Fly). 29.0.5 fixed it
  (OTP-20275).
- `secure_renegotiate` (OTP-20080): OTP 29 rejects only `false`; Mint passes `true`.
- Hostname checks (29.0.1, OTP-20130): `public_key` no longer falls back to a
  certificate's common name. OTP 28.5.0.9 already read identities only from the
  subjectAltName, so the S3 rule store client's requirement that its endpoint's
  certificate carry one is unchanged.
- ssl (OTP-20070) prefers post-quantum key exchange; the S3 client negotiates down
  to classical algorithms with a server that lacks it. Guardian runs no TLS server and
  its Erlang distribution is plain TCP, so the TLS distribution defaults don't apply.
- `xmerl_scan` stops fetching external DTDs (29.1.3): only a test uses it, on
  Guardian's own output, which has no DTD.
- NIFs on macOS load with `RTLD_LOCAL` (OTP-20026), and `beam` exports only documented
  symbols (OTP-19643). Guardian's NIFs use only documented `enif_*` calls; the suite
  passes on macOS with them.

### PCRE2 goes back from 10.48 to 10.47

OTP 28.5.0.9 updated its embedded PCRE2 from 10.47 to 10.48 (OTP-20417). No OTP 29
release has that update yet: `re:version()` reports 10.47 on 29.1.3. `RLIKE` and
`replace` compile caller-supplied patterns with `:re`, so moving to OTP 29 undoes
10.48's fixes for them:

- Its six security advisories don't reach Guardian's patterns. OTP vendors PCRE2
  without the JIT, DFA matching or pattern conversion, which three of them are in
  (ChangeLog items 25, 35 and 26). One is for 32-bit CPUs only (36). One needs
  `PCRE2_MATCH_INVALID_UTF`, which `:re` doesn't expose (37). The last is in
  serialization (1), which `:re.compile/2` reaches only with its `export` option;
  `Guardian.Query.Regex` compiles with `[:unicode]` alone.
- Character classes that combine characters at or below U+00FF with characters at
  U+0100 and at U+8000 or above compiled and matched incorrectly before 10.48 (PCRE2
  #841), and can again. The simple class `[a\x{100}\x{8000}]` matches correctly on
  29.1.3; which classes go wrong wasn't narrowed down.
- Unicode properties stay at Unicode 16 instead of 17.
- Smaller interpreter changes go too: possessive repeats of backreferences (item 8)
  and two compile fixes for extended character classes in or before lookarounds
  (item 34).

These are narrow correctness gaps in uncommon patterns, not a reason to hold OTP 29.
`docs/architecture/system.md` section 10.4 lists the gap so each pass rechecks it,
until an OTP 29 patch ships PCRE2 10.48 or later.

### Rolling deploys

Erlang distribution works between OTP 28 and 29 nodes, so a rolling deploy behaves
like any release change (see [elixir-1-20-5](elixir-1-20-5.md)).

## Product spec impact

None. No statements in `docs/product/overview.md` or `docs/product/spec.md` change.

## Validation

- On local Elixir 1.20.5 with OTP 29.1.3: formatting, Credo, compiling with warnings
  as errors, and
  `mix test --include cluster --include lifecycle --warnings-as-errors` passed, and so
  did the pre-commit gate. The NIFs were rebuilt from clean on OTP 29.
- A local `MIX_ENV=prod mix release` on OTP 29.1.3 succeeded, and the built
  `bin/guardian` contains neither `--cookie` nor `-setcookie`.
- No local Docker build: the development machine has no container runtime. Fly's
  builder builds the image at deploy.

## Deploy notes

Nothing beyond the standard deploy. After deploying, check that the build log shows
the `hexpm/elixir:1.20.5-erlang-29.1.3` builder, that the running release reports OTP
29.1.3, and that rules load from the S3 store (the TLS client's first use on the
new release).
