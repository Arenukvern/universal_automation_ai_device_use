/// The OS-intents tier (ADR 0011): an executor for Apple's cross-app
/// intent surface, macOS-first.
///
/// The installed 27.2 SDK binds the WWDC26 AppIntents symbols, but they
/// are intent-AUTHOR protocols — the system exposes no public
/// outside-process invoke API — so the executor surface an agent can
/// drive is the Shortcuts layer (`shortcuts` CLI). Composes with
/// intentcall: apps DECLARE intents (intentcall platform_sync emits
/// their Swift), UA EXECUTES through the system's Shortcuts projection.
library;

export 'src/intents_catalog_bridge.dart';
export 'src/intents_driver.dart';
