import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:universal_automation_interface/universal_automation_interface.dart';
import 'package:universal_automation_semantics/universal_automation_semantics.dart';
import 'package:universal_driver_macos/universal_driver_macos.dart';

import '../capture/capture_request.dart';
import '../composition/desktop_os_factory.dart';
import '../mcp/http_footprint.dart';
import '../mcp/mcp_server.dart' as mcp;
import '../plan/checks.dart';
import '../plan/plan.dart';
import '../package_version.dart';
import '../runner/registry.dart';
import '../runner/runner.dart';

/// The composition root's driver registration (ADR 0004): the desktop
/// OS tier is linked here — the only place in the binary — so the
/// embeddable toolkit core stays native-import-free.
final _desktopFactories = {
  AutomationTransport.osAccessibility: desktopOsAccessibilityFactory,
};

/// Exit code: every executed step passed.
const exitOk = 0;

/// Exit code: an automation step failed (or the report says not-ok).
const exitFailure = 1;

/// Exit code: usage or input error.
const exitUsage = 2;

/// Exit code: `serve --http` stopped because physical footprint crossed
/// the cap. Same value as [exitFootprintCap].
const exitHttpFootprintCap = exitFootprintCap;

/// Runs the `universal-automation` CLI; returns the process exit code.
Future<int> runToolkitCli(List<String> arguments) async {
  late final int code;
  try {
    code = await _dispatch(arguments);
  } on UsageException catch (error) {
    stderr.writeln('usage: ${error.message}');
    code = exitUsage;
  } on SpecViolationException catch (error) {
    stderr.writeln(jsonEncode({'ok': false, 'violations': error.violations}));
    code = exitFailure;
  } on AutomationException catch (error) {
    stderr.writeln(
      jsonEncode({'ok': false, 'error': error.kind, 'message': error.message}),
    );
    code = exitFailure;
  }
  return code;
}

/// A CLI usage failure.
class UsageException implements Exception {
  /// Creates the exception.
  const UsageException(this.message);

  /// What to print.
  final String message;

  @override
  String toString() => message;
}

Uri? _parseCdp(String? value) {
  if (value == null) return null;
  final uri = Uri.tryParse(value);
  if (uri == null || !uri.hasScheme) {
    throw UsageException('--cdp must be an absolute URI (got $value)');
  }
  return uri;
}

Uri? _parseEndpoint(String? value, String flag) {
  if (value == null) return null;
  final uri = Uri.tryParse(value);
  if (uri == null || !uri.hasScheme) {
    throw UsageException('$flag must be an absolute URI (got $value)');
  }
  return uri;
}

/// The capture options a screenshot command asked for.
///
/// The same vocabulary the MCP tool takes, so both agent faces speak the
/// same words about a capture.
CaptureRequest _captureRequest(ArgResults command) {
  final maxPx = int.tryParse(command['max-px'] as String? ?? '');
  final quality = int.tryParse(command['quality'] as String? ?? '');
  try {
    return CaptureRequest.fromArguments({
      'maxPx': maxPx == null ? null : maxPx,
      'fullPage': command['full-page'] == true,
      'format': command['format'] as String?,
      'quality': quality == null ? null : quality,
    });
  } on FormatException catch (error) {
    throw UsageException(error.message);
  }
}

/// Captures the anchored application's main window (the MCP path's law,
/// measured 2026-11-26): on-screen first, then largest area, because a
/// palette or a tooltip is never the surface the caller means.
///
/// Refuses — never falls back to the display — when the app has no window:
/// a display frame passed off as the app is the defect this replaces.
Future<List<int>> _anchoredWindowBytes(
  MacosDriver macos, {
  required String path,
  int maxPx = 0,
}) async {
  final pid = macos.targetPid ?? 0;
  if (pid == 0) {
    throw const UsageException(
      'the app anchor did not resolve to one running pid — pass '
      '--app pid=<n>, or --window-id <id>',
    );
  }
  final known = await macos.windows(pid: pid, onScreenOnly: false);
  if (known.isEmpty) {
    throw UsageException(
      'the anchored app (pid $pid) has no window to capture — list them '
      'with --list-windows (then pass --window-id)',
    );
  }
  final visible = known.where((w) => w.onScreen != false).toList();
  final candidates = visible.isEmpty ? known : visible;
  double area(OsWindowRecord window) =>
      (window.bounds?.width ?? 0) * (window.bounds?.height ?? 0);
  var main = candidates.first;
  for (final window in candidates) {
    if (area(window) > area(main)) main = window;
  }
  return macos.windowScreenshot(main.windowId, maxPx: maxPx);
}

