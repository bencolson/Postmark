# Building, Versioning, and Releasing Postmark

## Versioning Standard

`Config/Version.xcconfig` is the **single source of truth** for both `Postmark.app` and `PostmarkMail.appex`, as well as `Makefile`:

```xcconfig
MARKETING_VERSION = 0.2.0
CURRENT_PROJECT_VERSION = 1
```

- **`MARKETING_VERSION`** (`CFBundleShortVersionString`): Semantic Versioning (`MAJOR.MINOR.PATCH`).
  - `PATCH` — bug fixes and polish
  - `MINOR` — new features / UI changes (backwards-compatible)
  - `MAJOR` — breaking rule-file or architecture changes
- **`CURRENT_PROJECT_VERSION`** (`CFBundleVersion`): Monotonically increasing integer (`1`, `2`, `3`, …). Sparkle 2 compares this value (`sparkle:version`) to detect newer builds — it **must** increment on every release.
- **Git tags:** Annotated tags matching `v<MARKETING_VERSION>` (e.g. `v0.2.1`).

### Version Commands

| Command | Effect |
|---------|--------|
| `make version` | Show current `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` |
| `make bump-patch` / `bump-minor` / `bump-major` | Update `Config/Version.xcconfig` locally (no commit/tag) |
| `make release-patch` / `release-minor` / `release-major` | Bump `Config/Version.xcconfig`, commit, and create annotated tag `vX.Y.Z` |

## Local Builds

| Command | Output |
|---------|--------|
| `make build` | Debug `build/Postmark.app` (ad-hoc signed, MailKit appex rebuilt & registered) |
| `make run` | Build and launch `build/Postmark.app` |
| `make release` | Optimized universal (`arm64` + `x86_64`) `build/Postmark.app` (ad-hoc signed) |
| `make install` | Developer ID–signed build installed into `/Applications/Postmark.app` |
| `make release-dmg` | Signed, notarized, stapled `build/Postmark.dmg` |

## Cutting a Release (Local Sign/Notarize + GitHub Pages Appcast)

Signing and notarization run locally using your macOS Keychain (no Apple certificates or credentials needed in GitHub Secrets).

### One-Time Machine Setup
1. Run `make setup` and set `SIGNING_IDENTITY` and `TEAM_ID` in `Makefile.local`.
2. Run `make notary-login` to store your notarytool credentials in Keychain.
3. Ensure your Sparkle EdDSA key is in Keychain (`make sparkle-keygen`) and its public key is set in `Postmark/App/Info.plist` (`SUPublicEDKey`).
4. In GitHub **Settings → Pages**, set **Source** to **GitHub Actions**.

### Publish a Release
1. Commit all changes on `main`.
2. Bump and tag:
   ```bash
   make release-patch   # or release-minor / release-major
   ```
3. Build, sign, notarize, generate the signed Sparkle `appcast.xml`, push, and create the GitHub Release in one step:
   ```bash
   make publish
   ```
4. `.github/workflows/pages.yml` automatically deploys `appcast.xml` from the published GitHub Release to `https://bencolson.github.io/Postmark/appcast.xml` (~10 seconds on `ubuntu-latest`).
