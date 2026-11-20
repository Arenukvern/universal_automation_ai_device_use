import 'dart:typed_data';

import 'package:universal_automation_interface/universal_automation_interface.dart';

import 'webdriver_client.dart';

/// [AutomationDriver] over a W3C WebDriver session.
///
/// Classic WebDriver has no accessibility-tree endpoint, so the semantic
/// snapshot is **scraped in-page**: one `execute/sync` walk of the DOM
/// (tag + ARIA → role, name/value/bounds per node) rendered straight
/// into the family's [AxNode] model — the same observation format the
/// CDP and OS tiers emit, so the observe→act loop reads identically on
/// Safari. Role resolution for `role`/`name` act locators runs the SAME
/// mapping, so a node seen in [snapshot] is the node an act targets
/// (ADR 0009).
///
/// The tier is also a [ConfigurableCapture], but the standard offers
/// exactly one capture verb: `GET /session/{id}/screenshot` returns a PNG
/// of the current viewport. There is no full-page scope, no size
/// parameter, and no encoding choice, so every capture option beyond the
/// plain viewport PNG refuses loudly rather than silently handing back a
/// cheaper frame.
class WebDriverDriver implements AutomationDriver, ConfigurableCapture {
  /// Creates a driver over a started session.
  WebDriverDriver(this._client);

  final WebDriverClient _client;
  bool _closed = false;
  Uri? _lastUrl;
  int _revision = 0;

  @override
  DriverCapabilities get capabilities => const DriverCapabilities(
    screenshot: true,
    inputSynthesis: true,
    pointerCoordinates: true,
    semanticWrite: true,
    navigate: true,
    // The scrape-based semantic snapshot (ADR 0009): DOM+ARIA in-page,
    // not a protocol a11y endpoint — but the family contract holds.
    a11yTree: true,
    evaluate: true,
  );

  /// The underlying client.
  WebDriverClient get client => _client;

  /// The last URL this driver observed or navigated to; `null` before
  /// the first page contact. Lets compositions track the live surface
  /// the way the CDP tier reports `target.url`.
  Uri? get lastUrl => _lastUrl;

  @override
  Future<Snapshot> snapshot() async {
    final result = await _client.executeScript(
      '$_semanticLib$_snapshotEntry\nreturn __uatkSnapshot();',
      const [],
    );
    if (result is! Map<String, Object?>) {
      throw const ProtocolException('webdriver scrape returned no page map');
    }
    final url = result['url'];
    if (url is String && url.isNotEmpty) {
      final parsed = Uri.tryParse(url);
      // First contact is not a change — there are no earlier nodes to
      // invalidate; only a LATER page switch bumps the revision.
      if (parsed != null && parsed != _lastUrl) {
        if (_lastUrl != null) _revision++;
        _lastUrl = parsed;
      }
    }
    final rootJson = result['root'];
    final root = rootJson is Map<String, Object?>
        ? AxNode.fromJson(rootJson)
        : null;
    return Snapshot(
      roots: root == null ? const [] : [root],
      capturedAt: DateTime.now(),
      revision: _revision,
    );
  }