/// Captures with the requested options, translating a tier's refusal into
/// a usage error that names the route out.
Future<List<int>> _capture(
  CaptureRequest request,
  AutomationDriver driver,
) async {
  try {
    return await request.capture(driver);
  } on DriverUnsupportedException catch (error) {
    throw UsageException(error.message);
  } on SpecViolationException catch (error) {
    throw UsageException(error.violations.join('; '));
  }
}

/// The resolved serve face (ADR 0003): which transport ad-hoc calls
/// attach to by default, and the per-transport endpoint registry.
///
/// `--cdp`, `--webdriver`, and `--os` are no longer mutually exclusive:
/// every tier named is configured. Unspecified tiers fall back to the
/// environment (`UNIVERSAL_AUTOMATION_CDP`, `UNIVERSAL_AUTOMATION_WEBDRIVER`)
/// so MCP configs can add a browser without editing `args`. The default
/// transport is the desktop tier when `--os` is given (the plugin
/// default), else cdp when configured, else webdriver, else cdp.
typedef ServeTierConfig = (AutomationTransport, Map<AutomationTransport, Uri>);

/// The env value for [key], with the empty string reading as unset —
/// MCP configs ship empty env values as visible knobs.
String? _env(String key) {
  final value = Platform.environment[key];
  return value == null || value.isEmpty ? null : value;
}

ServeTierConfig _serveTierConfig(ArgResults options) {
  final cdp = _parseCdp(options['cdp'] as String?);
  final webdriver = _parseEndpoint(
    options['webdriver'] as String?,
    '--webdriver',
  );
  final vm = _parseVm(options['vm'] as String?);
  final os = options['os'] == true;
  final envCdp = _parseCdp(_env('UNIVERSAL_AUTOMATION_CDP'));
  final envWebdriver = _parseEndpoint(
    _env('UNIVERSAL_AUTOMATION_WEBDRIVER'),
    'UNIVERSAL_AUTOMATION_WEBDRIVER',
  );
  final envVm = _parseVm(_env('UNIVERSAL_AUTOMATION_VM'));
  final endpoints = <AutomationTransport, Uri>{
    if (envCdp != null) AutomationTransport.cdp: envCdp,
    if (envWebdriver != null) AutomationTransport.webdriver: envWebdriver,
    if (envVm != null) AutomationTransport.vmService: envVm,
    if (webdriver != null) AutomationTransport.webdriver: webdriver,
    if (cdp != null) AutomationTransport.cdp: cdp,
    if (vm != null) AutomationTransport.vmService: vm,
  };
  final defaultTransport = os
      ? AutomationTransport.osAccessibility
      : vm != null || envVm != null
      ? AutomationTransport.vmService
      : endpoints.containsKey(AutomationTransport.cdp)
      ? AutomationTransport.cdp
      : endpoints.containsKey(AutomationTransport.webdriver)
      ? AutomationTransport.webdriver
      : AutomationTransport.cdp;
  return (defaultTransport, endpoints);
}

Uri? _parseVm(String? value) {
  if (value == null) return null;
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !uri.hasScheme ||
      !(uri.scheme == 'http' ||
          uri.scheme == 'https' ||
          uri.scheme == 'ws' ||
          uri.scheme == 'wss')) {
    throw UsageException(
      '--vm must be an absolute VM service URI (http(s) or ws, got $value)',
    );
  }
  return uri;
}

Future<ResolvedSession> _attachAdHoc(
  ArgResults options, {
  ArgResults? command,
}) async {
  final (transport, endpoints) = _serveTierConfig(options);
  final registry = SessionRegistry(
    bindings: const {},
    factories: _desktopFactories,
  );
  final appSpec = options['app'] as String?;
  if (appSpec != null) {
    if (transport != AutomationTransport.osAccessibility) {
      throw const UsageException('--app anchors the OS tier (--os) only');
    }
    final eq = appSpec.indexOf('=');
    if (eq <= 0) {
      throw UsageException(
        '--app must be pid=<n> | bundle=<id> | name=<name> (got $appSpec)',
      );
    }
    final kind = appSpec.substring(0, eq);
    final value = appSpec.substring(eq + 1);
    return _DetachingSession(
      await registry.attachApp(
        transport,
        pid: kind == 'pid' ? int.tryParse(value) : null,
        bundleId: kind == 'bundle' ? value : null,
        name: kind == 'name' ? value : null,
      ),
      registry,
    );
  }
  final endpoint = endpoints[transport];
  if (endpoint == null) {
    if (transport == AutomationTransport.osAccessibility) {
      return _DetachingSession(
        await registry.attachFocused(transport),
        registry,
      );
    }
    throw const UsageException(
      'choose a transport: --cdp <http-base>, --webdriver <http-base>, '
      '--vm <vm-service-uri>, or --os (the desktop accessibility tier of '
      'this host); env UNIVERSAL_AUTOMATION_CDP / UNIVERSAL_AUTOMATION_VM '
      'also configure the browser and Flutter tiers',
    );
  }
  // The target selector rides the endpoint URI, so the choice reaches the
  // browser tier through every surface (CLI, MCP, plan) without a second
  // channel. It applies to the CDP tier only.
  final targetId = command?['target-id'] as String?;
  final targetUrl = command?['target-url'] as String?;
  final targetTitle = command?['target-title'] as String?;
  var resolved = endpoint;
  if (targetId != null || targetUrl != null || targetTitle != null) {
    if (transport != AutomationTransport.cdp) {
      throw const UsageException(
        '--target-id/--target-url/--target-title select a browser tab and '
        'need the CDP tier (--cdp)',
      );
    }
    resolved = endpoint.replace(
      fragment: Uri(
        queryParameters: {
          if (targetId != null) 'targetId': targetId,
          if (targetUrl != null) 'targetUrl': targetUrl,
          if (targetTitle != null) 'targetTitle': targetTitle,
        },
      ).query,
    );
  }
  return _DetachingSession(
    await registry.attachUri(resolved, transport),
    registry,
  );
}

