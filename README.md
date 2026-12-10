<p align="center">
  <img src="Postmark/Resources/Assets.xcassets/AppIcon.appiconset/app-icon-512x512@1x.png" width="128" height="128" alt="Postmark icon">
</p>

<h1 align="center">Postmark</h1>

<p align="center">
  <strong>Quiet AI inbox triage for Apple Mail, with built-in production paperwork forwarding to <a href="https://silo.day">Silo</a>.</strong>
</p>

<p align="center">
  <a href="https://github.com/bencolson/Postmark/releases/latest">Download</a> &middot;
  <a href="#features">Features</a> &middot;
  <a href="#works-with-silo">Silo Integration</a> &middot;
  <a href="#getting-started">Getting Started</a> &middot;
  <a href="#privacy">Privacy</a> &middot;
  <a href="#building-from-source">Build from Source</a> &middot;
  <a href="#credits--license">Credits</a>
</p>

---

Postmark lives quietly in your macOS menu bar and keeps your Apple Mail inbox organized using your own AI API key (**OpenRouter**, **OpenAI**, or **Anthropic**). When new mail arrives, Postmark classifies each message against your rules, moves or marks it read, optionally drafts a reply in Mail's Drafts folder, and forwards film/TV production paperwork straight into **[Silo](https://silo.day)**.

## Features

- **Bring your own AI provider** — Use **OpenRouter**, **OpenAI**, or **Anthropic** with any model you prefer.
- **Fast + reliable triage** — Reacts to incoming mail via a lightweight Apple Mail extension, backed by a configurable scheduled poll so nothing gets missed.
- **Customizable categories & rules** — Define categories, edit classification prompts, and choose per-category actions: leave in Inbox or move to a mailbox, mark as read, draft a reply (never auto-sent), or forward to an address.
- **Safe Dry-Run mode** — Test new rules or prompt tweaks under **Settings → Rules** without moving mail, forwarding documents, or marking messages as processed.
- **Built-in [Silo](https://silo.day) forwarding** — Automatically spots production documents in attachments (and optionally inline HTML call sheets) and forwards them straight to your Silo inbox.
- **Live Activity log** — Inspect every poll, classification, action, and forward in real time (with an option to open automatically on launch).
- **Quiet hours & automatic updates** — Pause automatic triage and notifications on your own schedule, and stay up to date automatically via Sparkle 2.

## Works with [Silo](https://silo.day)

Postmark is built to pair seamlessly with **[Silo](https://silo.day)** for freelance crew and production workflows.

Regardless of how an email is categorized, Postmark inspects incoming attachments (and, if enabled, inline HTML email bodies) to identify shoot paperwork:

- **Call Sheets**
- **Movement Orders**
- **Risk Assessments**
- **Storyboards**
- **Treatments**
- **Specs**

Eligible documents are forwarded directly to your personal `@mail.silo.day` inbound address (optionally attaching the email body as a PDF so inline details travel with the document), while invoices, logos, signatures, and unrelated files are left untouched. Choose which document types to forward and manage your inbound address in **Settings → Silo**.

## Getting Started

**Requirements:** macOS 14 (Sonoma) or later and Apple Mail.

1. **Install:** Download the latest `Postmark.dmg` from [GitHub Releases](https://github.com/bencolson/Postmark/releases/latest) and drag **Postmark** to your Applications folder.
2. **Grant permissions:** Launch Postmark from Applications and allow **Automation** access to Apple Mail when prompted. (For instant triggers when mail arrives, enable the **PostmarkMail** extension in **Mail → Settings → Extensions**.)
3. **Connect an AI provider:** Click the Postmark menu-bar icon, open **Settings → Providers**, choose **OpenRouter**, **OpenAI**, or **Anthropic**, pick a model, and paste your API key.
4. **Configure Rules (and optional Silo):**
   - Review your categories, actions, and prompts in **Settings → Rules**.
   - Turn on **Dry-run mode** and right-click the menu-bar icon → **Triage Now (Dry Run)** to preview what Postmark would do in the **Activity** window.
   - If you use **[Silo](https://silo.day)**, enter your `@mail.silo.day` address in **Settings → Silo**.
5. **Go live:** Turn off **Dry-run mode** and switch on **Automatic Triage** in **Settings → General** (or from the right-click menu-bar menu).

> **Tip:** Left-click the menu-bar icon to open **Settings**; right-click for quick actions (**Triage Now**, **Automatic Triage**, **Activity…**, and **Check for Updates…**).

## Privacy

- **Secrets stay in Keychain:** Your AI API keys and Silo inbound address are stored exclusively in macOS Keychain — never in plain-text config files.
- **Direct to your provider:** Email content is sent only to the AI provider you configure (and eligible production documents to your own `@mail.silo.day` address).
- **Local storage:** Rules live locally at `~/Library/Application Support/Postmark/PostmarkRules.json`, and cooldown history stays in a local SQLite database.
- **No telemetry:** Zero analytics, tracking, or third-party servers.

## Building from Source

Requires Xcode 16+ on macOS 14+.

```bash
git clone https://github.com/bencolson/Postmark.git
cd Postmark
make build
make run
```

Open `Postmark.xcodeproj` in Xcode to build, run, or inspect SwiftUI Previews directly.

| Command | Description |
|---------|-------------|
| `make build` | Debug build (`build/Postmark.app`, embeds Sparkle, signs inside-out) |
| `make run` | Build and launch Postmark |
| `make test` | Run the test suite (`swift test`) |
| `make release` | Optimized universal (`arm64` + `x86_64`) build |
| `make sign` | Developer ID–signed build (requires `Makefile.local`) |
| `make release-dmg` | Signed, notarized, stapled `build/Postmark.dmg` |
| `make version` | Show current version & build number from `Config/Version.xcconfig` |
| `make bump-patch` / `bump-minor` / `bump-major` | Bump `Config/Version.xcconfig` on `dev` before opening a PR to `main` |
| `make tag` | Tag `vX.Y.Z` on `main` after merging a `dev` → `main` PR |
| `make publish` | Sign & notarize locally, sign Sparkle appcast, push tag, and publish GitHub Release |
| `make clean` | Remove build artifacts |

See [docs/RELEASING.md](docs/RELEASING.md) for the versioning, signing, and Sparkle 2 release workflow.

### Tests

`make test` runs the `PostmarkTests` target: unit tests for the MIME parser, prompt isolation, output parsing, AI clients (HTTP stubbed), sanitisers and stores, plus end-to-end triage runs against a fake Mail and a scripted model. The tests need no Mail account, Keychain entries, API keys or network, and they never touch `~/Library/Application Support/Postmark`: under XCTest, `AppPaths` redirects all files to a temp folder. CI runs the suite and an Xcode build on every pull request.

To pin a known limitation you aren't fixing yet, add a `testKnownGap_…` test that asserts the correct behaviour inside `XCTExpectFailure`. It will start failing once the gap is fixed; then drop the `XCTExpectFailure` line.

## Credits & License

Postmark was originally forked from [apple-mail-ai-plugin](https://github.com/jpwahle/apple-mail-ai-plugin) by [Jan Philip Wahle](https://github.com/jpwahle), repurposing its macOS menu-bar, SwiftUI, and Apple Mail scripting scaffold into an automatic inbox triage and [Silo](https://silo.day) forwarding app.

Released under the [MIT License](LICENSE).
