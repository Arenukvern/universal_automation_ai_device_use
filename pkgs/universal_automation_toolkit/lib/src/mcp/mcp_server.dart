import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:universal_automation_interface/universal_automation_interface.dart';
import 'package:universal_automation_semantics/universal_automation_semantics.dart';
import 'package:universal_browser_webdriver/universal_browser_webdriver.dart';
import 'package:universal_driver_macos/universal_driver_macos.dart';
import 'package:xsoulspace_permission_core/xsoulspace_permission_core.dart';

import '../capture/capture_request.dart';
import '../consent/consent_gated_driver.dart';
import '../consent/os_permission_authorizer.dart';
import '../plan/checks.dart';
import '../plan/plan.dart';
import '../presence/presence_bus.dart';
import '../plan/steps.dart';
import '../runner/jobs.dart';
import '../package_version.dart';
import '../runner/registry.dart';
import '../runner/runner.dart';

part 'computer_use_tool.dart';

/// MCP protocol versions this server speaks; the client's advertised
/// version is echoed when supported, else the newest one is offered.
const mcpSupportedVersions = ['2024-11-05', '2025-03-26', '2025-06-18'];

/// Server identity advertised at `initialize`.
final Map<String, String> mcpServerInfo = {
  'name': 'universal-automation-toolkit',
  'title': 'Universal Automation Toolkit',
  'version': toolkitPackageVersion,
};

/// The toolkit's MCP face: observe/act/verify ad-hoc verbs plus plan
/// tools, over newline-delimited JSON-RPC 2.0 on stdio.
///
/// The handler is separable from the stdio shell so tests exercise the
/// protocol in-process.
final class ToolkitMcpServer {
  final List<Map<String, Object?>> _outbound = [];

  /// Server-initiated notices queued by [handle]. The stdio loop writes
  /// them; callers that only use [handle] can read them here.
  List<Map<String, Object?>> takeOutbound() {
    if (_outbound.isEmpty) return const [];
    final copy = List<Map<String, Object?>>.of(_outbound);
    _outbound.clear();
    return copy;
  }

  /// Creates a server. [endpoints] is the per-transport endpoint
  /// registry backing ad-hoc verbs (ADR 0003): explicit per-call
  /// arguments win, then this registry, then [handlesDirectory] +
  /// [browserHandle] (an oka-published handle artifact holding an
  /// absolute URI — e.g. a moli `serve` CDP endpoint). [defaultEndpoint]
  /// is the pre-ADR 0003 convenience: it seeds the cdp tier when
  /// [endpoints] carries none. [defaultTransport] selects the tier
  /// verbs attach to when a call passes neither `transport` nor
  /// `endpoint`. [factories] extends or replaces the built-in
  /// per-transport drivers (the composition-root seam, e.g. the
  /// instrumented Flutter tier registered by mcp_flutter).
  /// [jobsDirectory] hosts the resident job plane's receipts (ADR 0064);
  /// `null` defaults to `~/.uatk/jobs`.
  ToolkitMcpServer({
    Uri? defaultEndpoint,
    Map<AutomationTransport, Uri> endpoints = const {},
    AutomationTransport defaultTransport = AutomationTransport.cdp,
    Map<String, String> overrides = const {},
    Map<AutomationTransport, DriverFactory>? factories,
    String? jobsDirectory,
    this.handlesDirectory,
    this.browserHandle,
    PermissionGate? consentGate,
    this.consentOrigin = 'universal-automation-mcp',
  }) : _defaultTransport = defaultTransport,
       _endpoints = {
         if (defaultEndpoint != null) AutomationTransport.cdp: defaultEndpoint,
         ...endpoints,
       },
       _overrides = overrides,
       _extraFactories = factories,
       _consentGate = consentGate,
       _jobsDirectory = jobsDirectory ?? _defaultJobsDirectory();

  /// The tier a call attaches to when it names neither `transport` nor
  /// `endpoint` (ADR 0003).
  final AutomationTransport _defaultTransport;

  /// Per-transport endpoints: CLI flags > env > handle artifacts,
  /// resolved by the composition root before the server exists.
  final Map<AutomationTransport, Uri> _endpoints;

  /// Directory of handle artifacts (`<handle>` files holding an
  /// absolute endpoint URI), published by oka or any lifecycle owner.
  final String? handlesDirectory;

  /// Handle name backing the browser tier when no `--cdp` endpoint is
  /// configured (ADR 0003's optional browser, e.g. a moli serve).
  final String? browserHandle;

  final Map<String, String> _overrides;
  final Map<AutomationTransport, DriverFactory>? _extraFactories;

  /// The OS-consent chain for automation surfaces (ADR 0064's contract
  /// half on the [ConsentGatedDriver]): when set, resolved sessions'
  /// drivers ask `accessibility` before snapshots/acts and
  /// `screenRecording` before screenshots. `null` composes no gate —
  /// the drivers' typed TCC exceptions remain the only consent surface.
  final PermissionGate? _consentGate;

  /// Attribution for consent requests this server raises.
  final String consentOrigin;
  final Map<String, Observation> _lastObservations = {};
  final PresenceBus _presence = PresenceBus();

  /// The MCP client's advertised name (initialize clientInfo) — the
  /// default agentId when a call passes none (ADR 0010 event plane).
  String? _clientName;
  final Map<String, _WindowPreviewSession> _previewSessions = {};
  ComputerBind? _computerBind;
  OsPermissionAuthorizer? _osPermissionAuthorizer;
  final String _jobsDirectory;
  SessionRegistry? _registry;
  JobQueue? _jobQueue;

  /// The lazily spawned Safari WebDriver endpoint (ADR 0009): spawned
  /// ONLY on explicit `transport: "webdriver"` opt-in (the failing
  /// safaridriver session attempt activates Safari — the auto-route
  /// never spawns). The process outlives nothing — [dispose] stops it.
  SafariDriverEndpoint? _safariEndpoint;

  /// The standing opt-in receipt: what a Safari anchor on the OS tier
  /// means, and what the tracked session would add.
  static const _safariOptInReceipt =
      'Safari runs on the OS tier here: pages opened in the background '
      '(no focus taken) and the Window menu names the tabs, but page '
      'controls need the tracked session — one-time `sudo safaridriver '
      '--enable`, then pass transport: "webdriver" (safaridriver\'s '
      'failing session attempt activates Safari, so it never spawns '
      'implicitly)';

  /// `~/.uatk/jobs`, or a temp sibling when HOME is unavailable.
  static String _defaultJobsDirectory() {
    final home = Platform.environment['HOME'];
    return home == null
        ? '${Directory.systemTemp.path}/uatk-jobs'
        : '$home/.uatk/jobs';
  }

  JobQueue get _jobs => _jobQueue ??= JobQueue(
    directory: _jobsDirectory,
    factories: _extraFactories,
    handlesDirectory: handlesDirectory,
  );

  SessionRegistry get _sessions {
    final existing = _registry;
    if (existing != null) return existing;
    final registry = SessionRegistry(
      bindings: const {},
      overrides: _overrides,
      factories: _extraFactories,
    );
    _registry = registry;
    return registry;
  }

  /// Handles one decoded JSON-RPC message; returns the full response
  /// (`{id, result}` or `{id, error}`), or `null` for notifications.
  Future<Map<String, Object?>?> handle(Map<String, Object?> message) async {
    final id = message['id'];
    final method = message['method'];
    if (method is! String) {
      return id == null ? null : _error(id, -32600, 'method missing');
    }
    final isNotification = id == null;
    final params = message['params'];
    try {
      switch (method) {
        case 'initialize':
          return _result(id, await _initialize(params));
        case 'notifications/initialized':
          _outbound.addAll([
            <String, Object?>{
              'jsonrpc': '2.0',
              'method': 'notifications/tools/list_changed',
            },
            <String, Object?>{
              'jsonrpc': '2.0',
              'method': 'notifications/resources/list_changed',
            },
            <String, Object?>{
              'jsonrpc': '2.0',
              'method': 'notifications/prompts/list_changed',
            },
          ]);
          return null;
        case 'notifications/cancelled':
          return null;
        case 'ping':
          return _result(id, <String, Object?>{});
        case 'tools/list':
          return _result(id, {'tools': toolDescriptors()});
        case 'resources/list':
          return _result(id, {'resources': <Object?>[]});
        case 'resources/templates/list':
          return _result(id, {'resourceTemplates': <Object?>[]});
        case 'prompts/list':
          return _result(id, {'prompts': <Object?>[]});
        case 'tools/call':
          if (isNotification) return null;
          return _result(id, await _toolsCall(params));
        default:
          if (isNotification) return null;
          return _error(id, -32601, 'unknown method: $method');
      }
    } on McpToolError catch (error) {
      return isNotification
          ? null
          : _result(id, {
              'content': [
                {'type': 'text', 'text': error.message},
                if (error.details != null && error.details!.isNotEmpty)
                  {'type': 'text', 'text': jsonEncode(error.details)},
              ],
              'isError': true,
            });
    } on Object catch (error) {
      return isNotification
          ? null
          : _error(id, -32603, 'internal error: $error');
    }
  }

  Map<String, Object?> _initialize(Object? params) {
    final requested = params is Map<String, Object?>
        ? params['protocolVersion']
        : null;
    final clientInfo = params is Map<String, Object?>
        ? params['clientInfo']
        : null;
    if (clientInfo is Map<Object?, Object?> && clientInfo['name'] is String) {
      _clientName = clientInfo['name'] as String;
    }
    final version = mcpSupportedVersions.contains(requested)
        ? requested! as String
        : mcpSupportedVersions.last;
    return {
      'protocolVersion': version,
      'capabilities': {
        'tools': {'listChanged': true},
        'resources': {'subscribe': false, 'listChanged': true},
        'prompts': {'listChanged': true},
      },
      'serverInfo': mcpServerInfo,
      'instructions':
          'Universal automation toolkit (observe/act/verify). Call '
          'automation_capabilities first: it reports which tiers this '
          'server has configured, which verbs work where, and how the '
          'browser tier is wired. Desktop tier (osAccessibility) works '
          'immediately; navigate opens the system browser there. Honor '
          'list-changed notices and call tools/list, resources/list, and '
          'prompts/list again.',
    };
  }

  Future<Map<String, Object?>> _toolsCall(Object? params) async {
    if (params is! Map<String, Object?>) {
      throw const McpToolError('tools/call params must be an object');
    }
    final name = params['name'];
    if (name is! String) throw const McpToolError('tools/call needs a name');
    final arguments =
        (params['arguments'] as Map<Object?, Object?>? ?? const {}).map(
          (key, value) => MapEntry('$key', value),
        );
    final Map<String, Object?> payload;
    try {
      payload = await switch (name) {
        'automation_observe' => _observe(arguments),
        'automation_act' => _act(arguments),
        'automation_verify' => _verify(arguments),
        'automation_screenshot' => _screenshot(arguments),
        'automation_preview' => _preview(arguments),
        'automation_computer' => _computer(arguments),
        'automation_list_apps' => _listApps(arguments),
        'automation_presence' => _presenceStatus(arguments),
        'automation_request_consent' => _requestConsent(arguments),
        'automation_validate_plan' => _validatePlan(arguments),
        'automation_run_plan' => _runPlan(arguments),
        'automation_run_background' => _runBackground(arguments),
        'automation_job' => _jobStatus(arguments),
        'automation_capabilities' => _capabilities(),
        _ => throw McpToolError('unknown tool: $name'),
      };
    } on FormatException catch (error) {
      throw McpToolError(error.message);
    } on AutomationException catch (error) {
      // Tool-level automation failures are results with isError, not
      // protocol errors (MCP contract). Details survive the boundary
      // (ADR 0003): the prose block stays first, a JSON block carries
      // kind + structured details (remedies, pids, violations). The
      // protocol code rides too: `{"kind":"protocol"}` alone left the
      // agent unable to tell a refused capture from any other failure.
      throw McpToolError(
        '${error.kind}: ${error.message}',
        details: {
          'kind': error.kind,
          if (error case ProtocolException(:final code?))
            if (!error.details.containsKey('code')) 'code': code,
          ...error.details,
        },
      );
    }
    // A screenshot with `image: true` rides as a second content block;
    // the reserved key never reaches the JSON text.
    final image = payload.remove('_imageContent');
    return {
      'content': [
        {'type': 'text', 'text': jsonEncode(payload)},
        if (image != null) image,
      ],
      'isError': false,
    };
  }

