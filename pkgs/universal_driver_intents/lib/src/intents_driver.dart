import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:universal_automation_interface/universal_automation_interface.dart';

/// One shortcut — the Shortcuts-layer projection of an app's App Intents.
@immutable
class ShortcutDescriptor {
  /// Creates a descriptor for [name] as reported by `shortcuts list`.
  const ShortcutDescriptor({required this.name});

  /// The shortcut's user-visible name — the `shortcuts run` argument.
  final String name;
}

/// One finished CLI process.
class CliOutcome {
  /// Creates the outcome from the finished process's streams.
  const CliOutcome(this.exitCode, this.stdout, this.stderr);

  /// Process exit code (0 = success).
  final int exitCode;

  /// Decoded standard output.
  final String stdout;

  /// Decoded standard error.
  final String stderr;
}

/// The process seam: command + arguments + optional stdin → outcome.
/// Tests inject canned outcomes, never spawn.
typedef ProcessRunner = Future<CliOutcome> Function(
  String executable,
  List<String> arguments, {
  String? stdinText,
});

/// The real runner: spawns the CLI, pipes optional stdin, waits.
Future<CliOutcome> defaultRun(
  String executable,
  List<String> arguments, {
  String? stdinText,
}) async {
  final process = await Process.start(executable, arguments);
  if (stdinText != null) {
    process.stdin.write(stdinText);
    await process.stdin.flush();
  }
  await process.stdin.close();
  final stdout = await process.stdout.transform(utf8.decoder).join();
  final stderr = await process.stderr.transform(utf8.decoder).join();
  final exitCode = await process.exitCode;
  return CliOutcome(exitCode, stdout, stderr);
}

/// The OS-intents tier driver (ADR 0011): invokes the Shortcuts layer
/// over the `shortcuts` CLI — the surface an outside process can
/// actually drive for Apple's cross-app intent system.
///
/// Why no Swift bridge in v1 (measured 2026-11-21, Xcode 27.2): the
/// WWDC26 AppIntents symbols bind (IntentExecutionTargets,
/// RelevantEntities, EntityCollection, SyncableEntity, LongRunningIntent,
/// IntentValueRepresentation) but they are intent-AUTHOR protocols —
/// conformed inside the declaring app. The system mediates cross-app
/// invocation; for an agent process the drivable projection is Shortcuts
/// (apps' intents surface there as actions).
///
/// Contract mapping: enumeration → `shortcuts list`; invocation →
/// `InvokeAction(name: '<shortcut>')` → `shortcuts run` (a string
/// `input` argument rides stdin via `-i -`).
final class IntentsDriver implements AutomationDriver, AutomationActionCatalog {
  /// Creates a driver over the `shortcuts` CLI; tests inject [runner].
  IntentsDriver({ProcessRunner runner = defaultRun})
    : _run = runner,
      capabilities = const DriverCapabilities(inputSynthesis: true);

  /// The process runner seam.
  final ProcessRunner _run;

  @override
  final DriverCapabilities capabilities;

  @override
  Future<Snapshot> snapshot() {
    throw const DriverUnsupportedException(
      'snapshot: the intents tier carries no semantic tree; observe the '
      'target app through its own tier (OS AX / browser) instead',
    );
  }

  @override
  Future<void> perform(AutomationAction action) async {
    if (action is! InvokeAction) {
      throw const DriverUnsupportedException(
        'perform: the intents tier invokes named intents only; pass '
        'InvokeAction(name: "<shortcut>")',
      );
    }
    final input = action.args['input'];
    final inputText = input is String ? input : null;
    final exit = await _run('shortcuts', [
      'run',
      action.name,
      if (inputText != null) ...['-i', '-'],
    ], stdinText: inputText);
    if (exit.exitCode != 0) {
      throw ProtocolException(
        'shortcuts run "${action.name}" failed '
        '(exit ${exit.exitCode}): ${exit.stderr.trim()}',
        details: {'shortcut': action.name, 'exitCode': exit.exitCode},
      );
    }
  }

  @override
  Future<Uint8List> screenshot() {
    throw const DriverUnsupportedException(
      'screenshot: the intents tier carries no pixels; use the capture '
      'tier (ScreenCaptureKit) or the lens burst',
    );
  }

  @override
  Future<void> close() async {}

  /// The catalog seam: shortcuts listed as surface actions —
  /// honest-by-absence when no Shortcuts database is visible.
  @override
  Future<List<SurfaceActionDescriptor>> actions() async {
    final exit = await _run('shortcuts', ['list']);
    if (exit.exitCode != 0) {
      return const [];
    }
    return [
      for (final line in const LineSplitter().convert(exit.stdout))
        if (line.trim().isNotEmpty)
          SurfaceActionDescriptor(
            name: line.trim(),
            description:
                'Shortcuts action (OS-intents tier; '
                'invoke name "${line.trim()}")',
          ),
    ];
  }
}
