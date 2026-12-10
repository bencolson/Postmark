APP_NAME = Postmark
BUNDLE_NAME = Postmark
BUNDLE_ID = ltd.colson.postmark
BUILD_DIR = build
APP_BUNDLE = $(BUILD_DIR)/$(APP_NAME).app
EXECUTABLE = $(APP_BUNDLE)/Contents/MacOS/$(BUNDLE_NAME)
ICONSET = Postmark/Resources/Assets.xcassets/AppIcon.appiconset
VERSION_XCCONFIG = Config/Version.xcconfig
SPARKLE_BIN_DIR = $(BUILD_DIR)/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin

# Single source of truth for version + build number (shared with Xcode targets).
VERSION ?= $(shell sed -n 's/^MARKETING_VERSION[[:space:]]*=[[:space:]]*//p' $(VERSION_XCCONFIG) | tr -d '[:space:]')
BUILD_NUMBER ?= $(shell sed -n 's/^CURRENT_PROJECT_VERSION[[:space:]]*=[[:space:]]*//p' $(VERSION_XCCONFIG) | tr -d '[:space:]')

# Release/distribution config. Never commit credentials to this repo:
# * Developer ID + team id live in Makefile.local (gitignored).
# * The notary password / API key is stored in the macOS keychain ONLY, via
#   `make notary-login` (profiles are named, never value-bearing here).
#   See Makefile.local.example.
-include Makefile.local

# Set to your Developer ID for distribution, or leave empty for ad-hoc
SIGNING_IDENTITY ?=
# Set to your Apple ID for notarization
APPLE_ID ?=
TEAM_ID ?=
# notarytool keychain profile (created by `make notary-login`)
KEYCHAIN_PROFILE ?= PostmarkNotary
SPARKLE_PRIV_KEY ?=
APPCAST_URL ?= https://bencolson.github.io/Postmark/appcast.xml

.PHONY: build test run clean release dmg sign notarize release-dmg publish install uninstall render-icon \
        appcast setup notary-login version bump-patch bump-minor bump-major tag \
        release-patch release-minor release-major sparkle-keygen

# Print current marketing version & monotonic build number.
version:
	@echo "Postmark v$(VERSION) (build $(BUILD_NUMBER))"

# Bump version in Config/Version.xcconfig (without committing/tagging).
bump-patch:
	@bash scripts/bump-version.sh patch

bump-minor:
	@bash scripts/bump-version.sh minor

bump-major:
	@bash scripts/bump-version.sh major

# Create annotated tag v$(VERSION) on main (use after merging a version-bumped PR from dev → main).
tag:
	@BRANCH="$$(git rev-parse --abbrev-ref HEAD)"; \
	if [ "$$BRANCH" != "main" ]; then \
		echo "❌ Releases must be tagged from main (currently on '$$BRANCH')."; \
		exit 1; \
	fi
	@if [ -n "$$(git status --porcelain --untracked-files=no)" ]; then \
		echo "❌ Working tree has uncommitted changes."; \
		exit 1; \
	fi
	@git tag -a "v$(VERSION)" -m "Postmark v$(VERSION) (build $(BUILD_NUMBER))"
	@echo "🏷️  Created tag v$(VERSION) (build $(BUILD_NUMBER)) on main"

# Bump version, commit Config/Version.xcconfig, and create annotated vX.Y.Z tag (main only).
release-patch:
	@bash scripts/bump-version.sh patch --tag

release-minor:
	@bash scripts/bump-version.sh minor --tag

release-major:
	@bash scripts/bump-version.sh major --tag

# Check or generate Sparkle EdDSA signing key in macOS Keychain.
sparkle-keygen:
	@test -x "$(SPARKLE_BIN_DIR)/generate_keys" || { \
		echo "Resolving Sparkle package…"; \
		xcodebuild -project $(BUNDLE_NAME).xcodeproj -scheme $(BUNDLE_NAME) \
			-derivedDataPath $(BUILD_DIR)/DerivedData -resolvePackageDependencies; \
	}
	@"$(SPARKLE_BIN_DIR)/generate_keys"

