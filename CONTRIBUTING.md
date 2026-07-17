# Contributing

## Development setup

```bash
brew install bats-core shellcheck   # macOS
# apt-get install bats shellcheck   # Debian/Ubuntu
```

## Running checks

```bash
shellcheck -x scripts/claude-hibernate.sh install.sh tests/shims/* tests/helpers.bash
bats tests/
```

Both run in CI (`.github/workflows/ci.yml`) on macOS and Linux, plus a parse
check under macOS system bash 3.2.

## Architecture

One self-contained bash script: `scripts/claude-hibernate.sh`. Read
[docs/SPEC.md](docs/SPEC.md) first — it is the authoritative design document
(CLI contract, detection rules, state schema, launcher matrix, test plan).

Ground rules:

- **bash 3.2 compatible** — no associative arrays, no `${var,,}`, no
  `readarray`. macOS ships bash 3.2 and this must run there untouched.
- **shellcheck-clean** with `-x`; intentional exceptions carry targeted
  `# shellcheck disable=SCXXXX` comments.
- **python3 only for JSON** and logic that is genuinely painful in bash
  (transcript parsing, settings merge, grid AppleScript generation), embedded
  as heredocs. No other runtime dependencies.
- **Never break the wake path**: `wake` must always degrade to `print`
  (paste-able commands) rather than fail.
- Claude Code internals (transcript format, process naming) are unsupported
  surface — code touching them must fail soft and be covered by `doctor`.

## Tests

Tests are bats files in `tests/`. Every test is hermetic: helpers point
`CLAUDE_CONFIG_DIR`, `CLAUDE_HIBERNATE_STATE_DIR`, and `XDG_STATE_HOME` into
a per-test tmpdir, and `tests/shims/` provides fake `ps`/`lsof`/`tmux`/
`claude`/`launchctl`/`systemctl`/`crontab` binaries driven by table files
(`FAKE_PS_TABLE` etc). No test touches real user state or real processes;
anything that would open a GUI goes through a shim (e.g.
`CLAUDE_HIBERNATE_OSA_CMD=cat`).

When adding behavior: add a test, keep the spec (`docs/SPEC.md`) in sync, and
add a CHANGELOG entry.
