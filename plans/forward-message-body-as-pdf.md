# Plan: forward the original message body (as PDF) alongside attachments

**Goal** — when Postmark forwards a message (Silo doc-forward pass, and the
per-rule `forwardTo` pass), also forward the *original message body* with its
formatting intact. Decision: **render the body to a PDF and attach it** — HTML
email content is rejected (see Decision below).

## Decision: PDF attachment, not HTML email content

| Route | Viability |
|---|---|
| Forward body as **HTML email content** | **Rejected.** Mail's AppleScript outgoing-message `content` property is plain text only — there is no supported way to create an HTML-bodied forward via AppleScript, so formatting would not survive even if Mail accepted it. |
| Forward body as **PDF attachment** | **Chosen.** Silo's inbound webhook **only ingests attachments** (`InboundEmailWebhookController.php:66` — zero attachments → 204, body never read). `application/pdf` is on the allowlist (`InboundContentTypes::ALLOWED_CONTENT_TYPES`), and the `.pdf`-extension fallback also admits octet-stream-labelled forwards. The correct HTML body is already obtainable from `source of m` (the same RFC822 source `MailBridge.resolveAttachments` already fetches). |

Motive case this unblocks: an email whose call sheet is **inline in an HTML
body** (not a MIME attachment) currently forwards nothing and Silo silent-drops
it. An attached body PDF gives Silo something to file and run extraction on.

## Data flow

```
TriageCoordinator
  └ resolveMessage(for:)            (one `source of m` fetch — no second AppleScript call)
       ├ attachments: [MailAttachment]   (unchanged, via existing MIMEParser.parse)
       └ bodyPart: html/plain + cid map  (new MIMEParser extraction)
  └ SiloForwarder.forward / .forwardWholeMessage
       ├ render bodyPart → body.pdf  (best-effort, timeout+size-capped)
       └ MailScripts.forwardAttachments(..., attachments: [eligible files..., body.pdf])
            → Mail sends attachments incl. body PDF
Silo inbound webhook → stores body.pdf in shoot-date folder, runs extraction (unchanged)
```

## Changes

### 1. `Postmark/Services/Mail/MIMEParser.swift` — expose the body part
- Add `struct MessageBody { let html: String?; let plain: String?; let cidParts: [String: Data] }` and
  `static func body(source: String) -> MessageBody`.