final class _DetachingSession implements ResolvedSession {
  _DetachingSession(this._inner, this._registry);

  final ResolvedSession _inner;
  final SessionRegistry _registry;

  @override
  SessionBinding get binding => _inner.binding;

  @override
  AutomationDriver get driver => _inner.driver;

  @override
  Uri? get url => _inner.url;

  @override
  BehavioralDriver? asBehavioral() => _inner.asBehavioral();

  @override
  Future<void> detach() => _registry.detachAll();
}

String? _named(String? value, String field) {
  if (value == null) return null;
  if (value.isEmpty) throw UsageException('--$field must not be empty');
  return value;
}

Future<int> _dispatch(List<String> arguments) async {
  final parser = ArgParser(allowTrailingOptions: true)
    ..addFlag(
      'version',
      negatable: false,
      help: 'Print toolkit version and exit.',
    )
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage.')
    ..addOption('cdp', help: 'CDP HTTP base (e.g. http://127.0.0.1:9222).')
    ..addOption(
      'webdriver',
      help:
          'WebDriver (grid) HTTP base; combinable with --cdp/--os (ADR '
          '0003 tier registry). Env fallback: '
          'UNIVERSAL_AUTOMATION_WEBDRIVER.',
    )
    ..addOption(
      'vm',
      help:
          'Flutter/Dart VM service URI (http(s) or ws) — drives the '
          'instrumented tier: the app binds the MCP toolkit and this '
          'tier speaks its ext.mcp.toolkit.* extensions (semantic '
          'snapshot, ref actions, background screenshots). Env fallback: '
          'UNIVERSAL_AUTOMATION_VM.',
    )
    ..addFlag(
      'os',
      negatable: false,
      help: 'Drive the desktop accessibility tier of this host (macOS AX focused app / Linux AT-SPI / Windows UIA); endpoint-free.',
    )
    ..addOption(
      'app',
      help:
          'OS tier: anchor to one running application instead of the '
          'focused one — pid=<n> | bundle=<bundleId> | name=<name> '
          '(ADR 0064; observation and semantic verbs then work in '
          'background).',
    )
    ..addOption('timeout', help: 'Attach timeout seconds.', defaultsTo: '10')
    ..addFlag('pretty', negatable: false, help: 'Pretty-print JSON output.');
  parser.addCommand('observe')
    ..addOption('out', help: 'Write the snapshot JSON to a file too.')
    ..addOption(
      'view-subtree',
      help: 'SemanticView subtreeOf: a ref (s_N) or an identifier (ADR 0052).',
    )
    ..addOption('view-prefix', help: 'SemanticView identifierPrefix.')
    ..addOption(
      'view-fields',
      help: 'Comma-separated rendered fields among role,name,value,bounds.',
    )
    ..addOption(
      'at',
      help:
          'Ground this x,y point to the innermost node covering it '
          '(ADR 0053).',
    )
    ..addOption(
      'view-max',
      help: 'Cap on shown nodes; the render admits trimming.',
    );
  parser.addCommand('act')
    ..addOption('navigate', help: 'Navigate to this URL.')
    ..addOption('click-name', help: 'Click by accessible name.')
    ..addOption('click-css', help: 'Click by CSS selector.')
    ..addOption('click-role', help: 'Click by semantic role (with a name).')
    ..addOption(
      'click-at',
      help: 'Click at viewport coordinates: x,y (ADR 0053; CDP tier).',
    )
    ..addOption('move-to', help: 'Move the pointer to x,y without pressing.')
    ..addOption('drag', help: 'Drag from x1,y1 to x2,y2 (ADR 0053; CDP tier).')
    ..addOption(
      'button',
      help:
          'Pointer button for coordinate verbs: left (default), right, '
          'middle.',
    )
    ..addOption(
      'click-count',
      help: 'click-at repeats: 2 = double-click, 3 = triple.',
    )
    ..addMultiOption(
      'modifier',
      help:
          'Keyboard modifier chord for click-at/drag/key: '
          'shift/control/alt/meta (repeatable).',
    )
    ..addOption('type-text', help: 'Type this text (caret or --type-css).')
    ..addOption('type-css', help: 'CSS selector to focus before typing.')
    ..addFlag('submit', negatable: false, help: 'Press Enter after typing.')
    ..addOption(
      'set-value',
      help:
          'Set this value into the element (semantic write, ADR 0064; '
          'background-safe — prefer over --type-text).',
    )
    ..addOption('set-name', help: 'Accessible name for --set-value.')
    ..addOption('set-css', help: 'CSS selector for --set-value.')
    ..addOption('set-role', help: 'Semantic role for --set-value.')
    ..addOption(
      'element-action',
      help:
          'Perform this advertised element action (AXConfirm, …) on '
          'the element named by --set-name/--set-css/--set-role.',
    )
    ..addOption('key', help: 'Press this named key.')
    ..addOption('scroll', help: 'Scroll direction (down/up/left/right).')
    ..addOption('distance', help: 'Scroll distance in logical pixels.')
    ..addOption('evaluate', help: 'Evaluate this read-only expression.')
    ..addOption('invoke', help: 'Invoke this catalog action name.')
    ..addMultiOption('arg', help: 'k=v argument for invoke (repeatable).')
    ..addFlag(
      'return-state',
      negatable: false,
      help: 'Print the post-action state render (ADR 0052) with the result.',
    )
    ..addOption('profile', help: "'humanPrior' or a profile JSON file path.")
    ..addOption('seed', help: 'Deterministic synthesis seed.');
  parser.addCommand('verify')
    ..addMultiOption('exists', help: 'role=,name=,nameContains= (repeatable).')
    ..addMultiOption('absent', help: 'role=,name=,nameContains= (repeatable).')
    ..addMultiOption('value', help: 'locator + equals=/contains= (repeatable).')
    ..addOption('url-contains', help: 'The surface URL must contain this.');
  parser.addCommand('screenshot')
    ..addOption('out', mandatory: true, help: 'PNG destination path.')
    ..addFlag(
      'list-windows',
      negatable: false,
      help: 'List capturable windows (OS tier) instead of capturing.',
    )
    ..addOption(
      'window-id',
      help: 'Capture this window (OS tier) instead of the display.',
    )
    ..addOption(
      'max-px',
      help: 'Cap the long side in pixels (e.g. 1024; 0 = no cap).',
    )
    ..addFlag(
      'full-page',
      negatable: false,
      help: 'Capture the whole scrollable surface (a scrolling tier only).',
    )
    ..addOption(
      'format',
      help: 'Encoding: png (lossless, default) or jpeg.',
      allowed: ['png', 'jpeg'],
    )
    ..addOption('quality', help: 'JPEG quality 1..100 (jpeg only).')
    ..addOption(
      'target-id',
      help:
          'Attach to this CDP target id (a browser tab) instead of the first.',
    )
    ..addOption(
      'target-url',
      help: 'Attach to the CDP tab whose URL contains this.',
    )
    ..addOption(
      'target-title',
      help: 'Attach to the CDP tab whose title contains this.',
    );
  parser.addCommand('validate')
    ..addOption('plan', mandatory: true, help: 'Plan document path.');
  parser.addCommand('run')
    ..addOption('plan', mandatory: true, help: 'Plan document path.')
    ..addOption('scenario', help: 'Scenario to run (default: the only one).')
    ..addOption('out', help: 'Output directory (screenshots, receipts).')
    ..addMultiOption('set', help: 'handle=uri session override (repeatable).')
    ..addOption(
      'handles-dir',
      help: 'Directory of session-<name>-handle artifacts (endpoint URIs).',
    );
  parser.addCommand('actions');
  parser.addCommand('serve')
    ..addOption(
      'http',
      help:
          'Serve MCP over loopback HTTP (POST /mcp) on this port instead '
          'of stdio; the connector URL is http://127.0.0.1:<port>/mcp.',
    )
    ..addFlag(
      'install-http-agent',
      help:
          'Write a user LaunchAgent plist for `serve --os --http <port>` '
          'and exit. Does not load the agent. Requires a fixed --http port.',
    )
    ..addOption(
      'jobs-dir',
      help:
          'Directory for background job receipts (ADR 0064; default '
          '~/.uatk/jobs).',
    )
    ..addOption(
      'handles-dir',
      help:
          'Directory of handle artifacts (endpoint URIs) for '
          '--browser-handle (ADR 0003; e.g. oka-published sessions).',
    )
    ..addOption(
      'browser-handle',
      help:
          'Handle name backing the browser tier when no --cdp endpoint '
          'is configured — the artifact <handles-dir>/<name> holds an '
          'absolute URI (e.g. a moli serve CDP endpoint).',
    )
    ..addMultiOption(
      'set',
      help: 'handle=uri session override for plans (repeatable).',
    );

  if (arguments.isEmpty ||
      arguments.contains('--help') ||
      arguments.contains('-h')) {
    stderr.writeln(parser.usage);
    return exitOk;
  }
  ArgResults options;
  try {
    options = parser.parse(arguments);
  } on ArgParserException catch (error) {
    throw UsageException(error.message);
  }
  if (options['version'] == true) {
    stdout.writeln(toolkitPackageVersion);
    return exitOk;
  }
  final command = options.command;
  if (command == null) {
    throw const UsageException(
      'a command is required (observe, act, '
      'verify, screenshot, validate, run, serve)',
    );
  }
  final pretty = options['pretty'] == true;
  final output = (Object? payload) {
    final json = pretty
        ? const JsonEncoder.withIndent('  ').convert(payload)
        : jsonEncode(payload);
    stdout.writeln(json);
  };

  switch (command.name) {
    case 'serve':
      final (defaultTransport, endpoints) = _serveTierConfig(options);
      final httpPort = command['http'] as String?;
      final jobsDir = command['jobs-dir'] as String?;
      final handlesDir = command['handles-dir'] as String?;
      final browserHandle = command['browser-handle'] as String?;
      if (browserHandle != null && browserHandle.isEmpty) {
        throw const UsageException('--browser-handle must not be empty');
      }
      if (browserHandle != null && handlesDir == null) {
        throw const UsageException(
          '--browser-handle needs --handles-dir (the artifact '
          '<handles-dir>/<browser-handle> holds the endpoint URI)',
        );
      }
      final overrides = {
        for (final entry in command['set'] as List<String>)
          if (entry.contains('=')) entry.split('=')[0]: entry.split('=')[1],
      };
      if (command['install-http-agent'] == true && httpPort == null) {
        throw const UsageException(
          '--install-http-agent needs a fixed --http port',
        );
      }
      if (httpPort != null) {
        final port = int.tryParse(httpPort);
        if (port == null || port < 0 || port > 65535) {
          throw UsageException('--http must be a TCP port (got $httpPort)');
        }
        if (command['install-http-agent'] == true) {
          if (port == 0) {
            throw const UsageException(
              '--install-http-agent needs a fixed --http port',
            );
          }
          final plist = writeHttpLaunchAgent(port: port);
          stderr.writeln(
            jsonEncode({
              'ok': true,
              'plist': plist.path,
              'loaded': false,
              'launchctl': 'launchctl load ${plist.path}',
            }),
          );
          return exitOk;
        }
        final httpServer = await mcp.startMcpHttp(
          port: port,
          endpoints: endpoints,
          defaultTransport: defaultTransport,
          overrides: overrides,
          factories: _desktopFactories,
          jobsDirectory: jobsDir,
          handlesDirectory: handlesDir,
          browserHandle: browserHandle,
        );
        stderr.writeln(
          jsonEncode({
            'ok': true,
            'transport': 'http',
            'url': 'http://127.0.0.1:${httpServer.port}/mcp',
          }),
        );
        // Serve until the client terminates the process, or until the
        // physical footprint crosses the cap and a fresh process should
        // take the port.
        try {
          await watchHttpFootprint(
            capBytes: httpFootprintCapBytes(),
            readFootprintBytes: physicalFootprintBytes,
          );
        } on FootprintCapExceeded catch (error) {
          stderr.writeln(
            jsonEncode({
              'reason': 'footprint_cap',
              'footprintBytes': error.footprintBytes,
              'capBytes': error.capBytes,
            }),
          );
          await httpServer.close(force: true);
          return exitHttpFootprintCap;
        }
      }
      await mcp.serveMcpStdio(
        endpoints: endpoints,
        defaultTransport: defaultTransport,
        overrides: overrides,
        factories: _desktopFactories,
        jobsDirectory: jobsDir,
        handlesDirectory: handlesDir,
        browserHandle: browserHandle,
      );
      return exitOk;
    case 'validate':
      final plan = await AutomationPlan.load(command['plan'] as String);
      output({
        'ok': true,
        'scenarios': plan.scenarios.keys.toList(),
        'sessions': plan.sessions.keys.toList(),
      });
      return exitOk;
    case 'run':
      final plan = await AutomationPlan.load(command['plan'] as String);
      final overrides = {
        for (final entry in command['set'] as List<String>)
          if (entry.contains('=')) entry.split('=')[0]: entry.split('=')[1],
      };
      final report =
          await PlanRunner(
            attachTimeout: Duration(
              seconds: int.tryParse(options['timeout'] as String) ?? 10,
            ),
            factories: _desktopFactories,
            handleBaseDirectory: command['handles-dir'] as String?,
          ).run(
            plan,
            scenarioName: command['scenario'] as String?,
            sessionOverrides: overrides,
            outDir: command['out'] as String?,
          );
      output(report.toJson());
      return report.ok ? exitOk : exitFailure;
    case 'observe':
      final session = await _attachAdHoc(options);
      try {
        final snapshot = await session.driver.snapshot();
        final view = _viewFromArgs(command);
        final atRaw = command['at'] as String?;
        (double, double)? at;
        if (atRaw != null) {
          at = (_coordPart(atRaw, 0, '--at'), _coordPart(atRaw, 1, '--at'));
        }
        final out = command['out'] as String?;
        if (out != null) {
          final file = File(out);
          await file.parent.create(recursive: true);
          await file.writeAsString(jsonEncode(snapshot.toJson()));
        }
        if (view != null || at != null) {
          // A view asked: the rendered observation + ref index (the
          // raw tree rides `--out` when given). A grounding point
          // resolves against the same full walk.
          final observation = Observation.of(
            snapshot,
            view ?? const SemanticView(),
          );
          output({
            'observation': observation.toJson(),
            if (at case (final x, final y))
              'at': {
                'ref': observation.nodeAt(x, y).ref,
                'role': observation.nodeAt(x, y).node.role,
                if (observation.nodeAt(x, y).node.name != null)
                  'name': observation.nodeAt(x, y).node.name,
                'x': x,
                'y': y,
              },
          });
        } else {
          output(snapshot.toJson());
        }
        return exitOk;
      } finally {
        await session.detach();
      }
    case 'actions':
      final session = await _attachAdHoc(options);
      try {
        // AutomationActionCatalog is not an AutomationDriver subtype, so
        // an is-check cannot promote: cast explicitly.
        final driver = session.driver;
        final catalog = driver is AutomationActionCatalog
            ? driver as AutomationActionCatalog
            : throw const DriverUnsupportedException(
                'this driver does not advertise a surface-action catalog',
              );
        output({
          'actions': [
            for (final action in await catalog.actions()) action.toJson(),
          ],
        });
        return exitOk;
      } finally {
        await session.detach();
      }
    case 'screenshot':
      final session = await _attachAdHoc(options, command: command);
      try {
        final request = _captureRequest(command);
        final driver = session.driver;
        // An is-check cannot promote through the ResolvedSession seam:
        // cast explicitly (the catalog gotcha).
        final macos = driver is MacosDriver ? driver : null;
        final listWindows = command['list-windows'] == true;
        final windowId = command['window-id'] as String?;
        final maxPx = int.tryParse(command['max-px'] as String? ?? '') ?? 0;
        if (listWindows || windowId != null) {
          // Window discovery and window capture are the native tier's
          // surface; plain display capture is not.
          if (macos == null) {
            throw const UsageException(
              'window capture needs the OS tier (--os)',
            );
          }
        }
        if (listWindows) {
          final windows = await macos!.windows();
          output([
            for (final window in windows)
              {
                'windowId': window.windowId,
                'pid': window.pid,
                'name': window.name,
              },
          ]);
          return exitOk;
        }
        final bytes = windowId != null
            ? await macos!.windowScreenshot(int.parse(windowId), maxPx: maxPx)
            : macos != null && options['app'] != null
            // The anchored surface (the MCP path's law, measured
            // 2026-11-26): `--app` names an app, so the capture must be
            // THAT app's window. Without this the flag was silently
            // dropped here and the display grab answered — a picture of
            // whatever was frontmost, which is how a cline browser
            // showed up for `--app pid=<last_answer>`.
            ? await _anchoredWindowBytes(
                macos,
                path: command['out'] as String,
                maxPx: maxPx,
              )
            : await _capture(request, driver);
        final file = File(command['out'] as String);
        await file.parent.create(recursive: true);
        await file.writeAsBytes(bytes, flush: true);
        final captureFacts = driver is CaptureProvenance
            ? (driver as CaptureProvenance).lastCaptureFacts
            : null;
        output({
          'ok': true,
          'path': file.path,
          'bytes': bytes.length,
          if (captureFacts != null && captureFacts.isNotEmpty)
            'captureFacts': captureFacts,
        });
        return exitOk;
      } finally {
        await session.detach();
      }
    case 'verify':
      final checks = _checksFromArgs(
        exists: command['exists'] as List<String>,
        absent: command['absent'] as List<String>,
        values: command['value'] as List<String>,
        urlContains: command['url-contains'] as String?,
      );
      if (checks.isEmpty) {
        throw const UsageException('verify needs at least one check');
      }
      final session = await _attachAdHoc(options);
      try {
        final snapshot = await session.driver.snapshot();
        final failures = [
          for (final check in checks)
            if (check.evaluate(snapshot, url: session.url) case final reason?)
              reason,
        ];
        output({
          'ok': failures.isEmpty,
          if (failures.isNotEmpty) 'failures': failures,
        });
        return failures.isEmpty ? exitOk : exitFailure;
      } finally {
        await session.detach();
      }
    case 'act':
      final action = _actionFromArgs(command);
      final wantState = command['return-state'] == true;
      final session = await _attachAdHoc(options);
      try {
        Future<Map<String, Object?>> statePayload() async => wantState
            ? {
                // The act loop's closing read (ADR 0052): post-action
                // state through the default view.
                'state': Observation.of(
                  await session.driver.snapshot(),
                  const SemanticView(maxNodes: 200),
                ).render(),
              }
            : const {};
        final profileName = command['profile'] as String?;
        if (profileName == null) {
          await session.driver.perform(action);
          // An `invoke` answers: carry the app's result rather than only the
          // fact that a call was dispatched (the CLI lane, same law as MCP).
          Map<String, Object?>? invoked;
          if (action is InvokeAction && session.driver is ToolResultSource) {
            invoked = (session.driver as ToolResultSource).lastToolResult;
          }
          output({
            'ok': true,
            ...await statePayload(),
            if (invoked != null && invoked.isNotEmpty) 'result': invoked,
          });
          return exitOk;
        }
        final behavioral = session.asBehavioral();
        if (behavioral == null) {
          throw const DriverUnsupportedException(
            'this transport cannot honor behavior profiles',
          );
        }
        final profile = profileName == 'humanPrior'
            ? BehaviorProfile.humanPrior(
                int.tryParse(command['seed'] as String? ?? '') ??
                    DateTime.now().microsecondsSinceEpoch,
              )
            : BehaviorProfile.fromJson(
                (jsonDecode(File(profileName).readAsStringSync())
                        as Map<Object?, Object?>)
                    .map((key, value) => MapEntry('$key', value)),
              );
        final outcome = await behavioral.performWith(
          action,
          profile,
          seed: int.tryParse(command['seed'] as String? ?? ''),
        );
        output({
          'ok': true,
          'behavior': outcome.toJson(),
          ...await statePayload(),
        });
        return exitOk;
      } finally {
        await session.detach();
      }
    default:
      throw UsageException('unknown command ${command.name}');
  }
}

