---
name: universal-automation
description: >
  Drive browsers (CDP/WebDriver), native macOS/Linux/Windows apps, and
  Flutter surfaces through the universal_automation family: the
  observe/act/verify loop, declarative plans composed as typed Dart
  (YAML snapshots for agents), intent routing, screencast recording, and
  humanized input dynamics (ADR-0044 behavior profiles). Use when a task
  needs UI automation, browser driving, plan-based testing, or
  app-intent invocation — via the `universal-automation` CLI, the
  `automation_*` MCP tools, or a Dart plan file.
---

# Universal Automation Toolkit

**One MCP server** with platform adapters behind the same tools (ADR 0009).
Never add a separate per-platform MCP server (`android-use`, `ios-use`, …).
Add a `universal_driver_*` / `universal_browser_*` adapter and register its
factory on the toolkit registry; keep a single client `mcp.json` entry.

One vocabulary for the observe/act/verify loop across browser and OS
tiers (ADR 0046). **Never owns target lifecycle** (apps, emulators, simulators):
oka creates targets and declares `oka_devices` id + typed `vmServiceUri` before
attach — never scrape `flutter run` or tool output. UA still runs **bounded tool
calls** (`adb`, `xcrun`, …) through **`oka_process`** / **`universal_tooling_runtime`**.

**Dart is the source of truth; YAML/JSON documents are snapshots** (the
agent interchange). Code steps make plans first-class code: terminal
commands, oka calls, arbitrary checks.

## Linked tiers

| Tier                       | Transport         | Notes                                                                                                                             |
| -------------------------- | ----------------- | --------------------------------------------------------------------------------------------------------------------------------- |
| Chromium / Flutter web AOT | `cdp`             | snapshots, semantic clicks, profiles, `record`; full page, size cap, JPEG, tab selection                                          |
| Safari / WebDriver ends    | `webdriver`       | actions + screenshots; no a11y tree; no full page, resize, or JPEG (W3C has none)                                                 |
| macOS apps                 | `osAccessibility` | focused app; Accessibility (+Screen Recording) TCC; `navigate` opens the system browser (ADR 0003); size cap + JPEG, no full page |
| Linux apps                 | `osAccessibility` | session D-Bus AT-SPI; `navigate` opens the system browser                                                                         |
| Windows apps               | `osAccessibility` | UIA sidecar binary; `navigate` opens the system browser                                                                           |
| Flutter JIT (debug)        | `vmService`       | inject `DriverFactory` (composition root)                                                                                         |

## MCP tools (plugin server mounted)

| Tool                         | Purpose                                                                                                                                                                                                                                                             |
| ---------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `automation_capabilities`    | What this server can reach — default transport, per-tier endpoints + reachability probe, verb matrix, routing + handle config. Call first when unsure which tier a verb will take.                                                                                  |
| `automation_observe`         | Semantic snapshot of a surface (read-only). Pass `view` (`{subtreeOf, identifierPrefix, fields, maxNodes, panes}`) for a rendered, ref-stable observation instead of the raw tree; `diff: true` adds +/-/~ rows against the previous viewed observation (ADR 0052). |
| `automation_act`             | navigate/click/type/key/scroll/evaluate/invoke; optional `profile` (ADR-0044 humanized delivery) + `seed`; `returnState: true` attaches the post-action state render — act + observe in one call.                                                                   |
| `automation_verify`          | Checks: `{exists: {role?, name?}}`, `{absent: …}`, `{value: {locator, equals/contains}}`, `{urlContains: s}`.                                                                                                                                                       |
| `automation_screenshot`      | PNG to a local path (opt-in pixels; the semantic channel is primary). `fullPage`, `maxPx`, `format`/`quality` choose how much and how large; `targetId`/`targetUrl`/`targetTitle` pick the browser tab. An **`app` anchor captures that application's window** (returns `windowId`, `bounds`, `clickWith`); no anchor means the main display. |
| `automation_list_apps`       | macOS tier: running, anchorable apps — feed a row into any OS call's `app` argument (background observe/act, ADR 0064).                                                                                                                                             |
| `automation_request_consent` | Ask the OS for a grant the tier needs (`accessibility` for the app tree, `screenRecording` for pixels). The OS shows its own prompt; a capture never raises it by itself.                                                                                           |
| `automation_validate_plan`   | Fail-closed snapshot validation.                                                                                                                                                                                                                                    |
| `automation_run_plan`        | Run a scenario; structured JSON report + receipts.                                                                                                                                                                                                                  |

