import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:universal_automation_toolkit/src/cli/toolkit_cli.dart';
import 'package:universal_automation_toolkit/src/mcp/http_footprint.dart';

void main() {
  test('cap parses megabytes, and 0 disables', () {
    expect(httpFootprintCapBytes({}), defaultHttpFootprintCapBytes);
    expect(httpFootprintCapBytes({'UA_HTTP_FOOTPRINT_CAP_MB': '0'}), 0);
    expect(
      httpFootprintCapBytes({'UA_HTTP_FOOTPRINT_CAP_MB': '32'}),
      32 * 1024 * 1024,
    );
    expect(
      httpFootprintCapBytes({'UA_HTTP_FOOTPRINT_CAP_MB': 'nope'}),
      defaultHttpFootprintCapBytes,
    );
  });

  test('one over-cap sample ends the watch', () async {
    final samples = <int>[40, 150];
    var index = 0;
    await expectLater(
      watchHttpFootprint(
        capBytes: 100,
        readFootprintBytes: () => samples[index++],
        wait: (_) async {},
      ),
      throwsA(
        isA<FootprintCapExceeded>()
            .having((error) => error.footprintBytes, 'footprint', 150)
            .having((error) => error.capBytes, 'cap', 100),
      ),
    );
  });

  test('a disabled cap does not read the footprint', () async {
    var finished = false;
    final pending = watchHttpFootprint(
      capBytes: 0,
      readFootprintBytes: () => throw StateError('read'),
      wait: (_) async {},
    );
    unawaited(pending.then((_) => finished = true));
    await Future<void>.delayed(Duration.zero);
    expect(finished, isFalse);
  });

  test('launch agent plist is written and not loaded', () async {
    final dir = await Directory.systemTemp.createTemp('ua-http-agent-');
    addTearDown(() => dir.delete(recursive: true));
    final file = writeHttpLaunchAgent(
      port: 8199,
      executable: '/usr/bin/universal-automation',
      directory: dir,
    );
    final text = file.readAsStringSync();
    expect(text, contains('<key>KeepAlive</key><true/>'));
    expect(text, contains('<key>ThrottleInterval</key><integer>10</integer>'));
    expect(text, contains('<string>/usr/bin/universal-automation</string>'));
    expect(text, contains('<string>--os</string>'));
    expect(text, contains('<string>--http</string>'));
    expect(text, contains('<string>8199</string>'));
    expect(text, isNot(contains('launchctl')));
  });

  test('CLI install flag writes the plist and returns', () async {
    final dir = await Directory.systemTemp.createTemp('ua-http-agent-cli-');
    addTearDown(() async {
      debugHttpAgentDirectory = null;
      await dir.delete(recursive: true);
    });
    debugHttpAgentDirectory = dir;
    final code = await runToolkitCli([
      'serve',
      '--install-http-agent',
      '--http',
      '8199',
    ]);
    expect(code, exitOk);
    final written = dir.listSync().whereType<File>().toList();
    expect(written, hasLength(1));
    expect(written.single.readAsStringSync(), contains('8199'));
  });

  test('CLI install flag without a port is usage', () async {
    expect(
      await runToolkitCli(['serve', '--install-http-agent']),
      exitUsage,
    );
  });

  test('macOS physical footprint is a live positive byte count', () {
    final bytes = physicalFootprintBytes();
    expect(bytes, greaterThan(0));
    expect(bytes, lessThan(64 * 1024 * 1024 * 1024));
  }, skip: !Platform.isMacOS);
}