  /// Parses a per-call `transport` argument; `null` when absent, loud
  /// on an unknown name.
  static AutomationTransport? parseTransport(Object? value) {
    if (value == null) return null;
    final transport = switch ('$value') {
      'cdp' => AutomationTransport.cdp,
      'webdriver' => AutomationTransport.webdriver,
      'os' || 'osAccessibility' => AutomationTransport.osAccessibility,
      'vm' || 'vmService' => AutomationTransport.vmService,
      _ => null,
    };
    if (transport == null) {
      throw McpToolError(
        'unknown transport "$value" '
        '(cdp | webdriver | osAccessibility | vmService)',
      );
    }
    return transport;
  }

  /// The event-plane identity for this call (ADR 0010): an explicit
  /// `agentId` argument wins, then the MCP clientInfo name from
  /// `initialize`, then the generic fallback. Transport-independent —
  /// the same string rides MCP calls, harness actors, and code callers.
  String _agentId(Map<String, Object?> arguments) {
    final value = arguments['agentId'];
    if (value is String && value.isNotEmpty) return value;
    final client = _clientName;
    if (client != null && client.isNotEmpty) return client;
    return 'agent';
  }

  /// The presence surface key for a session (stable across calls of one
  /// attachment: transport + binding name).
  static String _surfaceKey(ResolvedSession session) =>
      '${session.binding.transport.name}:${session.binding.name}';

  /// Records presence and returns the soft-collision receipt (ADR 0010
  /// event plane): other agents live on the same surface right now.
  /// v1 is soft-only — warnings, never refusals.
  Map<String, Object?> _recordPresence(
    ResolvedSession session,
    String agentId,
    String verb, {
    String? receipt,
    (double, double)? pointer,
  }) {
    final surface = _surfaceKey(session);
    _presence.record(
      agentId,
      surface,
      verb: verb,
      receipt: receipt,
      pointer: pointer,
    );
    final others = _presence.othersOn(agentId, surface);
    if (others.isEmpty) return const {};
    return {
      'agentId': agentId,
      'presenceWarning': {
        'kind': 'softOverlap',
        'agents': [for (final other in others) other.toJson()],
        'note':
            'another agent is active on this surface right now (soft '
            'warning — v1 makes no hard claims; coordinate via '
            'automation_presence)',
      },
    };
  }

  Future<ResolvedSession> _session(
    Map<String, Object?> arguments, {
    String? affinityVerb,
  }) async {
    final session = await _attachSession(arguments, affinityVerb: affinityVerb);
    final gate = _consentGate;
    if (gate == null) return session;
    final authorizer = _osPermissionAuthorizer ??= OsPermissionAuthorizer(
      gate: gate,
      origin: consentOrigin,
      subject: session.binding.name,
    );
    return _ConsentSession(
      session,
      ConsentGatedDriver(
        session.driver,
        gate: gate,
        requestOrigin: consentOrigin,
        subject: session.binding.name,
        authorizer: authorizer,
      ),
    );
  }

  /// The verbs that have no desktop-tier meaning (ADR 0003): when the
  /// caller names none of `transport`/`endpoint`, the default tier is
  /// the desktop, and a browser tier is configured, these attach to the
  /// browser instead — and the tool result reports `routedTo`.
  static const instrumentedAffinityVerbs = {
    'navigate',
    'evaluate',
    'invoke',
    'console',
  };

  /// The configured browser tier, cdp preferred (ADR 0003): the
  /// endpoint registry first, then the `browserHandle` artifact under
  /// [handlesDirectory] (an oka-published handle — the file holds an
  /// absolute URI; the cdp tier is the default reading, matching moli
  /// and debug-port endpoints).
  ({AutomationTransport transport, Uri endpoint})? _configuredBrowser() {
    final cdp = _endpoints[AutomationTransport.cdp];
    if (cdp != null) return (transport: AutomationTransport.cdp, endpoint: cdp);
    final handle = browserHandle;
    final dir = handlesDirectory;
    if (handle != null && dir != null) {
      final artifact = File('$dir/$handle');
      if (artifact.existsSync()) {
        final value = artifact.readAsStringSync().trim();
        final uri = value.isEmpty ? null : Uri.tryParse(value);
        if (uri != null && uri.hasScheme) {
          return (transport: AutomationTransport.cdp, endpoint: uri);
        }
      }
    }
    final webdriver = _endpoints[AutomationTransport.webdriver];
    if (webdriver != null) {
      return (transport: AutomationTransport.webdriver, endpoint: webdriver);
    }
    return null;
  }

  /// The native app-tool channel (ADR 0012): a Flutter app instrumented
  /// with `mcp_toolkit` registers AgentCallEntry tools, and the VM service
  /// calls them directly. No browser, webview or JS bridge sits between
  /// the MCP server and either native surface.
  Uri? _configuredNativeApp() => _endpoints[AutomationTransport.vmService];

  /// `invoke` prefers the native app channel over a browser tier. The
  /// answer rides back on the receipt through [ToolResultSource].
  bool _willRouteToNativeApp(Map<String, Object?> arguments, String? verb) =>
      verb == 'invoke' &&
      parseTransport(arguments['transport']) == null &&
      arguments['endpoint'] == null &&
      _defaultTransport == AutomationTransport.osAccessibility &&
      _configuredNativeApp() != null;

  /// True when this call's arguments would affinity-route to the
  /// browser tier (the same predicate [_attachSession] applies).
  bool _willRouteToBrowser(Map<String, Object?> arguments, String? verb) =>
      verb != null &&
      instrumentedAffinityVerbs.contains(verb) &&
      !_willRouteToNativeApp(arguments, verb) &&
      parseTransport(arguments['transport']) == null &&
      arguments['endpoint'] == null &&
      _defaultTransport == AutomationTransport.osAccessibility &&
      _configuredBrowser() != null;

  Future<ResolvedSession> _attachSession(
    Map<String, Object?> arguments, {
    String? affinityVerb,
  }) async {
    final transport = parseTransport(arguments['transport']);
    final endpointValue = arguments['endpoint'];
    if (transport == null &&
        endpointValue == null &&
        affinityVerb != null &&
        instrumentedAffinityVerbs.contains(affinityVerb) &&
        _defaultTransport == AutomationTransport.osAccessibility) {
      // ADR 0012: app tools are native. `invoke` reaches an instrumented
      // Flutter app over the VM service before any browser affinity —
      // there is no web hop between two native surfaces.
      final nativeApp = _willRouteToNativeApp(arguments, affinityVerb)
          ? _configuredNativeApp()
          : null;
      if (nativeApp != null) {
        return _sessions.attachUri(nativeApp, AutomationTransport.vmService);
      }
      // ADR 0003 affinity routing: an instrumented-only verb on a
      // desktop-default server follows the configured browser tier.
      final browser = _configuredBrowser();
      if (browser != null) {
        return _sessions.attachUri(browser.endpoint, browser.transport);
      }
    }
    final resolvedTransport = transport ?? _defaultTransport;
    if (resolvedTransport == AutomationTransport.osAccessibility) {
      // ADR 0009 Safari auto-route: on macOS the Safari browser is
      // drivable (tracked session, semantic scrape) — a Safari anchor or
      // a navigate with no configured browser tier lands there instead
      // of the untracked system-browser open.
      final safari = await _maybeAttachSafari(arguments, affinityVerb);
      if (safari != null) return safari;
      final app = arguments['app'];
      if (app is Map<Object?, Object?>) {
        // The ADR 0064 anchor: bind the named application, not focus.
        final pid = app['pid'];
        return _sessions.attachApp(
          resolvedTransport,
          pid: pid is int ? pid : (pid is num ? pid.toInt() : null),
          bundleId: app['bundleId'] is String
              ? app['bundleId'] as String
              : null,
          name: app['name'] is String ? app['name'] as String : null,
        );
      }
      if (endpointValue == null) {
        // No anchor: the desktop tier binds the focused application.
        return _sessions.attachFocused(resolvedTransport);
      }
    }
    Uri? uri;
    if (endpointValue != null) {
      uri = Uri.tryParse('$endpointValue');
      if (uri == null || !uri.hasScheme) {
        throw McpToolError('endpoint must be an absolute URI: $endpointValue');
      }
    }
    uri ??= _endpoints[resolvedTransport];
    if (uri == null) {
      // ADR 0009 opt-in: `transport: "webdriver"` with no endpoint on
      // macOS spawns the tracked Safari session on purpose — the caller
      // asked for the browser tier by name, so the safaridriver gate
      // failure is a LOUD typed remedy, never a silent OS fallback.
      if (resolvedTransport == AutomationTransport.webdriver &&
          endpointValue == null &&
          Platform.isMacOS &&
          _defaultTransport == AutomationTransport.osAccessibility) {
        try {
          final endpoint = _safariEndpoint ??=
              await SafariDriverEndpoint.spawnOnAnyPort();
          return await _sessions.attachUri(
            endpoint.client.serverUri,
            AutomationTransport.webdriver,
          );
        } on EndpointUnreachableException catch (error) {
          await _safariEndpoint?.stop();
          _safariEndpoint = null;
          throw McpToolError(error.message, details: error.details);
        }
      }
      throw McpToolError(
        'no endpoint for transport "${resolvedTransport.name}": start '
        'serve with --cdp/--webdriver/--vm/--os, set env '
        'UNIVERSAL_AUTOMATION_CDP / UNIVERSAL_AUTOMATION_VM (or '
        '--browser-handle for an oka-published browser), or pass '
        '"endpoint"/"transport" per call — automation_capabilities '
        'reports what this server sees',
        details: {
          'transport': resolvedTransport.name,
          'remedy': 'configure the tier or pass endpoint per call',
        },
      );
    }
    return _sessions.attachUri(
      _withTargetSelector(uri, arguments),
      resolvedTransport,
    );
  }

  /// Attaches the Safari WebDriver session when this call means Safari
  /// (ADR 0009): a `com.apple.Safari` app anchor or a navigate verb that
  /// would otherwise open the untracked system browser — served by the
  /// OS tier with the opt-in receipt, never by an implicit spawn (the
  /// failing safaridriver session attempt activates Safari — measured).
  /// `null` means "attach the OS tier instead". A user-configured
  /// webdriver endpoint serves a Safari anchor without spawning; the
  /// CDP affinity path (above) has already taken Chromium endpoints.
  Future<ResolvedSession?> _maybeAttachSafari(
    Map<String, Object?> arguments,
    String? affinityVerb,
  ) async {
    if (!Platform.isMacOS) return null;
    if (arguments['transport'] != null || arguments['endpoint'] != null) {
      return null;
    }
    final app = arguments['app'];
    final safariAnchor =
        app is Map<Object?, Object?> &&
        (app['bundleId'] == 'com.apple.Safari' || app['name'] == 'Safari');
    final navigateFallback =
        affinityVerb == 'navigate' &&
        app == null &&
        arguments['url'] is String &&
        _configuredBrowser() == null;
    if (!safariAnchor && !navigateFallback) return null;
    final configured = _endpoints[AutomationTransport.webdriver];
    if (configured != null) {
      // A configured webdriver endpoint serves a Safari anchor without
      // spawning; its failures stay loud (the user chose the tier).
      return _sessions.attachUri(configured, AutomationTransport.webdriver);
    }
    // ADR 0009 amendment (zero-activation law, measured): safaridriver's
    // failing session attempt ACTIVATES Safari even though the session
    // never opens — so the auto-route NEVER spawns. The default Safari
    // experience is the OS tier with fallback receipts; the tracked
    // scrape-backed session is explicit opt-in (`transport: "webdriver"`,
    // handled in [_attachSession]).
    return null;
  }

