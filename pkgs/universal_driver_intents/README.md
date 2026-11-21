# universal_driver_intents

The OS-intents tier (ADR 0011) — the executor for Apple's cross-app intent surface, macOS-first.

## The measured surface (Xcode 27.2, 2026-11-21)

The WWDC26 AppIntents symbols bind (`IntentExecutionTargets`, `RelevantEntities`, `EntityCollection`, `SyncableEntity`, `LongRunningIntent`, `IntentValueRepresentation`) — but they are intent-AUTHOR protocols, conformed inside the declaring app. The system mediates cross-app invocation; the drivable projection for an agent process is **Shortcuts**: apps expose their intents as Shortcuts actions.

## Usage

```dart
final driver = IntentsDriver();
final catalog = await driver.actions(); // shortcuts list → SurfaceActions
await driver.perform(InvokeAction('High Power'));
await driver.perform(const InvokeAction('Shorten URL', args: {'input': 'https://…'}));
```

- `InvokeAction(name)` → `shortcuts run <name>`; a string `input` arg rides stdin (`-i -`).
- `snapshot()`/`screenshot()` refuse loudly — this tier carries neither tree nor pixels.
- Non-macOS: `actions()` returns an empty catalog (honest-by-absence); `perform` fails with the CLI's exit.

## intentcall composition

intentcall stays the declarer/projector (AgentIntentDescriptor, platform_sync emitting App Intents Swift into host apps); this package is the executor intentcall deliberately lacks. UA consumes intentcall as published — no migration.
