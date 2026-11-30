import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:universal_automation_interface/universal_automation_interface.dart';
import 'package:universal_automation_toolkit/universal_automation_toolkit.dart';
import 'package:universal_driver_macos/universal_driver_macos.dart';

Future<Map<String, Object?>?> call(
  ToolkitMcpServer server,
  int id,
  String method, [
  Object? params,
]) => server.handle({
  'jsonrpc': '2.0',
  'id': id,
  'method': method,
  if (params != null) 'params': params,
});

/// Decodes the text content payload of a tools/call result.
Map<String, Object?> payloadOf(Map<String, Object?>? response) => jsonDecode(
  (((response!['result'] as Map<String, Object?>)['content'] as List<Object?>)
              .single
          as Map<String, Object?>)['text']
      as String,
) as Map<String, Object?>;

/// Records every bridge call and replays scripted observations — the
/// macOS-driver test's FakeBridge pattern, trimmed to what the anchor
/// and focus-contract paths touch.
final class FakeAxDriverBridge implements AxDriverBridge {
  BridgeJsonResult snapshotResult = (code: 0, json: _appJson);
  BridgeJsonResult snapshotAppResult = (code: 0, json: _appJson);
  BridgeJsonResult appsResult = (code: 0, json: _appsJson);
  BridgeJsonResult frontmostResult = (code: 0, json: _safariJson);
  int activateResult = 0;

  /// When true, `activateApp` still returns 0 but the app never becomes
  /// frontmost — macOS declined (another app fullscreen, another Space).
  bool declineActivation = false;

  /// How many `frontmost` reads still answer with the OLD app after an
  /// activation — a Space switch is not instant, and the first activation of
  /// a freshly launched app is slower still. The rung must wait for the
  /// switch rather than refuse a steal that is happening (measured
  /// 2026-11-26: a 1.5s budget refused a switch that did land).
  int activationLagPolls = 0;

  BridgeJsonResult? _frontmostAfterLag;

  int _lagSeen = 0;

  final calls = <String>[];
  final pressed = <int>[];
  final setValues = <(int, String)>[];
  final elementActionCalls = <(int, String)>[];
  int? lastSnapshotPid;
  int? lastActivatedPid;

  @override
  String version() => 'xs-ax-driver/1';

  @override
  bool axTrusted() => true;

  @override
  bool requestTrust() => true;

  @override
  BridgeJsonResult snapshotJson({
    required int maxDepth,
    required int maxNodes,
  }) {
    calls.add('snapshot');
    return snapshotResult;
  }

  @override
  BridgeJsonResult snapshotAppJson({
    required int maxDepth,
    required int maxNodes,
    required int pid,
    int preferWebContent = 1,
  }) {
    calls.add('snapshotApp(pid=$pid)');
    lastSnapshotPid = pid;
    return snapshotAppResult;
  }

  @override
  BridgeJsonResult appsJson() {
    calls.add('apps');
    return appsResult;
  }

  @override
  BridgeJsonResult frontmostJson() {
    calls.add('frontmost');
    final after = _frontmostAfterLag;
    if (after != null) {
      if (_lagSeen < activationLagPolls) {
        _lagSeen++;
        return frontmostResult;
      }
      return after;
    }
    return frontmostResult;
  }

  @override
  int activateApp(int pid) {
    calls.add('activate($pid)');
    lastActivatedPid = pid;
    // Activation moves the event stream's owner, as the real workspace
    // would — unless macOS declines it (`declineActivation`), which is the
    // measured case: the request posted, the app never came forward.
    if (!declineActivation) {
      // The switch lands after a lag, as a real Space switch does.
      _frontmostAfterLag = (code: 0, json: _finderJson);
      if (activationLagPolls == 0) frontmostResult = _frontmostAfterLag!;
    }
    return activateResult;
  }

  @override
  bool openUrlBackground(Uri url) {
    calls.add('openUrlBackground($url)');
    // Default false: the driver falls back to the portable shell path,
    // which this suite's openUrl seam intercepts anyway.
    return false;
  }

  @override
  int launchApp(String bundleId) => 4242;

  @override
  int terminateApp(int pid) => 0;

