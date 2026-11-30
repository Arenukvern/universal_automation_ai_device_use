import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:universal_automation_interface/universal_automation_interface.dart'
    show ElementNotFoundException, ProtocolException;
import 'package:universal_driver_macos/universal_driver_macos.dart';

/// A menu-bar-only walk — what an application exposes when its only
/// window is on another Space (no AXWindow element at all).
const _menuOnlyJson =
    '{"role":"application","name":"AutoClaw","attributes":{"axid":"0",'
    '"pid":"42","uaPreferWebContent":"true","uaWebRootFound":"false",'
    '"uaWebTrimmed":"false"},"children":[{"role":"menu","attributes":'
    '{"axid":"1"},"children":[{"role":"menuitem","name":"Edit",'
    '"attributes":{"axid":"2","axActions":"AXPress"}}]}]}';

/// A visible Chromium window whose tree has not materialized: a window
/// holding nothing but an empty group.
const _emptyShellJson =
    '{"role":"application","name":"AutoClaw","attributes":{"axid":"0",'
    '"pid":"42","uaPreferWebContent":"true","uaWebRootFound":"false",'
    '"uaWebTrimmed":"false"},"children":[{"role":"window","name":"AutoClaw",'
    '"attributes":{"axid":"1"},"children":[{"role":"generic","attributes":'
    '{"axid":"2"}}]}]}';

/// A materialized tree: the web-first walk lands on a web area holding
/// a control.
const _materializedJson =
    '{"role":"webarea","name":"AutoClaw","attributes":{"axid":"0",'
    '"uaPreferWebContent":"true","uaWebRootFound":"true",'
    '"uaWebTrimmed":"false","uaWebRootRole":"AXWebArea"},'
    '"children":[{"role":"button","name":"Send","attributes":{"axid":"2",'
    '"axActions":"AXPress"}}]}';

String _windowsJson(List<(int id, bool? onScreen)> windows) => jsonEncode([
  for (final (id, onScreen) in windows)
    {
      'windowId': id,
      'pid': 42,
      'name': 'w$id',
      'bounds': {'left': 0, 'top': 0, 'width': 200, 'height': 100},
      'onScreen': ?onScreen,
    },
]);

/// A PNG header whose IHDR size fields read 20x10 — exactly what the
/// driver's device-size read needs, nothing more.
final _sizedPng = Uint8List.fromList([
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, //
  0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52, //
  0, 0, 0, 20, 0, 0, 0, 10, 8, 6, 0, 0, 0,
]);

/// The bridge members these tests reach; anything else fails loudly.
/// Deliberately WITHOUT off-screen listing — that capability is added by
/// [_AllBridge] alone, so the driver's fallback path is exercised too.
class _BaseBridge implements AxDriverBridge {
  _BaseBridge({
    this.windows = const [],
    this.appJson = _menuOnlyJson,
    this.windowShot = 0,
    this.displayShot = 0,
  });

  final List<(int, bool?)> windows;
  final String appJson;
  final int windowShot;
  final int displayShot;

  @override
  bool axTrusted() => true;

  @override
  BridgeJsonResult snapshotAppJson({
    required int maxDepth,
    required int maxNodes,
    required int pid,
    int preferWebContent = 1,
  }) => (code: 0, json: appJson);

  @override
  BridgeJsonResult windowsJson({int pid = 0}) => (
    code: 0,
    json: _windowsJson(windows.where((w) => w.$2 != false).toList()),
  );

  @override
  BridgeBytesResult screenshotWindowPng({
    required int windowId,
    int maxPx = 0,
  }) => (code: windowShot, bytes: _sizedPng);

  @override
  BridgeBytesResult screenshotPng({int displayId = 0, int maxPx = 0}) =>
      (code: displayShot, bytes: _sizedPng);

  @override
  void releaseAll() {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} is not faked');
}

/// The native bridge's shape: it also names off-Space windows.
final class _AllBridge extends _BaseBridge implements AllWindowListingBridge {
  _AllBridge({super.windows, super.windowShot});

  @override
  BridgeJsonResult allWindowsJson({int pid = 0}) =>
      (code: 0, json: _windowsJson(windows));
}

const _noControls = {'webRootFound': false, 'axWindows': 0, 'controls': 0};
const _hiddenWindow = {'appWindows': 1, 'windowsOnScreen': 0};
const _visibleWindow = {'appWindows': 1, 'windowsOnScreen': 1};