/// The `--view-*` flags as a [SemanticView]; `null` when none given.
SemanticView? _viewFromArgs(ArgResults command) {
  final subtree = command['view-subtree'] as String?;
  final prefix = command['view-prefix'] as String?;
  final fieldsRaw = command['view-fields'] as String?;
  final maxRaw = command['view-max'] as String?;
  if (subtree == null &&
      prefix == null &&
      fieldsRaw == null &&
      maxRaw == null) {
    return null;
  }
  final max = maxRaw == null ? null : int.tryParse(maxRaw);
  if (maxRaw != null && max == null) {
    throw UsageException('--view-max must be an integer (got $maxRaw)');
  }
  return SemanticView(
    subtreeOf: subtree,
    identifierPrefix: prefix,
    fields: fieldsRaw == null
        ? SemanticView.defaultFields
        : {
            for (final name in fieldsRaw.split(','))
              SemanticField.parse(name.trim()),
          },
    maxNodes: max,
  );
}

double _coordPart(String spec, int index, String flag) {
  final parts = spec.split(',');
  if (parts.length <= index) {
    throw UsageException('$flag needs comma-separated coordinates (got $spec)');
  }
  final value = double.tryParse(parts[index].trim());
  if (value == null) {
    throw UsageException('$flag coordinates must be numbers (got $spec)');
  }
  return value;
}