# Render the app icon slices from scripts/render-icon.swift. No-op when slices
# are already newer than the script.
render-icon:
	@if [ "$(ICONSET)/Contents.json" -nt scripts/render-icon.swift ] && [ -n "$$(ls $(ICONSET)/app-icon-512x512@1x.png 2>/dev/null)" ]; then \
		echo "✅ Icon slices up to date"; \
	else \
		swift scripts/render-icon.swift; \
	fi

# Generate/update Sparkle appcast.xml from build/Postmark.dmg.
appcast:
	@SPARKLE_BIN_DIR="$(SPARKLE_BIN_DIR)" python3 scripts/generate-appcast.py \
		--dmg "$(BUILD_DIR)/$(BUNDLE_NAME).dmg" \
		--version "$(VERSION)" \
		--build "$(BUILD_NUMBER)" \
		--tag "v$(VERSION)" \
		--existing "$(APPCAST_URL)" \
		--output "$(BUILD_DIR)/appcast.xml"

# Development build (assumes icon rendered). Copies the complete .app bundle
# (including Sparkle.framework + Info.plist), swaps the MailKit appex binary
# with the bare-swiftc build, re-signs inside-out, and keeps a single appex
# registered with PlugInKit.
# Unit tests (SwiftPM test target: parsers, sanitizers, prompt guard, forward budget).
test:
	swift test

build: render-icon
	xcodebuild -project $(BUNDLE_NAME).xcodeproj \
		-scheme $(BUNDLE_NAME) \
		-configuration Debug \
		-destination 'platform=macOS' \
		-derivedDataPath $(BUILD_DIR)/DerivedData \
		MARKETING_VERSION="$(VERSION)" \
		CURRENT_PROJECT_VERSION="$(BUILD_NUMBER)" \
		ENABLE_DEBUG_DYLIB=NO \
		CODE_SIGNING_ALLOWED=NO \
		build
	@rm -rf "$(APP_BUNDLE)"
	@mkdir -p "$(BUILD_DIR)"
	@cp -R "$(BUILD_DIR)/DerivedData/Build/Products/Debug/$(BUNDLE_NAME).app" "$(APP_BUNDLE)"
	@cp Postmark/Resources/PostmarkRules.json.template "$(APP_BUNDLE)/Contents/Resources/" 2>/dev/null || true
	@bash scripts/build-mailkit-appex.sh "$(APP_BUNDLE)/Contents/PlugIns/PostmarkMail.appex"
	@bash scripts/sign-bundle.sh "$(APP_BUNDLE)" -
	@echo "\n✅ Built: $(APP_BUNDLE) v$(VERSION) ($(BUILD_NUMBER))"
	@bash scripts/register-mailkit-appex.sh

# Release build (optimized, universal: arm64 + x86_64, ad-hoc signed)
release: render-icon
	xcodebuild -project $(BUNDLE_NAME).xcodeproj \
		-scheme $(BUNDLE_NAME) \
		-configuration Release \
		-destination 'generic/platform=macOS' \
		-derivedDataPath $(BUILD_DIR)/DerivedData \
		MARKETING_VERSION="$(VERSION)" \
		CURRENT_PROJECT_VERSION="$(BUILD_NUMBER)" \
		ARCHS="arm64 x86_64" \
		ONLY_ACTIVE_ARCH=NO \
		CODE_SIGNING_ALLOWED=NO \
		build
	@rm -rf "$(APP_BUNDLE)"
	@mkdir -p "$(BUILD_DIR)"
	@cp -R "$(BUILD_DIR)/DerivedData/Build/Products/Release/$(BUNDLE_NAME).app" "$(APP_BUNDLE)"
	@cp Postmark/Resources/PostmarkRules.json.template "$(APP_BUNDLE)/Contents/Resources/" 2>/dev/null || true
	@bash scripts/build-mailkit-appex.sh "$(APP_BUNDLE)/Contents/PlugIns/PostmarkMail.appex"
	@bash scripts/sign-bundle.sh "$(APP_BUNDLE)" -
	@lipo "$(EXECUTABLE)" -verify_arch arm64 x86_64 || \
		{ echo "❌ Expected universal binary, got: $$(lipo -archs "$(EXECUTABLE)")"; exit 1; }
	@echo "Architectures: $$(lipo -archs "$(EXECUTABLE)")"
	@echo "\n✅ Release built: $(APP_BUNDLE) v$(VERSION) ($(BUILD_NUMBER))"
	@bash scripts/register-mailkit-appex.sh

