// 与 Python 版逐字一致：期望值由 archive/2026-11-15-model-dart/src/tool/make_fixtures.py 用 lab/model-contract/gemini_contract.py 生成。
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/validate_v3.dart';

void main() {
  final schema = jsonDecode(File('../../../lab/model-contract/extract_v3.schema.json').readAsStringSync()) as Map;
  final cases = (jsonDecode(File('test/legacy/extraction/v3_cases.json').readAsStringSync()) as List).cast<Map>();

  test('样例数与覆盖面', () {
    expect(cases.length, greaterThan(90));
    expect(cases.where((c) => (c['fatal'] as List).isNotEmpty), isNotEmpty);
    expect(cases.where((c) => (c['dropped'] as List).isNotEmpty), isNotEmpty);
  });
  for (final c in cases) {
    test(c['name'], () {
      final r = classifyV3(c['text'] as String, c['result'], schema);
      expect(r.fatal, c['fatal'], reason: 'fatal');
      expect(r.dropped, c['dropped'], reason: 'dropped');
    });
  }
}
