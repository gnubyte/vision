# Releasing Vision

A release is a version tag. Push a tag such as `v0.24.0` and GitHub Actions builds `Vision.dmg` (Mac) and
`Vision.ipa` (iPhone and iPad) and publishes them as a GitHub release with the notes in
`.github/release_notes.md`.

## 1. Bump the version

The version lives in two files, four lines. Change all four together:

| File | Line | Example |
| --- | --- | --- |
| `bundle.sh` (the Info.plist block) | `CFBundleShortVersionString` | `0.24.0` |
| `bundle.sh` (the Info.plist block) | `CFBundleVersion` (the build number: add 1 each release) | `27` |
| `iOS/project.yml` | `MARKETING_VERSION` | `"0.24.0"` |
| `iOS/project.yml` | `CURRENT_PROJECT_VERSION` (the same build number) | `"27"` |

Nothing else holds the version. The Mac app reads it from its bundle, and the iPhone app's `Info.plist` is
generated from `iOS/project.yml`. To check, run `git grep -n '0\.24\.0'` (with your version).

## 2. Write the notes

`.github/release_notes.md` is the text of every release.

- Keep the **Download** section at the top.
- Add `## What's new in X.Y.Z — <a short theme>` above the previous release's section.
- Write short bullets. Start each with a bold sentence that says what changed for the person using the app,
  then say where to find it (a menu, a setting, a slash command).
- Describe only what the merged code does.
- Don't write the list of commits: the release workflow adds "What changed since vPREVIOUS" by itself.

## 3. Merge

Put the bump and the notes in a pull request. Wait for **CI** and **iOS IPA** to pass, then merge it into
`main`.

## 4. Tag and push the tag

```bash
git checkout main && git pull
git tag -a v0.24.0 -m "Vision 0.24.0"
git push origin v0.24.0
```

The tag must be `v` followed by the version in `bundle.sh`. If it isn't, the release workflow stops before it
builds anything. Remove the wrong tag (here `v0.24`), then tag again. Only remove a tag that has no release on
the Releases page.

```bash
git push --delete origin v0.24 && git tag -d v0.24
```

## What the release workflow does

`.github/workflows/release.yml` runs for every pushed `v*` tag, on a `macos-15` runner:

1. Checks that the tag matches the version in `bundle.sh`. It warns if `iOS/project.yml` says something else.
2. Runs `bash bundle.sh release`, which makes `build/Vision.app` and `build/Vision.dmg` (ad-hoc signed).
3. Runs `bash iOS/build-ipa.sh`, which makes `iOS/build/Vision.ipa` (unsigned). It installs XcodeGen first if
   the runner doesn't have it.
4. Keeps both files as artifacts of the run (Actions ▸ the run ▸ Artifacts).
5. Deletes any release that already exists for the tag (the tag itself stays). Then it creates the release
   "Vision for macOS vX.Y.Z" with `.github/release_notes.md`, followed by the commits since the previous tag,
   and attaches `Vision.dmg` and `Vision.ipa`.

If a step fails, the last step prints the lines that say what went wrong, and the end of that step's log, as
an error annotation on the run.

## Re-running

- **Nothing in the code needs to change** (a runner problem, a GitHub outage): open **Actions ▸ Release DMG
  and IPA ▸ the run** and click **Re-run jobs ▸ Re-run all jobs**. On a run that passed, the button is just
  **Re-run all jobs**. Re-running is safe: the workflow deletes the release and makes it again.
- **The code needs a fix:** merge the fix into `main`, then move the tag to the new `main` and push it again.
  That starts a new run, which replaces the release:

  ```bash
  git checkout main && git pull
  git tag -fa v0.24.0 -m "Vision 0.24.0"
  git push --force origin v0.24.0
  ```

  If the old run is still going, the new one waits for it to finish and then replaces its release. Don't
  re-run an old run after moving the tag: it would build the old commit.

## By hand on a Mac (when Actions isn't available)

You need an Apple Silicon Mac with Swift 6 / Xcode 26, XcodeGen (`brew install xcodegen`) and the GitHub CLI
(`brew install gh`, then `gh auth login`).

1. Do steps 1 and 2 above.
2. Step 3 waits for CI, which can't run now. So run the same checks on the Mac before you merge:
   `swift build && swift test`, then `bash iOS/build-ipa.sh`. Merge only if both pass.
3. Do step 4, so the tag is on GitHub. Then:

```bash
git fetch --tags && git checkout v0.24.0

# The Mac app: build/Vision.dmg. "-" signs ad-hoc, like the workflow. Without it, bundle.sh signs with a
# Developer ID or Apple Development identity if this Mac has one.
VISION_SIGN_IDENTITY=- bash bundle.sh release

# The iPhone app: iOS/build/Vision.ipa (unsigned).
bash iOS/build-ipa.sh

# The notes, put together the way the workflow does it.
PREV="$(git describe --tags --abbrev=0 v0.24.0^)"
cp .github/release_notes.md /tmp/vision-notes.md
{
  printf '\n## What changed since %s\n\n' "$PREV"
  git log --no-decorate --pretty='- %h %s' "$PREV..v0.24.0" | sed 's/^/  /'
} >> /tmp/vision-notes.md

gh release create v0.24.0 --verify-tag \
  --title "Vision for macOS v0.24.0" \
  --notes-file /tmp/vision-notes.md \
  build/Vision.dmg iOS/build/Vision.ipa
```

- If the release already exists, replace its files with
  `gh release upload v0.24.0 build/Vision.dmg iOS/build/Vision.ipa --clobber`.
- If Actions runs for the tag later, it replaces your release with its own build of the same commit.