# One-time local config. Creates Makefile.local from the example (gitignored,
# no secrets: notary credentials live in the keychain, not in files).
setup:
	@if [ ! -f Makefile.local ]; then \
		cp Makefile.local.example Makefile.local; \
		echo "✅ Created Makefile.local — edit SIGNING_IDENTITY + TEAM_ID, then run: make notary-login"; \
	else \
		echo "Makefile.local already exists."; \
	fi

# Store notary credentials in the macOS keychain.
notary-login:
	@test -n "$(APPLE_ID)" || { echo "❌ Set APPLE_ID in Makefile.local (copy from Makefile.local.example)"; exit 1; }
	@test -n "$(TEAM_ID)" || { echo "❌ Set TEAM_ID in Makefile.local"; exit 1; }
	@echo "Storing notary credentials in the keychain as '$(KEYCHAIN_PROFILE)'…"
	xcrun notarytool store-credentials "$(KEYCHAIN_PROFILE)" --apple-id "$(APPLE_ID)" --team-id "$(TEAM_ID)"
	@echo "✅ Credentials stored. Now run: make release-dmg"

# Code sign (for distribution outside App Store). Signs Sparkle.framework
# (inside-out), PostmarkMail.appex, and Postmark.app with hardened runtime.
sign: render-icon
	@test -n "$(SIGNING_IDENTITY)" || { echo "❌ SIGNING_IDENTITY unset — put it in Makefile.local (see Makefile.local.example)"; exit 1; }
	@test -n "$(TEAM_ID)" || { echo "❌ TEAM_ID unset — put it in Makefile.local"; exit 1; }
	xcodebuild -project $(BUNDLE_NAME).xcodeproj -scheme $(BUNDLE_NAME) \
		-configuration Release -destination 'generic/platform=macOS' \
		-derivedDataPath $(BUILD_DIR)/DerivedData \
		MARKETING_VERSION="$(VERSION)" \
		CURRENT_PROJECT_VERSION="$(BUILD_NUMBER)" \
		ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
		CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES \
		CODE_SIGN_IDENTITY="$(SIGNING_IDENTITY)" DEVELOPMENT_TEAM="$(TEAM_ID)" \
		ENABLE_HARDENED_RUNTIME=YES \
		CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
		OTHER_CODE_SIGN_FLAGS=--timestamp \
		build
	@rm -rf "$(APP_BUNDLE)"
	@mkdir -p "$(BUILD_DIR)"
	@cp -R "$(BUILD_DIR)/DerivedData/Build/Products/Release/$(BUNDLE_NAME).app" "$(APP_BUNDLE)"
	@cp Postmark/Resources/PostmarkRules.json.template "$(APP_BUNDLE)/Contents/Resources/" 2>/dev/null || true
	@bash scripts/build-mailkit-appex.sh "$(APP_BUNDLE)/Contents/PlugIns/PostmarkMail.appex"
	@bash scripts/sign-bundle.sh "$(APP_BUNDLE)" "$(SIGNING_IDENTITY)"
	@bash scripts/register-mailkit-appex.sh

# Notarize (requires Apple Developer account + `make notary-login` once).
notarize: sign
	@xcrun notarytool history --keychain-profile "$(KEYCHAIN_PROFILE)" >/dev/null 2>&1 || { echo "❌ keychain profile '$(KEYCHAIN_PROFILE)' not found — run: make notary-login"; exit 1; }
	@echo "Creating ZIP for notarization…"
	@rm -f "$(BUILD_DIR)/$(BUNDLE_NAME).zip"
	ditto -c -k --keepParent "$(APP_BUNDLE)" "$(BUILD_DIR)/$(BUNDLE_NAME).zip"
	xcrun notarytool submit "$(BUILD_DIR)/$(BUNDLE_NAME).zip" --keychain-profile "$(KEYCHAIN_PROFILE)" --wait
	xcrun stapler staple "$(APP_BUNDLE)"
	@spctl -a -vv "$(APP_BUNDLE)"
	@echo "✅ Notarized and stapled: $(APP_BUNDLE)"