String _buttonOption(ArgResults command) {
  final button = command['button'] as String?;
  if (button == null) return 'left';
  if (const {'left', 'right', 'middle'}.contains(button) == false) {
    throw UsageException(
      '--button must be left, right, or middle (got $button)',
    );
  }
  return button;
}

/// The chord modifier list for coordinate/key verbs; unknown names
/// fail closed here (usage error) before any transport sees them.
List<String> _modifierOption(ArgResults command) {
  final raw = command['modifier'] as List<Object?>? ?? const [];
  try {
    return parseModifiers(raw);
  } on FormatException catch (error) {
    throw UsageException(error.message);
  }
}

AutomationAction _actionFromArgs(ArgResults command) {
  final navigate = command['navigate'] as String?;
  if (navigate != null) {
    final uri = Uri.tryParse(navigate);
    if (uri == null || !uri.hasScheme) {
      throw UsageException('--navigate must be an absolute URI');
    }
    return NavigateAction(uri);
  }
  final clickName = _named(command['click-name'] as String?, 'click-name');
  final clickCss = command['click-css'] as String?;
  final clickRole = command['click-role'] as String?;
  if (clickName != null || clickCss != null || clickRole != null) {
    return ClickAction(css: clickCss, role: clickRole, name: clickName);
  }
  final modifiers = _modifierOption(command);
  final clickAt = command['click-at'] as String?;
  if (clickAt != null) {
    return ClickAtAction(
      _coordPart(clickAt, 0, '--click-at'),
      _coordPart(clickAt, 1, '--click-at'),
      button: _buttonOption(command),
      clickCount: int.tryParse(command['click-count'] as String? ?? '') ?? 1,
      modifiers: modifiers,
    );
  }
  final moveTo = command['move-to'] as String?;
  if (moveTo != null) {
    return MoveAction(
      _coordPart(moveTo, 0, '--move-to'),
      _coordPart(moveTo, 1, '--move-to'),
    );
  }
  final drag = command['drag'] as String?;
  if (drag != null) {
    final parts = drag.split(',');
    if (parts.length != 4) {
      throw const UsageException('--drag needs x1,y1,x2,y2');
    }
    return DragAction(
      _coordPart(drag, 0, '--drag'),
      _coordPart(drag, 1, '--drag'),
      _coordPart(drag, 2, '--drag'),
      _coordPart(drag, 3, '--drag'),
      button: _buttonOption(command),
      modifiers: modifiers,
    );
  }
  final typeText = command['type-text'] as String?;
  if (typeText != null) {
    return TypeAction(
      typeText,
      css: command['type-css'] as String?,
      submit: command['submit'] == true,
    );
  }
  final setValue = command['set-value'] as String?;
  if (setValue != null) {
    final name = command['set-name'] as String?;
    final css = command['set-css'] as String?;
    final role = command['set-role'] as String?;
    if (name == null && css == null && role == null) {
      throw const UsageException(
        '--set-value needs a locator: --set-name, --set-css, or --set-role',
      );
    }
    return SetValueAction(setValue, css: css, role: role, name: name);
  }
  final elementAction = command['element-action'] as String?;
  if (elementAction != null) {
    final name = command['set-name'] as String?;
    final css = command['set-css'] as String?;
    final role = command['set-role'] as String?;
    if (name == null && css == null && role == null) {
      throw const UsageException(
        '--element-action needs a locator: --set-name, --set-css, or '
        '--set-role',
      );
    }
    return ElementAction(elementAction, css: css, role: role, name: name);
  }
  final key = command['key'] as String?;
  if (key != null) {
    return KeyPressAction(key, modifiers: _modifierOption(command));
  }
  final scroll = command['scroll'] as String?;
  if (scroll != null) {
    return ScrollAction(
      direction: scroll,
      distance: double.tryParse(command['distance'] as String? ?? ''),
    );
  }
  final evaluate = command['evaluate'] as String?;
  if (evaluate != null) return EvaluateAction(evaluate);
  final invoke = command['invoke'] as String?;
  if (invoke != null) {
    return InvokeAction(
      invoke,
      args: {
        for (final pair in command['arg'] as List<String>)
          if (pair.contains('=')) pair.split('=')[0]: pair.split('=')[1],
      },
    );
  }
  throw const UsageException(
    'act needs one of --navigate, --click-name, --click-css, --click-role, '
    '--click-at, --move-to, --drag, --type-text, --set-value, '
    '--element-action, --key, --scroll, --evaluate, --invoke',
  );
}

