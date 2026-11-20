import 'dart:async';
import 'dart:io';

import 'package:universal_automation_interface/universal_automation_interface.dart';

import 'webdriver_client.dart';

/// Spawns and supervises `safaridriver`, macOS's bundled WebDriver
/// implementation for Safari (and WebKit views).
///
/// One-time setup: run `safaridriver --enable` as the target user. The
/// endpoint is an [owned] process — stop it on teardown; attaching to a
/// user-started safaridriver instead makes it [borrowed] and this class
/// is not the right tool (hand the URI to [WebDriverClient] directly).
class SafariDriverEndpoint {
  SafariDriverEndpoint._(this._process, this.client);

  final Process _process;
  bool _stopped = false;

  /// The WebDriver client bound to the spawned driver.
  final WebDriverClient client;

  /// Spawns `safaridriver -p <port>` and waits for `/status`.
  static Future<SafariDriverEndpoint> spawn({
    int port = 7051,
    String binary = 'safaridriver',
    Duration timeout = const Duration(seconds: 15),
  }) => _spawnOne(port, binary, timeout);

  /// Spawns on the first port from [ports] that answers — serve-side
  /// convenience for machines where the default port is already taken.
  ///
  /// Each attempt gets one process; a process that exits early (port in
  /// use) moves the scan to the next port instead of failing the serve.
  static Future<SafariDriverEndpoint> spawnOnAnyPort({
    List<int> ports = const [7051, 7052, 7053, 7054],
    String binary = 'safaridriver',
    Duration timeout = const Duration(seconds: 15),
  }) {
    assert(ports.isNotEmpty, 'ports must not be empty');
    return _scanPorts(ports, binary, timeout);
  }

  static Future<SafariDriverEndpoint> _scanPorts(
    List<int> ports,
    String binary,
    Duration timeout,
  ) async {
    Object? last;
    for (final port in ports) {
      try {
        return await _spawnOne(port, binary, timeout);
      } on Object catch (error) {
        last = error;
      }
    }
    throw EndpointUnreachableException(
      'safaridriver did not accept any of the ports $ports',
      details: {'ports': ports, 'lastError': '$last'},
    );
  }

  static Future<SafariDriverEndpoint> _spawnOne(
    int port,
    String binary,
    Duration timeout,
  ) async {
    if (!Platform.isMacOS) {
      throw const DriverUnsupportedException(
        'safaridriver only exists on macOS',
      );
    }
    final process = await Process.start(binary, ['-p', '$port']);
    final serverUri = Uri.parse('http://127.0.0.1:$port');
    final client = WebDriverClient(serverUri);
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final exitCheck = process.exitCode.then<bool>((code) => code != 0);
      if (await Future.any([exitCheck, Future<bool>.value(false)])) {
        throw const EndpointUnreachableException('safaridriver exited early');
      }
      try {
        await client.status();
        return SafariDriverEndpoint._(process, client);
      } on Object catch (error) {
        if (DateTime.now().isAfter(deadline)) {
          process.kill();
          throw EndpointUnreachableException(
            'safaridriver did not answer /status on port $port: $error',
            details: {'port': port},
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  /// Stops the driver process. Idempotent.
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await client.deleteSession();
    _process.kill();
  }
}