# Create DMG for distribution (from the signed app)
dmg: sign
	@rm -f "$(BUILD_DIR)/$(BUNDLE_NAME).dmg"
	./scripts/create-dmg.sh "$(APP_NAME)" "$(APP_BUNDLE)" "$(BUILD_DIR)/$(BUNDLE_NAME).dmg"
	@echo "✅ DMG created: $(BUILD_DIR)/$(BUNDLE_NAME).dmg"

# Full distribution: sign → notarize+staple app → DMG → sign DMG → notarize+staple DMG
release-dmg: notarize
	@test -n "$(SIGNING_IDENTITY)" || { echo "❌ SIGNING_IDENTITY unset — see Makefile.local.example"; exit 1; }
	@rm -f "$(BUILD_DIR)/$(BUNDLE_NAME).dmg"
	./scripts/create-dmg.sh "$(APP_NAME)" "$(APP_BUNDLE)" "$(BUILD_DIR)/$(BUNDLE_NAME).dmg"
	codesign --force --options runtime --timestamp --sign "$(SIGNING_IDENTITY)" "$(BUILD_DIR)/$(BUNDLE_NAME).dmg"
	xcrun notarytool submit "$(BUILD_DIR)/$(BUNDLE_NAME).dmg" --keychain-profile "$(KEYCHAIN_PROFILE)" --wait
	xcrun stapler staple "$(BUILD_DIR)/$(BUNDLE_NAME).dmg"
	@spctl -a -vv --type open --context context:primary-signature "$(BUILD_DIR)/$(BUNDLE_NAME).dmg"
	@echo "✅ Distribution-ready DMG: $(BUILD_DIR)/$(BUNDLE_NAME).dmg (v$(VERSION) build $(BUILD_NUMBER))"

# End-to-end local release: sign + notarize DMG → sign Sparkle appcast →
# push commit/tag → publish GitHub Release (triggers GitHub Pages appcast deploy).
publish: release-dmg appcast
	@command -v gh >/dev/null 2>&1 || { echo "❌ gh CLI not installed (brew install gh)"; exit 1; }
	@BRANCH="$$(git rev-parse --abbrev-ref HEAD)"; \
	if [ "$$BRANCH" != "main" ]; then \
		echo "❌ Releases must be published from main (currently on '$$BRANCH')."; \
		exit 1; \
	fi
	@if ! git rev-parse "v$(VERSION)" >/dev/null 2>&1; then \
		echo "❌ Tag v$(VERSION) not found. Run \`make tag\` on main first."; \
		exit 1; \
	fi
	@git push origin "v$(VERSION)"
	@if gh release view "v$(VERSION)" >/dev/null 2>&1; then \
		gh release upload "v$(VERSION)" "$(BUILD_DIR)/$(BUNDLE_NAME).dmg" "$(BUILD_DIR)/appcast.xml" --clobber; \
	else \
		gh release create "v$(VERSION)" "$(BUILD_DIR)/$(BUNDLE_NAME).dmg" "$(BUILD_DIR)/appcast.xml" \
			--title "Postmark v$(VERSION)" \
			--generate-notes \
			--latest; \
	fi
	@echo "\n🚀 Published Postmark v$(VERSION) (build $(BUILD_NUMBER))"
	@echo "   GitHub Actions will deploy appcast.xml to $(APPCAST_URL) shortly."

# Build and run
run: build
	@bash scripts/register-mailkit-appex.sh "$(APP_BUNDLE)"
	@open "$(APP_BUNDLE)"

# Install to /Applications
install: sign
	@rm -rf "/Applications/$(APP_NAME).app"
	@cp -R "$(APP_BUNDLE)" "/Applications/$(APP_NAME).app"
	@RESTART_APPEX=1 bash scripts/register-mailkit-appex.sh
	@echo "✅ Installed to /Applications/$(APP_NAME).app (v$(VERSION) build $(BUILD_NUMBER))"

# Uninstall from /Applications
uninstall:
	@rm -rf "/Applications/$(APP_NAME).app"
	@bash scripts/register-mailkit-appex.sh
	@echo "✅ Removed /Applications/$(APP_NAME).app"

# Clean build artifacts
clean:
	rm -rf $(BUILD_DIR)
	@echo "✅ Cleaned"
