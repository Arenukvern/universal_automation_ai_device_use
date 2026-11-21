# universal_automation_lens

The lens — a native Flutter view of ANY surface agents act on (ADR 0010).

A background browser, an admin panel, a native app being driven by agents:
the lens shows what is happening without stealing focus, because
ScreenCaptureKit observes background windows directly (measured in
ADR 0009's background matrix).

## Three planes (the OBS capture model)

| Plane | Path | Allocations |
|---|---|---|
| **Texture** (live view) | SCK window stream → IOSurface-backed CVPixelBuffer → `FlutterTexture` → engine Metal renderer → `Texture` widget | zero Dart bytes per frame |
| **Event** (presence) | tiny structured structs (agentId, pointer, receipt) fed by the host | KB-scale |
| **Byte** (evidence) | `LensController.burst` one-shot PNG only | on demand |

No webview, no WebSocket frames, no encoder on the hot path — encode only
at the output boundary.

## Usage

```dart
final controller = LensController();
final windows = await controller.listWindows();
if (!await controller.consentPreflight()) {
  await controller.consentRequest(); // explicit, host-app consent
}
// ...
LensView(
  controller: controller,
  windowId: windows.first.windowId,
  energy: const LensEnergy(mode: LensEnergyMode.balanced),
  presences: [
    LensPresence(agentId: 'zcode', label: 'zcode', color: Colors.teal, x: .6, y: .3, receipt: 'click @ (123, 456)'),
  ],
);
```

## Energy policy

Configurable, never a hard gate (owner decision: MacBooks live on
battery). `performance` (60 fps, native), `balanced` (30 fps, 1440 px),
`saver` (10 fps, 720 px) are defaults the host can override per attach;
SCK delivers only-on-change, so a still page costs ~nothing regardless.

One stream per windowId in-process, reference-counted consumers — the
last consumer stops the stream and unregisters the texture
(**no consumer → no stream**, the absolute law).

## Platform notes

- **macOS 12.3+** via ScreenCaptureKit (`SCContentFilter(desktopIndependentWindow:)`);
  `burst` one-shot grabs use `SCScreenshotManager` (macOS 14+, fallback to
  the stream's latest frame below).
- Screen-recording consent attaches to the **host app**; a missing consent
  throws `LensConsentException` — loud, never an empty pane.
- Windows (WGC→D3D texture) and Linux (PipeWire→DMA-BUF) follow on the
  same plugin seam.

## Where this package lives

Beside — not inside — the pure-Dart `pkgs/` pub workspace: the workspace
resolves with a standalone Dart SDK in CI (`dart pub get` cannot resolve
`sdk: flutter` dependencies), and this is a host-side widget package with
no workspace dependencies. See ADR 0010.
