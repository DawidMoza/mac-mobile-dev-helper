---
name: bump-version
description: Test and build Mac Mobile Dev Helper locally, push the release, then verify publication and the update on the user's Mac. Use when asked to bump the version or release the current changes, including an explicit version.
---

# Bump version

A version bump includes clearing local `dist`, incrementing the version, committing, pushing, and verifying publication and update discovery. Proceed without another confirmation unless a concrete ambiguity prevents choosing the repository, release contents, or push destination. Creating or editing this skill alone does not execute a release.

## Workflow

1. Resolve the current Git repository root and inspect its working tree, branch, upstream, version sources, and release workflow. Fetch the relevant remote refs and tags before selecting a version. Use the existing upstream destination, or `origin` and the current branch when no upstream is configured. Resolve a missing destination or detached HEAD before making changes.
2. Use the version explicitly requested, or increment the latest integer release number by one (`v13` → `v14`). Determine the current version from the repository's actual release source; check remote tags to avoid collisions. Announce the old and new versions.
3. Clear only `<repository-root>/dist`, including hidden generated files. A missing folder is fine. Resolve the repository root first; never use a broad clean command. If `dist` is a symlink, remove the link itself without following it. Leave `dist` absent or empty at the end.
4. Update the repository's authoritative version and any coupled version metadata or lockfiles. Preserve environment overrides and the integer versioning convention. Select the new tag now and create it on the final commit after validation. Do not rewrite historical release references or introduce a second versioning system.
5. Review and stage only the intended release changes, including the updated version. Inspect untracked files before staging. Preserve unrelated local work. Run `git diff --check` and `git diff --cached --check`. Commit with a message such as `chore: release v14`. Do not amend an existing commit unless requested.
6. On the user's Mac, run `./scripts/release.sh "$tag" --push` from the repository root with the selected tag. This command tests and builds the committed `HEAD` in an isolated directory under `temporary/`, checks the app version, executable and signature, then creates the tag and pushes the branch and tag atomically. Use `--check` alone for a rehearsal. Never push a release tag by hand. GitHub only publishes and will not run the Mac checks.
7. Stop on validation failure. Fix release-related problems, commit the corrections and repeat the local checks. If the push failed, inspect the local tag and both remote refs before retrying. Never force-push, push all tags or move a published tag. If both remote refs already match, continue with verification.
8. Verify that the remote branch and release tag point to the intended commit. Always complete the publication and Mac checks below before reporting success.

## Verify every release

1. Follow the **Release** workflow in GitHub Actions for the exact tag and commit. Wait for the Linux **publish** job and its **Create GitHub Release** step to succeed. If the run fails or is cancelled, inspect its annotations and logs. For a transient runner failure, check whether the release already exists before retrying the same run. Never move a tag to retry publication.
2. From the repository root on the user's Mac, run `bash .agents/skills/bump-version/scripts/verify-public-release.sh "$tag"` with the exact pushed tag. The script checks GitHub's public latest stable release and the updater's first-choice redirect. Retry briefly for propagation if they disagree. A Git tag alone can appear through the updater's fallback even when publication failed.
3. Before installing anything, open the installed **Mac Mobile Dev Helper** on the user's Mac. Click **Check for Updates** to bypass the daily timer. Wait for the check to finish and verify the button reads **Update vOLD -> vNEW** with the installed version and the exact new tag. Leave the offer available unless the user requested installation. If the installed version is already current or newer, report that an upgrade offer could not be verified. Never downgrade the Mac to test it.
4. Report the commit, branch, tag, local test and build results, `dist` status, release link, and observed update button. If a check fails or the Mac is unavailable, state exactly what passed and what remains unverified. Keep publication and update visibility separate in the report.

## Mac Mobile Dev Helper conventions

Apply these details only to `DawidMoza/mac-mobile-dev-helper`; recheck the files in case its release conventions have changed.

- Published versions are sequential integer Git tags named `vN`. The first integer release is `v13`, following legacy `v0.1.12`; subsequent releases are `v14`, `v15`, and so on. Preserve old tags and compatibility with legacy versions in the updater. Use the latest release tag as the version baseline, rather than the fallback version in `scripts/build-app.sh`.
- `.github/workflows/release.yml` runs on pushed integer version tags and publishes a source release using Ubuntu. The installer and updater still build the tagged source on each Mac.
- Update the fallback `VERSION` in `scripts/build-app.sh` to the selected integer without the `v` prefix, retaining the environment override and `v`-prefix stripping. This keeps direct local builds aligned with the release. Installation and self-update already pass the tag through `VERSION`.
- Keep the existing `BUNDLE_VERSION` convention unless the user requests a build-number change.
- The release script runs `swift test` and `scripts/build-app.sh` once locally. It cleans its own temporary build on exit. Verify the project's `dist` remains absent or empty.