  @override
  Future<void> perform(AutomationAction action) async {
    switch (action) {
      case NavigateAction(:final url):
        // ADR 0003: the scheme allowlist binds NavigateAction on every
        // tier, protocol ones included.
        validateOpenableUrl(url);
        await _client.navigate(url);
        await _waitForLoad();
        _lastUrl = url;
        _revision++;
      case ClickAction(:final css, :final role, :final name):
        final element = css != null
            ? await _client.findElementByCss(css)
            : await _resolveByRole(role ?? 'generic', name);
        await _client.elementClick(element);
      case TypeAction(:final text, :final css, :final submit):
        final element = await _client.findElementByCss(css ?? 'body');
        await _client.sendKeys(element, text);
        if (submit) await _client.keyPress('\n');
      case ScrollAction(:final direction, :final distance):
        await _scroll(direction, distance);
      case KeyPressAction(:final key, :final modifiers):
        if (modifiers.isEmpty) {
          final wireKey = _wireKeys[key];
          if (wireKey == null) {
            throw DriverUnsupportedException(
              'WebDriver: key "$key" is not in the supported set '
              '(${_wireKeys.keys.toList()})',
            );
          }
          await _client.keyPress(wireKey);
        } else {
          // A chord is one keyboard source: modifiers down, the key,
          // modifiers up (release order mirrors the press).
          await _client.runInputSources([
            {
              'type': 'key',
              'id': 'keyboard',
              'actions': [
                for (final modifier in modifiers)
                  {'type': 'keyDown', 'value': _wireKey(modifier)},
                {'type': 'keyDown', 'value': _wireKey(key)},
                {'type': 'keyUp', 'value': _wireKey(key)},
                for (final modifier in modifiers.reversed)
                  {'type': 'keyUp', 'value': _wireKey(modifier)},
              ],
            },
          ]);
        }
      case EvaluateAction(:final expression):
        // W3C execute/sync runs a function BODY; a bare expression needs
        // the `return`. Multi-statement sources (they carry their own
        // `return`) pass through untouched.
        final trimmed = expression.trim();
        final body = trimmed.startsWith('return ') || trimmed.contains(';')
            ? trimmed
            : 'return ($trimmed)';
        await _client.executeScript(body, const []);
      case ClickAtAction(
        :final x,
        :final y,
        :final button,
        :final clickCount,
        :final modifiers,
      ):
        // W3C pointer actions carry no click state; multi-clicks are
        // adjacent down/up pairs, which remotes fold into their
        // double/triple-click recognition.
        await _dispatchPointerChord(
          _client,
          modifiers,
          [
            _pointerMove(x, y),
            for (var press = 1; press <= clickCount.clamp(1, 3); press++) ...[
              {'type': 'pointerDown', 'button': _w3cButton(button)},
              {'type': 'pointerUp', 'button': _w3cButton(button)},
            ],
          ],
        );
      case MoveAction(:final x, :final y):
        await _client.runPointerActions([_pointerMove(x, y)]);
      case DragAction(
        :final fromX,
        :final fromY,
        :final toX,
        :final toY,
        :final button,
        :final modifiers,
      ):
        await _dispatchPointerChord(
          _client,
          modifiers,
          [
            _pointerMove(fromX, fromY),
            {'type': 'pointerDown', 'button': _w3cButton(button)},
            _pointerMove(toX, toY),
            {'type': 'pointerUp', 'button': _w3cButton(button)},
          ],
        );
      case InvokeAction(:final name):
        throw DriverUnsupportedException(
          'the WebDriver tier has no surface action registry; '
          'InvokeAction("$name") needs the instrumented or CDP tier',
        );
      case SetValueAction(:final value, :final css, :final role, :final name):
        final element = css != null
            ? await _client.findElementByCss(css)
            : await _resolveByRole(role ?? 'generic', name);
        await _setValue(element, value);
      case ElementAction(:final action):
        throw DriverUnsupportedException(
          'the WebDriver protocol has no advertised-action surface '
          '(got "$action"); the OS tier is the element-action path',
        );
    }
  }

  @override
  Future<Uint8List> screenshot() => _client.screenshot();

  /// Captures one frame honoring [options].
  ///
  /// Only the plain viewport PNG is servable: the standard's screenshot
  /// verb takes no parameters, so the tier cannot extend the frame, cap
  /// its size, or re-encode it. Each of those refuses with
  /// [DriverUnsupportedException] and names the CDP tier as the route
  /// out; an invalid option set is rejected by [CaptureOptions.ensureValid]
  /// before anything is requested.
  @override
  Future<Uint8List> capture(CaptureOptions options) async {
    options.ensureValid();
    if (options.fullPage) {
      throw const DriverUnsupportedException(
        'the W3C standard has no full-page screenshot: '
        'GET /session/{id}/screenshot captures the viewport only; '
        'use a CDP endpoint (--cdp) for full-page capture',
        details: {
          'remedy': 'use the CDP tier (serve --cdp) for full-page capture',
        },
      );
    }
    if (options.maxPx != null) {
      throw const DriverUnsupportedException(
        'the W3C standard cannot resize a screenshot: '
        'GET /session/{id}/screenshot has no scale parameter; '
        'use a CDP endpoint (--cdp) for a size-capped capture',
        details: {
          'remedy': 'use the CDP tier (serve --cdp) for a size-capped capture',
        },
      );
    }
    if (options.format != CaptureFormat.png) {
      throw const DriverUnsupportedException(
        'the W3C standard returns PNG only: '
        'GET /session/{id}/screenshot has no encoding parameter; '
        'use a CDP endpoint (--cdp) for a JPEG capture',
        details: {
          'remedy': 'use the CDP tier (serve --cdp) for a JPEG capture',
        },
      );
    }
    // The plain viewport PNG is what the standard serves; the driver's
    // own screenshot() is that frame.
    final bytes = await screenshot();
    return bytes;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _client.deleteSession();
  }

