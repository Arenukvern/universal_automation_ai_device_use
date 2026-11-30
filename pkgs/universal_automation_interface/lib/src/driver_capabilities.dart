import 'package:meta/meta.dart';

/// What a driver can do, declared up front so compositions can validate
/// before attaching (the `StorageCapabilities` pattern).
@immutable
class DriverCapabilities {
  /// Creates a capability set.
  const DriverCapabilities({
    this.attach = true,
    this.screenshot = false,
    this.screencast = false,
    this.a11yTree = false,
    this.inputSynthesis = false,
    this.evaluate = false,
    this.behaviorDynamics = false,
    this.pointerCoordinates = false,
    this.semanticWrite = false,
    this.pidScopedEvents = false,
    this.navigate = false,
  });

  /// The canonical all-features set.
  static const DriverCapabilities full = DriverCapabilities(
    screenshot: true,
    screencast: true,
    a11yTree: true,
    inputSynthesis: true,
    evaluate: true,
    behaviorDynamics: true,
    pointerCoordinates: true,
    semanticWrite: true,
    pidScopedEvents: true,
    navigate: true,
  );

  /// Attaching to an existing target is supported.
  final bool attach;

  /// Single-frame screenshots (`AutomationDriver.screenshot`).
  final bool screenshot;

  /// Continuous frames (screencast package sources).
  final bool screencast;

  /// Semantic/accessibility snapshots (`AutomationDriver.snapshot`).
  final bool a11yTree;

  /// Input synthesis (`AutomationDriver.perform`).
  final bool inputSynthesis;

  /// Read-only evaluation (`EvaluateAction`).
  final bool evaluate;

  /// Declarative behavior delivery (`BehavioralDriver.performWith`).
  final bool behaviorDynamics;

  /// Coordinate pointer verbs (`ClickAtAction`, `MoveAction`,
  /// `DragAction` — ADR 0053). False means those actions refuse loudly;
  /// locator verbs are unaffected.
  final bool pointerCoordinates;

  /// Semantic element writes (`SetValueAction`, `ElementAction` —
  /// ADR 0064): act below the focus layer, valid on background targets.
  /// False means those actions refuse loudly.
  final bool semanticWrite;

  /// Delivery to an anchored background target without moving focus
  /// (ADR 0064 rung — macOS `CGEventPostToPid`):
  ///
  /// - keyboard: `TypeAction`, `KeyPressAction` — always covered.
  /// - scroll: `ScrollAction` — covered when the session is anchored.
  /// - pointer, SEMANTIC (the background default): `ClickAtAction` with a
  ///   `windowId` and no `pixelInjection` resolves the innermost bounded
  ///   node in the ANCHORED app's own AX tree and presses it (ADR 0012) —
  ///   no screen-space dependency, no focus, no synthesized event. When
  ///   the tree has no bounds it falls back to an AX hit-test
  ///   (`AXUIElementCopyElementAtPosition`), refusing a hit on another
  ///   application rather than pressing a stranger's button.
  /// - pointer, EVENTS: `pixelInjection: true` posts real pointer events and
  ///   needs the window on the current Space (refuses with the reason
  ///   otherwise). GLOBAL pointer verbs (`clickAt` without a windowId,
  ///   `MoveAction`, `DragAction`) carry screen coordinates and stay
  ///   focus-bound: they need `foreground: true` (ADR 0064 ladder).
  ///
  /// A post is fire-and-forget, so an anchored action's receipt is not
  /// proof the app reacted — verify with an observation.
  final bool pidScopedEvents;

  /// `NavigateAction` succeeds: either the driver drives an instrumented
  /// navigation surface, or it opens the URL in the system browser (an
  /// untracked surface — ADR 0003). False means navigate refuses loudly.
  final bool navigate;

  /// Serializes the capability set.
  Map<String, Object?> toJson() => {
    'attach': attach,
    'screenshot': screenshot,
    'screencast': screencast,
    'a11yTree': a11yTree,
    'inputSynthesis': inputSynthesis,
    'evaluate': evaluate,
    'behaviorDynamics': behaviorDynamics,
    'pointerCoordinates': pointerCoordinates,
    'semanticWrite': semanticWrite,
    'pidScopedEvents': pidScopedEvents,
    'navigate': navigate,
  };

  @override
  String toString() => 'DriverCapabilities${toJson()}';
}