Ad-hoc tools take a `transport` (`cdp | webdriver | osAccessibility`)
plus an `endpoint` (HTTP base); `osAccessibility` is the desktop tier —
it binds the **focused application** and needs no endpoint. Without
arguments the server uses its `serve` default (`--cdp <base>`, or
`--os` for the desktop tier). A browser with several tabs open takes
`targetId` / `targetUrl` / `targetTitle` to name the one you mean.

## Cold start (first call)

1. `automation_capabilities` — one read-only call: the default
   transport, whether a browser tier is configured (and reachable), the
   verb matrix. No trial-and-error.
2. Desktop work: `automation_list_apps` → anchor via `app: {pid}` →
   `automation_observe` with a `view` → act with `returnState: true`.
3. Browser work: with a browser tier configured, `navigate`/`evaluate`/
   `invoke` attach to it automatically (`routedTo` in the result says
   so). With none configured, desktop `navigate` opens the OS default
   browser — an **untracked** surface: observe it by anchoring the
   browser app, drive it by configuring a tier (below).

## Background operation (no focus shift)

The OS tier can work an app you are not looking at. The rungs, measured:

1. **Semantic (best):** `automation_observe` with an `app` anchor, then
   `click`/`setValue`/`elementAction` by role/name — AX actions act below
   the focus layer. Needs the app to expose an AX tree.
2. **Window-local pointer:** `automation_screenshot {app: {pid}}` returns a
   `windowId`; then
   `automation_act {action: "clickAt", windowId, x, y, pixelInjection: true}`
   maps window points to screen space and posts to the target pid.
3. **Keyboard / scroll:** `type`, `key`, `scroll` on an anchored session post
   to the pid.
4. **Last resort:** `foreground: true` — an explicit opt-in that activates the
   app and records the cost (`focusContract: activated`).

Rules that keep this honest: a **global** pointer verb (`clickAt` with no
`windowId`, `moveTo`, `drag`) is still the HID stream and refuses with
`foregroundRequired` on a background anchor. A post is fire-and-forget — the
receipt proves macOS accepted the event, not that the app reacted: verify with
a fresh observation. An anchored screenshot refuses when the app has no window
(pass `listWindows: true, onScreenOnly: false` to see what the window server
holds) instead of quietly returning the display.

## Flutter apps (desktop / mobile, debug)

A Flutter app's AX tree is empty until semantics are enabled — an OS-tier
anchor sees the menu bar and nothing else. Two ways through:

- **The app's own agent tools (rung 0 — try this first):** a debug app built on
the Flutter MCP toolkit publishes `agent_catalog` / `agent_invoke` over the VM
service, so an app that registers shell or domain tools for agents can be driven
by tool call. `automation_act {action: "invoke", name: "shell_open_tab",
args: {"id": "boards"}, returnState: true}` — no pointer, no focus, no visible
window, no TCC grant. Measured 2026-11-26: this switched Last Answer's pane
while the app was `active: false` and every window read `onScreen: false`.
Discover the names with `{action: "invoke", name: "…"}` guesses or the app's
docs; a refusal names the registry miss.
- **Instrumented tier (preferred in debug):** attach the app's Flutter MCP
toolkit server and drive it over the VM service — semantic snapshot plus
`tap`/`enterText` by ref, no OS events, no focus, no TCC grants. `serve --vm
<uri>` / `transport: "vmService"`.
- **Semantics + OS tier:** with app semantics enabled the widget tree
materializes in AX and rungs 1-2 above work without the VM service.

