import 'package:test/test.dart';
import 'package:universal_automation_interface/universal_automation_interface.dart';

void main() {
  group('system URL open (ADR 0003 lowering)', () {
    test('the macOS invocation opens in the background (ADR 0064)', () {
      final args = systemOpenArgs(Uri.parse('https://pub.dev/packages/x'));
      expect(args.first, '-g',
          reason: 'without -g, `open` activates the browser and steals '
              "the user's focus on every desktop-tier navigate");
      expect(args.last, 'https://pub.dev/packages/x');
    });

    test('the scheme allowlist refuses script-bearing schemes', () async {
      await expectLater(
        openUrlViaSystem(Uri.parse('javascript:alert(1)')),
        throwsA(isA<DriverUnsupportedException>()),
      );
      await expectLater(
        openUrlViaSystem(Uri.parse('data:text/html,hi')),
        throwsA(isA<DriverUnsupportedException>()),
      );
    });
  });
}
