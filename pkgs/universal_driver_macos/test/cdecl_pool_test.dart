import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('every @_cdecl drains a typed autorelease pool', () {
    final source = File(
      'bridge/src/driver_bridge.swift',
    ).readAsStringSync();
    final cdecls = RegExp(
      r'@_cdecl\("([^"]+)"\)',
    ).allMatches(source).toList();
    expect(cdecls, hasLength(41));
    for (final match in cdecls) {
      final name = match.group(1)!;
      final after = source.substring(match.end);
      final brace = after.indexOf('{');
      expect(brace, greaterThan(0), reason: name);
      final window = after.substring(brace, brace + 80);
      expect(
        window,
        contains('autoreleasepool { () ->'),
        reason: name,
      );
    }
  });
}
