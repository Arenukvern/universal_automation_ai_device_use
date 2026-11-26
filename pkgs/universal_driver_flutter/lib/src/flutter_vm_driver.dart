import 'dart:convert';
import 'dart:typed_data';

import 'package:universal_automation_interface/universal_automation_interface.dart';

import 'flutter_vm_client.dart';

/// [AutomationDriver] over the MCP toolkit's VM-service extensions — the
/// instrumented tier's observe/act/verify loop in the family vocabulary.
///
/// Locator grammar (the instrumented tier has no CSS):
/// - `css` — a snapshot ref from the latest [snapshot] (`"s_12"`), or a
///   label substring; refs are the stable instrumented element ids.
/// - `name` — first node whose label contains it (case-insensitive).
/// - `role` — first node whose semantic role matches (`button`,
///   `textbox`, …); role and name compose.
///
/// Navigation surface: the toolkit's *named routes* ([NavigateAction]'s
/// path becomes the route name). A URL that is not a registered route is
/// refused loudly — this driver never pretends to be a browser.
///
/// Every act resolves its locator against a fresh snapshot: refs are only
/// meaningful per snapshot, so acts observe first.
final class FlutterVmDriver
    implements AutomationDriver, ToolResultSource, CaptureProvenance {
  /// Drives the app behind [client].
  FlutterVmDriver(FlutterVmClient client) : this.custom(client.callExtension);

  /// Drives through a custom [ExtensionCall] (tests, alternate transports).
  ///
  /// [verifyTaps] sends the toolkit's own `awaitChange` with every tap and
  /// text entry, so "dispatched" is answered separately from "the tree
  /// moved". The extension reports `settled: false` when nothing changed —
  /// the measured failure mode of a tap on a node that is scrolled out of
  /// its strip (2026-11-26: `ok` twice, pane never changed). Turn it off
  /// only for apps whose taps legitimately change no semantics.
  FlutterVmDriver.custom(this._call, {this.verifyTaps = true});

  final ExtensionCall _call;

  /// Whether tap/text entries carry the toolkit's change-await.
  final bool verifyTaps;

  /// The current action's answer, when it had one (see [ToolResultSource]).
  Map<String, Object?>? _lastToolResult;

  @override
  Map<String, Object?>? get lastToolResult => _lastToolResult;

  /// The previous capture's bytes, so a repeat can be named (see
  /// [CaptureProvenance]): an app that is not on screen stops rendering and
  /// hands back the same frame, which is indistinguishable from "the UI did
  /// not change" unless the comparison is made.
  Uint8List? _previousCapture;

  Map<String, Object?>? _captureFacts;

  @override
  Map<String, Object?>? get lastCaptureFacts => _captureFacts;

  /// How long a tap may take to show its effect, before the tier calls it
  /// a change that did not happen.
  static const Map<String, Object?> _awaitChange = {
    'timeoutMs': 1600,
    'settleMs': 200,
  };

  bool _closed = false;
  int _revision = 0;

  @override
  DriverCapabilities get capabilities => const DriverCapabilities(
    attach: true,
    screenshot: true,
    a11yTree: true,
    inputSynthesis: true,
  );

  /// Turns the toolkit's own change verdict into a refusal.
  ///
  /// The extension answers `settled: false` when the tree did not move
  /// after the dispatch — the tier must not call that success.
  static void _requireSettled(Map<String, dynamic> raw, String what) {
    if (raw['settled'] == false) {
      final observed = raw['observedAfterMs'] ?? '?';
      throw ProtocolException(
        '$what was dispatched but the widget tree did not change '
        '($observed ms observed): the receipt proves dispatch, not a hit. '
        'The target may be scrolled out of view or covered — observe, then '
        'retry (or construct the driver with verifyTaps: false when a tap '
        'legitimately changes nothing).',
      );
    }
  }

  @override
  Future<Snapshot> snapshot() async {
    _ensureOpen();
    final data = _unwrap(await _call(ToolkitWire.semanticSnapshot));
    _revision = (data['snapshot_id'] as num?)?.toInt() ?? _revision;
    final flat = <String, Map<String, Object?>>{
      for (final node in (data['nodes'] as List<Object?>? ?? const []))
        if (node is Map && node['ref'] is String)
          node['ref']! as String: _stringMap(node),
    };
    // The wire is flat; `children` holds refs. Nodes nobody links to are
    // the roots — nesting under them rebuilds the tree.
    final linked = <String>{
      for (final node in flat.values)
        ...(node['children'] as List<Object?>? ?? const []).whereType<String>(),
    };
    return Snapshot(
      roots: [
        for (final entry in flat.entries)
          if (!linked.contains(entry.key))
            _axNode(entry.key, entry.value, flat),
      ],
      capturedAt: DateTime.now().toUtc(),
      revision: _revision,
    );
  }

  @override
  Future<void> perform(AutomationAction action) async {
    _ensureOpen();
    // Every action starts without an answer: a result is only ever the
    // CURRENT action's, never the previous one's (the whole reason the
    // getter is safe to read after an act).
    _lastToolResult = null;
    switch (action) {
      case NavigateAction(:final url):
        await _navigate(url);
      case InvokeAction(:final name, :final args):
        // The app's own agent surface (ADR-0017): the zero-focus tier. A
        // tool call crosses the VM-service socket, so it works while the
        // window is invisible or the app is not frontmost — measured
        // 2026-11-26 on Last Answer's `shell_open_tab`.
        final raw = _unwrap(
          await _call(
            ToolkitWire.agentInvoke,
            args: {'name': name, 'json': jsonEncode(args)},
          ),
        );
        if (raw['success'] == false) {
          throw ProtocolException(
            'the app refused "$name": ${raw['error']} — '
            'ask ${ToolkitWire.agentCatalog} what it registers',
          );
        }
        // The app's answer, minus the VM-service envelope: `type` and
        // `method` describe the transport, not what the tool said.
        _lastToolResult = {
          for (final entry in raw.entries)
            if (entry.key != 'type' && entry.key != 'method')
              entry.key: entry.value,
        };
      case ClickAction(:final css, :final role, :final name):
        final ref = await _resolveRef(css: css, role: role, name: name);
        final raw = _unwrap(
          await _call(
            ToolkitWire.tapWidget,
            args: {
              'ref': ref,
              if (verifyTaps) 'awaitChange': _awaitChange,
            },
          ),
        );
        if (raw['success'] == false) {
          throw ProtocolException(
            'tap refused at ref "$ref": ${raw['error']} — '
            '${raw['hint'] ?? raw['message'] ?? 'no hint'}',
          );
        }
        _requireSettled(raw, 'tap at ref "$ref"');
      case TypeAction(:final text, :final css, :final submit):
        if (css == null) {
          throw const DriverUnsupportedException(
            'FlutterVmDriver.type needs a locator (css = ref or label); '
            'the instrumented tier does not type into "whatever is '
            'focused"',
          );
        }
        final ref = await _resolveRef(css: css);
        final raw = _unwrap(
          await _call(
            ToolkitWire.enterText,
            args: {
              'ref': ref,
              'text': text,
              if (verifyTaps) 'awaitChange': _awaitChange,
            },
          ),
        );
        if (raw['success'] == false) {
          throw ProtocolException(
            'enter_text refused at ref "$ref": ${raw['error']} — '
            '${raw['hint'] ?? raw['message'] ?? 'no hint'}',
          );
        }
        _requireSettled(raw, 'text entry at ref "$ref"');
        if (submit) await _pressKey('Enter');
      case KeyPressAction(:final key):
        await _pressKey(key);
      case ScrollAction(:final direction, :final distance):
        final raw = _unwrap(
          await _call(
            ToolkitWire.scroll,
            args: {
              'direction': direction.toLowerCase(),
              'distance': ?distance,
            },
          ),
        );
        if (raw['success'] == false) {
          throw ProtocolException(
            'scroll refused: ${raw['error']} — ${raw['hint'] ?? 'no hint'}',
          );
        }
      default:
        throw DriverUnsupportedException(
          'FlutterVmDriver does not support ${action.runtimeType} — the '
          'instrumented tier is ref/semantics-addressed (invoke, evaluate '
          'and coordinate verbs live with the composition root or other '
          'tiers)',
        );
    }
  }

  @override
  Future<Uint8List> screenshot() async {
    _ensureOpen();
    _captureFacts = null;
    final raw = await _call(
      ToolkitWire.viewScreenshots,
      args: {'compress': false},
    );
    final images = (_unwrap(raw)['images'] as List<Object?>? ?? const [])
        .whereType<String>()
        .toList();
    if (images.isEmpty) {
      throw const ProtocolException('view_screenshots returned no images');
    }
    // Multi-view apps list every view; the first is the main one.
    final bytes = base64Decode(images.first);
    final previous = _previousCapture;
    final identical = previous != null && _sameBytes(previous, bytes);
    _previousCapture = bytes;
    _captureFacts = {
      // The honest signal: not "fresh" (unknowable here) but "this frame is
      // byte-identical to the one before it", which is what a caller needs
      // before concluding that nothing changed.
      'identicalToPrevious': identical,
      'capturedAt': DateTime.now().toUtc().toIso8601String(),
      if (identical)
        'note':
            'identical to the previous capture — an app whose window is not '
            'on screen stops rendering, so this may be a stale frame; verify '
            'with the semantic tree, not pixels',
    };
    return bytes;
  }

  @override
  Future<void> close() async {
    _closed = true;
  }

  Future<void> _navigate(Uri url) async {
    final route = url.path.isEmpty ? url.toString() : url.path;
    final Map<String, Object?> raw;
    try {
      raw = await _call(
        ToolkitWire.navigate,
        args: {'action': 'push', 'route': route},
      );
    } on Exception catch (error) {
      throw DriverUnsupportedException(
        'FlutterVmDriver refuses navigation to "$url": the app rejected '
        'route "$route" ($error)',
      );
    }
    if (_unwrap(raw)['success'] == false) {
      final error = _unwrap(raw)['error'];
      throw DriverUnsupportedException(
        'FlutterVmDriver refuses navigation to "$url": route "$route" is '
        'not a registered named route of this app${error == null ? '' : ' ($error)'}',
      );
    }
  }

  /// Resolves locators against a fresh snapshot. Order: exact ref, label
  /// substring, role+name compose.
  Future<String> _resolveRef({
    String? css,
    String? role,
    String? name,
  }) async {
    if (css == null && role == null && name == null) {
      throw const DriverUnsupportedException(
        'FlutterVmDriver needs a locator: css (ref or label), name, or role',
      );
    }
    final nodes = (await snapshot()).nodes.toList();
    if (css != null) {
      for (final node in nodes) {
        final candidate = node.attributes['ref'];
        if (candidate != null && candidate == css) return candidate;
      }
      for (final node in nodes) {
        final label = node.name;
        final ref = node.attributes['ref'];
        if (label != null &&
            ref != null &&
            label.toLowerCase().contains(css.toLowerCase())) {
          return ref;
        }
      }
      throw ElementNotFoundException('css', css);
    }
    for (final node in nodes) {
      final label = node.name;
      final ref = node.attributes['ref'];
      final roleOk = role == null || node.role == role;
      final nameOk = name == null ||
          (label != null && label.toLowerCase().contains(name.toLowerCase()));
      if (ref != null && roleOk && nameOk) return ref;
    }
    throw ElementNotFoundException(role != null ? 'role' : 'name', role ?? name!);
  }

  Future<void> _pressKey(String key) async {
    final raw = _unwrap(
      await _call(ToolkitWire.pressKey, args: {'key': key}),
    );
    if (raw['success'] == false) {
      throw ProtocolException(
        'press_key rejected "$key": ${raw['error']} — accepted names: '
        '${raw['acceptedNames'] ?? 'single characters'}',
      );
    }
  }

  /// Nests the flat ref-linked wire nodes into [AxNode]s.
  AxNode _axNode(
    String ref,
    Map<String, Object?> wire,
    Map<String, Map<String, Object?>> flat,
  ) {
    final type = wire['type'] as String?;
    final identifier = wire['identifier'] as String?;
    final bounds = wire['bounds'];
    return AxNode(
      role: _role(type),
      name: (wire['label'] as String?) ?? identifier,
      value: wire['value'] as String?,
      bounds: bounds is Map
          ? AxBounds(
              left: (bounds['left'] as num).toDouble(),
              top: (bounds['top'] as num).toDouble(),
              width: ((bounds['right'] as num) - (bounds['left'] as num))
                  .toDouble(),
              height: ((bounds['bottom'] as num) - (bounds['top'] as num))
                  .toDouble(),
            )
          : null,
      attributes: {
        'ref': ref,
        'type': ?type,
        'identifier': ?identifier,
        if (wire['enabled'] is bool) 'enabled': '${wire['enabled']}',
      },
      children: [
        for (final childRef
            in (wire['children'] as List<Object?>? ?? const [])
                .whereType<String>())
          if (flat[childRef] case final child?) _axNode(childRef, child, flat),
      ],
    );
  }

  /// Maps the toolkit's node classifier onto the family's lowercase
  /// protocol-agnostic roles; the raw type stays in `attributes.type`.
  static String _role(String? type) => switch (type) {
    'textField' => 'textbox',
    'header' => 'heading',
    'tappable' || 'longPressable' || 'widget' || null => 'generic',
    _ => type.toLowerCase(),
  };

  static bool _sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Map<String, Object?> _unwrap(Map<String, dynamic> raw) =>
      (raw['data'] ?? raw) as Map<String, Object?>;

  Map<String, Object?> _stringMap(Map<Object?, Object?> raw) => {
    for (final entry in raw.entries)
      if (entry.key is String) entry.key! as String: entry.value,
  };

  void _ensureOpen() {
    if (_closed) {
      throw StateError('FlutterVmDriver is closed');
    }
  }
}