Coordinates against a Flutter app with no semantics and no VM service are the
only remaining route — and they are blind.

**Measured 2026-11-25 (Last Answer, semantics on):** the macOS AX tier still
walked only the menu bar (166 nodes, zero widget names) — enabling semantics
in the app did not make the widget tree visible to AX. The VM tier, by
contrast, read the live widget tree immediately.

**A VM-tier tap receipt is not proof of a hit.** The driver resolves a
locator strictly (a miss throws `ElementNotFoundException`) and then calls
`ext.mcp.toolkit.tap_widget`; the extension answers `success: true` when it
dispatched a tap at the node's rect — including a node that is scrolled out
of its strip, where the tap lands on nothing. Observed: tapping
`view.tab.boards` returned ok twice while the pane never changed. Read the
post-action state (or observe again) before believing an act on this tier.

**Use `expectChange: true` (added 2026-11-26).** It makes the receipt
falsifiable by the tools rather than by your attention: the server
fingerprints the semantic tree before and after (waiting `settleMs`, default
400) and answers `ok: false, reason: "noChange"` when the tree did not move.
Reach for it on every act whose whole point is a visible result — a tab, a
button, a submit. `noChange` is evidence, not a verdict about the app: the
target may be scrolled out, covered, or reachable only by another tier, so
observe before retrying. Leave it off when no change is expected (selecting
the already-active tab, a no-op toggle).

**On the VM tier, taps self-verify (2026-11-26).** `FlutterVmDriver` now sends
the toolkit's own `awaitChange` with every tap and text entry and refuses with
"was dispatched but the widget tree did not change" when the app reports
`settled: false`. Construct the driver with `verifyTaps: false` only for an app
whose taps legitimately change no semantics.

**The answer rides back (added 2026-11-26).** `perform` returns `void`, so an
invoked tool used to be write-only — you could verify that something happened
but never read what the app said. A driver that can answer implements
`ToolResultSource`; both surfaces carry it as `result`:

```
universal-automation act --vm <uri> --invoke shell_state
{"ok":true,"result":{"ok":true,"activeTab":"boards","groups":[...]}}
```

The VM-service envelope keys (`type`, `method`) are stripped — they describe the
transport, not the answer. The result is cleared before every action, so it can
never be a stale answer from a previous one.

 `FlutterVmDriver` now sends
the toolkit's own `awaitChange` with every tap and text entry and refuses with
"was dispatched but the widget tree did not change" when the app reports
`settled: false`. Construct the driver with `verifyTaps: false` only for an app
whose taps legitimately change no semantics.

**Two `clickAt` paths on the OS tier — they are not equivalent.**

- `clickAt {windowId, x, y}` **without** `pixelInjection` → the semantic path:
the innermost bounded node in the **anchored app's own AX tree** containing
that window-local point is pressed (ADR 0012) — no screen-space dependency,
no focus, no synthesized event. **This is the background default.** Only
when the app tree exposes no bounds does it fall back to a system-wide AX
hit-test (`AXUIElementCopyElementAtPosition`), which needs the point
uncovered on the current Space and refuses a hit on another pid
(`window-local clickAt hit pid X, expected anchored pid Y`) instead of
pressing a stranger's button.
- `pixelInjection: true` → real pointer events posted to the pid. Needs the
window on the current Space; refuses with the reason otherwise.

The receipt names which path ran: `focusCost: "none"` for the AX press,
`focusCost: "stealsFocus"` for pixels. Read it — an `ok` alone does not
say whether the click was free.

This is the same split Codex computer use uses, and it is why that product
works in the background: its service imports `SCStream` / `SCContentFilter`
(observation) and `AXUIElementPerformAction` /
`AXUIElementCopyElementAtPosition` (actuation) — and **no** `CGEventPost`, no
`CGEventPostToPid`, no `CGWarpMouseCursorPosition` (measured 2026-11-26 from
`~/.codex/computer-use`). The small window it shows is the stream, not the
surface being clicked.

