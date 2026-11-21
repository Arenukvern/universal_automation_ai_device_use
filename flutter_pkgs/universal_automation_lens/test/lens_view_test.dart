import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:universal_automation_lens/universal_automation_lens.dart';

const _texturePayload = {
  'textureId': 9,
  'width': 1440,
  'height': 900,
  'fps': 30,
  'refCount': 1,
};

class _MockNative {
  final channel = const MethodChannel('lens_view_test_channel');
  final methods = <String>[];
  Object? Function(String method, Map<Object?, Object?> args)? onCall;

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final args = (call.arguments as Map?)?.cast<Object?, Object?>() ?? {};
          methods.add(call.method);
          return onCall?.call(call.method, args);
        });
  }
}

LensController _controller(_MockNative native) =>
    LensController(channel: native.channel);

void main() {
  late _MockNative native;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    native = _MockNative()
      ..install()
      ..onCall = (method, _) => method == 'attach' ? _texturePayload : null;
  });

  testWidgets(
    'LensView renders the Texture once attached and detaches on dispose',
    (tester) async {
      final controller = _controller(native);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: LensView(controller: controller, windowId: 42)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(Texture), findsOneWidget);
      expect(find.text('Attaching…'), findsNothing);

      // Dispose: pump a different tree and expect the detach call.
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox.shrink())),
      );
      await tester.pumpAndSettle();
      expect(native.methods.where((m) => m == 'detach'), hasLength(1));
    },
  );

  testWidgets('LensView renders presence markers with labels and receipts', (
    tester,
  ) async {
    final controller = _controller(native);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LensView(
            controller: controller,
            windowId: 42,
            presences: const [
              LensPresence(
                agentId: 'zcode',
                label: 'zcode',
                color: Color(0xFF008080),
                y: 0.25,
                receipt: 'click @ (123, 456)',
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(Texture), findsOneWidget);
    expect(find.text('zcode'), findsOneWidget);
    expect(find.text('click @ (123, 456)'), findsOneWidget);
  });

  testWidgets('missing consent renders the loud denial, not an empty pane', (
    tester,
  ) async {
    native.onCall = (_, _) => throw PlatformException(
      code: 'screenRecordingDenied',
      message: 'screen recording consent missing for the host app',
      details: 'grant Screen Recording to the host app',
    );
    final controller = _controller(native);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: LensView(controller: controller, windowId: 42)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(Texture), findsNothing);
    expect(find.text('Screen recording consent needed'), findsOneWidget);
    expect(find.textContaining('Screen Recording'), findsOneWidget);
  });

  testWidgets('windowId change detaches the old window and reattaches', (
    tester,
  ) async {
    final controller = _controller(native);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: LensView(controller: controller, windowId: 42)),
      ),
    );
    await tester.pumpAndSettle();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: LensView(controller: controller, windowId: 43)),
      ),
    );
    await tester.pumpAndSettle();

    final attaches = native.methods.where((m) => m == 'attach').length;
    final detaches = native.methods.where((m) => m == 'detach').length;
    expect(attaches, 2);
    expect(detaches, 1);
  });

  testWidgets('status callback surfaces attaching then attached', (
    tester,
  ) async {
    final controller = _controller(native);
    final statuses = <LensStatus>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LensView(
            controller: controller,
            windowId: 42,
            onStatus: statuses.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(statuses.first, LensStatus.attaching);
    expect(statuses.last, LensStatus.attached);
  });
}
