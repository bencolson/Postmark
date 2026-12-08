# Building, Versioning, and Releasing Postmark

## Branch Strategy & GitHub Rules

- **`dev`** — Active day-to-day development. All features, refactors, bug fixes, and version bumps land here first.
- **`main`** — Production release branch, protected by an active GitHub Repository Ruleset (**Protect main (PRs from dev)**):
  - **Pull Requests required** (no direct pushes to `main`; `0` approving reviews required so solo `dev` → `main` PRs can be merged immediately).
  - **Force pushes blocked** (`non_fast_forward`).
  - **Branch deletion blocked** (`deletion`).
  - **Annotated `v*` tags** are pushed on `main` after merging a PR to cut a release.

## Versioning Standard

`Config/Version.xcconfig` is the **single source of truth** for both `Postmark.app` and `PostmarkMail.appex`, as well as `Makefile`:

```xcconfig
MARKETING_VERSION = 0.3.0
CURRENT_PROJECT_VERSION = 2
```

- **`MARKETING_VERSION`** (`CFBundleShortVersionString`): Semantic Versioning (`MAJOR.MINOR.PATCH`).
  - `PATCH` — bug fixes and polish
  - `MINOR` — new features / UI changes (backwards-compatible)
  - `MAJOR` — breaking rule-file or architecture changes
- **`CURRENT_PROJECT_VERSION`** (`CFBundleVersion`): Monotonically increasing integer (`1`, `2`, `3`, …). Sparkle 2 compares this value (`sparkle:version`) to detect newer builds — it **must** increment on every release.
- **Git tags:** Annotated tags matching `v<MARKETING_VERSION>` (e.g. `v0.3.1`), created on `main`.

### Version & Release Commands

| Command | Branch | Effect |
|---------|--------|--------|
| `make version` | any | Show current `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` |
| `make bump-patch` / `bump-minor` / `bump-major` | `dev` | Update `Config/Version.xcconfig` (increments SemVer + build number) |
| `make tag` | `main` | Create annotated tag `vX.Y.Z` on `main` after merging the `dev` → `main` PR |
| `make publish` | `main` | Build, sign, notarize DMG, sign Sparkle `appcast.xml`, push tag `vX.Y.Z`, and publish GitHub Release |

## Local Builds

| Command | Output |
|---------|--------|
| `make build` | Debug `build/Postmark.app` (ad-hoc signed, MailKit appex rebuilt & registered) |
| `make run` | Build and launch `build/Postmark.app` |
| `make release` | Optimized universal (`arm64` + `x86_64`) `build/Postmark.app` (ad-hoc signed) |
| `make install` | Developer ID–signed build installed into `/Applications/Postmark.app` |
| `make release-dmg` | Signed, notarized, stapled `build/Postmark.dmg` |

## Cutting a Release (`dev` → PR → `main` → `make publish`)

Signing and notarization run locally using your macOS Keychain (no Apple certificates or credentials needed in GitHub Secrets).

### One-Time Machine & Repo Setup
1. **Local signing:** Run `make setup` and set `SIGNING_IDENTITY` and `TEAM_ID` in `Makefile.local`.
2. **Notarization:** Run `make notary-login` to store your `notarytool` credentials in Keychain.
3. **Sparkle EdDSA key:** Ensure your Sparkle EdDSA key is in Keychain (`make sparkle-keygen`) and its public key is set in `Postmark/App/Info.plist` (`SUPublicEDKey`).
4. **GitHub Pages:** In GitHub **Settings → Pages**, set **Source** to **GitHub Actions**, and allow `v*` tags in the `github-pages` environment deployment rules.
5. **Branch protection:** `main` uses the **Protect main (PRs from dev)** repository ruleset (PRs required, no force pushes, no deletion).

### Release Steps
1. On **`dev`**, bump the version in `Config/Version.xcconfig` and push:
   ```bash
   make bump-patch   # or bump-minor / bump-major
   git add Config/Version.xcconfig
   git commit -m "chore: bump version to $(sed -n 's/^MARKETING_VERSION = //p' Config/Version.xcconfig)"
   git push origin dev
   ```
2. Open and merge a **Pull Request from `dev` → `main`**:
   ```bash
   gh pr create --base main --head dev --fill
   ```
3. Switch to **`main`**, pull the merged PR, tag, and publish:
   ```bash
   git checkout main && git pull
   make tag
   make publish
   ```
4. `.github/workflows/pages.yml` automatically deploys the signed `appcast.xml` from the published GitHub Release to `https://bencolson.github.io/Postmark/appcast.xml` (~15 seconds on `ubuntu-latest`).
5. Switch back to **`dev`** (and sync with `main` if needed) for ongoing work:
   ```bash
   git checkout dev
   ```
