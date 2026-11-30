import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:universal_automation_interface/universal_automation_interface.dart';

import 'activation_receipt.dart';
import 'driver_bridge.dart';
import 'macos_app.dart';
import 'observation_diagnosis.dart';

/// The host refuses to answer AX queries until the user grants
/// Accessibility (System Settings → Privacy & Security). Fixable
/// environment state; retry after [MacosDriver.requestTrust] succeeds.
final class AccessibilityPermissionRequiredException
    extends AutomationException {
  /// Creates the exception.
  const AccessibilityPermissionRequiredException()
    : super(
        'Accessibility permission required for universal_driver_macos; '
        'grant it in System Settings (or call requestTrust once)',
      );

  @override
  String get kind => 'permissionRequired';
}

/// [Screen Recording] consent is a separate TCC grant from
/// Accessibility: tree reads and input injection need the latter, any
/// pixel capture needs the former. The typed exceptions keep the two
/// fixable states apart.
final class ScreenRecordingPermissionRequiredException
    extends AutomationException {
  /// Creates the exception.
  const ScreenRecordingPermissionRequiredException()
    : super(
        'Screen Recording permission required for capture; request it '
        'in process (call requestScreenCaptureConsent once) or grant it in '
        'System Settings → Privacy & Security → Screen & System Audio',
      );

  @override
  String get kind => 'permissionRequired';
}

/// The capture API produced no image (native code 2) although the Screen
/// Recording preflight passed and the target exists. Neither a missing
/// grant ([ScreenRecordingPermissionRequiredException]) nor an unknown
/// window: on macOS 27.2 this state was measured as bound to the
/// EXECUTABLE'S FILE IDENTITY. The privacy daemon answers `Allowed`, a
/// byte-identical copy of the same binary at a new inode captures, and a
/// hard link to the refused file still does not — so the route out is a
/// new file, not a permission prompt or a code change.
final class CaptureRefusedException extends AutomationException {
  /// Creates the exception for [operation] (`screenshot`, `window
  /// screenshot`).
  CaptureRefusedException(this.operation, {this.code = 2})
    : super(
        '$operation produced no image (native code $code) although the '
        'Screen Recording preflight passed',
        details: {
          'code': code,
          'preflight': 'passed',
          'executable': Platform.resolvedExecutable,
          'remedy':
              "the refusal follows this executable's file identity: "
              'rebuild to a NEW output directory and relaunch from the '
              'new file (a rebuild that overwrites the same file keeps '
              'the refused identity)',
        },
      );

  /// The capture operation that failed.
  final String operation;

  /// The native code the bridge returned.
  final int code;

  @override
  String get kind => 'captureRefused';
}

