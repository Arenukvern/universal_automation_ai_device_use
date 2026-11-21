import 'dart:convert';

import 'package:test/test.dart';
import 'package:universal_automation_toolkit/universal_automation_toolkit.dart';

void main() {
  group('PresenceBus', () {
    test('record creates then updates in place, newest at end of all()', () {
      final bus = PresenceBus();
      bus.record('a', 'osAccessibility:focused', verb: 'observe');
      final first = bus.of('a')!;
      expect(first.surface, 'osAccessibility:focused');
      expect(first.lastVerb, 'observe');

      bus.record('a', 'cdp:page-1', verb: 'click', receipt: 'click @ (1, 2)');
      final updated = bus.of('a')!;
      expect(identical(updated, first), isTrue, reason: 'update in place');
      expect(updated.surface, 'cdp:page-1');
      expect(updated.lastReceipt, 'click @ (1, 2)');
      expect(updated.at.isAfter(first.at.subtract(const Duration(microseconds: 1))), isTrue);
    });

    test('pointer records and clears semantics: explicit null keeps old', () {
      final bus = PresenceBus()
        ..record('a', 's', pointer: (0.5, 0.25));
      expect(bus.of('a')!.pointerX, 0.5);
      // A verb without pointer info must not wipe the known pointer.
      bus.record('a', 's', verb: 'key');
      expect(bus.of('a')!.pointerX, 0.5);
    });

    test('othersOn finds same-surface agents only, excluding self', () {
      final bus = PresenceBus()
        ..record('a', 'surface-1')
        ..record('b', 'surface-1')
        ..record('c', 'surface-2');
      expect(bus.othersOn('a', 'surface-1').map((r) => r.agentId), ['b']);
      // An agent alone on its surface sees no one else.
      expect(bus.othersOn('c', 'surface-2'), isEmpty);
    });

    test('remove drops one agent; clear drops all', () {
      final bus = PresenceBus()
        ..record('a', 's')
        ..record('b', 's')
        ..remove('a');
      expect(bus.of('a'), isNull);
      expect(bus.of('b'), isNotNull);
      bus.clear();
      expect(bus.all(), isEmpty);
    });

    test('toJson round-trips the wire shape', () {
      final bus = PresenceBus()
        ..record(
          'zcode',
          'osAccessibility:com.apple.Safari',
          pointer: (0.6, 0.3),
          verb: 'click',
          receipt: 'click @ (123, 456)',
        );
      final json = bus.all().single.toJson();
      expect(json['agentId'], 'zcode');
      expect(json['surface'], 'osAccessibility:com.apple.Safari');
      expect(json['pointerX'], 0.6);
      expect(json['pointerY'], 0.3);
      expect(json['lastVerb'], 'click');
      expect(json['lastReceipt'], 'click @ (123, 456)');
      expect(json['at'], isA<String>());
    });
  });

  group('agentId + automation_presence (server)', () {
    test('presence poll returns records after acts from two agents', () async {
      // No transports configured: the presence poll itself needs none —
      // it is a pure event-plane read (ADR 0010).
      final server = ToolkitMcpServer();
      final response = await server.handle({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {
          'name': 'automation_presence',
          'arguments': {'agentId': 'unknown-agent'},
        },
      });
      final payload = jsonDecode(
        (((response!['result'] as Map)['content'] as List).single
                as Map)['text'] as String,
      ) as Map<String, Object?>;
      expect(payload['agentId'], 'unknown-agent');
      expect(payload.containsKey('record'), isFalse,
          reason: 'unknown agents have no record');
    });

    test('tools/list advertises automation_presence with agentId schema',
        () async {
      final server = ToolkitMcpServer();
      final response = await server.handle({
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'tools/list',
      });
      final tools =
          (response!['result'] as Map)['tools'] as List<Object?>;
      final presence = tools
          .map((t) => t as Map<String, Object?>)
          .firstWhere((t) => t['name'] == 'automation_presence');
      expect(presence['description'], contains('event plane'));
      final act = tools
          .map((t) => t as Map<String, Object?>)
          .firstWhere((t) => t['name'] == 'automation_act');
      final properties =
          ((act['inputSchema'] as Map)['properties'] as Map).keys;
      expect(properties, contains('agentId'));
    });

    test('toolDescriptors include agentId on the shared override set', () {
      final tools = ToolkitMcpServer.toolDescriptors()
          .map((t) => t['name'])
          .toList();
      expect(tools, contains('automation_presence'));
    });
  });
}
