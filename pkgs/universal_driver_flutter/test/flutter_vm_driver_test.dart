// Canned-extension tests: every wire shape here mirrors the MCP toolkit's
// service-extension envelopes (`flutter_mcp_toolkit_core` is the contract
// source on the registering side).
import 'dart:convert';

import 'package:test/test.dart';
import 'package:universal_automation_interface/universal_automation_interface.dart';
import 'package:universal_driver_flutter/universal_driver_flutter.dart';

final class _Canned {
  final calls = <(String, Map<String, Object?>)>[];

  /// Per-test override: return a response map, or null to fall through.
  Map<String, Object?>? Function(String name, Map<String, Object?> args)?
  override;

  Map<String, Object?> respond(String name, Map<String, Object?> args) {
    final custom = override?.call(name, args);
    if (custom != null) return custom;
    return switch (name) {
      ToolkitWire.semanticSnapshot => const {
          'data': {
            'snapshot_id': 7,
            'nodes': [
              {
                'ref': 's_1',
                'type': 'textField',
                'label': 'Email address',
                'identifier': 'email',
                'enabled': true,
                'children': ['s_2'],
              },
              {'ref': 's_2', 'type': 'tappable', 'label': 'Submit form'},
            ],
          },
        },
      ToolkitWire.viewScreenshots => const {
          'data': {'images': ['aGVsbG8=']},
        },
      ToolkitWire.navigate => {'data': {'success': false, 'error': 'unknown'}},
      ToolkitWire.pressKey => const {'data': {'success': true}},
      ToolkitWire.scroll => {'data': {'success': false, 'error': 'bad', 'hint': 'use down'}},
      _ => const {'data': {'success': true}},
    };
  }

  ExtensionCall get call => (name, {args = const {}}) async {
    calls.add((name, args));
    return respond(name, args);
  };
}

Future<FlutterVmDriver> driver(_Canned canned) async =>
    FlutterVmDriver.custom(canned.call);