- Walk the existing `Part` tree (reuse `collectAttachments`' traversal): collect the
  first `text/html` and first `text/plain` leaf (decode via the existing
  `decodedBody`), plus a map `Content-ID → decoded bytes` from every leaf that
  carries a `Content-ID` header (needed for `cid:` inline images).
- Parse the `Content-ID` header in the `Part` init (strip `<...>`).

### 2. `Postmark/Services/Mail/MailBridge.swift` — one fetch, two results
- Refactor `resolveAttachments(for:)`: internally it already runs
  `MailScripts.messageSource(messageID:)`. Add
  `static func resolveMessage(for messageID: String) async throws -> (attachments: [MailAttachment], body: MIMEParser.MessageBody)`.
- Keep `resolveAttachments` as a thin wrapper (or update the single caller in
  `TriageCoordinator`; grep first — only `TriageCoordinator` calls it). Never
  fetch `source` twice for one message.

### 3. New `Postmark/Services/Silo/BodyPDFRenderer.swift` — HTML/plain → PDF
- `import WebKit`. API verified against this SDK:
  `WKWebView.createPDF(configuration:completionHandler:)` (macOS 13+).
- `@MainActor static func render(body: MIMEParser.MessageBody) async throws -> Data`:
  1. Pick `body.html`; if absent, wrap `body.plain` in a minimal HTML template
     (`<html><body><pre style="font-family:-apple-system; white-space:pre-wrap">…escaped…</pre></body></html>`).
  2. Resolve `cid:` URLs: replace `src="cid:<id>"` / `url('cid:<id>')` with inline
     `data:<mime>;base64,<b64>` built from `cidParts` (call-sheet emails commonly
     embed logos/maps inline; without this the PDF shows broken-image icons).
  3. `WKWebView` (fresh config, `javaScriptEnabled = false`,
     `setValue(false, forKey: "drawsBackground")`), `loadHTMLString(html, baseURL: nil)`,
     await `didFinish` via a `WKNavigationDelegate` continuation wrapped in
     `withCheckedThrowingContinuation`; then
     `try await createPDF(configuration:)` → `Data`.
- Guards (reliability in a headless daemon):
  - **Timeout ~20s** for load + createPDF → throw.
  - **Size cap**: skip render if the HTML part exceeds ~2 MB (some call sheets
    embed multi-MB images; a render would block the sweep and bloat the forward).
  - A render failure is **never fatal**: the caller logs and forwards the real
    attachments anyway.

### 4. `Postmark/Models/PostmarkRules.swift` + template + fallback — config flag
- `ForwardConfig`: add `var includeBodyPDF: Bool? = nil` (optional so existing
  rule files still decode) with `var includeBodyPDFOrDefault: Bool { includeBodyPDF ?? true }`.
  Mirrors the `includeRead`/`includeReadOrDefault` pattern in `PollingConfig`.
- Ship `"includeBodyPDF": true` in `PostmarkRules.json.template` and in
  `RulesStore.fallbackRulesJSON`.

### 5. `Postmark/Services/Silo/SiloForwarder.swift` — attach the body PDF
- `forward(...)`: after `saveAttachments`, if `includeBodyPDFOrDefault`:
  `BodyPDFRenderer.render(messageBody)` → write `body.pdf` into the same temp
  folder, append `("…/message-body.pdf", "message-body.pdf")` to `attachFiles`,
  and record "Attached body PDF (N KiB)" in the Activity log.
  - **Eligibility change**: the forward now proceeds when `eligible.isEmpty`
    **if the body PDF rendered** (`!attachFiles.isEmpty` still guards the send —
    it now means "≥1 eligible doc attachment OR the body PDF"). This is the
    inline-HTML-call-sheet case: no MIME attachment, but the body *is* the doc.
  - A body-PDF render failure appends a non-fatal error to `outcome.errors`
    ("body PDF render failed (…), forwarded attachments only").
- `forwardWholeMessage(...)`: same — attach body.pdf when
  `includeBodyPDFOrDefault`; the existing `guard !attachFiles.isEmpty` ("never
  send an empty shell") then naturally covers "no attachments AND body render
  failed". Receipts that are HTML-in-body now forward usefully.
- Filename: `message-body.pdf` (stable; Silo dedupes by content hash across
  re-forwards, and per-email shoot-date folders prevent cross-message collision).
- Neither path changes the plain-text `content:` intro line (`forwardAttachments`
  body argument stays as-is) — the body PDF rides in as an attachment.

### 6. Shadow mode is untouched
- Body rendering is gated inside the two forward paths, which only run when
  `actingEnabled` (already the case). Shadow-mode log lines unchanged.

## Failure modes / edge cases

| Case | Behaviour |
|---|---|
| Body has no HTML part, only plain text | Wrapped and rendered; formatting = the `<pre>` template. |
| HTML references `cid:` images | Resolved to data URIs when the source carries those parts; missing parts degrade to broken-image icons, never a crash. |
| Body > 2 MB / render times out | Body PDF skipped, attachments still forwarded, non-fatal error logged. No message shadows postmark's sweep. |
| WKWebView unavailable at daemon runtime | Same non-fatal path (render throws → attachments only). |
| Zero eligible attachments + render fails | `attachFiles` empty → existing "skip, no empty message" guard fires as today. |
| Re-forward of the same message | Body PDF bytes are deterministic → Silo's `(user_id, content_hash)` dedup keeps one row. |
| Silo creates an extra `call_sheets` row for the body PDF | Expected and deliberate — the body *is* a document the user asked to preserve. Not a Postmark change. |

## Rollout

Backwards-compatible by construction: `includeBodyPDF` is optional (decodes to
`true` via `includeBodyPDFOrDefault`), so existing user rule files get the new
behaviour with no migration. No Silo server changes, no Mail app changes, no
new entitlements (WebKit is auto-linked; rendering needs no network entitlement).

## Validation

1. `make build` (all targets) — project compiles with the new file (auto-added
   via the synchronized folder group).
2. Standalone smoke test of the renderer against a **real HTML call sheet**:
   a tiny `/var/tmp` driver feeds a sample HTML-table body (plus a `cid:` image)
   through `BodyPDFRenderer` and asserts the output starts with `%PDF`. Then the
   same against the real McD's FESTIVE message source (the 1.8 MB fixture the
   MIME parser already validates with).
3. Manual end-to-end (dev Silo inbound, never prod): email yourself an
   **inline-HTML call sheet (no attachment)** → Triage Now → Activity log shows
   `Attached body PDF` → forwarded to the dev address → Silo files
   `<shoot-date>/message-body.pdf` and runs extraction.
4. Regression: email a normal call-sheet **with** a PDF attachment → both the
   real PDF and `message-body.pdf` are forwarded; nothing else regressed
   (classifier/cooldown/move paths untouched).
5. Shadow mode: `Enable Triage` off + Triage Now produces the existing shadow
   log lines — no forward, no render.

## Open items (decided, implementer can adjust)

- **Both forward paths** get the body PDF (Silo doc-forward *and* per-rule
  `forwardTo`). If you'd rather gate the two independently, add a second flag —
  not needed for v1.
- **`WKWebView` is the recommended renderer** (real browser layout → true
  formatting for HTML tables). `NSAttributedString(html:)` is the documented
  fallback if WebKit proves flaky, at the cost of table/CSS fidelity.