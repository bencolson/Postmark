# Building, Versioning, and Releasing Postmark

## Branch Strategy

- **`dev`** — Active day-to-day development. All new features, refactors, and fixes land here first.
- **`main`** — Production release branch. Only receives changes via **Pull Requests from `dev` → `main`**. All tagged releases (`vX.Y.Z`) and Sparkle updates are cut from `main`.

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

### Version Commands

| Command | Effect |
|---------|--------|
| `make version` | Show current `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` |
| `make bump-patch` / `bump-minor` / `bump-major` | Update `Config/Version.xcconfig` locally (great on `dev` before opening a release PR) |
| `make tag` | Create annotated tag `vX.Y.Z` on `main` (after merging a bumped PR from `dev`) |
| `make release-patch` / `release-minor` / `release-major` | Bump `Config/Version.xcconfig`, commit, and tag `vX.Y.Z` directly on `main` |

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

### One-Time Machine Setup
1. Run `make setup` and set `SIGNING_IDENTITY` and `TEAM_ID` in `Makefile.local`.
2. Run `make notary-login` to store your notarytool credentials in Keychain.
3. Ensure your Sparkle EdDSA key is in Keychain (`make sparkle-keygen`) and its public key is set in `Postmark/App/Info.plist` (`SUPublicEDKey`).
4. In GitHub **Settings → Pages**, set **Source** to **GitHub Actions**.

### Release Steps
1. On **`dev`**, bump the version in `Config/Version.xcconfig` and push:
   ```bash
   make bump-patch   # or bump-minor / bump-major
   git add Config/Version.xcconfig
   git commit -m "chore: bump version to $(sed -n 's/^MARKETING_VERSION = //p' Config/Version.xcconfig)"
   git push origin dev
   ```
2. Open and merge a **Pull Request from `dev` → `main`**.
3. Switch to **`main`**, pull, tag, and publish:
   ```bash
   git checkout main && git pull
   make tag
   make publish
   ```
   *(If you prefer bumping directly on `main` instead of in the PR, run `make release-patch && make publish` on `main`.)*
4. `.github/workflows/pages.yml` automatically deploys `appcast.xml` from the published GitHub Release to `https://bencolson.github.io/Postmark/appcast.xml` (~15 seconds on `ubuntu-latest`).
