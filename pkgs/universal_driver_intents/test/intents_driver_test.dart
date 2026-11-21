import 'package:intentcall_core/intentcall_core.dart';
import 'package:test/test.dart';
import 'package:universal_automation_interface/universal_automation_interface.dart';
import 'package:universal_driver_intents/universal_driver_intents.dart';

/// Records CLI invocations and replays canned outcomes.
final class _RecordingRunner {
  final calls = <({String exe, List<String> args, String? stdin})>[];
  CliOutcome next = const CliOutcome(0, '', '');

  Future<CliOutcome> run(
    String executable,
    List<String> arguments, {
    String? stdinText,
  }) async {
    calls.add((exe: executable, args: arguments, stdin: stdinText));
    return next;
  }
}

void main() {
  late _RecordingRunner runner;
  late IntentsDriver driver;

  setUp(() {
    runner = _RecordingRunner();
    driver = IntentsDriver(runner: runner.run);
  });

  group('IntentsDriver contract', () {
    test('capabilities declare input synthesis only', () {
      expect(driver.capabilities.inputSynthesis, isTrue);
      expect(driver.capabilities.a11yTree, isFalse);
      expect(driver.capabilities.screenshot, isFalse);
    });

    test('snapshot refuses loudly (no semantic tree on this tier)', () {
      expect(
        () => driver.snapshot(),
        throwsA(
          isA<DriverUnsupportedException>().having(
            (e) => e.message,
            'message',
            contains('no semantic tree'),
          ),
        ),
      );
    });

    test('screenshot refuses loudly (no pixels on this tier)', () {
      expect(
        () => driver.screenshot(),
        throwsA(isA<DriverUnsupportedException>()),
      );
    });

    test('perform(InvokeAction) lowers to shortcuts run', () async {
      runner.next = const CliOutcome(0, '', '');
      await driver.perform(const InvokeAction('High Power'));
      final call = runner.calls.single;
      expect(call.exe, 'shortcuts');
      expect(call.args, ['run', 'High Power']);
      expect(call.stdin, isNull);
    });

    test('string input rides stdin through -i -', () async {
      runner.next = const CliOutcome(0, '', '');
      await driver.perform(
        const InvokeAction('Shorten URL', args: {'input': 'https://x.dev'}),
      );
      final call = runner.calls.single;
      expect(call.args, ['run', 'Shorten URL', '-i', '-']);
      expect(call.stdin, 'https://x.dev');
    });

    test('non-string args do not fabricate stdin', () async {
      runner.next = const CliOutcome(0, '', '');
      await driver.perform(
        const InvokeAction('Toggle', args: {'verbose': true}),
      );
      final call = runner.calls.single;
      expect(call.args, ['run', 'Toggle']);
      expect(call.stdin, isNull);
    });

    test('non-InvokeAction actions refuse (typed, never silent)', () {
      expect(
        () => driver.perform(const ClickAction(css: '#x')),
        throwsA(
          isA<DriverUnsupportedException>().having(
            (e) => e.message,
            'message',
            contains('InvokeAction'),
          ),
        ),
      );
      expect(runner.calls, isEmpty);
    });

    test('nonzero exit raises ProtocolException naming the shortcut', () {
      runner.next = const CliOutcome(
        1,
        '',
        'Could not find a shortcut named: Missing',
      );
      expect(
        () => driver.perform(const InvokeAction('Missing')),
        throwsA(
          isA<ProtocolException>()
              .having(
                (e) => e.message,
                'message',
                contains('shortcuts run "Missing" failed'),
              )
              .having((e) => e.details['exitCode'], 'exitCode', 1),
        ),
      );
    });
  });

  group('AutomationActionCatalog seam', () {
    test('actions() lists shortcuts as SurfaceActions in CLI order', () async {
      runner.next = const CliOutcome(0, 'High Power\nShorten URL\n', '');
      final actions = await driver.actions();
      expect(actions.map((a) => a.name), ['High Power', 'Shorten URL']);
      expect(actions.first.description, contains('OS-intents tier'));
    });

    test('nonzero list exit is honest-by-absence (empty catalog)', () async {
      runner.next = const CliOutcome(127, '', 'command not found');
      expect(await driver.actions(), isEmpty);
    });

    test('blank lines are skipped, entries trimmed', () async {
      runner.next = const CliOutcome(0, '\n  Copy Across Devices  \n\n', '');
      final actions = await driver.actions();
      expect(actions.map((a) => a.name), ['Copy Across Devices']);
    });
  });

  group('IntentsCatalogBridge (intentcall composition)', () {
    test('projects shortcuts into valid AgentIntentDescriptors', () {
      const bridge = IntentsCatalogBridge();
      final descriptors = bridge.project(const [
        SurfaceActionDescriptor(
          name: 'High Power',
          description: 'Shortcuts action (OS-intents tier)',
        ),
      ]);
      final d = descriptors.single;
      expect(d.namespace, 'shortcuts');
      expect(d.name, 'high_power');
      expect(d.qualifiedName, 'shortcuts_high_power');
      expect(d.kind, AgentIntentKind.tool);
      // The real (spaced) name rides the automation hint's locator.
      expect(d.automation?.locator['name'], 'High Power');
      expect(d.automation?.driver, 'osIntents');
    });

    test('slugify is identifier-safe and stable', () {
      expect(
        IntentsCatalogBridge.slugify('Copy Across Devices'),
        'copy_across_devices',
      );
      expect(IntentsCatalogBridge.slugify('  Trim -- Me!  '), 'trim_me');
      expect(IntentsCatalogBridge.slugify('High Power'), 'high_power');
    });

    test('declared inputSchema rides verbatim', () {
      const bridge = IntentsCatalogBridge();
      final descriptors = bridge.project(const [
        SurfaceActionDescriptor(
          name: 'typed',
          inputSchema: {
            'type': 'object',
            'properties': {
              'text': {'type': 'string'},
            },
          },
        ),
      ]);
      expect(descriptors.single.inputSchema['properties'], isNotNull);
    });
  });
}