  /// Cancels window-preview timers. Idempotent.
  void cancelPreviews() {
    for (final session in _previewSessions.values) {
      session.timer?.cancel();
    }
    _previewSessions.clear();
  }

  /// Stops preview timers and the lazily spawned Safari driver. Idempotent.
  Future<void> dispose() async {
    cancelPreviews();
    await _sessions.detachAll();
    await _safariEndpoint?.stop();
    _safariEndpoint = null;
  }

  /// The endpoint with the browser-tab selector folded in.
  ///
  /// The selector rides the endpoint URI (the same place the OS tier
  /// encodes its app anchor), so the choice reaches the browser tier
  /// without a second channel. It applies to the CDP tier only.
  Uri _withTargetSelector(Uri uri, Map<String, Object?> arguments) {
    final id = arguments['targetId'];
    final url = arguments['targetUrl'];
    final title = arguments['targetTitle'];
    if (id == null && url == null && title == null) {
      return uri;
    }
    return uri.replace(
      fragment: Uri(
        queryParameters: {
          if (id is String) 'targetId': id,
          if (url is String) 'targetUrl': url,
          if (title is String) 'targetTitle': title,
        },
      ).query,
    );
  }

  Future<Map<String, Object?>> _observe(Map<String, Object?> arguments) async {
    final session = await _session(arguments);
    final agentId = _agentId(arguments);
    final presence = _recordPresence(session, agentId, 'observe');
    _applyMacosObservePrefs(session.driver, arguments);
    var snapshot = await session.driver.snapshot();
    final appAnchor = arguments['app'];
    // ADR 0012: materialize the anchored app's tree in the background
    // instead of raising it. Explicit by the caller's budget; the receipt
    // names focusChanged: false so an empty tree cannot be mistaken for a
    // focus steal that "fixed" it.
    final waitForTreeMs = arguments['waitForTreeMs'];
    Map<String, Object?>? backgroundTree;
    if (waitForTreeMs is int && waitForTreeMs > 0) {
      final anchorPid = appAnchor is Map<Object?, Object?>
          ? appAnchor['pid']
          : null;
      if (anchorPid is num) {
        if (session.driver case final MacosDriver driver) {
          backgroundTree = await driver.awaitBackgroundTree(
            pid: anchorPid.toInt(),
            waitMs: waitForTreeMs,
          );
          snapshot = await session.driver.snapshot();
        }
      }
    }
    final safariAnchored =
        appAnchor is Map<Object?, Object?> &&
        (appAnchor['bundleId'] == 'com.apple.Safari' ||
            appAnchor['name'] == 'Safari');
    final base = {
      'endpoint':
          '${session.binding.resolveUri(_overrides) ?? _endpoints[session.binding.transport]}',
      'transport': session.binding.transport.name,
      'url': session.url?.toString(),
      'agentId': agentId,
      if (backgroundTree != null) 'backgroundTree': backgroundTree,
      // ADR 0009 amendment receipt: Safari anchored on the OS tier —
      // what works here and what the tracked session would add.
      if (safariAnchored &&
          session.binding.transport == AutomationTransport.osAccessibility)
        'safariOptIn': _safariOptInReceipt,
      ...presence,
    };
    final viewValue = arguments['view'];
    final at = arguments['at'];
    if (viewValue == null && at is! Map<Object?, Object?>) {
      // No view, no grounding point: the raw tree (counts + full
      // snapshot JSON).
      return {
        ...base,
        'snapshot': snapshot.toJson(),
        ...await _macosWalk(session.driver, snapshot),
      };
    }
    // A view asked: the rendered observation + ref index replace the
    // raw tree (token economy; omit `view` for the raw form). An `at`
    // point grounds to the innermost node covering it (ADR 0053).
    final observation = Observation.of(
      snapshot,
      viewValue == null
          ? const SemanticView()
          : SemanticView.fromJson(viewValue),
    );
    final key = session.binding.name;
    final previous = arguments['diff'] == true ? _lastObservations[key] : null;
    _lastObservations[key] = observation;
    return {
      ...base,
      'view': observation.toJson(),
      ...await _macosWalk(session.driver, snapshot),
      if (previous != null) 'delta': observation.diff(previous).render(),
      if (at is Map<Object?, Object?> && at['x'] is num && at['y'] is num)
        'at': _groundedAt(
          observation,
          (at['x']! as num).toDouble(),
          (at['y']! as num).toDouble(),
        ),
    };
  }

  /// The macOS walk metadata merged with the window server's view of the
  /// observed application, plus a named `diagnosis` when the walk offers
  /// nothing to act on (a window on another Space, a Chromium shell whose
  /// tree has not materialized). A menu-bar-only walk used to arrive with
  /// no word about why; `{'state': 'ok'}` is the healthy answer. Empty
  /// for every other driver.
  Future<Map<String, Object?>> _macosWalk(
    AutomationDriver driver,
    Snapshot snapshot,
  ) async {
    if (driver is! MacosDriver) return const {};
    final meta = driver.lastWalkMeta;
    if (meta == null) return const {};
    final walkedPid = snapshot.roots.isEmpty
        ? null
        : int.tryParse(snapshot.roots.first.attributes['pid'] ?? '');
    final pid = walkedPid ?? driver.targetPid;
    final exposure = pid == null ? null : await driver.windowExposure(pid);
    return {
      'walkMeta': {...meta, ...?exposure},
      'diagnosis': diagnoseObservation(walkMeta: meta, exposure: exposure),
    };
  }

  /// The observe-at grounding read (ADR 0053): innermost walked node
  /// whose bounds contain the point; a miss fails the tool call.
  Map<String, Object?> _groundedAt(
    Observation observation,
    double x,
    double y,
  ) {
    final observed = observation.nodeAt(x, y);
    return {
      'ref': observed.ref,
      'role': observed.node.role,
      if (observed.node.name != null) 'name': observed.node.name,
      'x': x,
      'y': y,
    };
  }