  Future<void> _waitForLoad({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      try {
        final state = await _client.executeScript(
          'return document.readyState',
          const [],
        );
        if (state == 'complete') return;
      } on Object {
        // A navigation tearing the context down races the poll; the
        // bounded retry below handles it.
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    // Best-effort: a slow page must not wedge the act loop. The next
    // snapshot reports whatever is there now.
  }

  Future<void> _scroll(String direction, double? distance) async {
    final dir = direction.toLowerCase();
    await _client.executeScript(_scrollScript, [dir, distance]);
    // The scroll result is ignored; the next snapshot reports the
    // scrolled surface either way.
  }

  /// Resolves a `role`/`name` locator through the SAME semantic mapping
  /// [snapshot] renders — an act never targets a node the observation
  /// could not have shown (ADR 0009).
  ///
  /// The matching element is marked with a unique `data-` attribute in
  /// the page, then located through the trusted CSS finder, so the click
  /// and keystrokes stay protocol-synthesized events (not in-page
  /// `element.click()` calls).
  Future<WebElement> _resolveByRole(String role, String? name) async {
    final ref = 'uatk${DateTime.now().microsecondsSinceEpoch}';
    final script =
        '$_semanticLib$_resolveEntry\n'
        'return __uatkResolve('
        '${_jsString(role)}, '
        '${name == null ? 'null' : _jsString(name)}, '
        '${_jsString(ref)});';
    final match = await _client.executeScript(script, const []);
    if (match is! bool || !match) {
      throw ElementNotFoundException(
        'role: $role, name: ${name ?? 'any'}',
        'no rendered element matches the semantic locator '
        '(role: $role, name: ${name ?? 'any'}); observe first — '
        'the locator must match what the snapshot shows',
      );
    }
    return _client.findElementByCss('[data-$ref]');
  }

  Future<void> _setValue(WebElement element, String value) async {
    // Element arguments travel as wire references (the W3C element key).
    final tag = await _client.executeScript(
      'return arguments[0].tagName',
      [element.toWire()],
    );
    if (tag is String && (tag == 'SELECT' || tag == 'OPTION')) {
      // Selects don't take synthetic keystrokes; the in-page write
      // dispatches the change event so frameworks react.
      final ok = await _client.executeScript(
        _selectValueScript,
        [element.toWire(), value],
      );
      if (ok is! bool || !ok) {
        throw ElementNotFoundException(
          'value: $value',
          'no option matches "$value" on the select',
        );
      }
      return;
    }
    await _client.clearElement(element);
    await _client.sendKeys(element, value);
  }
}

Map<String, Object?> _pointerMove(double x, double y) => {
  'type': 'pointerMove',
  'duration': 0,
  'x': x,
  'y': y,
  'origin': 'viewport',
};

/// Family button names → W3C pointer-button codes (`left` 0, `middle` 1,
/// `right` 2).
int _w3cButton(String button) => switch (button.toLowerCase()) {
  'middle' => 1,
  'right' => 2,
  _ => 0,
};

/// The family's logical key names → W3C Unicode PUA wire keys, modifier
/// chord names included.
const _wireKeys = <String, String>{
  'Enter': '\uE007',
  'Tab': '\uE004',
  'Escape': '\uE00C',
  'Backspace': '\uE003',
  'ArrowLeft': '\uE012',
  'ArrowUp': '\uE013',
  'ArrowRight': '\uE014',
  'ArrowDown': '\uE015',
  'Shift': '\uE008',
  'Control': '\uE009',
  'Alt': '\uE00A',
  'Meta': '\uE03D',
};

String _wireKey(String key) {
  // Modifiers travel lowercase through the family vocabulary; named
  // keys are capitalized. Look up either shape.
  final wire =
      _wireKeys[key] ??
      _wireKeys[key.isEmpty ? key : key[0].toUpperCase() + key.substring(1)];
  if (wire == null) {
    throw DriverUnsupportedException(
      'WebDriver: key "$key" is not in the supported set '
      '(${_wireKeys.keys.toList()})',
    );
  }
  return wire;
}

/// Lowers one pointer gesture, holding a keyboard source with
/// [modifiers] alongside it when a chord is asked for.
///
/// Tick alignment (W3C dispatches sources tick by tick, idle past a
/// source's list): the key downs land in the opening ticks, then
/// `pause` actions idle the keyboard until the pointer's last tick has
/// passed, so the key ups strictly follow the release.
Future<void> _dispatchPointerChord(
  WebDriverClient client,
  List<String> modifiers,
  List<Map<String, Object?>> pointerActions,
) async {
  if (modifiers.isEmpty) {
    await client.runPointerActions(pointerActions);
    return;
  }
  final keyActions = [
    for (final modifier in modifiers)
      {'type': 'keyDown', 'value': _wireKey(modifier)},
    for (var i = 0; i < pointerActions.length - 1; i++)
      {'type': 'pause', 'duration': 0},
    for (final modifier in modifiers.reversed)
      {'type': 'keyUp', 'value': _wireKey(modifier)},
  ];
  await client.runInputSources([
    {'type': 'key', 'id': 'keyboard', 'actions': keyActions},
    {
      'type': 'pointer',
      'id': 'mouse',
      'parameters': {'pointerType': 'mouse'},
      'actions': pointerActions,
    },
  ]);
}

String _jsString(String value) {
  // Single-quoted JS literal, backslashes and quotes escaped. Raw
  // strings keep the backslash characters literal in THIS file too.
  const backslash = r'\';
  const doubleBackslash = r'\\';
  final noBackslashes = value.replaceAll(backslash, doubleBackslash);
  final noQuotes = noBackslashes.replaceAll("'", "$backslash'");
  return "'$noQuotes'";
}

/// The in-page semantic library shared by [WebDriverDriver.snapshot]'s
/// walk and `_resolveByRole`'s locator — one role mapping, two callers,
/// so an act never targets a node the observation could not have shown
/// (ADR 0009). Raw string: the JS reaches the page verbatim.
const _semanticLib = r'''
(() => {
  if (window.__uatkSem) return;
  window.__uatkSem = {
    roleName(el) {
      const explicit = el.getAttribute('role');
      if (explicit) return explicit;
      const tag = el.tagName.toLowerCase();
      if (tag === 'a') return 'link';
      if (tag === 'button') return 'button';
      if (tag === 'input') {
        const t = (el.type || 'text').toLowerCase();
        if (t === 'button' || t === 'submit' || t === 'reset') return 'button';
        if (t === 'checkbox') return 'checkbox';
        if (t === 'radio') return 'radio';
        if (t === 'range') return 'slider';
        if (t === 'hidden') return null;
        return 'textbox';
      }
      if (tag === 'textarea') return 'textbox';
      if (tag === 'select') return 'combobox';
      if (/^h[1-6]$/.test(tag)) return 'heading';
      if (tag === 'img') return 'image';
      if (tag === 'nav') return 'navigation';
      if (tag === 'main') return 'main';
      if (tag === 'form') return 'form';
      if (tag === 'table') return 'table';
      if (tag === 'label') return 'label';
      if (el.isContentEditable) return 'textbox';
      return 'generic';
    },
    nameOf(el) {
      const aria = el.getAttribute('aria-label');
      if (aria && aria.trim()) return aria.trim();
      const labelledby = el.getAttribute('aria-labelledby');
      if (labelledby) {
        const joined = labelledby.split(/\s+/)
          .map(id => { const n = document.getElementById(id);
                       return n ? n.textContent : ''; })
          .join(' ').trim();
        if (joined) return joined;
      }
      const tag = el.tagName;
      if (tag === 'IMG') {
        const alt = el.getAttribute('alt');
        if (alt && alt.trim()) return alt.trim();
      }
      if (tag === 'INPUT' || tag === 'TEXTAREA') {
        const ph = el.getAttribute('placeholder');
        if (ph && ph.trim()) return ph.trim();
        const labels = el.labels;
        if (labels && labels.length) {
          const t = (labels[0].textContent || '').trim();
          if (t) return t;
        }
      }
      return null;
    },
    valueOf(el) {
      const tag = el.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA') return String(el.value);
      if (tag === 'SELECT' && el.selectedOptions &&
          el.selectedOptions.length) {
        return el.selectedOptions[0].textContent.trim();
      }
      return null;
    },
    ownText(el, cap) {
      let out = '';
      for (const n of el.childNodes) {
        if (n.nodeType === 3) out += n.textContent;
      }
      out = out.replace(/\s+/g, ' ').trim();
      return cap && out.length > cap ? out.slice(0, cap) : out;
    },
    visible(el) {
      if (el.getAttribute('aria-hidden') === 'true') return false;
      if (el.getClientRects().length === 0) return false;
      return true;
    },
    nodeOf(el, depth, budget) {
      if (budget.count <= 0 || depth > 80) { budget.truncated = true; return null; }
      const role = this.roleName(el);
      if (role === null) return null;
      if (!this.visible(el)) return null;
      const kids = [];
      for (const child of el.children) {
        const node = this.nodeOf(child, depth + 1, budget);
        if (node !== null) kids.push(node);
      }
      const name = this.nameOf(el);
      const text = this.ownText(el, 120);
      const id = el.id || '';
      const meaningful = role !== 'generic' || name || text || id ||
          ['button', 'link', 'textbox', 'checkbox', 'radio', 'slider',
           'combobox', 'option'].includes(role);
      if (!meaningful && kids.length === 0) return null;
      if (!meaningful && kids.length === 1) return kids[0]; // hoist wrapper
      const r = el.getBoundingClientRect();
      const attributes = {};
      if (id) attributes.identifier = id;
      if (role === 'link' && el.href) attributes.href = el.href;
      if (el.disabled || el.getAttribute('aria-disabled') === 'true') {
        attributes.disabled = 'true';
      }
      const checked = el.getAttribute('aria-checked') ??
          (el.checked === true ? 'true' : null);
      if (checked != null) attributes.checked = checked;
      budget.count--;
      return {
        role: role,
        name: name || (role !== 'generic' ? null : (text || null)),
        value: this.valueOf(el),
        bounds: {left: r.left, top: r.top, width: r.width, height: r.height},
        attributes: attributes,
        children: kids,
      };
    },
  };
})();
''';

/// Snapshot-side entry: one bounded walk of the body, returning the page
/// identity plus the semantic root. Truncation is marked on the root's
/// attributes — a hidden budget overflow is never a silent one.
const _snapshotEntry = '''
function __uatkSnapshot() {
  const budget = {count: 600, truncated: false};
  const rootEl = document.body || document.documentElement;
  const root = window.__uatkSem.nodeOf(rootEl, 0, budget);
  if (root && budget.truncated) root.attributes.truncated = 'true';
  return {url: location.href, title: document.title, root: root};
}
''';

/// Locator-side entry: find the first rendered element matching the
/// semantic locator and mark it with a unique attribute for the trusted
/// CSS find.
const _resolveEntry = '''
function __uatkResolve(role, name, ref) {
  const candidates = document.querySelectorAll('body *');
  for (const el of candidates) {
    if (window.__uatkSem.roleName(el) !== role) continue;
    if (!window.__uatkSem.visible(el)) continue;
    if (name != null) {
      const shown = window.__uatkSem.nameOf(el) ||
          window.__uatkSem.ownText(el, 120);
      if (!shown || shown !== name) continue;
    }
    el.setAttribute('data-' + ref, '1');
    return true;
  }
  return false;
}
''';

const _scrollScript = '''
const dir = arguments[0], d = arguments[1];
const fallback = dir === 'up' || dir === 'down'
    ? Math.round(window.innerHeight * 0.8)
    : Math.round(window.innerWidth * 0.8);
const step = (d == null ? fallback : d) * (dir === 'up' || dir === 'left' ? -1 : 1);
window.scrollBy({left: dir === 'left' || dir === 'right' ? step : 0,
                 top: dir === 'up' || dir === 'down' ? step : 0,
                 behavior: 'instant'});
return [window.scrollX, window.scrollY];
''';

const _selectValueScript = '''
const el = arguments[0], value = arguments[1];
if (el.tagName === 'OPTION') {
  el.selected = true;
} else {
  const match = [...el.options].find(o => o.value === value ||
      o.textContent.trim() === value);
  if (!match) return false;
  el.value = match.value;
}
el.dispatchEvent(new Event('input', {bubbles: true}));
el.dispatchEvent(new Event('change', {bubbles: true}));
return true;
''';