**A window that is off screen cannot be clicked with pixels (refused, not
absorbed).** `clickAt` with a `windowId` and `pixelInjection: true` now refuses
with the window's state — another Space, minimized or hidden — and names the
two ways out (bring the app to this Space, or drive it without pixels). Measured
2026-11-26: six such clicks had returned `ok` with zero pixel change.
Coordinates are window-local **points**, not image pixels, whatever
`pixelInjection` says.

**`foreground: true` now verifies, and refuses when activation is declined.**
`activateApp` returning 0 means the request was posted, not that the app came
forward. The rung now waits a bounded window for the app to become frontmost
and answers `activation failed … the action was NOT dispatched` otherwise.
Measured: three activations had reported success while `list_apps` still named
another app active. The action is never retried into an app that never took
focus.

**Pixels can be stale; the receipt says so.** An app whose window is not on
screen stops rendering and hands back its last frame, which reads exactly like
"the UI did not change". Every VM-tier capture now carries `captureFacts`:
`identicalToPrevious` plus a note when true. Measured in one session: three
captures, identical bytes (906421), even after the pane switched to Boards —
while the semantic tree already read `coordination / requested (0)`. Verify with
semantics, not pixels.



## Optional browser tier (ADR 0003)

Flag beats env beats handle artifact:

```bash
universal-automation serve --os --cdp http://127.0.0.1:9222   # flags
UNIVERSAL_AUTOMATION_CDP=http://127.0.0.1:9222 ... serve --os # env (mcp.json)
universal-automation serve --os --handles-dir ~/.oka/handles --browser-handle moli
```

The handle artifact is the oka/moli route: something else starts the
browser (e.g. `moli serve` or `chromium --remote-debugging-port=9222`)
and publishes `<handles-dir>/<name>` containing the absolute URI; the
toolkit attaches and never owns the process.

### Which tab? (browser with several open)

A browser session lists **every** open tab, so attaching to "the first page"
is a guess. Name the tab you mean, and the attach refuses rather than
guessing when the choice is ambiguous:

```bash
universal-automation screenshot --cdp http://127.0.0.1:9222 \
  --target-url /checkout --out /tmp/checkout.png
```

`--target-id`, `--target-url`, `--target-title` (CLI) and `targetId` /
`targetUrl` / `targetTitle` (MCP) pick the tab. In a plan, the same choice
rides the session URI: `http://127.0.0.1:9222#targetUrl=/checkout`.

## Captures that a model can actually use

`automation_screenshot` (and the `screenshot` plan step) take options that
decide _how much_ and _how large_:

| Option                           | Effect                                              | Who honors it |
| -------------------------------- | --------------------------------------------------- | ------------- |
| `fullPage: true`                 | the whole scrollable surface, not just the viewport | CDP           |
| `maxPx: 1024`                    | cap the long side in pixels                         | CDP, macOS    |
| `format: "jpeg"` + `quality: 80` | much smaller for UI content                         | CDP, macOS    |

A tier that cannot honor an option **refuses and names the route out** — it
never quietly returns something else.

`maxPx` is a _budget_, not a fidelity loss: the image is scaled by the
browser **at capture time**, and a vision model downsamples large images to
its own input budget anyway, so capping there keeps every pixel the model
would have seen. A cap smaller than that resolution does discard detail, so
the cap is your explicit choice.

macOS pixels additionally need the **Screen Recording** grant. When it is
missing, ask for it — the OS shows its own prompt:

```
automation_request_consent {kind: "screenRecording"}
```

Accessibility (`kind: "accessibility"`) is the grant for reading and driving
the app tree. A capture never raises either prompt by itself.

## The loop (semantic-first)

Observe through a `view`, act with `returnState`, verify — the agent
reads refs and deltas, not pixels. Each rendered node carries a stable
`ref`; `diff: true` returns only what changed. Screenshots are opt-in
enrichment, and coordinates are the fallback tier (canvas, games,
surfaces no accessibility tree can see), not the primary path.