  Future<Map<String, Object?>> _act(Map<String, Object?> arguments) async {
    final action = arguments['action'];
    if (action is! String) {
      throw const McpToolError('automation_act needs an action');
    }
    if (action == 'console') {
      // The expression-independent console read (the act loop's ears):
      // buffered console API calls, page exceptions, and browser log
      // entries since attach — returned and cleared. Session reuse is
      // what lets the buffer accumulate real page history between
      // calls; each drain starts a fresh stretch.
      final session = await _session(arguments, affinityVerb: action);
      final driver = session.driver;
      if (driver is! ConsoleLogReader) {
        throw const McpToolError(
          'action "console" needs a transport that captures console '
          'output (the CDP tier today); pass "transport": "cdp" or an '
          '"endpoint" per call',
        );
      }
      return {
        'ok': true,
        'action': 'console',
        'console': [
          for (final entry in (driver as ConsoleLogReader).drainConsole())
            entry.toJson(),
        ],
      };
    }
    final actionBody = <String, Object?>{};
    switch (action) {
      case 'navigate':
        actionBody['navigate'] = {'url': arguments['url']};
      case 'click':
        actionBody['click'] = {
          if (arguments['css'] != null) 'css': arguments['css'],
          if (arguments['role'] != null) 'role': arguments['role'],
          if (arguments['name'] != null) 'name': arguments['name'],
        };
      case 'clickAt':
        actionBody['clickAt'] = {
          'x': arguments['x'],
          'y': arguments['y'],
          if (arguments['windowId'] != null) 'windowId': arguments['windowId'],
          if (arguments['pixelInjection'] == true) 'pixelInjection': true,
          if (arguments['button'] != null) 'button': arguments['button'],
          if (arguments['clickCount'] != null)
            'clickCount': arguments['clickCount'],
          if (arguments['modifiers'] is List)
            'modifiers': arguments['modifiers'],
        };
      case 'moveTo':
        actionBody['moveTo'] = {'x': arguments['x'], 'y': arguments['y']};
      case 'drag':
        actionBody['drag'] = {
          'fromX': arguments['fromX'],
          'fromY': arguments['fromY'],
          'toX': arguments['toX'],
          'toY': arguments['toY'],
          if (arguments['button'] != null) 'button': arguments['button'],
          if (arguments['modifiers'] is List)
            'modifiers': arguments['modifiers'],
        };
      case 'type':
        actionBody['type'] = {
          'text': arguments['text'],
          if (arguments['css'] != null) 'css': arguments['css'],
          if (arguments['submit'] == true) 'submit': true,
        };
      case 'setValue':
        // The semantic write (ADR 0064): set an element's value in
        // background — no keyboard focus, no event stream.
        actionBody['setValue'] = {
          'value': arguments['value'],
          if (arguments['css'] != null) 'css': arguments['css'],
          if (arguments['role'] != null) 'role': arguments['role'],
          if (arguments['name'] != null) 'name': arguments['name'],
        };
      case 'elementAction':
        // One advertised element action (AXConfirm, AXShowMenu, …).
        actionBody['elementAction'] = {
          'action': arguments['elementAction'],
          if (arguments['css'] != null) 'css': arguments['css'],
          if (arguments['role'] != null) 'role': arguments['role'],
          if (arguments['name'] != null) 'name': arguments['name'],
        };
      case 'key':
        actionBody['key'] = {
          'key': arguments['key'],
          if (arguments['modifiers'] is List)
            'modifiers': arguments['modifiers'],
        };
      case 'scroll':
        actionBody['scroll'] = {
          if (arguments['direction'] != null)
            'direction': arguments['direction'],
          if (arguments['distance'] != null) 'distance': arguments['distance'],
        };
      case 'evaluate':
        actionBody['evaluate'] = arguments['expression'];
      case 'invoke':
        actionBody['invoke'] = {
          'name': arguments['name'],
          if (arguments['args'] is Map<Object?, Object?>)
            'args': arguments['args'],
        };
      default:
        throw McpToolError('unknown action: $action');
    }
    final automationAction = ActStep.actionFromJson(actionBody);
    // Affinity routing receipt (ADR 0003): computed before attach so
    // the payload can name the reroute honestly.
    final routedBrowser = _willRouteToBrowser(arguments, action)
        ? _configuredBrowser()
        : null;
    final routedNative = _willRouteToNativeApp(arguments, action)
        ? _configuredNativeApp()
        : null;
    final session = await _session(arguments, affinityVerb: action);
    final agentId = _agentId(arguments);
    final profileName = arguments['profile'];
    // The closing read's baseline (measured 2026-11-26). A tier can answer
    // "dispatched" and still have hit nothing — a Flutter tap on a node
    // scrolled out of its strip is the observed case: `tap_widget` returned
    // success, the pane never changed. `expectChange: true` makes the
    // caller's expectation falsifiable: the server fingerprints the state
    // before and after and reports `noChange` instead of a bare ok.
    final expectChange = arguments['expectChange'] == true;
    final changeBaseline = expectChange
        ? _stateFingerprint(await session.driver.snapshot())
        : null;
    Map<String, Object?> payload;
    if (profileName == null) {
      payload = {
        ...await _performOrEvaluate(
          session,
          automationAction,
          action,
          arguments,
        ),
        'action': action,
        'agentId': agentId,
        if (routedNative != null)
          'routedTo': {
            'transport': AutomationTransport.vmService.name,
            'endpoint': '$routedNative',
            'reason':
                '"invoke" is a native app tool (ADR 0012): it crossed the '
                'VM service into the instrumented Flutter app, with no '
                'web or webview hop and no focus change',
          },
        if (routedBrowser != null)
          'routedTo': {
            'transport': routedBrowser.transport.name,
            'endpoint': '${routedBrowser.endpoint}',
            'reason':
                '"$action" has no desktop-tier surface; attached the '
                'configured browser tier (override per call with '
                '"transport"/"endpoint")',
          },
        if (action == 'navigate' &&
            session.binding.transport == AutomationTransport.osAccessibility)
          'navigate': {
            'surface': 'systemBrowser',
            'drivable': false,
            'hint':
                'the URL opened in the OS default browser — an untracked '
                'surface. Observe it: automation_list_apps + app:{pid} '
                'anchor. Drive it: attach a browser tier (serve --cdp, '
                'env UNIVERSAL_AUTOMATION_CDP, or --browser-handle) and '
                'navigate routes there automatically.',
            'safariOptIn': _safariOptInReceipt,
          },
        if (action == 'navigate' &&
            session.binding.transport == AutomationTransport.webdriver)
          'navigate': {
            'surface': 'safari (webdriver)',
            'drivable': true,
            'hint':
                'tracked safaridriver session — observe/act/screenshot '
                'attach here; role/name locators resolve against the '
                'same semantic mapping the snapshot renders (ADR 0009)',
          },
      };
    } else {
      final behavioral = session.asBehavioral();
      if (behavioral == null) {
        throw const McpToolError(
          'this transport cannot honor behavior profiles',
        );
      }
      final profile = profileName is String
          ? (profileName == 'humanPrior'
                ? BehaviorProfile.humanPrior(
                    (arguments['seed'] as int?) ??
                        DateTime.now().microsecondsSinceEpoch,
                  )
                : throw const McpToolError(
                    "string profile must be 'humanPrior'; pass a canonical "
                    'profile object for explicit facets',
                  ))
          : BehaviorProfile.fromJson(
              (profileName as Map<Object?, Object?>).map(
                (key, value) => MapEntry('$key', value),
              ),
            );
      final seed = arguments['seed'] as int?;
      final outcome = await behavioral.performWith(
        automationAction,
        profile,
        seed: seed,
      );
      payload = {'ok': true, 'action': action, 'behavior': outcome.toJson()};
    }
    payload = _withConsoleTail(payload, action, session.driver);
    // An `invoke` exists to answer: hand the app's result to the caller
    // instead of reporting only that a call was dispatched.
    if (action == 'invoke') {
      final driver = session.driver;
      if (driver case final ToolResultSource source) {
        final result = source.lastToolResult;
        if (result != null && result.isNotEmpty) {
          payload = {...payload, 'result': result};
        }
      }
    }
    if (changeBaseline != null) {
      // Settle first: an action that starts a rebuild or a short animation
      // must not read as "nothing happened" merely because the frame was
      // sampled too early.
      final settleMs = arguments['settleMs'] is int
          ? arguments['settleMs']! as int
          : 400;
      if (settleMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: settleMs));
      }
      final after = _stateFingerprint(await session.driver.snapshot());
      if (after == changeBaseline) {
        return {
          ...payload,
          'ok': false,
          'expectChange': true,
          'reason': 'noChange',
          'message':
              'the action was dispatched but the semantic tree did not '
              'change in ${settleMs}ms: the receipt proves dispatch, not a '
              'hit. The target may be scrolled out of view, covered, or '
              'reachable only by another tier — inspect the state (observe) '
              'before retrying, or drop expectChange when no change is '
              'expected.',
          'settleMs': settleMs,
        };
      }
    }
    // Event-plane presence (ADR 0010): who acted, where, what. Soft
    // collision warnings ride the same receipt — never a refusal.
    payload = {
      ...payload,
      ..._recordPresence(
        session,
        agentId,
        action,
        receipt:
            'ok: ${payload['ok'] == true} · ${_actReceiptLine(action, arguments)}',
        pointer: (arguments['x'] is num && arguments['y'] is num)
            ? (
                (arguments['x']! as num).toDouble(),
                (arguments['y']! as num).toDouble(),
              )
            : null,
      ),
    };
    if (arguments['returnState'] == true) {
      // The act loop's closing read: post-action state through the
      // default view, in the same tool result.
      final observation = Observation.of(
        await session.driver.snapshot(),
        const SemanticView(maxNodes: 200),
      );
      payload = {...payload, 'state': observation.render()};
    }
    return payload;
  }

  /// One receipt line for the presence record — the lens chip text.
  static String _actReceiptLine(String action, Map<String, Object?> arguments) {
    switch (action) {
      case 'navigate':
        return 'navigate ${arguments['url']}';
      case 'clickAt':
        return 'click @ (${arguments['x']}, ${arguments['y']})';
      case 'click':
        return 'click ${arguments['name'] ?? arguments['role'] ?? arguments['css'] ?? ''}'
            .trim();
      case 'type':
        final text = '${arguments['text'] ?? ''}';
        return 'type "${text.length > 24 ? '${text.substring(0, 24)}…' : text}"';
      case 'setValue':
        return 'setValue ${arguments['name'] ?? arguments['css'] ?? ''}'.trim();
      case 'key':
        return 'key ${arguments['key']}';
      case 'scroll':
        return 'scroll ${arguments['direction'] ?? ''} ${arguments['distance'] ?? ''}'
            .trim();
      case 'evaluate':
        return 'evaluate';
      default:
        return action;
    }
  }

  /// The presence poll (ADR 0010 event plane): tiny structured records —
  /// never frame bytes. The lens host feeds its overlay from here.
  Map<String, Object?> _presenceStatus(Map<String, Object?> arguments) {
    final agentId = arguments['agentId'];
    if (agentId is String && agentId.isNotEmpty) {
      final mine = _presence.of(agentId);
      return {
        'agentId': agentId,
        if (mine != null) ...{
          'surface': mine.surface,
          'record': mine.toJson(),
          'others': [
            for (final other in _presence.othersOn(agentId, mine.surface))
              other.toJson(),
          ],
        },
      };
    }
    return {
      'agents': [for (final record in _presence.all()) record.toJson()],
    };
  }

  /// The ADR 0064 actuation ladder: semantic verbs act below the focus  /// layer and dispatch directly; a global-event verb refused by the
  /// focus contract escalates ONLY when the caller explicitly asked
  /// (`foreground: true`) — activate the anchor, retry once, and record
  /// `focusContract: "activated"` so the cost stays visible. Default is
  /// refuse.
  Future<Map<String, Object?>> _performWithLadder(
    ResolvedSession session,
    AutomationAction automationAction,
    Map<String, Object?> arguments,
  ) async {
    try {
      await session.driver.perform(automationAction);
      return {'ok': true, ..._focusCostOf(automationAction)};
    } on ForegroundRequiredException catch (error) {
      if (arguments['foreground'] != true) rethrow;
      final driver = session.driver;
      if (driver is! OsActivator) rethrow;
      try {
        await (driver as OsActivator).activate(error.targetPid);
      } on ProtocolException catch (failure) {
        // The rung refused: the app is NOT frontmost, so the action must
        // not be retried into it. Answering `activated` here is how a
        // focus steal used to look like progress while nothing happened.
        throw McpToolError(
          'focus contract: activation failed — ${failure.message}',
          details: {
            'kind': 'protocol',
            'focusContract': 'activationUnconfirmed',
            ...failure.details,
          },
        );
      }
      await driver.perform(automationAction);
      // The cost stays visible: a focus steal is the one action here whose
      // price is the user's attention, so the receipt says what it took.
      final activation = switch (driver) {
        final MacosDriver macos => macos.lastActivation,
        _ => null,
      };
      return {
        'ok': true,
        'focusContract': 'activated',
        if (activation != null) 'activatedAfterMs': activation.afterMs,
      };
    }
  }

  /// The price of the `clickAt` path just taken, on the receipt: the two
  /// window-local paths are not equivalent, and `pixelInjection` reads like
  /// a rendering option. A real pointer event abandons the background
  /// guarantee (it needs the window on the current Space, and the host
  /// treats it as the user's pointer) — the receipt says so by name. The
  /// AX hit-test press costs no focus.
  static Map<String, Object?> _focusCostOf(AutomationAction action) =>
      switch (action) {
        ClickAtAction(pixelInjection: true) => const {
          'focusCost': 'stealsFocus',
        },
        ClickAtAction(windowId: _) => const {'focusCost': 'none'},
        _ => const {},
      };

  /// The evaluate result path: when the tier can return the value
  /// ([ExpressionEvaluator]), the act result carries it — the
  /// JSON-serializable value, or the unserializable-value descriptor. A
  /// page-side exception reports `ok: false` with the exception details
  /// (a result, not a transport error — the call may still be worth
  /// reading, e.g. for the console tail). Everything else takes the
  /// plain act ladder.
  Future<Map<String, Object?>> _performOrEvaluate(
    ResolvedSession session,
    AutomationAction automationAction,
    String action,
    Map<String, Object?> arguments,
  ) async {
    if (action == 'evaluate') {
      final driver = session.driver;
      if (driver is ExpressionEvaluator) {
        final Object? value;
        try {
          value = await (driver as ExpressionEvaluator).evaluateExpression(
            '${arguments['expression']}',
          );
        } on ProtocolException catch (error) {
          return {
            'ok': false,
            'error': {'message': error.message, ...error.details},
          };
        }
        return {'ok': true, 'result': value};
      }
    }
    return _performWithLadder(session, automationAction, arguments);
  }

  /// How much console history a `navigate`/`evaluate` act result
  /// appends — the tail of the buffer, not the whole drain.
  static const consoleTailLimit = 50;

  /// Appends the captured console tail to act results for the actions
  /// where new console output is the likely verification signal
  /// (`navigate`, `evaluate`). A peek: the buffer keeps its entries
  /// until the `console` action drains it. Omitted when nothing was
  /// logged or the transport does not capture console output.
  Map<String, Object?> _withConsoleTail(
    Map<String, Object?> payload,
    String action,
    AutomationDriver driver,
  ) {
    if (action != 'navigate' && action != 'evaluate') return payload;
    if (driver is! ConsoleLogReader) return payload;
    final entries = (driver as ConsoleLogReader).consoleEntries();
    if (entries.isEmpty) return payload;
    final tail = entries.length <= consoleTailLimit
        ? entries
        : entries.sublist(entries.length - consoleTailLimit);
    return {
      ...payload,
      'console': [for (final entry in tail) entry.toJson()],
    };
  }

  /// The anchor discovery record (ADR 0064): every running,
  /// anchorable application — the `app` argument of every OS-tier tool
  /// consumes one of these rows.
  Future<Map<String, Object?>> _listApps(Map<String, Object?> arguments) async {
    final session = await _session({
      ...arguments,
      'transport': 'osAccessibility',
    });
    final driver = session.driver;
    if (driver is! OsAppCatalog) {
      throw const McpToolError(
        'automation_list_apps needs an OS app catalog (macOS AX today); '
        'other OS transports do not expose an application record yet',
      );
    }
    final apps = await (driver as OsAppCatalog).runningApps();
    return {
      'apps': [
        for (final app in apps)
          {
            'pid': app.pid,
            'name': app.name,
            if (app.bundleId != null) 'bundleId': app.bundleId,
            'active': app.active,
            'hidden': app.hidden,
          },
      ],
    };
  }

  /// Asks the operating system for a consent grant the OS tier needs.
  ///
  /// A missing grant is otherwise a dead end: the tier refuses and the
  /// agent can only tell the user to open System Settings. This is the
  /// explicit ask — the OS shows its own prompt, and the result says
  /// whether the grant is now held.
  Future<Map<String, Object?>> _requestConsent(
    Map<String, Object?> arguments,
  ) async {
    final kind = arguments['kind'];
    if (kind != 'accessibility' && kind != 'screenRecording') {
      throw const McpToolError(
        'automation_request_consent needs kind '
        '"accessibility" or "screenRecording"',
      );
    }
    final session = await _session({
      ...arguments,
      'transport': 'osAccessibility',
    });
    final driver = session.driver;
    if (driver is! OsConsentRequester) {
      throw const McpToolError(
        'automation_request_consent needs the OS tier (transport '
        '"osAccessibility"); other tiers hold no OS consent',
      );
    }
    final requester = driver as OsConsentRequester;
    final granted = switch (kind) {
      'accessibility' => requester.requestAccessibilityConsent(),
      _ => requester.requestScreenCaptureConsent(),
    };
    return {
      'kind': kind,
      'granted': granted,
      if (!granted)
        'remedy':
            'the grant was not given; enable it in System Settings -> '
            'Privacy & Security',
    };
  }

  void _applyMacosObservePrefs(
    AutomationDriver driver,
    Map<String, Object?> arguments,
  ) {
    if (driver is! MacosDriver) return;
    driver.preferWebContent = arguments['preferWebContent'] != false;
  }

  MacosDriver? _resolveMacosDriver(ResolvedSession session) {
    final behavioral = session.asBehavioral();
    if (behavioral is MacosDriver) return behavioral as MacosDriver;
    final driver = session.driver;
    if (driver is MacosDriver) return driver;
    return null;
  }

  Future<Map<String, Object?>> _computer(Map<String, Object?> arguments) async {
    final action = arguments['action'];
    if (action is! String) {
      throw const McpToolError('automation_computer needs action');
    }
    final session = await _session(arguments);
    final driver = _resolveMacosDriver(session);
    if (driver == null) {
      throw const McpToolError(
        'automation_computer needs the OS tier (transport "osAccessibility")',
      );
    }
    final authorizer = _osPermissionAuthorizer;
    final result = await handleComputerUseAction(
      action: action,
      arguments: arguments,
      driver: driver,
      bind: _computerBind,
      requireConsent: authorizer == null
          ? null
          : (kind, title) => authorizer.require(kind, title: title),
    );
    _computerBind = result.bind;
    var payload = Map<String, Object?>.from(result.payload);
    // Event-plane presence (ADR 0010): the computer loop is a first-class
    // agent surface — same soft-collision receipt as automation_act.
    payload = {
      ...payload,
      ..._recordPresence(
        session,
        _agentId(arguments),
        action,
        receipt: 'computer $action',
        pointer: (arguments['x'] is num && arguments['y'] is num)
            ? (
                (arguments['x']! as num).toDouble(),
                (arguments['y']! as num).toDouble(),
              )
            : null,
      ),
    };
    final attachImage = arguments['image'] != false;
    if (attachImage && result.image != null) {
      payload['_imageContent'] = {
        'type': 'image',
        'mimeType': 'image/png',
        'data': base64Encode(result.image!),
      };
    }
    return payload;
  }

  Future<Map<String, Object?>> _preview(Map<String, Object?> arguments) async {
    final op = arguments['op'] ?? 'frame';
    if (op is! String) {
      throw const McpToolError('automation_preview needs op start|frame|stop');
    }
    final session = await _session(arguments);
    final driver = session.driver;
    if (driver is! OsWindowCapture) {
      throw const McpToolError(
        'automation_preview needs the OS tier (transport "osAccessibility")',
      );
    }
    final key = session.binding.name;
    switch (op) {
      case 'stop':
        _previewSessions.remove(key)?.timer?.cancel();
        return {'ok': true, 'op': 'stop'};
      case 'start':
        final windowId = arguments['windowId'];
        if (windowId is! int) {
          throw const McpToolError('automation_preview start needs windowId');
        }
        final intervalMs = arguments['intervalMs'] is int
            ? arguments['intervalMs']! as int
            : 500;
        final maxPx = arguments['maxPx'] is int
            ? arguments['maxPx']! as int
            : 640;
        _previewSessions.remove(key)?.timer?.cancel();
        final capture = driver as OsWindowCapture;
        final sessionPreview = _WindowPreviewSession(
          windowId: windowId,
          maxPx: maxPx,
          intervalMs: intervalMs,
          capture: capture,
        );
        _previewSessions[key] = sessionPreview;
        await sessionPreview.captureOnce();
        sessionPreview.timer = Timer.periodic(
          Duration(milliseconds: intervalMs),
          (_) => unawaited(sessionPreview.captureOnce()),
        );
        return {
          'ok': true,
          'op': 'start',
          'windowId': windowId,
          'intervalMs': intervalMs,
          'maxPx': maxPx,
        };
      case 'frame':
        final active = _previewSessions[key];
        if (active == null) {
          final windowId = arguments['windowId'];
          if (windowId is! int) {
            throw const McpToolError(
              'automation_preview frame needs an active preview or windowId',
            );
          }
          final maxPx = arguments['maxPx'] is int
              ? arguments['maxPx']! as int
              : 640;
          final bytes = await (driver as OsWindowCapture).windowScreenshot(
            windowId,
            maxPx: maxPx,
          );
          return {
            'ok': true,
            'op': 'frame',
            'windowId': windowId,
            'bytes': bytes.length,
            if (arguments['image'] == true)
              '_imageContent': {
                'type': 'image',
                'mimeType': 'image/png',
                'data': base64Encode(bytes),
              },
          };
        }
        final bytes = active.lastBytes;
        if (bytes == null) {
          await active.captureOnce();
        }
        final frame = active.lastBytes!;
        return {
          'ok': true,
          'op': 'frame',
          'windowId': active.windowId,
          'bytes': frame.length,
          if (arguments['image'] == true)
            '_imageContent': {
              'type': 'image',
              'mimeType': 'image/png',
              'data': base64Encode(frame),
            },
        };
      default:
        throw McpToolError('unknown automation_preview op: $op');
    }
  }

  Future<Map<String, Object?>> _verify(Map<String, Object?> arguments) async {
    final rawChecks = arguments['checks'];
    if (rawChecks is! List<Object?> || rawChecks.isEmpty) {
      throw const McpToolError('automation_verify needs a checks list');
    }
    final checks = [for (final raw in rawChecks) VerifyCheck.fromJson(raw)];
    final session = await _session(arguments);
    final snapshot = await session.driver.snapshot();
    final failures = [
      for (final check in checks)
        if (check.evaluate(snapshot, url: session.url) case final reason?)
          reason,
    ];
    return {
      'ok': failures.isEmpty,
      if (failures.isNotEmpty) 'failures': failures,
      'checks': checks.length,
    };
  }

  /// Every window the macOS bridge can name, off-Space ones included. A
  /// custom bridge without that capability answers with its on-screen
  /// list (visibility then stays unknown, and nothing is reported as
  /// off screen).
  static Future<List<OsWindowRecord>> _allWindows(
    MacosDriver macos,
    int pid,
  ) async {
    try {
      return await macos.windows(pid: pid, onScreenOnly: false);
    } on DriverUnsupportedException {
      return macos.windows(pid: pid);
    }
  }

  /// Whether [window] is known to be on the current Space; an unknown
  /// visibility is never read as off screen.
  static bool _isOnScreen(OsWindowRecord window) =>
      window is! MacosWindow || window.onScreen != false;

  /// Identity of a rendered state for the `expectChange` verdict: the
  /// ordered role/name/value triple of every node, and the node count.
  ///
  /// Deliberately coarse — it answers "did the surface move?" and never
  /// pretends to diff. Refs are left out because a tier may renumber them
  /// per snapshot (a renumbering is not a change the caller made).
  static String _stateFingerprint(Snapshot snapshot) {
    final buffer = StringBuffer()..write('${snapshot.nodes.length}|');
    for (final node in snapshot.nodes) {
      buffer
        ..write(node.role)
        ..write('\u0001')
        ..write(node.name ?? '')
        ..write('\u0001')
        ..write(node.value ?? '')
        ..write('\u0002');
    }
    return buffer.toString();
  }

  Future<Map<String, Object?>> _screenshot(
    Map<String, Object?> arguments,
  ) async {
    final session = await _session(arguments);
    final driver = session.driver;
    final maxPx = arguments['maxPx'] is int ? arguments['maxPx']! as int : 0;
    final imageBlocks = <Map<String, Object?>>[];

    if (arguments['listWindows'] == true) {
      if (driver is! OsWindowCapture) {
        throw const McpToolError(
          'listWindows needs the OS tier (transport "osAccessibility")',
        );
      }
      final pid = arguments['pid'] is int ? arguments['pid']! as int : 0;
      final onScreenOnly = arguments['onScreenOnly'] != false;
      // The macOS bridge names off-Space and hidden windows too: read the
      // full list once, answer the slice the caller asked for, and always
      // say how many were left out. An on-screen-only answer used to read
      // as "this application has no window" for a window on another
      // Space — the wrong conclusion from a correct list.
      final List<OsWindowRecord> known;
      if (driver case final MacosDriver macos) {
        known = await _allWindows(macos, pid);
      } else {
        known = await (driver as OsWindowCapture).windows(pid: pid);
      }
      final offScreen = known.where((window) => !_isOnScreen(window)).length;
      final windows = onScreenOnly
          ? known.where(_isOnScreen).toList(growable: false)
          : known;
      return {
        'windows': [
          for (final window in windows)
            {
              'windowId': window.windowId,
              'pid': window.pid,
              'name': window.name,
              if (window.bounds != null)
                'bounds': {
                  'left': window.bounds!.left,
                  'top': window.bounds!.top,
                  'width': window.bounds!.width,
                  'height': window.bounds!.height,
                },
              if (window case final MacosWindow own when own.onScreen != null)
                'onScreen': own.onScreen,
            },
        ],
        'onScreenOnly': onScreenOnly,
        if (onScreenOnly && offScreen > 0) 'offScreenWindows': offScreen,
        if (onScreenOnly && offScreen > 0)
          'note':
              '$offScreen window(s) of '
              '${pid == 0 ? 'these applications' : 'pid $pid'} are off '
              'screen (another Space, Stage Manager, minimized, hidden) '
              'and are not listed: pass onScreenOnly: false — they still '
              'capture and click by windowId',
      };
    }

    final path = arguments['path'];
    Uint8List bytes;
    // The ADR 0064 amendment (measured 2026-11-25): an APP ANCHOR names a
    // surface, so it must capture THAT application's window. It used to
    // fall through to the main-display grab, which silently returned the
    // frontmost window — an anchored "look at app X" answered with a
    // picture of some other app, and never handed back the windowId the
    // window-local click path needs. Refuse-not-degrade: an anchor with
    // no window refuses and names `listWindows`, never a display frame
    // passed off as the app.
    Map<String, Object?> windowFacts = const {};
    if (arguments['windowId'] != null) {
      if (arguments['windowId'] is! int) {
        throw const McpToolError('windowId must be an integer');
      }
      if (driver is! OsWindowCapture) {
        throw const McpToolError(
          'windowId needs the OS tier (transport "osAccessibility")',
        );
      }
      if (path is! String || path.isEmpty) {
        throw const McpToolError('automation_screenshot needs a path');
      }
      bytes = await (driver as OsWindowCapture).windowScreenshot(
        arguments['windowId']! as int,
        maxPx: maxPx,
      );
      windowFacts = {'surface': 'window', 'windowId': arguments['windowId']};
    } else if (arguments['app'] != null) {
      if (path is! String || path.isEmpty) {
        throw const McpToolError('automation_screenshot needs a path');
      }
      // `OsWindowCapture` is the window-surface face of a driver; the
      // explicit cast is this file's existing pattern for it.
      if (driver is! OsWindowCapture) {
        throw const McpToolError(
          'an app anchor captures that application\'s window; it needs the '
          'OS tier (transport "osAccessibility") — this transport has no '
          'window surface',
        );
      }
      final capture = driver as OsWindowCapture;
      final anchoredPid = driver is MacosDriver ? (driver.targetPid ?? 0) : 0;
      if (anchoredPid == 0) {
        throw const McpToolError(
          'the app anchor did not resolve to one running pid — pass '
          'app: {pid: N} or capture an explicit windowId',
        );
      }
      final known = driver is MacosDriver
          ? await _allWindows(driver, anchoredPid)
          : await capture.windows(pid: anchoredPid);
      if (known.isEmpty) {
        throw McpToolError(
          'the anchored app (pid $anchoredPid) has no window to capture — '
          'call automation_screenshot with {listWindows: true, pid: '
          '$anchoredPid, onScreenOnly: false} to see what the window '
          'server holds',
        );
      }
      // The app's main window: on-screen first (an off-Space window still
      // captures, but the visible one is what the caller means), then the
      // largest area — a panel or a tooltip is never the surface.
      double area(OsWindowRecord window) =>
          (window.bounds?.width ?? 0) * (window.bounds?.height ?? 0);
      final visible = known.where(_isOnScreen).toList(growable: false);
      final candidates = visible.isEmpty ? known : visible;
      // A plain loop, not reduce: `candidates` carries the driver's own
      // runtime list type (MacosWindow), and reduce's combiner is
      // invariant — the typed fold is clearer and avoids the variance.
      var main = candidates.first;
      for (final window in candidates) {
        if (area(window) > area(main)) main = window;
      }
      bytes = await capture.windowScreenshot(main.windowId, maxPx: maxPx);
      windowFacts = {
        'surface': 'window',
        'windowId': main.windowId,
        'window': main.name,
        if (main.bounds != null)
          'bounds': {
            'left': main.bounds!.left,
            'top': main.bounds!.top,
            'width': main.bounds!.width,
            'height': main.bounds!.height,
          },
        if (candidates.length > 1) 'otherWindows': candidates.length - 1,
        if (visible.isEmpty) 'windowOffScreen': true,
        // The coordinates a window-local click needs, spelled out: the
        // whole point of handing back a windowId.
        'clickWith': {
          'action': 'clickAt',
          'windowId': main.windowId,
          'pixelInjection': true,
        },
      };
    } else {
      if (path is! String || path.isEmpty) {
        throw const McpToolError('automation_screenshot needs a path');
      }
      // The options are the agent's explicit request: a tier that cannot
      // honor one refuses (and names the route out) rather than quietly
      // returning a cheaper frame.
      final request = CaptureRequest.fromArguments(arguments);
      try {
        bytes = await request.capture(driver);
      } on DriverUnsupportedException catch (error) {
        throw McpToolError(
          'automation_screenshot: ${error.message}',
          details: error.details,
        );
      } on SpecViolationException catch (error) {
        throw McpToolError(
          'automation_screenshot: ${error.violations.join("; ")}',
        );
      }
    }

    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
    // Opt-in image block (ADR 0052: images are enrichment, not the
    // primary channel) — agents that render them read it from content,
    // everyone else ignores it.
    if (arguments['image'] == true) {
      imageBlocks.add({
        'type': 'image',
        'mimeType': 'image/png',
        'data': base64Encode(bytes),
      });
    }
    return {
      'ok': true,
      'path': file.path,
      'bytes': bytes.length,
      ...windowFacts,
      // What the frame IS, when the tier can say: an app that is not on
      // screen stops rendering and hands back its last frame, which reads
      // exactly like "the UI did not change" (measured 2026-11-26).
      if (driver case final CaptureProvenance provenance)
        if (provenance.lastCaptureFacts case final facts? when facts.isNotEmpty)
          'captureFacts': facts,
      if (imageBlocks.isNotEmpty) '_imageContent': imageBlocks.single,
    };
  }

  Future<Map<String, Object?>> _validatePlan(
    Map<String, Object?> arguments,
  ) async {
    final path = _planPath(arguments);
    try {
      final plan = await AutomationPlan.load(path);
      return {
        'ok': true,
        'plan': path,
        'scenarios': plan.scenarios.keys.toList(),
      };
    } on SpecViolationException catch (error) {
      return {'ok': false, 'plan': path, 'violations': error.violations};
    }
  }

  Future<Map<String, Object?>> _runPlan(Map<String, Object?> arguments) async {
    final path = _planPath(arguments);
    final plan = await AutomationPlan.load(path);
    final overrides = (arguments['set'] as Map<Object?, Object?>? ?? const {})
        .map((key, value) => MapEntry('$key', '$value'));
    final report = await PlanRunner().run(
      plan,
      scenarioName: arguments['scenario'] as String?,
      sessionOverrides: overrides,
      outDir: arguments['out'] as String?,
    );
    return report.toJson();
  }

  String _planPath(Map<String, Object?> arguments) {
    final path = arguments['plan'];
    if (path is! String || path.isEmpty) {
      throw const McpToolError('a plan file path is required');
    }
    return path;
  }

  /// Submit-and-detach plan execution (ADR 0064's resident job plane):
  /// the call returns a jobId immediately; the serve process runs the
  /// job FIFO and persists every transition under the jobs directory.
  Future<Map<String, Object?>> _runBackground(
    Map<String, Object?> arguments,
  ) async {
    final path = _planPath(arguments);
    final overrides = (arguments['set'] as Map<Object?, Object?>? ?? const {})
        .map((key, value) => MapEntry('$key', '$value'));
    final job = _jobs.submit(
      planPath: path,
      scenario: arguments['scenario'] is String
          ? arguments['scenario'] as String
          : null,
      overrides: overrides,
      outDir: arguments['out'] is String ? arguments['out'] as String : null,
    );
    return {
      'jobId': job.id,
      'status': job.status,
      'jobsDirectory': _jobsDirectory,
    };
  }

  /// One job's record: status while in flight, the full run report when
  /// done. Reads persisted receipts too, so results survive a serve
  /// restart.
  Future<Map<String, Object?>> _jobStatus(
    Map<String, Object?> arguments,
  ) async {
    final id = arguments['jobId'];
    if (id is! String || id.isEmpty) {
      throw const McpToolError('automation_job needs a jobId');
    }
    final job = _jobs.status(id);
    if (job == null) {
      throw McpToolError('unknown job: $id');
    }
    return job.toJson();
  }

  /// The self-description surface (ADR 0003): what tiers this server
  /// sees, which verbs work where, how the browser tier is configured.
  /// Read-only, attaches nothing, prompts no TCC consent. The one call
  /// that replaces capability discovery by trial-and-error.
  Future<Map<String, Object?>> _capabilities() async {
    final browser = _configuredBrowser();
    final cdp = _endpoints[AutomationTransport.cdp];
    String? handleEndpoint;
    if (cdp == null && browserHandle != null && handlesDirectory != null) {
      handleEndpoint = browser?.endpoint.toString();
    }
    return {
      'serve': {
        'defaultTransport': _defaultTransport.name,
        'platform': Platform.operatingSystem,
        'affinity':
            'instrumented-only verbs (${instrumentedAffinityVerbs.join(", ")}) '
            'attach to the configured browser tier when the default is '
            'the desktop tier; override per call with transport/endpoint',
      },
      'tiers': {
        'cdp': await _tierRecord(
          AutomationTransport.cdp,
          probePath: '/json/version',
          browserField: 'Browser',
        ),
        'webdriver': await _tierRecord(
          AutomationTransport.webdriver,
          probePath: '/status',
        ),
        'osAccessibility': {
          'endpointFree': true,
          'verbs': [
            'observe',
            'click',
            'setValue',
            'elementAction',
            'clickAt',
            'moveTo',
            'drag',
            'type',
            'key',
            'scroll',
            'navigate (opens the system browser — untracked)',
            'screenshot',
            'listApps',
            'listWindows',
            'computer',
          ],
          'refuses': ['evaluate', 'invoke'],
          'computerUse': {
            'osWindowPixelInjection': Platform.isMacOS,
            'schema': 'openai-computer-v1-compatible',
            'consent': [
              for (final kind in computerUseOsConsentWireNames) kind.wireName,
            ],
          },
        },
        // ADR 0009: on macOS, Safari app anchors and untracked navigates
        // land on the tracked safaridriver session (semantic scrape
        // snapshots; one-time `sudo safaridriver --enable`).
        if (Platform.isMacOS)
          'safari': {
            'autoRoute':
                _defaultTransport == AutomationTransport.osAccessibility,
            'configuredWebdriver':
                _endpoints[AutomationTransport.webdriver] != null,
            'spawned': _safariEndpoint != null,
            'oneTimeSetup': 'sudo safaridriver --enable',
          },
      },
      'routing': {
        'instrumentedAffinityVerbs': instrumentedAffinityVerbs.toList(),
        // ADR 0012: `invoke` prefers the native app-tool channel.
        'nativeAppTierConfigured': _configuredNativeApp() != null,
        if (_configuredNativeApp() != null)
          'nativeAppTier': {
            'transport': AutomationTransport.vmService.name,
            'endpoint': '${_configuredNativeApp()}',
            'verb': 'invoke',
          },
        'browserTierConfigured': browser != null,
        if (browser != null)
          'browserTier': {
            'transport': browser.transport.name,
            'endpoint': '${browser.endpoint}',
          },
      },
      'openUrl': {
        'supported': Platform.isMacOS || Platform.isLinux || Platform.isWindows,
        'schemes': systemOpenUrlSchemes.toList(),
      },
      if (browserHandle != null || handlesDirectory != null)
        'handles': {
          if (handlesDirectory != null) 'dir': handlesDirectory,
          if (browserHandle != null) 'browserHandle': browserHandle,
          if (handleEndpoint != null) 'resolvedEndpoint': handleEndpoint,
        },
      'coldStart':
          'Desktop tier works immediately (macOS AX needs the '
          'Accessibility TCC grant for the host process). For a drivable '
          'browser: start one with a debug port (e.g. chromium '
          '--remote-debugging-port=9222, or moli serve) and configure '
          'it via --cdp, env UNIVERSAL_AUTOMATION_CDP, or '
          '--handles-dir + --browser-handle.',
    };
  }

  /// One tier's configuration + liveness record. The probe is a single
  /// short GET (2 s); an unreachable endpoint is an honest fact, not an
  /// error — the tier simply cannot be attached until it answers.
  Future<Map<String, Object?>> _tierRecord(
    AutomationTransport transport, {
    required String probePath,
    String? browserField,
  }) async {
    final endpoint = _endpoints[transport];
    if (endpoint == null) return {'configured': false};
    Map<String, Object?> probe;
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 2);
      try {
        final request = await client
            .getUrl(endpoint.replace(path: probePath))
            .timeout(const Duration(seconds: 2));
        final response = await request.close().timeout(
          const Duration(seconds: 2),
        );
        final body = await utf8.decoder.bind(response).join();
        probe = {
          'reachable': response.statusCode == 200,
          'status': response.statusCode,
          if (response.statusCode == 200 && browserField != null)
            ...() {
              try {
                final decoded = jsonDecode(body);
                final browserName = decoded is Map<Object?, Object?>
                    ? decoded[browserField]
                    : null;
                return {if (browserName != null) 'browser': '$browserName'};
              } on FormatException {
                return const <String, Object?>{};
              }
            }(),
        };
      } finally {
        client.close(force: true);
      }
    } on Object catch (error) {
      probe = {'reachable': false, 'error': '$error'};
    }
    return {'configured': true, 'endpoint': '$endpoint', 'probe': probe};
  }

  /// The tool descriptors (name, description, JSON Schema input).
  static List<Map<String, Object?>> toolDescriptors() {
    final transportOverride = {
      'agentId': {
        'type': 'string',
        'description':
            'Event-plane identity for this call (ADR 0010): whose cursor '
            'the lens shows and whom receipts name. Defaults to the MCP '
            'clientInfo name; a plain string works for code callers.',
      },
      'transport': {
        'type': 'string',
        'enum': ['cdp', 'webdriver', 'osAccessibility', 'vmService'],
        'description':
            'Overrides the serve transport for this call. '
            'osAccessibility is the desktop tier (macOS AX): semantic '
            'verbs (click/setValue/elementAction) act below the focus '
            'layer on background apps; global-event verbs (type/key/'
            'scroll/clickAt/moveTo/drag) need the target frontmost or an '
            'explicit foreground opt-in (ADR 0064).',
      },
      'app': {
        'type': 'object',
        'description':
            'OS tier: anchor to one running application instead of the '
            'focused one — {pid} | {bundleId} | {name}. Discover rows '
            'via automation_list_apps. Anchored sessions read and act on '
            'the app in background.',
        'properties': {
          'pid': {'type': 'integer'},
          'bundleId': {'type': 'string'},
          'name': {'type': 'string'},
        },
      },
      'endpoint': {
        'type': 'string',
        'description':
            'CDP/WebDriver HTTP base (e.g. http://127.0.0.1:9222); '
            'defaults to the serve --cdp endpoint',
      },
      // The browser-tab selector: which page target the CDP tier attaches
      // to. A browser with several tabs open lists them all, so "the
      // first one" is a guess — the selector makes the choice explicit
      // and refuses when it cannot be resolved.
      'targetId': {
        'type': 'string',
        'description':
            'CDP tier: attach to this page target id (a browser tab).',
      },
      'targetUrl': {
        'type': 'string',
        'description':
            'CDP tier: attach to the page target whose URL contains this.',
      },
      'targetTitle': {
        'type': 'string',
        'description':
            'CDP tier: attach to the page target whose title contains this.',
      },
    };
    Map<String, Object?> tool(
      String name,
      String description,
      Map<String, Object?> inputSchema,
    ) => {'name': name, 'description': description, 'inputSchema': inputSchema};
    return [
      tool(
        'automation_observe',
        'Capture a semantic (accessibility) snapshot of an automated '
            'surface. Read-only; the observe half of observe/act/verify. '
            'Over the desktop tier this is the focused application\'s tree. '
            'Pass `view` (identifierPrefix/subtreeOf/fields/maxNodes/panes) '
            'to get a rendered, ref-stable observation instead of the raw '
            'tree; pass `diff: true` to also get +/-/~ rows against the '
            'session\'s previous viewed observation. On the macOS tier '
            'read `diagnosis` before concluding anything from an empty or '
            'menu-only tree: it names the state (a window on another '
            'Space leaves the tree entirely; a visible Chromium/Electron '
            'window is an empty shell until its tree materializes) and '
            'the route out — an absent window is not a closed window.',
        {
          'type': 'object',
          'properties': {
            ...transportOverride,
            'at': {
              'type': 'object',
              'properties': {
                'x': {'type': 'number'},
                'y': {'type': 'number'},
              },
              'required': ['x', 'y'],
              'description':
                  'Ground this surface point to the innermost node '
                  'covering it (ADR 0053)',
            },
            'view': {
              'type': 'object',
              'description':
                  'SemanticView wire form: fields (role/name/value/'
                  'bounds), subtreeOf (a ref like s_3 or an identifier), '
                  'identifierPrefix, maxNodes, panes {name: view}.',
            },
            'diff': {
              'type': 'boolean',
              'description':
                  'With view: also return the delta against this '
                  "session's previous viewed observation.",
            },
            'preferWebContent': {
              'type': 'boolean',
              'description':
                  'macOS OS tier: prefer AXWebArea subtree when walking '
                  '(default true). Set false for full-application trees.',
            },
            'waitForTreeMs': {
              'type': 'integer',
              'description':
                  'macOS tier with an app anchor: ask that app to expose '
                  'its AX tree without activating it, then re-observe '
                  'until a control appears or the budget is spent '
                  '(max 5000). The receipt answers focusChanged: false. '
                  'This is the background route out of an empty tree — '
                  'foreground: true is an explicit last resort.',
            },
          },
        },
      ),
      tool(
        'automation_act',
        'Perform one intent-level action: navigate | click | type | '
            'setValue | elementAction | key | scroll | evaluate | invoke | '
            'console. setValue/elementAction are the semantic write path '
            '(ADR 0064): they act on the element below the focus layer, '
            'valid on background applications — prefer them over type/key '
            'for text and confirmations. Global-event verbs on a background '
            'target refuse with foregroundRequired unless foreground: true '
            '(then the anchor is activated and the retry recorded). Tier '
            'notes: navigate/evaluate/invoke/console have no desktop-tier '
            'surface — on an osAccessibility server, `invoke` affinity-'
            'routes to a configured native Flutter app over the VM '
            'service first (ADR 0012, no web/webview); navigate/evaluate/'
            'console follow a configured browser tier instead (routedTo '
            'says so). With neither configured, navigate opens the OS '
            'default browser (untracked surface) and evaluate/invoke/'
            'console refuse. evaluate returns '
            'the expression\'s value as `result` (unserializable values as '
            'a type/description descriptor; a page exception as '
            'ok:false + error details). console returns and clears the '
            'buffered console output and page errors; navigate/evaluate '
            'results append the last ~50 entries as `console`. Optional '
            'behavior profile dispatches with ADR 0044 dynamics '
            '(event-stream verbs only). returnState attaches the '
            'post-action state render — the act loop\'s closing read in '
            'one call.',
        {
          'type': 'object',
          'required': ['action'],
          'properties': {
            'action': {
              'type': 'string',
              'enum': [
                'navigate',
                'click',
                'clickAt',
                'moveTo',
                'drag',
                'type',
                'setValue',
                'elementAction',
                'key',
                'scroll',
                'evaluate',
                'invoke',
                'console',
              ],
            },
            'url': {
              'type': 'string',
              'description':
                  'navigate: absolute URL (desktop tier opens it in the '
                  'system browser; schemes http/https/file/mailto only)',
            },
            'css': {'type': 'string'},
            'role': {'type': 'string'},
            'text': {'type': 'string'},
            'value': {
              'type': 'string',
              'description':
                  'setValue: the full replacement value for the element',
            },
            'elementAction': {
              'type': 'string',
              'description':
                  'elementAction: the advertised action name (AXConfirm, '
                  'AXShowMenu, …) — read axActions from the snapshot',
            },
            'foreground': {
              'type': 'boolean',
              'description':
                  'Explicit opt-in to steal focus: activate the anchored '
                  'app and retry a focus-refused global verb once '
                  '(ADR 0064 ladder; default false = refuse)',
            },
            'submit': {'type': 'boolean'},
            'key': {'type': 'string'},
            'direction': {
              'type': 'string',
              'enum': ['up', 'down', 'left', 'right'],
            },
            'distance': {'type': 'number'},
            'expression': {'type': 'string'},
            'x': {
              'type': 'number',
              'description': 'clickAt/moveTo: viewport X coordinate',
            },
            'y': {
              'type': 'number',
              'description': 'clickAt/moveTo: viewport Y coordinate',
            },
            'windowId': {
              'type': 'integer',
              'description':
                  'clickAt: window-local coordinates (semantic AXPress '
                  'by default; pair with pixelInjection for computer-use)',
            },
            'pixelInjection': {
              'type': 'boolean',
              'description':
                  'clickAt with windowId: real pointer events to the pid — '
                  'abandons the background guarantee (needs the window on '
                  'the current Space); the receipt answers '
                  'focusCost: stealsFocus',
            },
            'fromX': {'type': 'number', 'description': 'drag: press X'},
            'fromY': {'type': 'number', 'description': 'drag: press Y'},
            'toX': {'type': 'number', 'description': 'drag: release X'},
            'toY': {'type': 'number', 'description': 'drag: release Y'},
            'button': {
              'type': 'string',
              'enum': ['left', 'right', 'middle'],
              'description': 'pointer button for coordinate verbs',
            },
            'clickCount': {
              'type': 'integer',
              'description': 'clickAt: 2 = double-click, 3 = triple',
            },
            'modifiers': {
              'type': 'array',
              'items': {
                'type': 'string',
                'enum': ['shift', 'control', 'alt', 'meta'],
              },
              'description': 'Keyboard chord for clickAt/drag/key (ADR 0053)',
            },
            'name': {
              'type': 'string',
              'description':
                  'click accessible name, or catalog action name for invoke',
            },
            'args': {'type': 'object'},
            'returnState': {
              'type': 'boolean',
              'description':
                  'Return the post-action semantic state render with the '
                  'result.',
            },
            'expectChange': {
              'type': 'boolean',
              'description':
                  'Falsify the action: fingerprint the semantic state before '
                  'and after, and answer ok:false / reason:noChange when the '
                  'tree did not move. A dispatch receipt is not a hit (a tap '
                  'on a scrolled-out node is the measured case).',
            },
            'settleMs': {
              'type': 'integer',
              'description':
                  'expectChange: how long to wait before the closing read '
                  '(default 400) so a rebuild or short animation is not read '
                  'as nothing happening.',
            },
            ...transportOverride,
            'profile': {
              'description':
                  "'humanPrior' or a canonical BehaviorProfile object",
            },
            'seed': {'type': 'integer'},
          },
        },
      ),
      tool(
        'automation_verify',
        'Assert post-conditions against one fresh snapshot: checks are '
            '{exists: {role?, name?, nameContains?}} | {absent: {...}} | '
            '{value: {locator: {...}, equals?|contains?}} | {urlContains: s}.',
        {
          'type': 'object',
          'required': ['checks'],
          'properties': {
            'checks': {
              'type': 'array',
              'items': {'type': 'object'},
            },
            ...transportOverride,
          },
        },
      ),
      tool(
        'automation_screenshot',
        'Capture one PNG frame to a local file path. `windowId` scopes '
            'the capture to one window (OS tier); `image` attaches the PNG '
            'as an opt-in image content block; `maxPx` caps the long side '
            'in pixels. `fullPage` captures beyond the viewport (a '
            'scrolling tier only); `format`/`quality` choose the encoding '
            '(png is lossless, jpeg is smaller). A tier that cannot honor '
            'an option refuses and names the route out.',
        {
          'type': 'object',
          'required': ['path'],
          'properties': {
            'path': {'type': 'string'},
            'windowId': {
              'type': 'integer',
              'description':
                  'Capture this window instead of the display (OS tier; '
                  'discover ids via listWindows). A window on another '
                  'Space or hidden still captures.',
            },
            'listWindows': {
              'type': 'boolean',
              'description':
                  'List capturable windows (OS tier) instead of '
                  'capturing. Lists ON-SCREEN windows only by default and '
                  'reports how many are off screen: a window on another '
                  'Space, staged away, minimized or hidden is not a '
                  'missing window — pass onScreenOnly: false to see it.',
            },
            'pid': {
              'type': 'integer',
              'description':
                  'With listWindows: only the windows of this application '
                  '(0 = every regular application).',
            },
            'onScreenOnly': {
              'type': 'boolean',
              'description':
                  'With listWindows: false also lists windows on other '
                  'Spaces and hidden ones (each carries an onScreen '
                  'flag). Default true.',
            },
            'image': {
              'type': 'boolean',
              'description':
                  'Attach the PNG as an image content block '
                  '(opt-in; many agents prefer the semantic channel)',
            },
            'maxPx': {
              'type': 'integer',
              'description':
                  'Cap the long side in pixels (e.g. 1024). The image is '
                  'scaled at capture time, so this is quality-preserving: '
                  'a vision model resizes large images down anyway.',
            },
            'fullPage': {
              'type': 'boolean',
              'description':
                  'Capture the whole scrollable surface, not just the '
                  'visible viewport (a scrolling tier only).',
            },
            'format': {
              'type': 'string',
              'enum': ['png', 'jpeg'],
              'description':
                  'Encoding of the capture. png is lossless (default); '
                  'jpeg is much smaller for UI content.',
            },
            'quality': {
              'type': 'integer',
              'description':
                  'JPEG quality 1..100 (jpeg only). Higher keeps more '
                  'detail at the cost of size.',
            },
            ...transportOverride,
          },
        },
      ),
      tool(
        'automation_preview',
        'Poll a window preview stream for background observation (ADR 0065). '
            'op start begins interval capture; frame returns the latest PNG; '
            'stop cancels the session poll.',
        {
          'type': 'object',
          'properties': {
            ...transportOverride,
            'op': {
              'type': 'string',
              'enum': ['start', 'frame', 'stop'],
            },
            'windowId': {'type': 'integer'},
            'intervalMs': {'type': 'integer'},
            'maxPx': {'type': 'integer'},
            'image': {'type': 'boolean'},
          },
          'required': ['op'],
        },
      ),
      tool(
        'automation_computer',
        'OpenAI-style computer-use loop on a bound OS window (UA ADR 0008): '
            'bind, screenshot (image block + width/height/scale), '
            'click/double_click/move/drag/scroll in image pixel space, '
            'type/keypress via pid delivery — no focus steal. Missing TCC '
            'grants refuse with remedy automation_request_consent.',
        {
          'type': 'object',
          'required': ['action'],
          'properties': {
            ...transportOverride,
            'action': {
              'type': 'string',
              'enum': [
                'bind',
                'unbind',
                'screenshot',
                'click',
                'double_click',
                'move',
                'drag',
                'scroll',
                'type',
                'keypress',
                'wait',
              ],
            },
            'app': {
              'type': 'object',
              'description': 'Anchor {pid|bundleId|name} before bind/act',
            },
            'windowId': {'type': 'integer'},
            'x': {'type': 'number'},
            'y': {'type': 'number'},
            'fromX': {'type': 'number'},
            'fromY': {'type': 'number'},
            'toX': {'type': 'number'},
            'toY': {'type': 'number'},
            'dx': {'type': 'number'},
            'dy': {'type': 'number'},
            'text': {'type': 'string'},
            'key': {'type': 'string'},
            'button': {
              'type': 'string',
              'enum': ['left', 'right', 'middle'],
            },
            'modifiers': {
              'type': 'array',
              'items': {'type': 'string'},
            },
            'maxPx': {'type': 'integer'},
            'image': {
              'type': 'boolean',
              'description':
                  'Attach PNG image block on screenshot (default true)',
            },
            'ms': {
              'type': 'integer',
              'description': 'wait: milliseconds (max 5000)',
            },
          },
        },
      ),
      tool(
        'automation_list_apps',
        'List running, anchorable applications (macOS tier): pid, name, '
            'bundleId, active, hidden. Feed a row into any OS-tier call\'s '
            '`app` argument to anchor that application — observation and '
            'semantic actions then work in background without stealing '
            'focus (ADR 0064).',
        {
          'type': 'object',
          'properties': {...transportOverride},
        },
      ),
      tool(
        'automation_presence',
        'Read the event plane (ADR 0010): who is acting on which surface '
            'right now — per-agent surface key, pointer, last verb, last '
            'receipt line, timestamp. Tiny structured JSON (KB-scale, '
            'never frame bytes): the lens host polls this to draw agent '
            'pointers and labels. Collisions are soft warnings only in '
            'v1 — this verb never claims or reserves a surface.',
        {
          'type': 'object',
          'properties': {
            'agentId': {
              'type': 'string',
              'description':
                  'Filter to one agent: returns its record plus the '
                  'others currently on the same surface. Omit for all '
                  'records (oldest update first).',
            },
          },
        },
      ),
      tool(
        'automation_request_consent',
        'Ask the operating system for a consent grant the OS tier needs '
            '(macOS: "accessibility" for reading and driving the app tree, '
            '"screenRecording" for capturing pixels). The OS shows its own '
            'prompt; the result reports whether the grant is now held. '
            'Explicit by design — a capture never triggers the prompt '
            'itself.',
        {
          'type': 'object',
          'required': ['kind'],
          'properties': {
            'kind': {
              'type': 'string',
              'enum': ['accessibility', 'screenRecording'],
              'description': 'Which OS grant to ask for.',
            },
            ...transportOverride,
          },
        },
      ),
      tool(
        'automation_validate_plan',
        'Validate a declarative plan document (.yaml/.yml/.json) '
            'fail-closed: every violation is reported, nothing attaches.',
        {
          'type': 'object',
          'required': ['plan'],
          'properties': {
            'plan': {'type': 'string'},
          },
        },
      ),
      tool(
        'automation_run_plan',
        'Run a scenario of a declarative plan: sessions attach lazily, '
            'steps run in order, the report is structured JSON with per-step '
            'status and behavior receipts.',
        {
          'type': 'object',
          'required': ['plan'],
          'properties': {
            'plan': {'type': 'string'},
            'scenario': {'type': 'string'},
            'out': {
              'type': 'string',
              'description': 'output directory for screenshots and receipts',
            },
            'set': {
              'type': 'object',
              'description':
                  'session handle overrides: {handleName: endpointUri}',
            },
          },
        },
      ),
      tool(
        'automation_run_background',
        'Submit a plan run to the resident job plane and detach '
            '(ADR 0064): returns a jobId immediately; the serve process '
            'executes jobs FIFO and persists receipts. Poll with '
            'automation_job. This is the background-connection shape: the '
            'client is a control plane, the serve process owns execution.',
        {
          'type': 'object',
          'required': ['plan'],
          'properties': {
            'plan': {'type': 'string'},
            'scenario': {'type': 'string'},
            'out': {
              'type': 'string',
              'description': 'output directory for screenshots and receipts',
            },
            'set': {
              'type': 'object',
              'description':
                  'session handle overrides: {handleName: endpointUri}',
            },
          },
        },
      ),
      tool(
        'automation_capabilities',
        'Report what this server can reach before any attach: the default '
            'transport, per-tier endpoints with a short reachability probe '
            '(cdp /json/version, webdriver /status), the desktop tier\'s '
            'verb set (navigate opens the system browser there), the '
            'instrumented-affinity routing set (navigate/evaluate/invoke '
            'follow a configured browser tier), open-url scheme allowlist, '
            'and handle configuration. Read-only; call this first when '
            'unsure which tier a verb will take.',
        {'type': 'object', 'properties': <String, Object?>{}},
      ),
      tool(
        'automation_job',
        'One background job\'s record: status (queued|running|succeeded|'
            'failed) while in flight, the full run report when done. Reads '
            'persisted receipts, so results survive a serve restart.',
        {
          'type': 'object',
          'required': ['jobId'],
          'properties': {
            'jobId': {'type': 'string'},
          },
        },
      ),
    ];
  }

  static Map<String, Object?> _result(Object? id, Object? result) => {
    'jsonrpc': '2.0',
    'id': id,
    'result': result,
  };

  static Map<String, Object?> _error(Object? id, int code, String message) => {
    'jsonrpc': '2.0',
    'id': id,
    'error': {'code': code, 'message': message},
  };
}