List<VerifyCheck> _checksFromArgs({
  required List<String> exists,
  required List<String> absent,
  required List<String> values,
  required String? urlContains,
}) {
  CheckLocator locator(String spec) {
    final parts = {
      for (final pair in spec.split(','))
        if (pair.contains('=')) pair.split('=')[0]: pair.split('=')[1],
    };
    return CheckLocator(
      role: parts['role'],
      name: parts['name'],
      nameContains: parts['nameContains'],
    );
  }

  return [
    for (final spec in exists) ExistsCheck(locator: locator(spec)),
    for (final spec in absent) AbsentCheck(locator: locator(spec)),
    for (final spec in values)
      () {
        final parts = {
          for (final pair in spec.split(','))
            if (pair.contains('=')) pair.split('=')[0]: pair.split('=')[1],
        };
        final locatorSpec = [
          if (parts.containsKey('role')) 'role=${parts['role']}',
          if (parts.containsKey('name')) 'name=${parts['name']}',
          if (parts.containsKey('nameContains'))
            'nameContains=${parts['nameContains']}',
        ].join(',');
        return ValueCheck(
          locator: locator(locatorSpec),
          equals: parts['equals'],
          contains: parts['contains'],
        );
      }(),
    if (urlContains != null) UrlContainsCheck(urlContains),
  ];
}