## Dart plans (primary)

```dart
final plan = AutomationPlan(
  sessions: [
    cdp('browser', uri: Uri.parse('http://127.0.0.1:9222')),
    SessionBinding(name: 'mac', transport: AutomationTransport.osAccessibility),
  ],
  profiles: {'humanish': BehaviorProfile.humanPrior(7)},
  intents: IntentRegistry.fromFiles(['app.intents.json']),
  scenarios: [
    scenario('checkout', steps: [
      navigate(Uri.parse('https://example.com/cart')),
      waitFor([exists(role: 'button', name: 'Checkout')]),
      intent('app', 'fill-email', args: {'text': 'a@b.c'}),
      click(name: 'Checkout', profile: 'humanish', seed: 42),
      exec('flutter', args: ['test']),                    // terminal step
      code((context) async => {'oka': 'call anything'}),  // first-class code
      verifyThat([absent(name: 'Error')]),
      record(const Duration(seconds: 2), '/tmp/out'),      // screencast
      shot('/tmp/cart.png'),
      shot('/tmp/full.png', fullPage: true, maxPx: 1024),
    ]),
  ],
);
final report = await PlanRunner().run(plan, scenarioName: 'checkout');
```

Snapshot export (for agents; refuses code steps):
`planDocument(plan)` → YAML/JSON.

## CLI (snapshots + ad-hoc)

```bash
universal-automation observe  --cdp http://127.0.0.1:9222
universal-automation act      --cdp http://127.0.0.1:9222 --click-name Submit
universal-automation verify   --cdp http://127.0.0.1:9222 --exists role=button,name=Go
universal-automation actions  --cdp http://127.0.0.1:9222
universal-automation screenshot --cdp http://127.0.0.1:9222 --out /tmp/s.png
universal-automation screenshot --cdp http://127.0.0.1:9222 --out /tmp/full.png --full-page
universal-automation screenshot --cdp http://127.0.0.1:9222 --out /tmp/s.jpg --format jpeg --quality 80
universal-automation screenshot --cdp http://127.0.0.1:9222 --out /tmp/tab.png --target-url /checkout
# Instrumented tier: the app's OWN agent tool over the VM service — no pointer,
# no visible window, no TCC grant (the highest background rung):
universal-automation act --vm http://127.0.0.1:PORT/TOKEN=/ \
  --invoke shell_open_tab --arg id=boards --return-state
# An anchored capture of one app's window (returns its windowId + bounds):
universal-automation screenshot --os --app pid=50548 --out /tmp/win.png
universal-automation run      --plan plan.yaml --scenario checkout --out /tmp/out
universal-automation run      --plan plan.yaml --handles-dir ~/.oka/handles
universal-automation serve    --cdp http://127.0.0.1:9222   # MCP stdio
universal-automation serve    --http 8931                    # MCP POST /mcp

# Desktop tier (focused app; macOS AX / Linux AT-SPI / Windows UIA):
universal-automation observe  --os
universal-automation act      --os --click-name New\ Folder
universal-automation serve    --os                           # MCP over the desktop tier
```

Exit codes: 0 pass, 1 automation failure, 2 usage. Results are JSON on
stdout.

## MCP server setup

For an installed MCP client, use `plugin/mcp.json` as the template. Prefer
`command` `universal-automation` on PATH after `plugin/install.sh`, or set
`UNIVERSAL_AUTOMATION_BIN` to the packaged
`pkgs/universal_automation_toolkit/build/cli/<target>/bundle/bin/universal_automation`
executable. Keep `serve --os` for desktop automation. The AOT bundle is the
recommended route for the native tier because it carries linked native assets.

