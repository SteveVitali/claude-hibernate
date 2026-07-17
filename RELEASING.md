# Releasing claude-hibernate

## Versioning

Semver. The single source of truth is `CLAUDE_HIBERNATE_VERSION` in
`scripts/claude-hibernate.sh`.

## Release checklist

1. Update `CLAUDE_HIBERNATE_VERSION` in `scripts/claude-hibernate.sh`.
2. Add a dated section to `CHANGELOG.md`.
3. Verify: `shellcheck -x scripts/claude-hibernate.sh && bats tests/`.
4. Commit, tag, push:

   ```bash
   git tag -a v1.0.0 -m "v1.0.0"
   git push origin main --tags
   ```

5. Compute the release tarball digest and update `Formula/claude-hibernate.rb`:

   ```bash
   curl -fsSL https://github.com/SteveVitali/claude-hibernate/archive/refs/tags/v1.0.0.tar.gz | shasum -a 256
   ```

   Set `url` to the new tag and `sha256` to the digest, then commit.

6. If publishing via a Homebrew tap, copy `Formula/claude-hibernate.rb` into
   the tap repo (e.g. `SteveVitali/homebrew-tap`), then:

   ```bash
   brew install SteveVitali/tap/claude-hibernate
   claude-hibernate --version
   ```

## Install channels

- **curl installer** — `install.sh` always tracks `main`.
- **Homebrew** — the formula pins the release tag; update per the steps above.
- **manual** — copying `scripts/claude-hibernate.sh` anywhere on PATH is fully
  supported; the script has no repo-relative dependencies.
