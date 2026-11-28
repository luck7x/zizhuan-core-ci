import 'dart:convert';

import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

/// 测试模拟界面：按投影里的人物选择整行，再提交这行的全部定位签名。
Future<List<MentionTarget>> rowTargets(Store s, List<String> events, String selectorOrPerson) async {
  final targets = <MentionTarget>[];
  for (final event in events) {
    if (!selectorOrPerson.startsWith('person:')) {
      targets.add((eventKey: event, selector: selectorOrPerson));
      continue;
    }
    final rows = await s.q('SELECT selectors FROM mentions WHERE event_key=? AND person_id=?', [event, selectorOrPerson.substring(7)]);
    if (rows.isEmpty) targets.add((eventKey: event, selector: selectorOrPerson)); // 无效选择器继续交给公开 API 拒绝。
    for (final row in rows) {
      for (final selector in (jsonDecode(row['selectors'] as String) as List).cast<String>()) {
        targets.add((eventKey: event, selector: selector));
      }
    }
  }
  return targets;
}
