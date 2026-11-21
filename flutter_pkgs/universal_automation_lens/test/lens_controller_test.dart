import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_automation_lens/universal_automation_lens.dart';

/// A scripted native end for controller tests: records calls, replays answers.
class _MockNative {
  final channel = const MethodChannel('lens_test_channel');
  final calls = <String, Object?>{};
  Object? Function(String method, Map<Object?, Object?> args)? onCall;

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final args = (call.arguments as Map?)?.cast<Object?, Object?>() ?? {};
          calls[call.method] = args;
          return onCall?.call(call.method, args);
        });
  }
}

void main() {
  late _MockNative native;
  late LensController controller;

  Map<Object?, Object?> args(String method) =>
      (native.calls[method] as Map?)?.cast<Object?, Object?>() ?? const {};

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    native = _MockNative()..install();
    controller = LensController(channel: native.channel);
  });

  test('consentPreflight returns the native boolean', () async {
    native.onCall = (_, _) => true;
    expect(await controller.consentPreflight(), isTrue);
  });

  test('listWindows decodes CG metadata', () async {
    native.onCall = (_, _) => [
      {
        'windowId': 42,
        'appName': 'Safari',
        'title': 'pub.dev — Admin',
        'x': 1,
        'y': 2,
        'width': 1440,
        'height': 900,
      },
      {'windowId': 7, 'appName': 'Terminal'}, // sparse entry tolerated
    ];
    final windows = await controller.listWindows();
    expect(windows, hasLength(2));
    expect(windows.first.windowId, 42);
    expect(windows.first.title, 'pub.dev — Admin');
    expect(windows.last.title, isEmpty);
  });

  test('attach forwards energy payload and decodes attachment', () async {
    native.onCall = (_, _) => {
      'textureId': 5,
      'width': 1440,
      'height': 900,
      'fps': 30,
      'refCount': 1,
    };
    final attachment = await controller.attach(
      42,
      energy: const LensEnergy(mode: LensEnergyMode.saver, fps: 8),
    );
    expect(attachment.textureId, 5);
    expect(attachment.fps, 30);
    final energy = args('attach')['energy']! as Map<Object?, Object?>;
    expect(energy['mode'], 'saver');
    expect(energy['fps'], 8);
  });

  test(
    'attach raises a typed LensConsentException on screenRecordingDenied',
    () {
      native.onCall = (_, _) => throw PlatformException(
        code: 'screenRecordingDenied',
        message: 'screen recording consent missing for the host app',
        details: 'grant Screen Recording to the host app',
      );
      expect(
        () => controller.attach(42),
        throwsA(
          isA<LensConsentException>()
              .having((e) => e.message, 'message', contains('consent missing'))
              .having((e) => e.message, 'remedy', contains('Screen Recording')),
        ),
      );
    },
  );

  test('detach forwards windowId; setEnergy reconfigures', () async {
    native.onCall = (method, _) {
      if (method == 'detach') return 1;
      if (method == 'setEnergy') {
        return {
          'textureId': 5,
          'width': 720,
          'height': 450,
          'fps': 10,
          'refCount': 1,
        };
      }
      return null;
    };
    expect(await controller.detach(42), 1);
    expect(args('detach')['windowId'], 42);
    final attachment = await controller.setEnergy(
      42,
      const LensEnergy(mode: LensEnergyMode.saver),
    );
    expect(attachment?.fps, 10);
    expect(args('setEnergy')['windowId'], 42);
  });

  test('burst passes maxPx and returns bytes', () async {
    native.onCall = (_, _) => Uint8List.fromList([1, 2, 3]);
    final bytes = await controller.burst(42, maxPx: 640);
    expect(bytes, [1, 2, 3]);
    expect(args('burst')['maxPx'], 640);
  });

  test('windowGone native push reaches the stream', () async {
    final gone = controller.onWindowGone.first;
    // Simulate the native push through the platform message handler.
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          native.channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('windowGone', {'windowId': 42}),
          ),
          (data) {},
        );
    expect(await gone, 42);
  });
}