  /// The system-wide hit-test answer; code 4 (no element) by default.
  BridgeJsonResult hitTestResult = (code: 4, json: '');

  @override
  BridgeJsonResult elementAtPositionJson({
    required double x,
    required double y,
  }) => hitTestResult;

  @override
  int press(int handle) {
    calls.add('press($handle)');
    pressed.add(handle);
    return 0;
  }

  @override
  int focus(int handle) => 0;

  @override
  int setValue(int handle, String value) {
    calls.add('setValue($handle)');
    setValues.add((handle, value));
    return 0;
  }

  @override
  int performElementAction(int handle, String action) {
    calls.add('elementAction($handle,$action)');
    elementActionCalls.add((handle, action));
    return 0;
  }

  @override
  int typeText(String text) => 0;

  @override
  int keyPress(String key) => 0;

  @override
  int scroll(double dx, double dy) => 0;

  @override
  int pointerMove({
    required double x,
    required double y,
    Iterable<String> modifiers = const [],
  }) => 0;

  @override
  int pointerButton({
    required double x,
    required double y,
    required String button,
    required bool down,
    int clickCount = 1,
    Iterable<String> modifiers = const [],
  }) => 0;

  @override
  int keyDown(String key) => 0;

  @override
  int keyUp(String key) => 0;

  @override
  int typeTextToPid(int pid, String text) {
    pidTypedText.add((pid: pid, text: text));
    return 0;
  }

  /// Recorded pid-scoped typing (the ADR 0064 rung).
  final pidTypedText = <({int pid, String text})>[];
  final scrollToPidCalls = <({int pid, double dx, double dy})>[];

  @override
  int keyPressToPid(int pid, String key) => 0;

  @override
  int keyDownToPid(int pid, String key) => 0;

  @override
  int keyUpToPid(int pid, String key) => 0;

  @override
  int pointerMoveToPid(
    int pid, {
    required double x,
    required double y,
    Iterable<String> modifiers = const [],
  }) => 0;

  @override
  int pointerButtonToPid(
    int pid, {
    required double x,
    required double y,
    required String button,
    required bool down,
    int clickCount = 1,
    Iterable<String> modifiers = const [],
  }) => 0;

  @override
  int scrollToPid(int pid, {required double dx, required double dy}) {
    scrollToPidCalls.add((pid: pid, dx: dx, dy: dy));
    return 0;
  }

  @override
  void releaseAll() {}

  @override
  BridgeBytesResult screenshotPng({int displayId = 0, int maxPx = 0}) =>
      (code: 0, bytes: Uint8List.fromList([1]));

  @override
  BridgeBytesResult screenshotWindowPng({
    required int windowId,
    int maxPx = 0,
  }) {
    capturedWindowIds.add(windowId);
    return (code: 0, bytes: Uint8List.fromList([1]));
  }

  /// Scripted window list (ADR 0064 anchored capture).
  BridgeJsonResult windowsResult = (code: 0, json: '[]');

  /// Every windowId the capture path actually asked for.
  final capturedWindowIds = <int>[];

  @override
  BridgeJsonResult windowsJson({int pid = 0}) => windowsResult;
}

const _appJson =
    '{"role":"application","name":"Finder",'
    '"attributes":{"axid":"0","pid":"42"},'
    '"children":['
    '{"role":"button","name":"Save","attributes":{"axid":"2"}},'
    '{"role":"textbox","name":"Search","value":"","attributes":{"axid":"3"}}'
    ']}';

const _appsJson =
    '[{"pid":42,"bundleId":"com.apple.finder","name":"Finder",'
    '"active":false,"hidden":false},'
    '{"pid":1234,"bundleId":"com.apple.Safari","name":"Safari",'
    '"active":true,"hidden":false}]';

const _safariJson =
    '{"pid":1234,"bundleId":"com.apple.Safari","name":"Safari",'
    '"active":true,"hidden":false}';

/// Two windows of the anchored pid: a small palette AND the main editor.
/// The capture must pick the editor, never "whatever window came first".
const _windowsJson =
    '[{"windowId":501,"pid":42,"name":"Colour panel",'
    '"bounds":{"left":10,"top":10,"width":120,"height":80}},'
    '{"windowId":502,"pid":42,"name":"Notes",'
    '"bounds":{"left":0,"top":0,"width":1200,"height":800}}]';