/// A tool-level failure surfaced as an MCP result with `isError: true`.
class McpToolError implements Exception {
  /// Creates the error. [details] rides as a second JSON content block
  /// (ADR 0003) so agents get machine-readable remedies, not just prose.
  const McpToolError(this.message, {this.details});

  /// Human-readable message.
  final String message;

  /// Structured details (kind, remedy, locator, …); may be empty.
  final Map<String, Object?>? details;

  @override
  String toString() => message;
}

/// Runs the stdio loop: reads newline-delimited JSON-RPC from [stdin],
/// writes responses to [stdout]. Returns when stdin closes.
Future<void> serveMcpStdio({
  Uri? defaultEndpoint,
  Map<AutomationTransport, Uri> endpoints = const {},
  AutomationTransport defaultTransport = AutomationTransport.cdp,
  Map<String, String> overrides = const {},
  Map<AutomationTransport, DriverFactory>? factories,
  String? jobsDirectory,
  String? handlesDirectory,
  String? browserHandle,
}) async {
  final server = ToolkitMcpServer(
    defaultEndpoint: defaultEndpoint,
    endpoints: endpoints,
    defaultTransport: defaultTransport,
    overrides: overrides,
    factories: factories,
    jobsDirectory: jobsDirectory,
    handlesDirectory: handlesDirectory,
    browserHandle: browserHandle,
  );
  final lines = stdin.transform(utf8.decoder).transform(const LineSplitter());
  try {
    await for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      Map<String, Object?> message;
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is! Map<String, Object?>) {
          stdout.writeln(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': null,
              'error': {'code': -32600, 'message': 'not a request object'},
            }),
          );
          continue;
        }
        message = decoded;
      } on FormatException catch (error) {
        stdout.writeln(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': null,
            'error': {
              'code': -32700,
              'message': 'parse error: ${error.message}',
            },
          }),
        );
        continue;
      }
      final response = await server.handle(message);
      for (final notice in server.takeOutbound()) {
        stdout.writeln(jsonEncode(notice));
      }
      if (response != null) {
        stdout.writeln(jsonEncode(response));
      }
      await stdout.flush();
    }
  } finally {
    // A lazily spawned Safari driver process must not outlive the serve
    // (ADR 0009): stop it with the loop, even on a mid-message abort.
    await server.dispose();
  }
}