/// [AutomationDriver] over the macOS accessibility tree (AXUIElement) and
/// CGEvent input synthesis.
///
/// Observe: the focused application's tree (or, when [targetPid] is
/// anchored, that application's tree — the background read), depth-
/// bounded, mapped onto the family's [Snapshot]; plus
/// [elementAtPosition] hit-testing for hover affordances (the Vosges
/// use case). Act: AXPress for semantic clicks, `setValue` /
/// advertised element actions as the semantic write path (ADR 0064 —
/// valid on background targets), CGEvent for typing, keys, and
/// scrolling. Verify: snapshot deltas.
///
/// The ADR 0064 focus contract is structural: semantic verbs act below
/// the focus layer on the anchored target; global-event verbs (type,
/// key, scroll, the coordinate verbs) route through the OS event stream
/// and are refused with `ForegroundRequiredException` unless the
/// frontmost application is the one this session observed — without the
/// check, a mid-session focus switch would silently drive the wrong app.
///
/// One rung pierces that contract honestly (ADR 0064): in an anchored
/// session (`targetPid` set), `TypeAction` and `KeyPressAction` post
/// their keyboard events straight to the target's event queue
/// (`CGEventPostToPid`) — the user's focus never moves. Delivery is
/// fire-and-forget; apps that drop events while inactive fall back to
/// the explicit `foreground: true` ladder. Pointer and scroll verbs
/// stay focus-bound — they carry global screen coordinates, so posting
/// them to a pid would act on whatever sits under the cursor.
///
/// Element handles cached by the native bridge are invalidated by every
/// new observation; a click on a stale handle transparently re-observes
/// once before giving up.
class MacosDriver
    implements
        AutomationDriver,
        OsAppCatalog,
        OsActivator,
        OsWindowCapture,
        OsDisplayCapture,
        ConfigurableCapture,
        OsConsentRequester {
  /// Creates a driver. [snapshotDepth] and [snapshotMaxNodes] bound the
  /// tree walk (AX trees of real apps can be enormous; hover needs only
  /// the visible surface). [targetPid] anchors every observation to that
  /// application instead of the focused one (`ax://pid/<pid>` sessions,
  /// ADR 0064); `null` keeps the focused-app binding.
  MacosDriver({
    AxDriverBridge? bridge,
    this.targetPid,
    this.snapshotDepth = 12,
    this.snapshotMaxNodes = 600,
    this.preferWebContent = true,
    Future<void> Function(Uri url)? openUrl,
  }) : bridge = bridge ?? NativeAxDriverBridge(),
       // An anchored session observes its target by construction — the
       // focus contract has a reference point before the first walk.
       _observedPid = targetPid,
       _injectedOpenUrl = openUrl;

  /// The native bridge seam.
  final AxDriverBridge bridge;

  /// The application every observation binds (`null` = focused app).
  final int? targetPid;

  final Future<void> Function(Uri url)? _injectedOpenUrl;

  /// The system-browser navigation seam (ADR 0003): `NavigateAction`
  /// hands the URL to the OS handler — an untracked surface. Tests
  /// inject a recording no-op. Production default: the native
  /// background open first (`NSWorkspace`, `activates: false`) — plain
  /// `open` activates the browser and even `open -g` is measured to
  /// lose on macOS 27.2 — falling back to the portable shell path when
  /// the bridge lacks the symbol or refuses.
  late final Future<void> Function(Uri url) _openUrl =
      _injectedOpenUrl ?? _backgroundOpenWithFallback;

  Future<void> _backgroundOpenWithFallback(Uri url) async {
    validateOpenableUrl(url);
    if (bridge.openUrlBackground(url)) return;
    await openUrlViaSystem(url);
  }

  /// Maximum tree depth per snapshot.
  final int snapshotDepth;

  /// Maximum node count per snapshot.
  final int snapshotMaxNodes;

  /// Web-first AX walk for browser hosts (ADR 0065).
  bool preferWebContent;

  /// Walk metadata from the latest snapshot root (ADR 0065) plus what
  /// the walked tree says about the application's windows
  /// ([describeWalk]). The window server's view is a separate read:
  /// [windowExposure].
  Map<String, Object?>? get lastWalkMeta {
    final snapshot = _lastSnapshot;
    final roots = snapshot?.roots;
    if (roots == null || roots.isEmpty) return null;
    final attrs = roots.first.attributes;
    if (attrs['uaWebRootFound'] == null) return null;
    return {
      'preferWebContent': attrs['uaPreferWebContent'] == 'true',
      'webRootFound': attrs['uaWebRootFound'] == 'true',
      'webTrimmed': attrs['uaWebTrimmed'] == 'true',
      if (attrs['uaWebRootRole'] != null) 'webRootRole': attrs['uaWebRootRole'],
      if (attrs['uaWebRootName'] != null) 'webRootName': attrs['uaWebRootName'],
      ...describeWalk(snapshot!),
    };
  }

  /// The window server's view of [pid] — how many windows it holds and
  /// how many are on screen. `null` when the bridge cannot list off-screen
  /// windows (a custom bridge) or the listing failed; an absent value is
  /// never turned into "no window".
  Future<Map<String, Object?>?> windowExposure(int pid) async {
    _ensureOpen();
    try {
      final windows = await this.windows(pid: pid, onScreenOnly: false);
      return {
        'appWindows': windows.length,
        'windowsOnScreen': windows
            .where((window) => window.onScreen == true)
            .length,
      };
    } on AutomationException {
      return null;
    }
  }

  bool _closed = false;
  int _revision = 0;
  Snapshot? _lastSnapshot;
  DateTime? _lastObservationAt;

  /// The ADR 0064 focus contract reference point, maintained by
  /// [snapshot] / [snapshotOfApp] / [ensureForeground].
  int? _observedPid;

  /// Whether [action] routes through the global OS event stream and is
  /// therefore bound by the focus contract (ADR 0064).
  static bool requiresForeground(AutomationAction action) => switch (action) {
    ClickAtAction(:final windowId) when windowId != null => false,
    TypeAction() ||
    KeyPressAction() ||
    ScrollAction() ||
    ClickAtAction() ||
    MoveAction() ||
    DragAction() => true,
    NavigateAction() ||
    ClickAction() ||
    SetValueAction() ||
    ElementAction() ||
    EvaluateAction() ||
    InvokeAction() => false,
  };

  /// The focus contract gate (ADR 0064): refuse [action] unless the
  /// frontmost application is the one this session last observed —
  /// global-event verbs reach whatever owns the event stream, and
  /// without this check a mid-session focus switch would silently drive
  /// the wrong app. With no observation yet, the frontmost app at
  /// dispatch IS the target and is recorded as such. Semantic verbs
  /// (locator press/setValue/element actions) never reach this gate.
  Future<void> ensureForeground(AutomationAction action) async {
    final app = await frontmost();
    // The anchored target is the ONLY acceptable frontmost pid: adopting
    // whatever happens to be frontmost when no observation has landed yet
    // made the contract theatre — an anchored session's first global act
    // posted into an unrelated app and returned ok (measured 2026-11-26:
    // a click meant for `last_answer` while Telegram held focus).
    final observed = _observedPid ?? targetPid;
    if (observed == null) {
      _observedPid = app.pid;
      return;
    }
    if (app.pid != observed) {
      throw ForegroundRequiredException(
        verb: action.runtimeType.toString(),
        targetPid: observed,
        frontmostPid: app.pid,
      );
    }
  }

  @override
  DriverCapabilities get capabilities => const DriverCapabilities(
    screenshot: true,
    a11yTree: true,
    inputSynthesis: true,
    pointerCoordinates: true,
    semanticWrite: true,
    pidScopedEvents: true,
    navigate: true,
  );

  /// When the last snapshot was taken — the reference point for the
  /// behavior layer's reaction floor.
  DateTime? get lastObservationAt => _lastObservationAt;

  /// Whether the process may query the accessibility tree right now.
  bool get axTrusted {
    _ensureOpen();
    return bridge.axTrusted();
  }

  /// Whether the Accessibility grant is held right now (never prompts) —
  /// the [OsConsentRequester] spelling of [axTrusted].
  @override
  bool get accessibilityTrusted => axTrusted;

  /// Whether the Screen Recording grant is held right now (never
  /// prompts).
  ///
  /// Screen Recording is a second TCC grant, separate from
  /// Accessibility: a capture needs it, a tree read does not.
  @override
  bool get screenCaptureTrusted {
    _ensureOpen();
    if (bridge case final ScreenCaptureConsentBridge consent) {
      return consent.screenCaptureTrusted();
    }
    throw const DriverUnsupportedException(
      'This bridge does not expose the Screen Recording consent state',
    );
  }

  /// Raises the system consent prompt when untrusted; returns the
  /// resulting status (a manual System Settings step may still be needed).
  bool requestTrust() {
    _ensureOpen();
    return bridge.requestTrust();
  }

  /// Raises the system Accessibility prompt; returns the resulting
  /// status.
  @override
  bool requestAccessibilityConsent() => requestTrust();

  /// Raises the system Screen Recording prompt; returns the resulting
  /// status.
  ///
  /// Explicit user action only: a capture never triggers the prompt, it
  /// refuses with the typed permission exception instead.
  @override
  bool requestScreenCaptureConsent() {
    _ensureOpen();
    if (bridge case final ScreenCaptureConsentBridge consent) {
      return consent.requestScreenCapture();
    }
    throw const DriverUnsupportedException(
      'This bridge does not expose the Screen Recording consent request',
    );
  }

  // -- APP MANAGEMENT (the macOS rung: manage APPLICATIONS, not only
  // whatever currently holds focus) --

  /// The running, Dock-able applications — the discovery record every
  /// app-targeted call consumes.
  @override
  Future<List<MacosApp>> runningApps() async {
    _ensureOpen();
    final result = bridge.appsJson();
    if (result.code != 0) {
      throw ProtocolException('runningApps failed', code: result.code);
    }
    return MacosApp.listFromJson(result.json);
  }

  /// The application that currently owns the key window.
  Future<MacosApp> frontmost() async {
    _ensureOpen();
    final result = bridge.frontmostJson();
    if (result.code == 2) {
      throw const ElementNotFoundException('frontmostApplication', 'frontmost');
    }
    if (result.code != 0) {
      throw ProtocolException('frontmost failed', code: result.code);
    }
    final decoded = jsonDecode(result.json);
    if (decoded is! Map<String, Object?>) {
      throw const ProtocolException('frontmost returned a non-object');
    }
    return MacosApp.fromJson(decoded);
  }

  /// The last successful activation, so a receipt can say how long the
  /// focus steal took instead of only that it happened.
  ActivationReceipt? _lastActivation;

  /// The measured cost of the most recent activation, when it succeeded.
  ActivationReceipt? get lastActivation => _lastActivation;

  /// Makes [pid] frontmost, and refuses unless it actually is.
  ///
  /// `activateApp` returning 0 means the REQUEST was posted, not that the
  /// app came forward: macOS can decline (another app fullscreen, the
  /// window on another Space), and the caller would then retry its action
  /// into an app that never took focus. Measured 2026-11-26: three
  /// activations reported success while `list_apps` still named another app
  /// as active. Activation is asynchronous, so the check waits a bounded
  /// window for the frontmost pid to become [pid] — and a Space switch is
  /// slower than a plain raise, so the window is generous.
  @override
  Future<void> activate(int pid) async {
    _ensureOpen();
    final code = bridge.activateApp(pid);
    if (code == 7) {
      throw ElementNotFoundException('application', 'activate pid=$pid');
    }
    if (code != 0) {
      throw ProtocolException('activate failed', code: code);
    }
    // A Space switch is not instant: activating an app whose window lives on
    // another Space animates the switch, and the first activation of a
    // freshly launched app can take longer still. 1.5s measured as a FALSE
    // REFUSAL on 2026-11-26 — the app did come forward, after the deadline.
    const step = Duration(milliseconds: 50);
    const budget = Duration(milliseconds: 6000);
    final stopwatch = Stopwatch()..start();
    int? frontmostPid;
    do {
      frontmostPid = (await frontmost()).pid;
      if (frontmostPid == pid) {
        _lastActivation = ActivationReceipt(
          pid: pid,
          afterMs: stopwatch.elapsedMilliseconds,
        );
        return;
      }
      await Future<void>.delayed(step);
    } while (stopwatch.elapsed < budget);
    _lastActivation = null;
    // Name what was actually observed, and the precondition that matters
    // for the retry: a click needs a window on the CURRENT Space. An app
    // launched outside the user's GUI session (a shell, not launchd) can
    // raise its window without ever becoming key — measured 2026-11-26.
    var onScreen = 0;
    try {
      onScreen = (await windows(pid: pid, onScreenOnly: false))
          .where((window) => window.onScreen != false)
          .length;
    } on Object {
      // Window facts are enrichment, never the reason to refuse.
    }
    throw ProtocolException(
      'pid $pid did not become frontmost within '
      '${budget.inMilliseconds}ms (last observed frontmost: $frontmostPid) — '
      'the action was NOT dispatched',
      code: 8,
      details: {
        'focusContract': 'activationUnconfirmed',
        'frontmostPid': frontmostPid,
        'onScreenWindows': onScreen,
        'remedy': onScreen == 0
            ? 'the app has no window on the current Space. If it was '
                'launched from a shell rather than launchd it cannot take '
                'key focus at all — relaunch it with `open -a <bundle>` '
                'and retry, or drive it without pixels (an app tool over '
                'the VM service).'
            : 'another application is holding focus (the user may be '
                'typing). Retry, or drive it without pixels.',
      },
    );
  }

  /// Launches (or activates, if already running) [bundleId]; returns the
  /// application's pid.
  Future<int> launch(String bundleId) async {
    _ensureOpen();
    final pid = bridge.launchApp(bundleId);
    if (pid == -7) {
      throw ElementNotFoundException('application', 'launch $bundleId');
    }
    if (pid < 0) {
      throw ProtocolException('launch failed', code: pid);
    }
    return pid;
  }

  /// Asks the application with [pid] to quit (graceful terminate).
  Future<void> terminate(int pid) async {
    _ensureOpen();
    final code = bridge.terminateApp(pid);
    if (code == 7) {
      throw ElementNotFoundException('application', 'terminate pid=$pid');
    }
    if (code != 0) {
      throw ProtocolException('terminate failed', code: code);
    }
  }

  /// The on-screen, normal-layer windows owned by [pid]
  /// (0 = every regular app) — the discovery record window-scoped
  /// capture consumes.
  /// Set [onScreenOnly] to false for other Spaces and hidden helper windows.
  /// Custom bridges without that optional capability refuse this mode.
  @override
  Future<List<MacosWindow>> windows({
    int pid = 0,
    bool onScreenOnly = true,
  }) async {
    _ensureOpen();
    final BridgeJsonResult result;
    if (onScreenOnly) {
      result = bridge.windowsJson(pid: pid);
    } else if (bridge case final AllWindowListingBridge expanded) {
      result = expanded.allWindowsJson(pid: pid);
    } else {
      throw const DriverUnsupportedException(
        'This bridge does not support offscreen window discovery',
      );
    }
    if (result.code != 0) {
      throw ProtocolException('windows failed', code: result.code);
    }
    return MacosWindow.listFromJson(result.json);
  }

  /// Captures one window's PNG (occlusion included, exact window
  /// bounds); [maxPx] caps the long side when set. Needs Screen
  /// Recording consent, not Accessibility.
  ///
  /// The base OS facade carries only the PNG cap; [windowCapture] is
  /// the options-aware sibling (encoding included).
  @override
  Future<Uint8List> windowScreenshot(int windowId, {int? maxPx}) async {
    _ensureOpen();
    final result = bridge.screenshotWindowPng(
      windowId: windowId,
      maxPx: maxPx ?? 0,
    );
    if (result.code == 2) await _noImage(windowId, 'window screenshot');
    return _capturedBytes(result, 'window screenshot');
  }

  /// One window PNG plus device-pixel dimensions and scale (ADR 0008).
  ///
  /// [maxPx] downscales the returned image; [scale] maps returned image
  /// pixels back to window points (width / bounds.width).
  Future<({
    Uint8List bytes,
    int width,
    int height,
    double scale,
  })> windowCaptureFrame(int windowId, {int maxPx = 0}) async {
    final bytes = await windowScreenshot(windowId, maxPx: maxPx);
    final (width, height) = _pngDeviceSize(bytes);
    final window = await _windowById(windowId);
    final bounds = window.bounds;
    final scale = bounds == null || bounds.width <= 0
        ? 1.0
        : width / bounds.width;
    return (bytes: bytes, width: width, height: height, scale: scale);
  }

  /// Scroll wheel lines into the anchored application (pid-scoped).
  Future<void> scrollToAnchored({required double dx, required double dy}) async {
    final pid = targetPid ?? _observedPid;
    if (pid == null) {
      throw const ProtocolException(
        'scroll requires an anchored application (app: {pid})',
        code: 6,
      );
    }
    _pointerCheck(bridge.scrollToPid(pid, dx: dx, dy: dy), 'scroll');
  }

  /// Moves the pointer on the anchored pid at screen coordinates.
  Future<void> pointerMoveToAnchored(
    double screenX,
    double screenY, {
    List<String> modifiers = const [],
  }) async {
    final pid = _requireAnchorPid('pointer move');
    _pointerCheck(
      bridge.pointerMoveToPid(
        pid,
        x: screenX,
        y: screenY,
        modifiers: modifiers,
      ),
      'move pointer',
    );
  }

  /// Drag in window-local points via pid-scoped pointer events (ADR 0008).
  Future<void> dragWindowPixel({
    required int windowId,
    required double fromX,
    required double fromY,
    required double toX,
    required double toY,
    String button = 'left',
    List<String> modifiers = const [],
  }) async {
    final window = await _windowById(windowId);
    final anchorPid = targetPid ?? _observedPid ?? window.pid;
    final (sx0, sy0) = _screenPointForWindowLocal(window, fromX, fromY);
    final (sx1, sy1) = _screenPointForWindowLocal(window, toX, toY);
    for (final modifier in modifiers) {
      _check(
        bridge.keyDownToPid(anchorPid, modifierKeyName(modifier)),
        'hold ${modifierKeyName(modifier)}',
      );
    }
    _pointerCheck(
      bridge.pointerMoveToPid(
        anchorPid,
        x: sx0,
        y: sy0,
        modifiers: modifiers,
      ),
      'move pointer',
    );
    _pointerCheck(
      bridge.pointerButtonToPid(
        anchorPid,
        x: sx0,
        y: sy0,
        button: button,
        down: true,
        modifiers: modifiers,
      ),
      'press $button',
    );
    _pointerCheck(
      bridge.pointerMoveToPid(
        anchorPid,
        x: sx1,
        y: sy1,
        modifiers: modifiers,
      ),
      'drag carry',
    );
    _pointerCheck(
      bridge.pointerButtonToPid(
        anchorPid,
        x: sx1,
        y: sy1,
        button: button,
        down: false,
        modifiers: modifiers,
      ),
      'release $button',
    );
    for (final modifier in modifiers.reversed) {
      _check(
        bridge.keyUpToPid(anchorPid, modifierKeyName(modifier)),
        'release ${modifierKeyName(modifier)}',
      );
    }
  }

  /// Captures one window's frame honoring [options] — the options-aware
  /// sibling of [windowScreenshot] (the base OS facade carries only the
  /// PNG cap).
  Future<Uint8List> windowCapture(int windowId, CaptureOptions options) =>
      _captureWith(options, windowId: windowId);

  /// The accessibility element at top-left-origin screen coordinates
  /// (the same system CGEvent mouse coordinates use). This is the hover
  /// query: throttle it to pointer-cadence, never per frame.
  Future<AxNode> elementAtPosition(double x, double y) async {
    _ensureOpen();
    if (!bridge.axTrusted()) {
      throw const AccessibilityPermissionRequiredException();
    }
    final result = bridge.elementAtPositionJson(x: x, y: y);
    final node = _nodeFromResult(result, 'elementAtPosition');
    return node;
  }

  @override
  Future<Snapshot> snapshot() async {
    _ensureOpen();
    if (!bridge.axTrusted()) {
      throw const AccessibilityPermissionRequiredException();
    }
    if (targetPid != null) return snapshotOfApp(targetPid!);
    final result = bridge.snapshotJson(
      maxDepth: snapshotDepth,
      maxNodes: snapshotMaxNodes,
    );
    final snapshot = _snapshotFrom(result);
    // The bridge stamps the observed application's pid on the root —
    // the focus contract's reference point for focused sessions.
    _observedPid = int.tryParse(snapshot.roots.first.attributes['pid'] ?? '');
    return snapshot;
  }

  /// Observes ANY running application's tree by pid — the background-app
  /// read the focused-app-only [snapshot] could not do (7 = unknown pid).
  Future<Snapshot> snapshotOfApp(int pid) async {
    _ensureOpen();
    if (!bridge.axTrusted()) {
      throw const AccessibilityPermissionRequiredException();
    }
    final result = bridge.snapshotAppJson(
      maxDepth: snapshotDepth,
      maxNodes: snapshotMaxNodes,
      pid: pid,
      preferWebContent: preferWebContent ? 1 : 0,
    );
    if (result.code == 7) {
      // No accessibility server answered for this pid: the process is
      // gone (a stale pid after the application restarted), or it is not
      // an AX-capable app, or it is not responding. Never a one-node
      // tree that reads as "an application with nothing in it".
      throw ElementNotFoundException(
        'application',
        'snapshot pid=$pid (no accessibility server answered: the process '
        'is gone, restarted under a new pid, or not responding)',
      );
    }
    final snapshot = _snapshotFrom(result);
    _observedPid = pid;
    return snapshot;
  }

  /// Materializes an application's AX tree without raising it (ADR 0012).
  ///
  /// The assistive kick is explicit and observably not a focus change: it
  /// asks the app to expose its tree, then re-observes by pid until a
  /// control appears or [waitMs] is spent. A window on another Space can
  /// legitimately stay opaque — the result names that instead of
  /// escalating to `foreground: true`.
  Future<Map<String, Object?>> awaitBackgroundTree({
    required int pid,
    int waitMs = 1500,
    int pollMs = 150,
  }) async {
    if (bridge case final AccessibilityKickBridge kick) {
      final asked = kick.requestAccessibilityJson(pid);
      if (asked.code != 0) {
        throw ProtocolException(
          'assistive kick refused for pid $pid (code ${asked.code})',
          code: asked.code,
        );
      }
    } else {
      throw const DriverUnsupportedException(
        'this bridge has no background assistive kick; it cannot '
        'materialize an app tree without focus. Re-observe, or use the '
        'app-tool channel over the VM service.',
      );
    }
    final deadline = DateTime.now().add(
      Duration(milliseconds: waitMs.clamp(0, 5000)),
    );
    var controls = 0;
    var nodes = 0;
    while (true) {
      final snapshot = await snapshotOfApp(pid);
      nodes = 0;
      controls = 0;
      for (final root in snapshot.roots) {
        for (final node in root.walk()) {
          nodes++;
          if (node.bounds == null) continue;
          final role = node.role.toLowerCase();
          if (role == 'menu' || role == 'menuitem') continue;
          controls++;
        }
      }
      if (controls > 0) {
        return {
          'state': 'ok',
          'pid': pid,
          'controls': controls,
          'nodes': nodes,
          'focusChanged': false,
        };
      }
      if (!DateTime.now().isBefore(deadline)) {
        return {
          'state': 'notExposed',
          'pid': pid,
          'controls': 0,
          'nodes': nodes,
          'focusChanged': false,
          'remedy':
              'the app kept its tree opaque without activation. Keep the '
              'window visible, use the app-tool channel over the VM '
              'service, or make foreground: true an explicit choice.',
        };
      }
      await Future<void>.delayed(
        Duration(milliseconds: pollMs.clamp(25, 500)),
      );
    }
  }

  Snapshot _snapshotFrom(BridgeJsonResult result) {
    final root = _nodeFromResult(result, 'snapshot');
    _revision += 1;
    _lastObservationAt = DateTime.now();
    _lastSnapshot = Snapshot(
      roots: [root],
      capturedAt: DateTime.now().toUtc(),
      revision: _revision,
    );
    return _lastSnapshot!;
  }

  @override
  Future<void> perform(AutomationAction action) async {
    _ensureOpen();
    switch (action) {
      case ClickAction(:final css, :final role, :final name):
        if (css != null) {
          throw const DriverUnsupportedException(
            'macOS AX has no css locator; click by role or name '
            '(resolved against the latest snapshot)',
          );
        }
        await _click(role: role, name: name);
      case TypeAction(:final text, :final css, :final submit):
        if (css != null) {
          throw const DriverUnsupportedException(
            'macOS AX has no css locator; the focused control receives '
            'the text (focus one via ClickAction first)',
          );
        }
        final pid = targetPid;
        if (pid != null) {
          // Anchored session (ADR 0064 rung): keyboard events post
          // straight to the target's event queue — the user's focus
          // never moves. Fire-and-forget delivery.
          _check(bridge.typeTextToPid(pid, text), 'type text (pid $pid)');
          if (submit) {
            _check(bridge.keyPressToPid(pid, 'Enter'), 'press Enter');
          }
          break;
        }
        await ensureForeground(action);
        _check(bridge.typeText(text), 'type text');
        if (submit) _check(bridge.keyPress('Enter'), 'press Enter');
      case KeyPressAction(:final key, :final modifiers):
        final pid = targetPid;
        if (pid != null) {
          _pidScopedKeyPress(pid, key, modifiers);
          break;
        }
        await ensureForeground(action);
        if (modifiers.isEmpty) {
          final code = bridge.keyPress(key);
          if (code == 1) {
            throw DriverUnsupportedException(
              'key "$key" is not mapped by the macOS driver',
            );
          }
          _check(code, 'press key $key');
        } else {
          // The chord: hold the modifiers, tap the key, release in
          // reverse — each modifier key event announces its flag.
          for (final modifier in modifiers) {
            _check(
              bridge.keyDown(modifierKeyName(modifier)),
              'hold ${modifierKeyName(modifier)}',
            );
          }
          final code = bridge.keyPress(key);
          if (code == 1) {
            throw DriverUnsupportedException(
              'key "$key" is not mapped by the macOS driver',
            );
          }
          _check(code, 'press key $key');
          for (final modifier in modifiers.reversed) {
            _check(
              bridge.keyUp(modifierKeyName(modifier)),
              'release ${modifierKeyName(modifier)}',
            );
          }
        }
      case ScrollAction(:final direction, :final distance):
        if (targetPid != null) {
          final (dx, dy) = _scrollLines(direction, distance);
          await scrollToAnchored(dx: dx, dy: dy);
          break;
        }
        await ensureForeground(action);
        await _scroll(direction, distance);
      case NavigateAction(:final url):
        // ADR 0003: no AX navigation surface exists, so navigate hands
        // the URL to the OS default handler instead of refusing. The
        // opened browser is untracked — observe it by anchoring the
        // browser app, drive it through a CDP session.
        validateOpenableUrl(url);
        await _openUrl(url);
      case EvaluateAction(:final expression):
        throw DriverUnsupportedException(
          'AX cannot evaluate expressions (${expression.length} chars); '
          'evaluation is an instrumented-tier capability',
          details: const {
            'remedy':
                'configure a browser tier (serve --cdp, env '
                'UNIVERSAL_AUTOMATION_CDP, or --browser-handle) and '
                're-send with transport "cdp"',
          },
        );
      case InvokeAction(:final name):
        throw DriverUnsupportedException(
          'the AX tier has no surface action registry; '
          'InvokeAction("$name") needs the instrumented or CDP tier',
          details: const {
            'remedy':
                'use elementAction for AX-advertised actions, or '
                'configure a browser tier (serve --cdp, env '
                'UNIVERSAL_AUTOMATION_CDP, or --browser-handle)',
          },
        );
      case SetValueAction(:final value, :final css, :final role, :final name):
        if (css != null) {
          throw const DriverUnsupportedException(
            'macOS AX has no css locator; set the value by role or name '
            '(resolved against the latest snapshot)',
          );
        }
        await _setValue(value, role: role, name: name);
      case ElementAction(:final action, :final css, :final role, :final name):
        if (css != null) {
          throw const DriverUnsupportedException(
            'macOS AX has no css locator; act by role or name (resolved '
            'against the latest snapshot)',
          );
        }
        await _elementAction(action, role: role, name: name);
      case ClickAtAction(
        :final x,
        :final y,
        :final windowId,
        :final button,
        :final clickCount,
        :final modifiers,
        :final pixelInjection,
      ) when windowId != null && pixelInjection:
        await _clickAtWindowPixel(
          windowId: windowId,
          x: x,
          y: y,
          button: button,
          clickCount: clickCount,
          modifiers: modifiers,
        );
      case ClickAtAction(
        :final x,
        :final y,
        :final windowId,
        :final clickCount,
      ) when windowId != null:
        await _clickAtWindowSemantic(
          windowId: windowId,
          x: x,
          y: y,
          clickCount: clickCount,
        );
      case ClickAtAction(
        :final x,
        :final y,
        :final button,
        :final clickCount,
        :final modifiers,
      ):
        await ensureForeground(action);
        // Chord lowering (ADR 0053): the bridge posts the modifier key
        // events (each announces its CGEventFlag) and the pointer
        // events carry the same mask, so the host sees one chord.
        for (final modifier in modifiers) {
          _check(
            bridge.keyDown(modifierKeyName(modifier)),
            'hold ${modifierKeyName(modifier)}',
          );
        }
        _pointerCheck(
          bridge.pointerMove(x: x, y: y, modifiers: modifiers),
          'move pointer',
        );
        for (var press = 1; press <= clickCount.clamp(1, 3); press++) {
          _pointerCheck(
            bridge.pointerButton(
              x: x,
              y: y,
              button: button,
              down: true,
              clickCount: press,
              modifiers: modifiers,
            ),
            'press $button (click $press)',
          );
          _pointerCheck(
            bridge.pointerButton(
              x: x,
              y: y,
              button: button,
              down: false,
              clickCount: press,
              modifiers: modifiers,
            ),
            'release $button (click $press)',
          );
        }
        for (final modifier in modifiers.reversed) {
          _check(
            bridge.keyUp(modifierKeyName(modifier)),
            'release ${modifierKeyName(modifier)}',
          );
        }
      case MoveAction(:final x, :final y):
        await ensureForeground(action);
        _pointerCheck(bridge.pointerMove(x: x, y: y), 'move pointer');
      case DragAction(
        :final fromX,
        :final fromY,
        :final toX,
        :final toY,
        :final button,
        :final modifiers,
      ):
        await ensureForeground(action);
        for (final modifier in modifiers) {
          _check(
            bridge.keyDown(modifierKeyName(modifier)),
            'hold ${modifierKeyName(modifier)}',
          );
        }
        _pointerCheck(
          bridge.pointerMove(x: fromX, y: fromY, modifiers: modifiers),
          'drag approach',
        );
        _pointerCheck(
          bridge.pointerButton(
            x: fromX,
            y: fromY,
            button: button,
            down: true,
            modifiers: modifiers,
          ),
          'press $button',
        );
        // The bridge posts carried moves as dragged events while the
        // button is down, so this reads as one gesture on the host.
        _pointerCheck(
          bridge.pointerMove(x: toX, y: toY, modifiers: modifiers),
          'drag carry',
        );
        _pointerCheck(
          bridge.pointerButton(
            x: toX,
            y: toY,
            button: button,
            down: false,
            modifiers: modifiers,
          ),
          'release $button',
        );
        for (final modifier in modifiers.reversed) {
          _check(
            bridge.keyUp(modifierKeyName(modifier)),
            'release ${modifierKeyName(modifier)}',
          );
        }
    }
  }

  /// The modifier-chord path over pid-scoped delivery (ADR 0064 rung):
  /// hold the modifiers, tap the key, release in reverse — same event
  /// shape as the focused path, each event posted to [pid].
  void _pidScopedKeyPress(int pid, String key, List<String> modifiers) {
    for (final modifier in modifiers) {
      _check(
        bridge.keyDownToPid(pid, modifierKeyName(modifier)),
        'hold ${modifierKeyName(modifier)}',
      );
    }
    final code = bridge.keyPressToPid(pid, key);
    if (code == 1) {
      throw DriverUnsupportedException(
        'key "$key" is not mapped by the macOS driver',
      );
    }
    _check(code, 'press key $key');
    for (final modifier in modifiers.reversed) {
      _check(
        bridge.keyUpToPid(pid, modifierKeyName(modifier)),
        'release ${modifierKeyName(modifier)}',
      );
    }
  }

  /// Captures the main display; [maxPx] caps the long side when set
  /// (the agent-facing image budget). Needs Screen Recording consent.
  @override
  Future<Uint8List> screenshot({int? maxPx}) async {
    _ensureOpen();
    final result = bridge.screenshotPng(maxPx: maxPx ?? 0);
    return _capturedBytes(result, 'screenshot');
  }

  /// Captures one frame of the main display honoring [options] — the
  /// macOS lowering of [ConfigurableCapture].
  ///
  /// The macOS tier captures a NATIVE surface: the main display, or one
  /// window through [windowCapture]. Such a surface has no scroll
  /// extent, so `fullPage` has nothing to reach and is refused loudly
  /// rather than silently reduced to the visible frame. The size cap
  /// and the encoding are honored natively.
  @override
  Future<Uint8List> capture(CaptureOptions options) => _captureWith(options);

  /// The one capture path behind [capture] and [windowCapture].
  Future<Uint8List> _captureWith(
    CaptureOptions options, {
    int? windowId,
  }) async {
    _ensureOpen();
    // An invalid option set is the caller's mistake, not a tier gap:
    // the family refuses it before any bridge call.
    options.ensureValid();
    if (options.fullPage) {
      throw const DriverUnsupportedException(
        'macOS captures a native display or window frame, which has no '
        'scroll extent: there is no beyond-the-viewport surface to '
        'capture (a scrolling tier serves full-page captures)',
      );
    }
    final maxPx = options.maxPx ?? 0;
    final quality = options.quality ?? 0;
    if (options.format == CaptureFormat.jpeg) {
      // The lossy path is a separate native verb, not a re-encode of
      // PNG bytes: a bridge without it refuses instead of shipping the
      // wrong encoding.
      if (bridge case final EncodedCaptureBridge encoded) {
        final result = windowId == null
            ? encoded.screenshotJpeg(maxPx: maxPx, quality: quality)
            : encoded.screenshotWindowJpeg(
                windowId: windowId,
                maxPx: maxPx,
                quality: quality,
              );
        if (windowId != null && result.code == 2) {
          await _noImage(windowId, 'window screenshot');
        }
        return _capturedBytes(
          result,
          windowId == null ? 'screenshot' : 'window screenshot',
        );
      }
      throw const DriverUnsupportedException(
        'This bridge cannot encode JPEG captures',
      );
    }
    final result = windowId == null
        ? bridge.screenshotPng(maxPx: maxPx)
        : bridge.screenshotWindowPng(windowId: windowId, maxPx: maxPx);
    if (windowId != null && result.code == 2) {
      await _noImage(windowId, 'window screenshot');
    }
    return _capturedBytes(
      result,
      windowId == null ? 'screenshot' : 'window screenshot',
    );
  }

  /// Maps the capture bridge's error codes onto the family's typed
  /// exceptions: 10 = the Screen Recording grant is missing, 2 = no
  /// image although the preflight passed ([CaptureRefusedException]).
  Uint8List _capturedBytes(BridgeBytesResult result, String operation) {
    if (result.code == 10) {
      throw const ScreenRecordingPermissionRequiredException();
    }
    if (result.code == 2) {
      throw CaptureRefusedException(operation);
    }
    if (result.code != 0) {
      throw ProtocolException('$operation failed', code: result.code);
    }
    return result.bytes;
  }

  /// Native code 2 on a window capture is "no image". It means an
  /// unknown window only when the window server holds no such window; a
  /// window that exists but yields no image is a refused capture and is
  /// reported as one — an off-Space window still captures, so "hidden"
  /// is never the explanation.
  Future<Never> _noImage(int windowId, String operation) async {
    final known = (await _windowsForLookup())
        .any((candidate) => candidate.windowId == windowId);
    if (known) throw CaptureRefusedException(operation);
    throw ElementNotFoundException('window', 'screenshot #$windowId');
  }

  /// Every window the bridge can name — off-Space and hidden ones
  /// included when the bridge lists them; a bridge without that
  /// capability contributes only its on-screen list.
  Future<List<MacosWindow>> _windowsForLookup() async {
    try {
      return await windows(onScreenOnly: false);
    } on DriverUnsupportedException {
      return windows();
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    bridge.releaseAll();
  }


  static (int width, int height) _pngDeviceSize(Uint8List bytes) {
    if (bytes.length < 24) return (0, 0);
    int read(int offset) =>
        (bytes[offset] << 24) |
        (bytes[offset + 1] << 16) |
        (bytes[offset + 2] << 8) |
        bytes[offset + 3];
    return (read(16), read(20));
  }

  int _requireAnchorPid(String verb) {
    final pid = targetPid ?? _observedPid;
    if (pid == null) {
      throw ProtocolException(
        '$verb requires an anchored application (app: {pid})',
        code: 6,
      );
    }
    return pid;
  }

  /// Resolves [windowId] across every window the bridge can name, so a
  /// window discovered off-Space stays addressable for capture and
  /// window-local clicks.
  Future<MacosWindow> _windowById(int windowId) async {
    final windows = await _windowsForLookup();
    for (final candidate in windows) {
      if (candidate.windowId == windowId) return candidate;
    }
    throw ElementNotFoundException('window', '#$windowId');
  }

  (double screenX, double screenY) _screenPointForWindowLocal(
    MacosWindow window,
    double x,
    double y,
  ) {
    final bounds = window.bounds;
    if (bounds == null) {
      throw ElementNotFoundException('window', 'bounds #${window.windowId}');
    }
    return (bounds.left + x, bounds.top + y);
  }

  Future<void> _clickAtWindowPixel({
    required int windowId,
    required double x,
    required double y,
    required String button,
    required int clickCount,
    required List<String> modifiers,
  }) async {
    final window = await _windowById(windowId);
    final anchorPid = targetPid ?? _observedPid ?? window.pid;
    if (targetPid != null && window.pid != targetPid) {
      throw ProtocolException(
        'window #$windowId belongs to pid ${window.pid}, expected $targetPid',
        code: 6,
      );
    }
    // A window that is not on the current Space renders (captures work) but
    // receives nothing: the events are posted and the app never hit-tests
    // them. Measured 2026-11-26 — six window-local clicks, `ok` each time,
    // zero pixel change. Refuse-not-degrade: name the precondition and the
    // two routes out instead of reporting a click that cannot have landed.
    if (window.onScreen == false) {
      throw ProtocolException(
        'window #$windowId (pid ${window.pid}) is off screen — another '
        'Space, minimized or hidden — so a window-local click cannot land. '
        'Bring the app to this Space, or drive it without pixels: an app '
        'tool over the VM service (`invoke`), or an AX action on a semantic '
        'target.',
        code: 7,
      );
    }
    final (screenX, screenY) = _screenPointForWindowLocal(window, x, y);
    for (final modifier in modifiers) {
      _check(
        bridge.keyDownToPid(anchorPid, modifierKeyName(modifier)),
        'hold ${modifierKeyName(modifier)}',
      );
    }
    _pointerCheck(
      bridge.pointerMoveToPid(
        anchorPid,
        x: screenX,
        y: screenY,
        modifiers: modifiers,
      ),
      'move pointer',
    );
    for (var press = 1; press <= clickCount.clamp(1, 3); press++) {
      _pointerCheck(
        bridge.pointerButtonToPid(
          anchorPid,
          x: screenX,
          y: screenY,
          button: button,
          down: true,
          clickCount: press,
          modifiers: modifiers,
        ),
        'press $button (click $press)',
      );
      _pointerCheck(
        bridge.pointerButtonToPid(
          anchorPid,
          x: screenX,
          y: screenY,
          button: button,
          down: false,
          clickCount: press,
          modifiers: modifiers,
        ),
        'release $button (click $press)',
      );
    }
    for (final modifier in modifiers.reversed) {
      _check(
        bridge.keyUpToPid(anchorPid, modifierKeyName(modifier)),
        'release ${modifierKeyName(modifier)}',
      );
    }
  }

  Future<void> _clickAtWindowSemantic({
    required int windowId,
    required double x,
    required double y,
    required int clickCount,
  }) async {
    final anchorPid = targetPid ?? _observedPid;
    MacosWindow? window;
    for (final candidate in await _windowsForLookup()) {
      if (candidate.windowId == windowId) {
        window = candidate;
        break;
      }
    }
    // An anchored session addresses only its own application's windows.
    if (window == null || (anchorPid != null && window.pid != anchorPid)) {
      throw ElementNotFoundException('window', '#$windowId');
    }
    if (window.bounds == null) {
      throw ElementNotFoundException('window', 'bounds #$windowId');
    }
    final bounds = window.bounds!;
    final screenX = bounds.left + x;
    final screenY = bounds.top + y;
    // Background default (ADR 0012): resolve the target from the ANCHORED
    // application's own AX tree first. That tree exists for an app on
    // another Space or behind the frontmost one, so no focus change and
    // no screen-space hit-test are needed. The system-wide hit-test below
    // stays as a fallback for trees that expose no bounds (web content is
    // the common case) — it deliberately refuses a hit on a stranger.
    var handle = anchorPid == null
        ? null
        : await _anchoredHandleAt(anchorPid, screenX, screenY);
    if (handle == null) {
      final node = await elementAtPosition(screenX, screenY);
      final hitPid = int.tryParse(node.attributes['pid'] ?? '');
      if (anchorPid != null && hitPid != null && hitPid != anchorPid) {
        throw ProtocolException(
          'window-local clickAt hit pid $hitPid, expected anchored pid '
          '$anchorPid',
          code: 6,
        );
      }
      handle = int.tryParse(node.attributes['axid'] ?? '');
    }
    if (handle == null) {
      throw ElementNotFoundException('position', '$x,$y');
    }
    for (var press = 1; press <= clickCount.clamp(1, 3); press++) {
      _check(bridge.press(handle), 'press (window-local)');
    }
  }

  /// The AX handle of the innermost node of [pid]'s tree covering the
  /// screen point. Bounds come from the application's own accessibility
  /// tree, not from what happens to be on screen, so an uncovered or
  /// off-Space window still resolves. `null` means "no bounded node" —
  /// the caller falls back to the system hit-test and names the refusal.
  Future<int?> _anchoredHandleAt(int pid, double x, double y) async {
    final snapshot = await snapshotOfApp(pid);
    AxNode? best;
    var bestArea = double.infinity;
    for (final root in snapshot.roots) {
      for (final node in root.walk()) {
        final bounds = node.bounds;
        if (bounds == null || bounds.width <= 0 || bounds.height <= 0) {
          continue;
        }
        if (x < bounds.left ||
            y < bounds.top ||
            x > bounds.left + bounds.width ||
            y > bounds.top + bounds.height) {
          continue;
        }
        final nodePid = int.tryParse(node.attributes['pid'] ?? '');
        if (nodePid != null && nodePid != pid) continue;
        final area = bounds.width * bounds.height;
        if (area < bestArea && node.attributes.containsKey('axid')) {
          best = node;
          bestArea = area;
        }
      }
    }
    return best == null ? null : int.tryParse(best.attributes['axid'] ?? '');
  }

  Future<void> _click({String? role, String? name}) async {
    var handle = _resolveHandle(role: role, name: name);
    if (handle == null) {
      // Locators go stale as surfaces change; re-observe once before
      // declaring the element missing.
      await snapshot();
      handle = _resolveHandle(role: role, name: name);
    }
    if (handle == null) {
      throw ElementNotFoundException(
        role != null ? 'role' : 'name',
        role ?? name ?? '',
      );
    }
    final code = bridge.press(handle);
    if (code == 5) {
      // Stale native handle (surface rebuilt between snapshot and press).
      await snapshot();
      final retry = _resolveHandle(role: role, name: name);
      if (retry == null) {
        throw ElementNotFoundException(
          role != null ? 'role' : 'name',
          role ?? name ?? '',
        );
      }
      _check(bridge.press(retry), 'press');
      return;
    }
    _check(code, 'press');
  }

  /// Resolves [role]/[name] against the latest snapshot, re-observing
  /// once when the locators went stale.
  Future<int> _handleFor({String? role, String? name}) async {
    var handle = _resolveHandle(role: role, name: name);
    if (handle == null) {
      await snapshot();
      handle = _resolveHandle(role: role, name: name);
    }
    if (handle == null) {
      throw ElementNotFoundException(
        role != null ? 'role' : 'name',
        role ?? name ?? '',
      );
    }
    return handle;
  }

  /// Retries [apply] once through a fresh observation when the native
  /// handle went stale between snapshot and use.
  Future<void> _withFreshHandle(
    int Function(int handle) apply, {
    required String operation,
    required String? role,
    required String? name,
  }) async {
    final handle = await _handleFor(role: role, name: name);
    var code = apply(handle);
    if (code == 5) {
      await snapshot();
      final retry = _resolveHandle(role: role, name: name);
      if (retry == null) {
        throw ElementNotFoundException(
          role != null ? 'role' : 'name',
          role ?? name ?? '',
        );
      }
      code = apply(retry);
    }
    if (code == 0) return;
    if (code == 3) {
      throw ProtocolException(
        '$operation refused by the host for this element (unadvertised '
        'action or not settable?)',
        code: code,
      );
    }
    _check(code, operation);
  }

  /// The semantic write path (ADR 0064): sets the element's value
  /// attribute in background — no keyboard focus, no event stream.
  Future<void> _setValue(String value, {String? role, String? name}) =>
      _withFreshHandle(
        (handle) => bridge.setValue(handle, value),
        operation: 'set value',
        role: role,
        name: name,
      );

  /// Performs one advertised element action (ADR 0064) — the general
  /// form of AXPress; valid on background targets.
  Future<void> _elementAction(String action, {String? role, String? name}) =>
      _withFreshHandle(
        (handle) => bridge.performElementAction(handle, action),
        operation: 'element action "$action"',
        role: role,
        name: name,
      );

  int? _resolveHandle({String? role, String? name}) {
    final snapshot = _lastSnapshot;
    if (snapshot == null) return null;
    final matches = snapshot.nodes
        .where(
          (node) =>
              (role == null || node.role == role.toLowerCase()) &&
              (name == null || node.name == name),
        )
        .toList(growable: false);
    if (matches.length > 1) {
      throw ProtocolException(
        'Ambiguous native element locator',
        details: {'role': role, 'name': name, 'matches': matches.length},
      );
    }
    if (matches.isEmpty) return null;
    final raw = matches.single.attributes['axid'];
    return raw == null ? null : int.tryParse(raw);
  }

  (double, double) _scrollLines(String direction, double? distance) {
    final normalized = direction.toLowerCase();
    final lines = (distance ?? 30) / 10; // ~10 px per wheel line.
    final dx = switch (normalized) {
      'right' => lines,
      'left' => -lines,
      _ => 0.0,
    };
    final dy = switch (normalized) {
      'up' => lines,
      'down' => -lines,
      _ => 0.0,
    };
    if (dx == 0 && dy == 0) {
      throw DriverUnsupportedException(
        'scroll direction "$direction" is not one of up/down/left/right',
      );
    }
    return (dx, dy);
  }

  Future<void> _scroll(String direction, double? distance) async {
    final (dx, dy) = _scrollLines(direction, distance);
    final normalized = direction.toLowerCase();
    _check(bridge.scroll(dx, dy), 'scroll $normalized');
  }

  AxNode _nodeFromResult(BridgeJsonResult result, String operation) {
    switch (result.code) {
      case 0:
        break;
      case 2:
        throw ElementNotFoundException('focusedApplication', operation);
      case 4:
        throw ElementNotFoundException('position', operation);
      case 10:
        throw const AccessibilityPermissionRequiredException();
      default:
        throw ProtocolException('$operation failed', code: result.code);
    }
    final decoded = jsonDecode(result.json);
    if (decoded is! Map<String, Object?>) {
      throw ProtocolException('$operation returned a non-object payload');
    }
    return AxNode.fromJson(decoded);
  }

  void _check(int code, String operation) {
    if (code == 0) return;
    if (code == 5) {
      throw ProtocolException(
        '$operation hit a stale element handle',
        code: code,
      );
    }
    throw ProtocolException('$operation failed', code: code);
  }

  /// Pointer-verb bridge codes map to the same table, with the
  /// Accessibility grant surfacing as the typed permission exception.
  void _pointerCheck(int code, String operation) {
    if (code == 0) return;
    if (code == 10) {
      throw const AccessibilityPermissionRequiredException();
    }
    if (code == 1) {
      throw DriverUnsupportedException(
        '$operation: the macOS bridge does not map that button name '
        '(use left, right, or middle)',
      );
    }
    throw ProtocolException('$operation failed', code: code);
  }

  void _ensureOpen() {
    if (_closed) throw StateError('MacosDriver is closed');
  }
}