const _finderJson =
    '{"pid":42,"bundleId":"com.apple.finder","name":"Finder",'
    '"active":false,"hidden":false}';

/// The plain text content of an isError tool result (not JSON) — the
/// prose block; structured details ride as a second block (ADR 0003).
String errorTextOf(Map<String, Object?>? response) =>
    (((response!['result'] as Map<String, Object?>)['content'] as List<Object?>)
                .first
            as Map<String, Object?>)['text']
        as String;

void main() {
  group('SessionRegistry.attachApp (ADR 0064 anchoring)', () {
    test('pid/bundle/name anchors become ax:// URIs at the factory', () async {
      final endpoints = <Uri>[];
      final registry = SessionRegistry(
        bindings: const {},
        factories: {
          AutomationTransport.osAccessibility: (binding, endpoint, timeout) {
            endpoints.add(endpoint);
            return Future<ResolvedSession>.value(_StubSession(binding));
          },
        },
      );
      await registry.attachApp(AutomationTransport.osAccessibility, pid: 4242);
      await registry.attachApp(
        AutomationTransport.osAccessibility,
        bundleId: 'com.apple.finder',
      );
      await registry.attachApp(
        AutomationTransport.osAccessibility,
        name: 'Finder',
      );
      expect(endpoints.map((uri) => '$uri').toList(), [
        'ax://pid/4242',
        'ax://bundle/com.apple.finder',
        'ax://name/Finder',
      ]);
    });

    test('no anchor falls back to the focused sentinel', () async {
      final endpoints = <Uri>[];
      final registry = SessionRegistry(
        bindings: const {},
        factories: {
          AutomationTransport.osAccessibility: (binding, endpoint, timeout) {
            endpoints.add(endpoint);
            return Future<ResolvedSession>.value(_StubSession(binding));
          },
        },
      );
      await registry.attachApp(AutomationTransport.osAccessibility);
      expect('${endpoints.single}', 'oka:focused');
    });

    test('non-OS transports refuse the anchor vocabulary loudly', () {
      final registry = SessionRegistry(bindings: const {});
      expect(
        () => registry.attachApp(AutomationTransport.cdp, pid: 4242),
        throwsA(isA<DriverUnsupportedException>()),
      );
    });

    test('unknown bundle/name anchors fail at the macOS factory', () async {
      final registry = SessionRegistry(
        bindings: const {},
        factories: {
          AutomationTransport.osAccessibility: desktopOsAccessibilityFactory,
        },
      );
      await expectLater(
        registry.attachApp(
          AutomationTransport.osAccessibility,
          name: 'Not Running',
        ),
        throwsA(
          isA<ElementNotFoundException>().having(
            (error) => error.locatorValue,
            'locatorValue',
            contains('Not Running'),
          ),
        ),
      );
    });

    test('a pid anchor attaches an anchored macOS driver', () async {
      final registry = SessionRegistry(
        bindings: const {},
        factories: {
          AutomationTransport.osAccessibility: desktopOsAccessibilityFactory,
        },
      );
      final session = await registry.attachApp(
        AutomationTransport.osAccessibility,
        pid: 4242,
      );
      final driver = session.driver;
      expect(driver, isA<MacosDriver>());
      expect(driver, isA<BehavioralMacosDriver>());
      expect(
        (driver as MacosDriver).targetPid,
        4242,
        reason: 'observations route to the anchored pid, not focus',
      );
    });
  });

  group('anchored capture (measured 2026-11-25)', () {
    ToolkitMcpServer serverWith(FakeAxDriverBridge bridge) => ToolkitMcpServer(
      defaultTransport: AutomationTransport.osAccessibility,
      factories: {
        AutomationTransport.osAccessibility: (binding, endpoint, timeout) =>
            Future<ResolvedSession>.value(
              _StubSession(
                binding,
                driver: BehavioralMacosDriver(bridge: bridge, targetPid: 42),
              ),
            ),
      },
    );

    test('an app anchor captures THAT app window and hands back its '
        'windowId + the click recipe', () async {
      final bridge = FakeAxDriverBridge()
        ..windowsResult = (code: 0, json: _windowsJson);
      final server = serverWith(bridge);
      final shot = await call(server, 20, 'tools/call', {
        'name': 'automation_screenshot',
        'arguments': {
          'path': '/tmp/ua-anchored-window.png',
          'app': {'pid': 42},
        },
      });
      final payload = payloadOf(shot);
      expect(payload['ok'], true, reason: '$payload');
      // The main window (largest area), never the first row.
      expect(payload['surface'], 'window');
      expect(payload['windowId'], 502);
      expect(payload['window'], 'Notes');
      expect(bridge.capturedWindowIds.single, 502);
      // The window-local click recipe travels with the picture: this is
      // what makes background actuation possible at all.
      expect(payload['clickWith'], {
        'action': 'clickAt',
        'windowId': 502,
        'pixelInjection': true,
      });
    });

    test('an anchored app with no window refuses and names listWindows — '
        'never a display frame passed off as the app', () async {
      final bridge = FakeAxDriverBridge();
      final server = serverWith(bridge);
      final shot = await call(server, 21, 'tools/call', {
        'name': 'automation_screenshot',
        'arguments': {
          'path': '/tmp/ua-anchored-none.png',
          'app': {'pid': 42},
        },
      });
      expect((shot!['result'] as Map<String, Object?>)['isError'], true);
      expect(errorTextOf(shot), contains('listWindows'));
      expect(
        bridge.capturedWindowIds,
        isEmpty,
        reason: 'nothing was captured, so nothing can be mislabelled',
      );
    });

    test('a clickAt receipt names its focus cost — the two window-local '
        'paths are not equivalent', () async {
      final bridge = FakeAxDriverBridge()
        ..windowsResult = (code: 0, json: _windowsJson);
      final server = serverWith(bridge);
      // Pixels: real events, the background guarantee is gone.
      final pixels = await call(server, 22, 'tools/call', {
        'name': 'automation_act',
        'arguments': {
          'action': 'clickAt',
          'windowId': 502,
          'x': 10,
          'y': 20,
          'pixelInjection': true,
          'app': {'pid': 42},
        },
      });
      expect(payloadOf(pixels)['focusCost'], 'stealsFocus');
      // No pixelInjection: the AX hit-test press costs no focus. The
      // hit resolves inside the anchored pid, so the press is allowed.
      bridge.hitTestResult = (
        code: 0,
        json:
            '{"role":"AXButton","name":"Notes button",'
            '"attributes":{"pid":"42","axid":"77"}}',
      );
      final semantic = await call(server, 23, 'tools/call', {
        'name': 'automation_act',
        'arguments': {
          'action': 'clickAt',
          'windowId': 502,
          'x': 10,
          'y': 20,
          'app': {'pid': 42},
        },
      });
      final semanticPayload = payloadOf(semantic);
      expect(semanticPayload['focusCost'], 'none');
      expect(bridge.pressed, contains(77));
    });
  });

  group('expectChange (measured 2026-11-26)', () {
    ToolkitMcpServer serverOver(_ChangeOnTapDriver driver) => ToolkitMcpServer(
      defaultTransport: AutomationTransport.osAccessibility,
      factories: {
        AutomationTransport.osAccessibility: (binding, endpoint, timeout) =>
            Future<ResolvedSession>.value(
              _StubSession(binding, driver: driver),
            ),
      },
    );

    test('a dispatched action that changed nothing reports noChange, '
        'not ok', () async {
      final driver = _ChangeOnTapDriver();
      final server = serverOver(driver);
      final tapped = await call(server, 30, 'tools/call', {
        'name': 'automation_act',
        'arguments': {
          'action': 'click',
          'name': 'Boards',
          'app': {'pid': 42},
          'expectChange': true,
          'settleMs': 0,
        },
      });
      final payload = payloadOf(tapped);
      expect(payload['ok'], false, reason: '$payload');
      expect(payload['expectChange'], true);
      expect(payload['reason'], 'noChange');
      expect(payload['message'], contains('dispatch'));
    });

    test('an action that moved the tree keeps the plain ok', () async {
      final driver = _ChangeOnTapDriver();
      final server = serverOver(driver);
      final typed = await call(server, 31, 'tools/call', {
        'name': 'automation_act',
        'arguments': {
          'action': 'type',
          'text': 'hello',
          'css': '#field',
          'app': {'pid': 42},
          'expectChange': true,
          'settleMs': 0,
        },
      });
      final payload = payloadOf(typed);
      expect(payload['ok'], true, reason: '$payload');
      expect(payload['reason'], isNull);
    });
  });

  group('invoke answers (measured 2026-11-26)', () {
    test('the app\'s result rides back on the receipt', () async {
      final driver = _AnsweringDriver();
      final server = ToolkitMcpServer(
        defaultTransport: AutomationTransport.osAccessibility,
        factories: {
          AutomationTransport.osAccessibility: (binding, endpoint, timeout) =>
              Future<ResolvedSession>.value(
                _StubSession(binding, driver: driver),
              ),
        },
      );
      final invoked = await call(server, 40, 'tools/call', {
        'name': 'automation_act',
        'arguments': {
          'action': 'invoke',
          'name': 'shell_state',
          'args': {'id': 'boards'},
          'app': {'pid': 42},
        },
      });
      final payload = payloadOf(invoked);
      expect(payload['ok'], true, reason: '$payload');
      // The answer, not just "it was dispatched": without this an invoked
      // app tool is write-only and a caller can never read what it said.
      expect(payload['result'], {'ok': true, 'activeTab': 'boards'});
    });

    test('a driver with no answer face adds nothing', () async {
      final server = ToolkitMcpServer(
        defaultTransport: AutomationTransport.osAccessibility,
        factories: {
          AutomationTransport.osAccessibility: (binding, endpoint, timeout) =>
              Future<ResolvedSession>.value(
                _StubSession(binding, driver: _NullDriver()),
              ),
        },
      );
      final invoked = await call(server, 41, 'tools/call', {
        'name': 'automation_act',
        'arguments': {
          'action': 'invoke',
          'name': 'shell_state',
          'app': {'pid': 42},
        },
      });
      final payload = payloadOf(invoked);
      expect(payload['ok'], true);
      expect(payload.containsKey('result'), isFalse);
    });
  });

  group('activation honesty (measured 2026-11-26)', () {
    ToolkitMcpServer serverWith(FakeAxDriverBridge bridge) => ToolkitMcpServer(
      defaultTransport: AutomationTransport.osAccessibility,
      factories: {
        AutomationTransport.osAccessibility: (binding, endpoint, timeout) =>
            Future<ResolvedSession>.value(
              _StubSession(
                binding,
                driver: BehavioralMacosDriver(bridge: bridge, targetPid: 42),
              ),
            ),
      },
    );

    test(
      'a declined activation refuses, and the action is NOT dispatched',
      () async {
        final bridge = FakeAxDriverBridge()..declineActivation = true;
        final server = serverWith(bridge);
        final refused = await call(server, 50, 'tools/call', {
          'name': 'automation_act',
          'arguments': {
            'action': 'clickAt',
            'x': 10,
            'y': 20,
            'app': {'pid': 42},
            'foreground': true,
          },
        });
        expect(
          (refused!['result'] as Map<String, Object?>)['isError'],
          true,
          reason: 'a refused activation is a refusal, not an ok',
        );
        expect(errorTextOf(refused), contains('did not become frontmost'));
        // The refusal names the precondition that matters for a retry: a click
        // needs a window on the current Space, and 0 means "cannot land here".
        final details =
            (refused!['result'] as Map<String, Object?>)['content']
                as List<Object?>;
        expect(
          details.toString(),
          contains('onScreenWindows'),
          reason: 'the receipt must say what was observed, not just refuse',
        );
        expect(
          bridge.pressed,
          isEmpty,
          reason:
              'nothing may be dispatched into an app that never took '
              'focus',
        );
        expect(bridge.setValues, isEmpty, reason: 'same for semantic writes');
      },
    );
    test(
      'a slow Space switch still counts as activated, with its cost named',
      () async {
        // The measured false refusal: activation landed, but after a 1.5s
        // budget had already refused it. Waiting for the switch is correct;
        // refusing a steal that is happening is not honesty, it is a lie in
        // the other direction.
        final bridge = FakeAxDriverBridge()..activationLagPolls = 12;
        final server = serverWith(bridge);
        final activated = await call(server, 51, 'tools/call', {
          'name': 'automation_act',
          'arguments': {
            'action': 'clickAt',
            'x': 10,
            'y': 20,
            'app': {'pid': 42},
            'foreground': true,
          },
        });
        final payload = payloadOf(activated);
        expect(payload['ok'], true, reason: '$payload');
        expect(payload['focusContract'], 'activated');
        expect(payload['activatedAfterMs'], isA<int>());
        expect(bridge.lastActivatedPid, 42);
      },
    );
  });

  group('MCP surface (ADR 0064)', () {
    test('app anchor routes observation to the anchored pid', () async {
      final bridge = FakeAxDriverBridge();
      final server = ToolkitMcpServer(
        defaultTransport: AutomationTransport.osAccessibility,
        factories: {
          AutomationTransport.osAccessibility: (binding, endpoint, timeout) =>
              Future<ResolvedSession>.value(
                _StubSession(
                  binding,
                  driver: BehavioralMacosDriver(
                    bridge: bridge,
                    targetPid: _anchorPid(endpoint),
                  ),
                ),
              ),
        },
      );
      final response = await call(server, 1, 'tools/call', {
        'name': 'automation_observe',
        'arguments': {
          'app': {'pid': 4242},
        },
      });
      expect(response!['result'] as Map<String, Object?>, isNotNull);
      expect(payloadOf(response)['snapshot'], isNotNull);
      expect(bridge.lastSnapshotPid, 4242);
      // Anchored observation never touches the focused app's walk.
      expect(bridge.calls.contains('snapshot'), isFalse);
    });

    test('setValue flows to the bridge as a semantic write', () async {
      final bridge = FakeAxDriverBridge();
      final server = ToolkitMcpServer(
        defaultTransport: AutomationTransport.osAccessibility,
        factories: {
          AutomationTransport.osAccessibility: (binding, endpoint, timeout) =>
              Future<ResolvedSession>.value(
                _StubSession(
                  binding,
                  driver: BehavioralMacosDriver(bridge: bridge),
                ),
              ),
        },
      );
      final response = await call(server, 2, 'tools/call', {
        'name': 'automation_act',
        'arguments': {
          'action': 'setValue',
          'name': 'Search',
          'value': 'hello background',
          'returnState': true,
        },
      });
      expect(payloadOf(response)['ok'], true);
      expect(payloadOf(response)['state'], isNotNull);
      expect(bridge.setValues, [(3, 'hello background')]);
    });

    test('elementAction performs the advertised action by name', () async {
      final bridge = FakeAxDriverBridge();
      final server = ToolkitMcpServer(
        defaultTransport: AutomationTransport.osAccessibility,
        factories: {
          AutomationTransport.osAccessibility: (binding, endpoint, timeout) =>
              Future<ResolvedSession>.value(
                _StubSession(
                  binding,
                  driver: BehavioralMacosDriver(bridge: bridge),
                ),
              ),
        },
      );
      final response = await call(server, 3, 'tools/call', {
        'name': 'automation_act',
        'arguments': {
          'action': 'elementAction',
          'elementAction': 'AXConfirm',
          'name': 'Save',
        },
      });
      expect(payloadOf(response)['ok'], true);
      expect(bridge.elementActionCalls, [(2, 'AXConfirm')]);
    });

    test('focus contract: global clickAt refuses; scroll/type use pid rung; '
        'foreground opt-in activates and records the cost', () async {
      final bridge = FakeAxDriverBridge();
      // Frontmost is Safari while the anchor is Finder (pid 42).
      final server = ToolkitMcpServer(
        defaultTransport: AutomationTransport.osAccessibility,
        factories: {
          AutomationTransport.osAccessibility: (binding, endpoint, timeout) =>
              Future<ResolvedSession>.value(
                _StubSession(
                  binding,
                  driver: BehavioralMacosDriver(bridge: bridge, targetPid: 42),
                ),
              ),
        },
      );

      // The ADR 0064 rung: anchored typing posts straight to the
      // target's event queue — no refusal, no activation.
      final typed = await call(server, 4, 'tools/call', {
        'name': 'automation_act',
        'arguments': {
          'action': 'type',
          'text': 'yes',
          'app': {'pid': 42},
        },
      });
      expect(payloadOf(typed)['ok'], true);
      expect(bridge.pidTypedText.single, (pid: 42, text: 'yes'));
      expect(bridge.lastActivatedPid, isNull);

      // Anchored scroll posts to the pid (ADR 0008 / 0066), no activation.
      final scrolled = await call(server, 6, 'tools/call', {
        'name': 'automation_act',
        'arguments': {
          'action': 'scroll',
          'direction': 'down',
          'app': {'pid': 42},
        },
      });
      expect(payloadOf(scrolled)['ok'], true);
      expect(bridge.scrollToPidCalls, isNotEmpty);
      expect(bridge.lastActivatedPid, isNull);

      // Global clickAt still uses the HID stream: refuse on background anchor.
      final refused = await call(server, 7, 'tools/call', {
        'name': 'automation_act',
        'arguments': {
          'action': 'clickAt',
          'x': 10,
          'y': 20,
          'app': {'pid': 42},
        },
      });
      expect((refused!['result'] as Map<String, Object?>)['isError'], true);
      expect(errorTextOf(refused), contains('foregroundRequired'));

      // Opt-in: activate the anchor, retry once, record the rung.
      final activated = await call(server, 5, 'tools/call', {
        'name': 'automation_act',
        'arguments': {
          'action': 'clickAt',
          'x': 10,
          'y': 20,
          'app': {'pid': 42},
          'foreground': true,
        },
      });
      expect(payloadOf(activated)['ok'], true);
      expect(payloadOf(activated)['focusContract'], 'activated');
      expect(bridge.lastActivatedPid, 42);
    });

    test('automation_list_apps enumerates the anchorable record', () async {
      final bridge = FakeAxDriverBridge();
      final server = ToolkitMcpServer(
        defaultTransport: AutomationTransport.osAccessibility,
        factories: {
          AutomationTransport.osAccessibility: (binding, endpoint, timeout) =>
              Future<ResolvedSession>.value(
                _StubSession(
                  binding,
                  driver: BehavioralMacosDriver(bridge: bridge),
                ),
              ),
        },
      );
      final response = await call(server, 6, 'tools/call', {
        'name': 'automation_list_apps',
        'arguments': {},
      });
      final payload = payloadOf(response);
      final apps = payload['apps']! as List<Object?>;
      expect(apps, hasLength(2));
      expect(
        (apps.first as Map<String, Object?>)['bundleId'],
        'com.apple.finder',
      );
    });
  });

  group('resident job plane (ADR 0064)', () {
    late Directory jobsDir;

    setUp(() {
      jobsDir = Directory.systemTemp.createTempSync('uat-jobs-test-');
    });
    tearDown(() {
      jobsDir.deleteSync(recursive: true);
    });

    test('submit-and-detach: a failing plan lands a durable receipt', () async {
      final plan = File('${jobsDir.parent.path}/unreachable-plan.yaml')
        ..writeAsStringSync('''
sessions:
  browser:
    transport: cdp
    uri: http://127.0.0.1:1
scenarios:
  main:
    steps:
      - observe: {}
''');
      final queue = JobQueue(directory: jobsDir.path);
      final job = queue.submit(planPath: plan.path);
      expect(job.status, 'queued', reason: 'submit returns immediately');

      // Poll to the terminal state (the queue drains asynchronously).
      BackgroundJob? current;
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (DateTime.now().isBefore(deadline)) {
        current = queue.status(job.id);
        if (current!.status == 'succeeded' || current.status == 'failed') {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(current!.status, 'failed');
      expect(
        current.report?['ok'],
        false,
        reason: 'the step failure rides the run report',
      );
      expect(current.report?['steps'], isNotNull);

      // The receipt is on disk and re-readable (survives restarts).
      final records = jobsDir.listSync().whereType<File>().toList();
      expect(records, hasLength(1));
      final restored = BackgroundJob.fromJson(
        jsonDecode(records.single.readAsStringSync()) as Map<String, Object?>,
      );
      expect(restored.status, 'failed');
    });

    test('a passing plan lands the full run report in the receipt', () async {
      final bridge = FakeAxDriverBridge();
      final plan = File('${jobsDir.parent.path}/anchor-plan.yaml')
        ..writeAsStringSync('''
sessions:
  finder:
    transport: osAccessibility
    uri: ax://pid/4242
scenarios:
  main:
    steps:
      - observe: {save: snap}
''');
      final queue = JobQueue(
        directory: jobsDir.path,
        factories: {
          AutomationTransport.osAccessibility: (binding, endpoint, timeout) =>
              Future<ResolvedSession>.value(
                _StubSession(
                  binding,
                  driver: BehavioralMacosDriver(
                    bridge: bridge,
                    targetPid: _anchorPid(endpoint),
                  ),
                ),
              ),
        },
      );
      final job = queue.submit(planPath: plan.path);
      BackgroundJob? current;
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (DateTime.now().isBefore(deadline)) {
        current = queue.status(job.id);
        if (current!.status == 'succeeded' || current.status == 'failed') {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(current!.status, 'succeeded');
      expect(current.report?['ok'], true);
      expect(
        bridge.lastSnapshotPid,
        4242,
        reason: 'the plan session anchored by uri drives the anchored pid',
      );
    });
  });
}

/// Resolves the `ax://pid/<n>` host of an anchored endpoint in tests.
int? _anchorPid(Uri endpoint) =>
    endpoint.scheme == 'ax' ? int.tryParse(endpoint.path.substring(1)) : null;

/// A resolved session over an optional fake driver.
final class _StubSession implements ResolvedSession {
  _StubSession(this.binding, {AutomationDriver? driver})
    : driver = driver ?? _NullDriver();

  @override
  final SessionBinding binding;

  @override
  final AutomationDriver driver;

  @override
  Uri? get url => null;

  @override
  BehavioralDriver? asBehavioral() => null;

  @override
  Future<void> detach() async {}
}

/// A driver whose tree changes only when the action actually lands — the
/// seam the `expectChange` verdict is measured against.
final class _ChangeOnTapDriver implements AutomationDriver {
  bool tapped = false;

  @override
  DriverCapabilities get capabilities => const DriverCapabilities();

  @override
  Future<Snapshot> snapshot() async => Snapshot(
    roots: [
      AxNode(role: 'application', name: tapped ? 'after-tap' : 'before-tap'),
    ],
    capturedAt: DateTime.now().toUtc(),
    revision: tapped ? 2 : 1,
  );

  @override
  Future<void> perform(AutomationAction action) async {
    // A tap that lands on nothing: dispatch happened, nothing changed.
    if (action is! ClickAction) tapped = true;
  }

  @override
  Future<Uint8List> screenshot() async => Uint8List(0);

  @override
  Future<void> close() async {}
}

/// A driver whose action answers — the `ToolResultSource` seam, exercised
/// through the MCP surface (a real VM driver is covered in
/// flutter_vm_driver_test).
final class _AnsweringDriver implements AutomationDriver, ToolResultSource {
  Map<String, Object?>? _result;

  @override
  Map<String, Object?>? get lastToolResult => _result;

  @override
  DriverCapabilities get capabilities => const DriverCapabilities();

  @override
  Future<Snapshot> snapshot() async => Snapshot(
    roots: const [AxNode(role: 'application', name: 'stub')],
    capturedAt: DateTime.now().toUtc(),
    revision: 1,
  );

  @override
  Future<void> perform(AutomationAction action) async {
    _result = switch (action) {
      InvokeAction() => const {'ok': true, 'activeTab': 'boards'},
      _ => null,
    };
  }

  @override
  Future<Uint8List> screenshot() async => Uint8List(0);

  @override
  Future<void> close() async {}
}

final class _NullDriver implements AutomationDriver {
  @override
  DriverCapabilities get capabilities => const DriverCapabilities();

  @override
  Future<Snapshot> snapshot() async => Snapshot(
    roots: [const AxNode(role: 'application', name: 'stub')],
    capturedAt: DateTime.now().toUtc(),
    revision: 1,
  );

  @override
  Future<void> perform(AutomationAction action) async {}

  @override
  Future<Uint8List> screenshot() async => Uint8List(0);

  @override
  Future<void> close() async {}
}