/// Binds a loopback HTTP server exposing the same toolkit as MCP over
/// HTTP: `POST /mcp` with one JSON-RPC message per request, one JSON
/// response per reply (the stateless shape of the MCP streamable-HTTP
/// transport). Stdio writes list-changed notices; HTTP accepts
/// `notifications/initialized` with 202 and does not push them.
///
/// Loopback only. For remote clients (e.g. the ChatGPT connector, which
/// requires a public HTTPS origin) front it with a tunnel deliberately —
/// the surface can drive real UIs.
/// Loopback MCP server plus the toolkit it disposes when the process stops.
final class McpHttpServer {
  McpHttpServer(this._http, this._toolkit);

  final HttpServer _http;
  final ToolkitMcpServer _toolkit;

  /// Bound loopback port.
  int get port => _http.port;

  /// Cancels preview timers, disposes drivers, and closes the socket.
  Future<void> close({bool force = false}) async {
    _toolkit.cancelPreviews();
    await _toolkit.dispose();
    await _http.close(force: force);
  }
}

Future<McpHttpServer> startMcpHttp({
  required int port,
  Uri? defaultEndpoint,
  Map<AutomationTransport, Uri> endpoints = const {},
  AutomationTransport defaultTransport = AutomationTransport.cdp,
  Map<String, String> overrides = const {},
  Map<AutomationTransport, DriverFactory>? factories,
  String? jobsDirectory,
  String? handlesDirectory,
  String? browserHandle,
}) async {
  final server = ToolkitMcpServer(
    defaultEndpoint: defaultEndpoint,
    endpoints: endpoints,
    defaultTransport: defaultTransport,
    overrides: overrides,
    factories: factories,
    jobsDirectory: jobsDirectory,
    handlesDirectory: handlesDirectory,
    browserHandle: browserHandle,
  );
  final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
  httpServer.listen((request) => _handleHttpMessage(server, request));
  return McpHttpServer(httpServer, server);
}