void main() {
  test('snapshot rebuilds the tree from flat ref-linked nodes', () async {
    final canned = _Canned();
    final d = await driver(canned);
    final snapshot = await d.snapshot();
    expect(snapshot.revision, 7);
    expect(snapshot.roots, hasLength(1));
    final root = snapshot.roots.single;
    // textField maps to the family's protocol-agnostic role.
    expect(root.role, 'textbox');
    expect(root.name, 'Email address');
    expect(root.attributes['ref'], 's_1');
    expect(root.attributes['enabled'], 'true');
    expect(root.children.single.role, 'generic');
  });

  test('click by ref taps the widget', () async {
    final canned = _Canned();
    final d = await driver(canned);
    await d.perform(const ClickAction(css: 's_2'));
    expect(
      canned.calls.map((c) => c.$1),
      containsAll([ToolkitWire.semanticSnapshot, ToolkitWire.tapWidget]),
    );
    final tap = canned.calls.last;
    expect(tap.$1, ToolkitWire.tapWidget);
    expect(tap.$2['ref'], 's_2');
    // The change-await rides every tap by default: the tier answers
    // "dispatched" separately from "the tree moved" (2026-11-26).
    expect(tap.$2['awaitChange'], isA<Map<String, Object?>>());
  });

  test('a tap the app reports as unchanging refuses loudly', () async {
    final canned = _Canned()
      ..override = (name, args) => name == ToolkitWire.tapWidget
          ? const {
              'data': {'success': true, 'settled': false, 'observedAfterMs': 1600},
            }
          : null;
    final d = await driver(canned);
    expect(
      () => d.perform(const ClickAction(css: 's_2')),
      throwsA(
        isA<ProtocolException>().having(
          (e) => e.message,
          'message',
          contains('did not change'),
        ),
      ),
    );
  });

  test('click by label substring resolves the ref', () async {
    final canned = _Canned();
    final d = await driver(canned);
    await d.perform(const ClickAction(css: 'submit'));
    expect(canned.calls.last.$2['ref'], 's_2');
  });

  test('role and name compose', () async {
    final canned = _Canned();
    final d = await driver(canned);
    // Only a textbox labeled Email exists; role must not degrade to
    // name-only matching.
    await d.perform(const ClickAction(role: 'textbox', name: 'email'));
    expect(canned.calls.last.$2['ref'], 's_1');
    expect(
      () => d.perform(const ClickAction(role: 'button', name: 'email')),
      throwsA(isA<ElementNotFoundException>()),
    );
  });

  test('an invoked tool\'s answer rides back on the driver', () async {
    final canned = _Canned()
      ..override = (name, args) => name == ToolkitWire.agentInvoke
          ? const {
              'data': {
                'ok': true,
                'activeTab': 'boards',
                'groups': ['dm', 'views'],
                'type': '_extensionType',
                'method': 'ext.mcp.toolkit.agent_invoke',
              },
            }
          : null;
    final d = await driver(canned);
    await d.perform(
      const InvokeAction('shell_state', args: {'id': 'boards'}),
    );
    // The app's answer, without the VM-service envelope keys.
    expect(d.lastToolResult, {
      'ok': true,
      'activeTab': 'boards',
      'groups': ['dm', 'views'],
    });
    expect(
      d.lastToolResult,
      isNot(contains('type')),
      reason: 'transport keys are not the answer',
    );
  });

  test('the answer is cleared by the next action, never stale', () async {
    final canned = _Canned()
      ..override = (name, args) => name == ToolkitWire.agentInvoke
          ? const {'data': {'ok': true, 'activeTab': 'boards'}}
          : null;
    final d = await driver(canned);
    await d.perform(const InvokeAction('shell_state'));
    expect(d.lastToolResult, isNotNull);
    // A click carries no answer, and must not inherit the invoke's.
    await d.perform(const ClickAction(css: 's_2'));
    expect(d.lastToolResult, isNull);
  });

  test('an invoked tool the app refuses throws, and leaves no answer', () async {
    final canned = _Canned()
      ..override = (name, args) => name == ToolkitWire.agentInvoke
          ? const {'data': {'success': false, 'error': 'unknown registry action: nope'}}
          : null;
    final d = await driver(canned);
    await expectLater(
      d.perform(const InvokeAction('nope')),
      throwsA(isA<ProtocolException>()),
    );
    expect(d.lastToolResult, isNull);
  });

  test('a repeat capture names itself identical — the stale-frame signal',
      () async {
    final canned = _Canned();
    final d = await driver(canned);
    await d.screenshot();
    expect(d.lastCaptureFacts?['identicalToPrevious'], isFalse);
    // The same frame again: an app that is not on screen stops rendering,
    // so this is exactly what a stale capture looks like.
    await d.screenshot();
    expect(d.lastCaptureFacts?['identicalToPrevious'], isTrue);
    expect(d.lastCaptureFacts?['note'], contains('stale'));
    expect(d.lastCaptureFacts?['capturedAt'], isA<String>());
  });

  test('a changed frame clears the stale signal', () async {
    final canned = _Canned();
    final d = await driver(canned);
    await d.screenshot();
    await d.screenshot();
    expect(d.lastCaptureFacts?['identicalToPrevious'], isTrue);
    // A different image (another base64 payload) is not a repeat.
    canned.override = (name, args) => name == ToolkitWire.viewScreenshots
        ? const {
            'data': {'images': ['aGVsbG8h']},
          }
        : null;
    await d.screenshot();
    expect(d.lastCaptureFacts?['identicalToPrevious'], isFalse);
    expect(d.lastCaptureFacts?.containsKey('note'), isFalse);
  });

  test('type enters text by ref; submit presses Enter', () async {
    final canned = _Canned();
    final d = await driver(canned);
    await d.perform(const TypeAction('a@b.c', css: 'email', submit: true));
    expect(
      canned.calls.map((c) => c.$1),
      containsAll([ToolkitWire.enterText, ToolkitWire.pressKey]),
    );
    final enter = canned.calls.where((c) => c.$1 == ToolkitWire.enterText).single;
    expect(enter.$2['ref'], 's_1');
    expect(enter.$2['text'], 'a@b.c');
    expect(enter.$2['awaitChange'], isA<Map<String, Object?>>());
  });

  test('type without a locator is refused', () async {
    final canned = _Canned();
    final d = await driver(canned);
    expect(
      () => d.perform(const TypeAction('hello')),
      throwsA(isA<DriverUnsupportedException>()),
    );
  });

  test('scroll refusal carries the app-side error and hint', () async {
    final canned = _Canned();
    final d = await driver(canned);
    expect(
      () => d.perform(const ScrollAction(direction: 'up')),
      throwsA(
        isA<ProtocolException>().having(
          (e) => e.message,
          'message',
          contains('bad — use down'),
        ),
      ),
    );
  });

  test('navigate to an unregistered route is refused loudly', () async {
    final canned = _Canned();
    final d = await driver(canned);
    expect(
      () => d.perform(NavigateAction(Uri.parse('/missing'))),
      throwsA(isA<DriverUnsupportedException>()),
    );
  });

  test('screenshot decodes the first view PNG', () async {
    final canned = _Canned();
    final d = await driver(canned);
    final png = await d.screenshot();
    expect(png, base64Decode('aGVsbG8='));
  });

  test('coordinate verbs are refused loudly, not silently', () async {
    final canned = _Canned();
    final d = await driver(canned);
    expect(
      () => d.perform(const ClickAtAction(10, 20)),
      throwsA(isA<DriverUnsupportedException>()),
    );
  });
}