`plugin/install.sh` runs `dart pub get`, builds with `dart build cli` into a
NEW `build/cli-<timestamp>/` directory, links the resulting binary into
`~/.local/bin` (or `UNIVERSAL_AUTOMATION_BIN_DIR`), then proves the new file
can capture. Never rebuild over a bundle that a `serve` process still runs
from, and never treat a `captureRefused` error as a permission problem — see
"macOS: a window you cannot see" below. It does not install a source-mode
fallback when the build produces no binary; correct the build first. For
source development, run from `pkgs/universal_automation_toolkit`:

```bash
dart run bin/universal_automation.dart serve --os
```

That source command is a development route, not a fallback implied by the MCP
client configuration. Rebuild and repoint/restart MCP clients after changing
the toolkit or its native driver.

## House rules and gotchas

- **Fail closed**: every plan violation is reported before anything
  attaches; capability gaps fail loudly, never silently degrade.
- **Borrowed sessions**: detaching never closes the target's process.
- Locators are semantic (`role`/accessible `name`) first; CSS is the
  fallback tier. `wait` instead of sleeps — deep links may resolve on
  the previous page's load event.
- macOS tier needs the Accessibility TCC grant for the _host process_
  (the MCP client or terminal that spawned the binary), and the Screen
  Recording grant for pixels. `automation_request_consent` asks for either;
  the OS shows its own prompt.
- A tier that cannot honor a capture option refuses and names the route
  out — it never returns a cheaper capture than the one asked for.
- Multi-session scenarios: `onSession('name', steps)` or per-step
  `session:`; handle bindings resolve via `--set name=uri` or handle
  artifacts under `--handles-dir`.
- For hermetic tests, compose against the family's fake CDP server
  (`package:universal_browser_cdp/universal_browser_cdp_testing.dart`).

## macOS: a window you cannot see (measured 2026-11-23, macOS 27.2)

An app whose window is not in front of you is the normal case, not a
failure. Before concluding "it has no window", read what the tools say:

- **Read `diagnosis` on every `automation_observe`** before trusting an
  empty or menu-only tree. `windowOffScreen` — the window exists on
  another Space, under Stage Manager, minimized or hidden; raise it
  (`automation_act` with `foreground: true` on a harmless verb for that
  app) and observe again. `windowNotExposed` / `windowTreeEmpty` — the
  window is visible but Chromium/Electron has not materialized its tree
  yet: observe again. `noWindowOpen` — the window server really holds no
  window. `ok` — there is something to act on. A hidden window leaves the
  accessibility tree entirely; the assistive kick cannot change that.
- **`listWindows` lists on-screen windows only by default** and answers
  `offScreenWindows: N` with a note when it left some out. Pass
  `onScreenOnly: false` (with `pid`) to name them; a hidden window still
  captures and clicks by `windowId`. An empty default list is not "no
  window".
- **A window that has never been shown captures as a black frame** — the
  app has not painted it. Raise it once.
- **`captureRefused`** (no image although the Screen Recording preflight
  passed) is bound to the executable's file identity, not to permissions
  or code: the privacy daemon answers Allowed, a hard link to the same
  file still fails, a byte-identical copy at a new inode captures. Re-run
  `plugin/install.sh` (it builds a new file); a rebuild into the same
  path keeps the refused identity.
- `elementNotFound … no accessibility server answered` on `observe` means
  the pid is gone — the app restarted. List apps again.
- **`click` returning `ok` means macOS accepted the AXPress**, not that
  the app did anything: verify with `returnState` or a fresh observe.
  Menu items of a closed status-bar menu are the common no-effect case.
- A locked screen (`CGSSessionScreenIsLocked`) or a sleeping display
  blocks every UI run: nothing renders and nobody sees the result. Ask
  the user to unlock instead of driving behind the lock screen.

## Native background loop (no browser, no webview, ADR 0012)

For a native macOS app or an instrumented Flutter app, the whole loop is
native:

1. `automation_list_apps` → `app: {pid}` (or `bundleId`/`name`) on every call.
2. `automation_observe` with `app` + `waitForTreeMs: 1500` when the tree is
   empty — the assistive kick materializes it without activation; the
   receipt's `backgroundTree.focusChanged` must be `false`. Do **not**
   reach for `foreground: true` except as an explicit last resort.
