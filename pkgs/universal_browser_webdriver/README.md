# universal_browser_webdriver

Pure-Dart W3C WebDriver client with a `safaridriver` endpoint adapter —
Safari automation with **no Java and no Node**.

Part of the `universal_automation_*` family
([ADR 0037](../../docs/decisions/0037_universal_automation_family.md)).

## What it does

- `WebDriverClient` — classic WebDriver over HTTP: sessions, navigation,
  element lookup (`css selector`, `xpath`, `link text`, …), clicks,
  typing, key actions, screenshots. Error envelopes map onto the family's
  typed exceptions.
- `WebDriverDriver` — the family's observe/act/verify contract over a
  session. The semantic snapshot is **scraped in-page**: one
  `execute/sync` DOM walk (tag + ARIA → role/name/value/bounds) rendered
  into the family's `AxNode` model — the same observation format the CDP
  and OS tiers emit. `role`/`name` act locators resolve through the SAME
  mapping (ADR 0009), so a node the snapshot shows is the node an act
  targets.
- `SafariDriverEndpoint` — spawns/supervises `safaridriver -p <port>`
  and waits for `/status`. One-time setup: `safaridriver --enable`.
- `package:universal_browser_webdriver/testing.dart` — a scriptable
  fake remote end for consumers' tests.

## Usage

```dart
final endpoint = await SafariDriverEndpoint.spawn(port: 7051);
final driver = WebDriverDriver(endpoint.client);
await driver.perform(NavigateAction(Uri.parse('https://example.test')));
final png = await driver.screenshot();

// Attaching to an externally owned driver (oka publishes the URI):
final client = WebDriverClient(Uri.parse('http://127.0.0.1:7051'));
await client.newSession(capabilities: {'browserName': 'safari'});
```

## WebDriver BiDi

## WebDriver BiDi

When `newSession` returns `capabilities.webSocketUrl`, `WebDriverClient.bidi()`
opens a **WebDriver BiDi** WebSocket (`WebDriverBidiConnection` — commands,
subscribe, live events). Remotes with no `webSocketUrl` throw
`DriverUnsupportedException` (e.g. safaridriver today). Classic HTTP remains
the primary toolkit command path; BiDi adds observation where the remote
supports it (e.g. chromedriver 106+, geckodriver).

## Non-claims
- No accessibility-tree snapshots: that is the OS-native tier
  (`universal_capture_macos`), not classic WebDriver.
- `snapshot()` intentionally throws — a silent empty tree would be worse.

- No console/network streams on the scrape tier (CDP covers Chromium).
- The scrape approximates computed roles from DOM + ARIA (scripts cannot
  call `getComputedRole`); native dialogs (file pickers, print) stay
  OS-tier territory.
- Safari one-time gate: `sudo safaridriver --enable` (the failure names
  the remedy).
