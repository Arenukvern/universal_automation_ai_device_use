# Background browser experience — measured matrix (macOS 27.2, 2026-11-21)

Companion to ADR 0009 (amendment). Every row measured live this session,
driving `https://pub.dev/packages/dart_changesets/admin` end-to-end
through the AOT build (`serve --os --http 8199`), frontmost monitored via
System Events at every step.

| Channel | Background? | Receipt |
|---|---|---|
| Navigate (`NSWorkspace`, `activates:false`) | ✅ zero activation | frontmost ZCode→ZCode across two navigates; 0 `didActivate` notifications (Swift probe) |
| `open -g` | ❌ ignored by Safari GetURL | measured ZCode→Safari shift |
| `open` (old default) | ❌ activates | the original focus-steal bug, fixed |
| safaridriver spawn (failing session) | ❌ ACTIVATES Safari | bisected: pinned-OS navigate = no shift; spawn chain = shift; also leaks a driver process |
| CG window metadata | ✅ universal awareness | window numbers + TITLES + bounds (`13882 = "Personal — dart_changesets package - Adm…"`) — no AX needed |
| ScreenCaptureKit window capture | ✅ real pixels | `automation_screenshot windowId:13882` → 373 KB PNG (this dir) — the admin panel, signed in, settings tree visible |
| `screencapture -l` CLI | ❌ "could not create image" for offscreen windows | CLI-only limitation; SCK works |
| AX windows/web (bridge + System Events) | ❌ menus only | `windowsCount=0` for Safari AND Chrome AND every WebContent pid; `AXManualAccessibility` unsupported (-25205) |
| Act on web controls | ❌ needs a channel | AX dead in background; pid-posted keyboard proven (ADR 0064), pid-posted pointer unproven; JS channels (safaridriver --enable / AppleScript JS / CDP) are the one-time enablers; owned webview = zero gates |

## The zero-activation law (ADR 0009 amendment, final)

The auto-route NEVER spawns safaridriver — its failing session attempt
activates Safari. Default Safari experience = OS tier + `safariOptIn`
receipts; the tracked scrape-backed session is explicit opt-in
(`transport: "webdriver"`). Desktop navigate lowers to the native
background open; the portable `open -g` path remains the fallback.

## Why the lens (mini-window) is the right product answer

The user's ChatGPT-pattern intuition, validated: AX is dead for
background web, but PIXELS are not. A `.nonactivatingPanel` floating
lens fed by the toolkit's ScreenCaptureKit window stream gives (a) the
human legibility ("what is the agent doing?"), (b) the agent a
pixel-grounded observation channel for any background app, and (c) with
an embedded WKWebView phase, a zero-gate CONTROL surface for web tasks.
Mirror tier = universal legibility (all apps, all browsers); embedded
tier = universal web control.
