---
name: release-roastier
description: Prepare, dry-run, and trigger Roastier releases. Use when the user asks to release Roastier, bump its version, make a patch/minor/major release, run a release dry run, trigger release CI, or download a canary build.
---

# Release Roastier

Releases are tag-driven by CI: bump the version in `Resources/Info.plist`, commit `Release Roastier vX.Y.Z`, and push `main`. The `Release` workflow then signs, notarizes, writes release notes with Copilot, pushes the `vX.Y.Z` tag, and publishes the GitHub Release. A push publishes whenever the current version's tag is missing, so a first or retried release needs no version bump. `RELEASING.md` covers modes and secrets.

## Workflow

1. Read `AGENTS.md` and `RELEASING.md`.
2. Run `git fetch origin main --tags` and `git status --short --branch`. Stop unless the tree is clean, on `main`, and level with `origin/main`.
3. Read the current version and build, and whether its tag exists:

   ```sh
   plutil -extract CFBundleShortVersionString raw Resources/Info.plist
   plutil -extract CFBundleVersion raw Resources/Info.plist
   git ls-remote --tags origin "refs/tags/v$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)"
   ```

4. **Current version untagged** (first or retried release): confirm with the user that this version should ship. If its build number isn't higher than the latest release tag's, raise only that and continue at step 6; otherwise skip to step 7 and commit with `--allow-empty`.
5. **Otherwise bump.** Ask for `patch`, `minor`, or `major` when unspecified (`X.Y.(Z+1)`, `X.(Y+1).0`, `(X+1).0.0`), and increment the build number by 1:

   ```sh
   plutil -replace CFBundleShortVersionString -string X.Y.Z Resources/Info.plist
   plutil -replace CFBundleVersion -string N Resources/Info.plist
   ```

6. Build and confirm the bundle's metadata, then commit only `Resources/Info.plist`:

   ```sh
   ./scripts/build.sh --release
   /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' -c 'Print :CFBundleVersion' .build/app/release/Roastier.app/Contents/Info.plist
   ```

7. Commit with the subject `Release Roastier vX.Y.Z` and no other subject text (the notes step matches it exactly), plus the trailer your instructions require. Push `main`.
8. Watch the run and report its URL, the tag, and the release URL:

   ```sh
   gh run list --workflow Release --branch main --limit 3
   gh run watch <run-id> --exit-status
   gh release view vX.Y.Z --json url --jq .url
   ```

## Dry Runs and Canaries

- Dry run (signs, notarizes, uploads an artifact, publishes nothing): `gh workflow run Release --ref main`, then watch it as above.
- Every non-publishing push to `main` uploads a signed, unnotarized canary:

  ```sh
  gh run download <run-id> --repo afollestad/Roastier -D ~/Downloads
  xattr -dr com.apple.quarantine ~/Downloads/Roastier-canary-*/Roastier.app
  ```

## Failures

- **Before `Create and push tag`:** nothing was published. Fix the cause, then `gh run rerun <run-id> --failed` or push again.
- **After `Create and push tag`:** check `gh release view vX.Y.Z` for a leftover draft or a live release. The run keeps the notarized ZIP, dSYMs, and release notes for 14 days: `gh run download <run-id> -n Roastier-vX.Y.Z -D <empty folder>`. The tag can't be deleted. A live release with both ZIPs is done; otherwise ask the user which to do:
  - Publish by hand: delete any draft, then from that folder run one `gh release create vX.Y.Z --repo afollestad/Roastier --verify-tag --title vX.Y.Z --notes-file release-notes.md` with both ZIPs. Files can't be added after publishing.
  - Release the next version: its generated notes start at this tag, so merge in the kept notes' bullets. `gh release edit --notes-file` replaces the whole text.
- **`Check secrets` or `Import signing certificate`:** point the user to `RELEASING.md` → Secrets; `./scripts/set-certificate-secrets.sh` resets the certificate secrets.

## Rules

- Never create or push release tags locally; CI owns them.
- Manual `workflow_dispatch` runs are dry runs only and never publish.
- Edit only the two version keys; never print, commit, or change secrets during a release.
- Stop if the target tag already exists, the version is not `X.Y.Z`, or the build number is not a larger integer.