Future<void> _handleHttpMessage(
  ToolkitMcpServer server,
  HttpRequest request,
) async {
  final respond = (int status, Object? body) async {
    request.response.statusCode = status;
    if (body != null) {
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
    }
    await request.response.close();
  };
  if (request.uri.path != '/mcp') {
    await respond(404, {
      'jsonrpc': '2.0',
      'id': null,
      'error': {'code': -32601, 'message': 'post to /mcp'},
    });
    return;
  }
  if (request.method != 'POST') {
    await respond(405, null);
    return;
  }
  final body = await utf8.decoder.bind(request).join();
  Map<String, Object?> message;
  try {
    final decoded = jsonDecode(body);
    if (decoded is! Map<String, Object?>)
      throw const FormatException('not a request object');
    message = decoded;
  } on FormatException catch (error) {
    await respond(400, {
      'jsonrpc': '2.0',
      'id': null,
      'error': {'code': -32700, 'message': 'parse error: ${error.message}'},
    });
    return;
  }
  final response = await server.handle(message);
  server.takeOutbound();
  if (response == null) {
    // A notification (or malformed notification): accepted, no body.
    await respond(202, null);
    return;
  }
  await respond(200, response);
}

/// A resolved session whose driver face is the consent-gated decorator;
/// everything else (binding, detach, the behavioral face) delegates.
///
/// Non-claim: the behavioral face is NOT gated in v1 — ADR 0044
/// profiles ride the inner driver directly, so composing a gate and a
/// behavior profile on one session leaves the profile path ungated.
final class _ConsentSession implements ResolvedSession {
  _ConsentSession(this._inner, this._gated);

  final ResolvedSession _inner;
  final ConsentGatedDriver _gated;

  @override
  SessionBinding get binding => _inner.binding;

  @override
  AutomationDriver get driver => _gated;

  @override
  Uri? get url => _inner.url;

  @override
  BehavioralDriver? asBehavioral() => _inner.asBehavioral();

  @override
  Future<void> detach() => _inner.detach();
}

final class _WindowPreviewSession {
  _WindowPreviewSession({
    required this.windowId,
    required this.maxPx,
    required this.intervalMs,
    required this.capture,
  });

  final int windowId;
  final int maxPx;
  final int intervalMs;
  final OsWindowCapture capture;
  Timer? timer;
  Uint8List? lastBytes;

  Future<void> captureOnce() async {
    lastBytes = await capture.windowScreenshot(windowId, maxPx: maxPx);
  }
}