void main() {
  group('window exposure', () {
    test('counts every window the server holds and the on-screen ones',
        () async {
      final driver = MacosDriver(
        bridge: _AllBridge(windows: [(7, true), (8, false), (9, null)]),
        targetPid: 42,
      );
      expect(await driver.windowExposure(42), {
        'appWindows': 3,
        'windowsOnScreen': 1,
      });
    });

    test('is unknown, never "no window", without the listing capability',
        () async {
      final driver = MacosDriver(
        bridge: _BaseBridge(windows: [(7, true)]),
        targetPid: 42,
      );
      expect(await driver.windowExposure(42), isNull);
    });
  });

  group('off-Space windows stay addressable', () {
    test('a window only the all-windows list names captures by id', () async {
      final driver = MacosDriver(
        bridge: _AllBridge(windows: [(7, true), (17900, false)]),
        targetPid: 42,
      );
      final frame = await driver.windowCaptureFrame(17900);
      expect(frame.width, 20);
      expect(frame.height, 10);
      // 20 image pixels across 200 points.
      expect(frame.scale, closeTo(0.1, 1e-9));
    });

    test('an unknown id is still not found', () async {
      final driver = MacosDriver(
        bridge: _AllBridge(windows: [(7, true)]),
        targetPid: 42,
      );
      await expectLater(
        driver.windowCaptureFrame(999),
        throwsA(isA<ElementNotFoundException>()),
      );
    });

    test('a bridge without the listing keeps its on-screen answers', () async {
      final driver = MacosDriver(
        bridge: _BaseBridge(windows: [(7, true)]),
        targetPid: 42,
      );
      final frame = await driver.windowCaptureFrame(7);
      expect(frame.width, 20);
    });
  });

  group('capture failures are told apart', () {
    test('no image for a window the server holds is a refused capture',
        () async {
      final driver = MacosDriver(
        bridge: _AllBridge(windows: [(17900, false)], windowShot: 2),
        targetPid: 42,
      );
      await expectLater(
        driver.windowScreenshot(17900),
        throwsA(
          isA<CaptureRefusedException>()
              .having((error) => error.kind, 'kind', 'captureRefused')
              .having((error) => error.details['code'], 'code', 2)
              .having(
                (error) => error.details['remedy'],
                'remedy',
                contains('NEW output directory'),
              ),
        ),
      );
    });

    test('no image for an unknown window stays not-found', () async {
      final driver = MacosDriver(
        bridge: _AllBridge(windows: [(7, true)], windowShot: 2),
      );
      await expectLater(
        driver.windowScreenshot(999),
        throwsA(isA<ElementNotFoundException>()),
      );
    });

    test('no image for a display is a refused capture', () async {
      final driver = MacosDriver(bridge: _BaseBridge(displayShot: 2));
      await expectLater(
        driver.screenshot(),
        throwsA(isA<CaptureRefusedException>()),
      );
    });

    test('the missing grant and other codes keep their types', () async {
      final refused = MacosDriver(bridge: _BaseBridge(displayShot: 10));
      await expectLater(
        refused.screenshot(),
        throwsA(isA<ScreenRecordingPermissionRequiredException>()),
      );
      final other = MacosDriver(bridge: _BaseBridge(displayShot: 4));
      await expectLater(
        other.screenshot(),
        throwsA(
          isA<ProtocolException>().having((error) => error.code, 'code', 4),
        ),
      );
    });
  });

  group('diagnoseObservation', () {
    test('a tree with a web root or a control is healthy', () {
      expect(
        diagnoseObservation(
          walkMeta: {..._noControls, 'webRootFound': true},
          exposure: _hiddenWindow,
        ),
        {'state': 'ok'},
      );
      expect(
        diagnoseObservation(
          walkMeta: {..._noControls, 'axWindows': 1, 'controls': 4},
          exposure: _visibleWindow,
        ),
        {'state': 'ok'},
      );
    });

    test('a window on another Space is named, with the route out', () {
      final diagnosis = diagnoseObservation(
        walkMeta: _noControls,
        exposure: _hiddenWindow,
      );
      expect(diagnosis['state'], 'windowOffScreen');
      final remedy = diagnosis['remedy']! as String;
      // ADR 0012: the background route comes first; raising is an
      // explicitly named last resort, not the default remedy.
      expect(remedy, contains('waitForTreeMs'));
      expect(remedy, contains('focusChanged: false'));
      expect(remedy.indexOf('waitForTreeMs'),
          lessThan(remedy.indexOf('foreground: true')));
      expect(remedy, contains('onScreenOnly: false'));
    });

    test('no window at all is distinct from a hidden one', () {
      expect(
        diagnoseObservation(
          walkMeta: _noControls,
          exposure: {'appWindows': 0, 'windowsOnScreen': 0},
        )['state'],
        'noWindowOpen',
      );
    });

    test('a visible window with nothing to act on is a materializing tree',
        () {
      expect(
        diagnoseObservation(
          walkMeta: _noControls,
          exposure: _visibleWindow,
        )['state'],
        'windowNotExposed',
      );
      expect(
        diagnoseObservation(
          walkMeta: {..._noControls, 'axWindows': 1},
          exposure: _visibleWindow,
        )['state'],
        'windowTreeEmpty',
      );
    });

    test('an unknown exposure is reported as unknown', () {
      final noWindow = diagnoseObservation(walkMeta: _noControls);
      expect(noWindow['state'], 'noWindowInTree');
      expect(noWindow['remedy'], contains('hidden, on another Space'));
      expect(
        diagnoseObservation(
          walkMeta: {..._noControls, 'axWindows': 1},
        )['state'],
        'windowTreeEmpty',
      );
    });
  });

  group('lastWalkMeta describes the walked tree', () {
    Future<Map<String, Object?>> walk(String json) async {
      final driver = MacosDriver(
        bridge: _BaseBridge(appJson: json),
        targetPid: 42,
      );
      await driver.snapshot();
      return driver.lastWalkMeta!;
    }

    test('a menu-bar-only walk has no window and no control', () async {
      final meta = await walk(_menuOnlyJson);
      expect(meta['axWindows'], 0);
      expect(meta['controls'], 0);
      expect(meta['nodes'], 3);
    });

    test('a window shell has a window and still no control', () async {
      final meta = await walk(_emptyShellJson);
      expect(meta['axWindows'], 1);
      expect(meta['controls'], 0);
    });

    test('a materialized tree reports its web root and control', () async {
      final meta = await walk(_materializedJson);
      expect(meta['webRootFound'], true);
      expect(meta['controls'], 1);
    });
  });
}
