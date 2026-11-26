import 'dart:typed_data';

import 'package:universal_automation_interface/universal_automation_interface.dart';
import 'package:xsoulspace_permission_core/xsoulspace_permission_core.dart';

import 'os_permission_authorizer.dart';

/// A policy refused an OS-consent surface (`consentRequired`). Distinct
/// from the drivers' typed TCC exceptions: those mean the OS lacks the
/// grant; this one means the composition's permission chain said no —
/// the driver call was never made.
class ConsentRequiredException extends AutomationException {
  /// Creates the exception for [permissionKind].
  ConsentRequiredException(this.permissionKind, {String? reason})
    : super(
        'consent denied for ${permissionKind.wireName}'
        '${reason == null ? '' : ': $reason'}',
        details: {
          'permissionKind': permissionKind.wireName,
          'remedy': 'automation_request_consent',
          'consentKind': permissionKind.wireName,
          if (reason != null) 'reason': reason,
        },
      );

  @override
  String get kind => 'consentRequired';

  /// The refused OS-consent kind (`accessibility`, `screenRecording`).
  final PermissionKind permissionKind;
}

/// Which OS-consent surface [action] rides: every driver verb acts
/// through the accessibility layer (tree reads, AX writes, input
/// injection); pixels need the separate screen-recording grant.
PermissionKind consentKindFor(AutomationAction action) =>
    PermissionKind.accessibility;

/// The OS-consent half of the shared permission contract
/// ([permission-core]), composed onto any [AutomationDriver].
///
/// Automation owns the consent FACTS — the drivers' typed TCC
/// exceptions — while the permission package owns the DECISIONS. This
/// decorator is the seam: before each guarded call it asks the
/// [PermissionGate] (`accessibility` for snapshot/perform,
/// `screenRecording` for screenshots); an [PermissionAllow] lets the
/// call through (per kind, for the decorator's lifetime), a
/// [PermissionDeny] refuses before the driver is touched
/// ([ConsentRequiredException]), and escalates resolve through the
/// gate's sink or deny structurally.
///
/// An [PermissionAllow] is not a TCC grant: if the OS lacks the grant,
/// the driver's own typed exception surfaces untouched — the policy
/// said yes, the operating system is the authority that matters.
final class ConsentGatedDriver
    implements
        AutomationDriver,
        ExpressionEvaluator,
        ConsoleLogReader,
        ToolResultSource {
  /// Wraps [inner]. [requestOrigin] attributes the requests (tool name,
  /// composition root); [subject] names the automation target when the
  /// composition knows it (an anchored app, an endpoint).
  ConsentGatedDriver(
    this._inner, {
    required PermissionGate gate,
    String requestOrigin = 'automation',
    String? subject,
    OsPermissionAuthorizer? authorizer,
  }) : _authorizer =
           authorizer ??
           OsPermissionAuthorizer(
             gate: gate,
             origin: requestOrigin,
             subject: subject,
           );

  final AutomationDriver _inner;
  final OsPermissionAuthorizer _authorizer;

  @override
  DriverCapabilities get capabilities => _inner.capabilities;

  /// Forwards the action's answer when the wrapped driver can give one —
  /// a gate must not make a tier write-only. `null` when the inner driver
  /// has no result face (or the action carried none), which reads exactly
  /// like "no result" to the caller.
  @override
  Map<String, Object?>? get lastToolResult =>
      _inner is ToolResultSource
      ? (_inner as ToolResultSource).lastToolResult
      : null;
  @override
  Future<Snapshot> snapshot() async {
    await _authorize(
      PermissionKind.accessibility,
      title: 'Read the accessibility tree of the automated surface',
    );
    return _inner.snapshot();
  }

  @override
  Future<void> perform(AutomationAction action) async {
    await _authorize(
      consentKindFor(action),
      title:
          'Act on the automated surface '
          '(${action.runtimeType.toString()})',
    );
    return _inner.perform(action);
  }

  @override
  Future<Uint8List> screenshot() async {
    await _authorize(
      PermissionKind.screenRecording,
      title: 'Capture pixels of the automated surface',
    );
    return _inner.screenshot();
  }

  @override
  Future<void> close() => _inner.close();

  /// The read half of `evaluate`, gated like every other act: the
  /// inner driver must carry the [ExpressionEvaluator] capability or
  /// the refusal is loud.
  @override
  Future<Object?> evaluateExpression(String expression) async {
    await _authorize(
      PermissionKind.accessibility,
      title: 'Evaluate a script on the automated surface',
    );
    final evaluator = _inner;
    if (evaluator is! ExpressionEvaluator) {
      throw const DriverUnsupportedException(
        'this driver cannot evaluate expressions',
      );
    }
    return (evaluator as ExpressionEvaluator).evaluateExpression(expression);
  }

  @override
  List<ConsoleEntry> consoleEntries() =>
      _consoleRead((reader) => reader.consoleEntries());

  @override
  List<ConsoleEntry> drainConsole() =>
      _consoleRead((reader) => reader.drainConsole());

  T _consoleRead<T>(T Function(ConsoleLogReader) read) {
    final reader = _inner;
    if (reader is! ConsoleLogReader) {
      throw const DriverUnsupportedException(
        'this driver does not capture console output',
      );
    }
    return read(reader as ConsoleLogReader);
  }

  Future<void> _authorize(PermissionKind kind, {required String title}) async =>
      _authorizer.require(kind, title: title);
}