3. Act with `setValue` / `elementAction` / semantic `clickAt {windowId, x, y}`
   (`focusCost: none`), or pid-scoped `type` / `key` / `scroll`.
4. Pass `expectChange: true` on dispatched events: `reason: noChange` names
   an event that was posted but did not land.
5. For app-defined tools, `automation_act` with `action: invoke`: with a VM
   service endpoint configured it routes to the Flutter app natively
   (`routedTo.transport: vmService`), and the app's answer rides back on
   the receipt. No JS channel and no owned webview sit between the two
   native processes.

## Background browser without CDP (macOS, ADR 0065)

1. `automation_list_apps` → `app: {bundleId: "com.google.Chrome"}`
2. `automation_observe` with `preferWebContent: true` (default) and a `view`
3. `automation_preview` `{op: start, windowId, intervalMs, maxPx}` then `{op: frame, image: true}`
4. `setValue` / `click` by locator, or `clickAt` with `windowId` for window-local semantic hits (no focus steal)

## Computer-use loop (Codex parity, no CDP, ADR 0008)

When the model emits pixel `click(x,y)` / `screenshot` / `type` (not AX locators):

1. `automation_capabilities` — confirm `computerUse.osWindowPixelInjection` on macOS
2. `automation_request_consent` for `accessibility` and `screenRecording` if refusals say so (human approves the OS dialog once)
3. `automation_list_apps` → anchor with `app: {pid}` on every call
4. `automation_computer` `{action: bind}` (optional `windowId`; default = largest on-screen window)
5. `automation_computer` `{action: screenshot}` — image block + `width`/`height`/`scale`; coords are in that image space
6. `click` / `double_click` / `move` / `scroll` / `type` / `keypress` / `wait` on `automation_computer`
7. Rebuild native bridge after driver changes: `./plugin/install.sh`

Semantic `automation_observe` / `automation_act` remain preferred when roles and names exist.

## Adding a platform adapter (checklist, ADR 0009)

1. Implement `AutomationDriver` (+ capability facades as needed) in a new or existing
   `universal_driver_*` / `universal_browser_*` package — not a new MCP binary.
2. Add conformance coverage in `universal_automation_conformance` for the tier’s honest verbs.
3. Register a `DriverFactory` on the composition root / registry; expose routing via existing
   `automation_*` tools (shared observe / act / capture first).
4. **Declared target only** — oka creates apps/emulators/simulators and hands inputs before
   the run: **`oka_devices`** id + typed **`vmServiceUri`** from oka's session manifest (never
   scraped output). UA never owns target lifecycle. Subprocesses for action/capture (`adb`,
   `xcrun`, …) are bounded **`oka_process`** calls; wire through **`universal_tooling_runtime`**,
   not ad-hoc spawn policy. **oka hosts UA** under supervision when deployed that way — do not
   embed oka runners in the MCP server.
5. Put truly platform-only verbs in a **named tool group** (namespace prefix) on the same
   server; list the group in `tools/list` **only** when the adapter package is installed **and**
   its declared target is attached or reachable; emit
   `notifications/tools/list_changed` when the group appears or disappears (keep the agent
   catalog lean — agents pick worse from 100+ tools).
6. Flutter tier: thin over **mcp_flutter's published attach-only driver** (today `VmClient` plus
   `ToolkitDriver` in `flutter_mcp_harness`, planned to split into its own attach-only package);
   fix gaps upstream in mcp_flutter — do not fork a second MCP product.
7. Document install-time optional dependencies; default lean install stays core + desktop OS +
   browser.
8. Update [ADR 0009](https://github.com/Arenukvern/universal_automation_ai_device_use/blob/main/docs/decisions/0009_one_mcp_server_with_adapters.mdx)
   only if the decision itself changes — otherwise extend README and this skill.
