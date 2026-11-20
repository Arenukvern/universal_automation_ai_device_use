import 'dart:convert';

import 'package:test/test.dart';
import 'package:universal_automation_conformance/universal_automation_conformance.dart';
import 'package:universal_automation_interface/universal_automation_interface.dart';
import 'package:universal_browser_webdriver/testing.dart';
import 'package:universal_browser_webdriver/universal_browser_webdriver.dart';

void main() {
  late FakeWebDriverServer server;
  late WebDriverClient client;

  setUp(() async {
    server = FakeWebDriverServer();
    final base = await server.start();
    client = WebDriverClient(base);
  });

  tearDown(() async {
    await client.deleteSession();
    await server.stop();
  });

  group('WebDriverClient', () {
    test('status works without a session', () async {
      final status = await client.status();
      expect(status['ready'], isTrue);
    });

    test('newSession stores the session id', () async {
      final id = await client.newSession(
        capabilities: {'browserName': 'safari'},
      );
      expect(id, startsWith('session-'));
      expect(client.sessionId, id);
      expect(server.sessions, hasLength(1));
    });

    test('navigate updates the remote url', () async {
      await client.newSession();
      await client.navigate(Uri.parse('https://example.test/page'));
      expect(server.currentUrl, 'https://example.test/page');
      expect(await client.currentUrl(), Uri.parse('https://example.test/page'));
      expect(await client.title(), 'Fake page');
    });

    test('find, click, and type flow', () async {
      await client.newSession();
      final element = await client.findElementByCss('#submit');
      expect(element.id, 'elem-1');
      await client.elementClick(element);
      await client.sendKeys(element, 'hello');
      expect(server.clicks, ['elem-1']);
      expect(server.typedTexts, ['hello']);
      expect(await client.elementText(element), 'fake element text');
    });

    test('key actions reach the remote end', () async {
      await client.newSession();
      await client.keyPress('');
      expect(server.keyPresses, ['']);
    });

    test('screenshot decodes', () async {
      await client.newSession();
      final bytes = await client.screenshot();
      expect(base64Encode(bytes), server.screenshotBase64);
    });

    test('error envelopes map to family exceptions', () async {
      await client.newSession();
      server.failNext = (
        error: 'no such element',
        message: '#missing',
        status: 404,
      );
      await expectLater(
        client.findElementByCss('#missing'),
        throwsA(
          isA<ElementNotFoundException>()
              .having((error) => error.locator, 'locator', 'unspecified')
              .having(
                (error) => error.locatorValue,
                'locatorValue',
                '#missing',
              ),
        ),
      );
    });

    test('deleteSession is idempotent', () async {
      await client.newSession();
      await client.deleteSession();
      await client.deleteSession();
      expect(client.sessionId, isNull);
    });

    test('KeyPressAction presses the W3C wire key', () async {
      final base = client.serverUri;
      final sessionClient = WebDriverClient(base);
      await sessionClient.newSession();
      final driver = WebDriverDriver(sessionClient);
      addTearDown(sessionClient.deleteSession);
      await driver.perform(const KeyPressAction('Enter'));
      expect(server.keyPresses, ['\uE007']);
      await expectLater(
        driver.perform(const KeyPressAction('F5')),
        throwsA(isA<DriverUnsupportedException>()),
      );
    });
  });

  group('WebDriverDriver capture', () {
    late WebDriverDriver driver;

    setUp(() async {
      final sessionClient = WebDriverClient(client.serverUri);
      await sessionClient.newSession();
      driver = WebDriverDriver(sessionClient);
      addTearDown(sessionClient.deleteSession);
    });

    test('the plain viewport PNG is served', () async {
      final bytes = await driver.capture(const CaptureOptions());
      expect(base64Encode(bytes), fakePngBase64);
    });

    test('a full-page capture refuses with the route out', () async {
      await expectLater(
        driver.capture(const CaptureOptions(fullPage: true)),
        throwsA(
          isA<DriverUnsupportedException>()
              .having(
                (error) => error.message,
                'message',
                contains('no full-page screenshot'),
              )
              .having(
                (error) => error.details['remedy'],
                'remedy',
                contains('--cdp'),
              ),
        ),
      );
    });

    test('a size cap refuses with the route out', () async {
      await expectLater(
        driver.capture(const CaptureOptions(maxPx: 800)),
        throwsA(
          isA<DriverUnsupportedException>()
              .having(
                (error) => error.message,
                'message',
                contains('cannot resize'),
              )
              .having(
                (error) => error.details['remedy'],
                'remedy',
                contains('--cdp'),
              ),
        ),
      );
    });

    test('a jpeg capture refuses with the route out', () async {
      await expectLater(
        driver.capture(
          const CaptureOptions(format: CaptureFormat.jpeg, quality: 80),
        ),
        throwsA(
          isA<DriverUnsupportedException>()
              .having(
                (error) => error.message,
                'message',
                contains('returns PNG only'),
              )
              .having(
                (error) => error.details['remedy'],
                'remedy',
                contains('--cdp'),
              ),
        ),
      );
    });

    test(
      'an invalid option set is rejected before anything is captured',
      () async {
        await expectLater(
          driver.capture(const CaptureOptions(quality: 80)),
          throwsA(isA<SpecViolationException>()),
        );
      },
    );
  });

  group('WebDriverDriver semantic scrape (ADR 0009)', () {
    late WebDriverDriver driver;
    late WebDriverClient sessionClient;

    setUp(() async {
      sessionClient = WebDriverClient(client.serverUri);
      await sessionClient.newSession();
      driver = WebDriverDriver(sessionClient);
      addTearDown(sessionClient.deleteSession);
    });

    test('capabilities declare the scrape-based tree and evaluate', () {
      expect(driver.capabilities.a11yTree, isTrue);
      expect(driver.capabilities.evaluate, isTrue);
    });

    test('snapshot parses the scrape into the family node model', () async {
      final snapshot = await driver.snapshot();
      expect(snapshot.roots, hasLength(1));
      expect(snapshot.roots.first.role, 'main');
      final link = snapshot.roots.first.byRole('link', name: 'More information');
      expect(link, isNotNull);
      expect(link!.bounds, isNotNull);
      expect(link.attributes['href'], 'https://fake.test/more');
      expect(driver.lastUrl, Uri.parse('https://fake.test/page'));
      expect(snapshot.revision, 0);
    });

    test('a changed URL bumps the revision (the navigation contract)',
        () async {
      await driver.snapshot();
      final before = driver.lastUrl;
      server.scrapeResult = {
        ...server.scrapeResult,
        'url': 'https://fake.test/next',
      };
      final snapshot = await driver.snapshot();
      expect(snapshot.revision, 1);
      expect(before, Uri.parse('https://fake.test/page'));
      expect(driver.lastUrl, Uri.parse('https://fake.test/next'));
    });

    test('EvaluateAction wraps bare expressions, passes statements', () async {
      await driver.perform(const EvaluateAction('1 + 1'));
      expect(server.executedScripts.last, 'return (1 + 1)');
      await driver.perform(const EvaluateAction('return 2 + 2;'));
      expect(server.executedScripts.last, 'return 2 + 2;');
    });

    test('ScrollAction lowers to an in-page scrollBy with direction args',
        () async {
      await driver.perform(const ScrollAction(direction: 'up', distance: 300));
      expect(server.executedScripts.last, contains('window.scrollBy'));
      expect(server.executeArgs.last, ['up', 300.0]);
    });

    test('NavigateAction waits for load state before reporting', () async {
      await driver.perform(
        NavigateAction(Uri.parse('https://fake.test/after')),
      );
      expect(server.currentUrl, 'https://fake.test/after');
      expect(
        server.executedScripts,
        contains(contains('document.readyState')),
      );
      expect(driver.lastUrl, Uri.parse('https://fake.test/after'));
    });

    test('role/name click resolves through the shared mapping', () async {
      server.executeAnswers['__uatkResolve'] = true;
      await driver.perform(
        const ClickAction(role: 'link', name: 'More information'),
      );
      expect(server.clicks, [server.dataRefElementId]);
      expect(
        server.executedScripts.firstWhere((s) => s.contains('__uatkResolve')),
        contains('__uatkSem'),
      );
    });

    test('an unmatched role/name locator refuses with the locator named',
        () async {
      await expectLater(
        driver.perform(const ClickAction(role: 'link', name: 'Nope')),
        throwsA(
          isA<ElementNotFoundException>().having(
            (error) => error.locator,
            'locator',
            contains('role: link'),
          ),
        ),
      );
    });

    test('select set-value dispatches the change event in-page', () async {
      server.elements['#choice'] = 'elem-select';
      server.executeAnswers['arguments[0].tagName'] = 'SELECT';
      server.executeAnswers['dispatchEvent'] = true;
      await driver.perform(
        const SetValueAction('Option A', css: '#choice'),
      );
      expect(
        server.executedScripts.where((s) => s.contains('dispatchEvent')),
        hasLength(1),
      );
      expect(server.typedTexts, isEmpty);
    });
  });

  group('Safari endpoint error mapping', () {
    test('the remote-automation gate names the one-time remedy', () async {
      await client.newSession();
      server.failNext = (
        error: 'session not created',
        message: 'Could not create a session: You must enable '
            "'Allow remote automation' in the Developer section of Safari "
            'Settings to control Safari via WebDriver.',
        status: 500,
      );
      final failing = WebDriverClient(client.serverUri);
      await expectLater(
        failing.newSession(),
        throwsA(
          isA<EndpointUnreachableException>()
              .having(
                (error) => error.details['remedy'],
                'remedy',
                contains('sudo safaridriver --enable'),
              ),
        ),
      );
    });
  });

  automationDriverConformanceTests(
    'WebDriverDriver over FakeWebDriverServer',
    createDriver: () async {
      final base = client.serverUri;
      final sessionClient = WebDriverClient(base);
      await sessionClient.newSession();
      return WebDriverDriver(sessionClient);
    },
  );
}
