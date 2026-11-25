import 'package:universal_automation_interface/universal_automation_interface.dart';

/// What a walked application tree says about its windows: the AX window
/// count, the count of actionable controls outside the menu bar, and the
/// node total. Pure arithmetic over what the walk actually returned —
/// it never infers a window the tree does not hold.
Map<String, Object?> describeWalk(Snapshot snapshot) {
  var axWindows = 0;
  var controls = 0;
  var nodes = 0;
  for (final node in snapshot.nodes) {
    nodes += 1;
    if (node.role == 'window') axWindows += 1;
    final menuBar = _menuRoles.contains(node.role);
    if (node.attributes.containsKey('axActions') && !menuBar) {
      controls += 1;
    }
  }
  return {'axWindows': axWindows, 'controls': controls, 'nodes': nodes};
}

const _menuRoles = {'menu', 'menuitem'};

/// Names why a walk of an application offers nothing to act on, and the
/// route out. An observation that is fine answers `{'state': 'ok'}`.
///
/// The states encode macOS behavior measured on 2026-11-23 (macOS 27.2,
/// an Electron application under Stage Manager):
///
/// - A window on another Space, staged away or minimized leaves the
///   accessibility tree entirely — no AXWindow element at all, whatever
///   assistive attributes are set. Only the menu bar remains walkable.
/// - A visible Chromium/Electron window is a shell of empty groups until
///   its accessibility tree materializes, which happens asynchronously
///   and only while the window is visible.
/// - The assistive kick (`requestAppAccessibility`) cannot make a hidden
///   window appear, and its own receipt does not predict the tree: on
///   Electron `AXManualAccessibility` reads back false either way.
///
/// [walkMeta] is the driver's walk metadata (carrying [describeWalk]);
/// [exposure] is the window server's view (`appWindows`,
/// `windowsOnScreen`) or `null` when it could not be read — an unknown
/// is reported as unknown, never as "no window".
Map<String, Object?> diagnoseObservation({
  required Map<String, Object?> walkMeta,
  Map<String, Object?>? exposure,
}) {
  if (walkMeta['webRootFound'] == true) return const {'state': 'ok'};
  if ((walkMeta['controls'] as int? ?? 0) > 0) return const {'state': 'ok'};

  final axWindows = walkMeta['axWindows'] as int? ?? 0;
  if (exposure == null) {
    return {
      'state': axWindows == 0 ? 'noWindowInTree' : 'windowTreeEmpty',
      'remedy': axWindows == 0
          ? _unknownExposureNoWindow
          : _unknownExposureEmptyTree,
    };
  }
  final appWindows = exposure['appWindows'] as int? ?? 0;
  final onScreen = exposure['windowsOnScreen'] as int? ?? 0;
  if (appWindows == 0) {
    return const {'state': 'noWindowOpen', 'remedy': _noWindowOpen};
  }
  if (onScreen == 0) {
    return const {'state': 'windowOffScreen', 'remedy': _windowOffScreen};
  }
  if (axWindows == 0) {
    return const {'state': 'windowNotExposed', 'remedy': _visibleButNotExposed};
  }
  return const {'state': 'windowTreeEmpty', 'remedy': _visibleButNotExposed};
}

const _noWindowOpen =
    'the window server holds no window for this application: open one '
    '(app-specific — its menu, the Dock, a launch), then observe again';

const _windowOffScreen =
    'the application has window(s) but none is on screen (another Space, '
    'Stage Manager, minimized, or a hidden application): raise it — '
    'automation_act with foreground: true on a harmless verb for this app '
    '— then observe again. A hidden window is still addressable: list it '
    'with automation_screenshot listWindows + onScreenOnly: false, then '
    'capture or click it by windowId';

const _visibleButNotExposed =
    'a window is on screen but the accessibility tree holds nothing to '
    'act on: observe again — Chromium/Electron applications materialize '
    'their tree asynchronously after the assistive kick, and only while '
    'the window is visible';

const _unknownExposureNoWindow =
    'the accessibility tree holds no window for this application (hidden, '
    'on another Space, or not yet materialized): raise it — automation_act '
    'with foreground: true — or observe again';

const _unknownExposureEmptyTree =
    'a window is exposed but carries no controls: observe again (the tree '
    'may still be materializing), keeping the window visible';
