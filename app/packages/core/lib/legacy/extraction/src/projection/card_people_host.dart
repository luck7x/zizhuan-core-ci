// 逐卡识别给 people 的卡级人物宿主（docs/people-plan.md S4）：认人输入来自当前有效切段下的抽取输出，重建走整卡投影。第 5 步随逐卡识别删除。
import 'dart:convert';

import '../../../../infra/src/db/store.dart';
import '../../../../people/src/card_people_host.dart';
import '../corrections/affected_cards.dart';
import 'person_input_from_extract.dart';
import 'rebuild.dart';
import 'segmentation.dart';

class ExtractionCardPeopleHost implements CardPeopleHost {
  const ExtractionCardPeopleHost();

  @override
  Future<CardPeopleSource> source(Store s, Row card) async {
    final run = card['current_run_id'] as String;
    Future<Map> stage(String name) async =>
        jsonDecode((await s.q('SELECT payload_json FROM run_outputs WHERE run_id=? AND stage=?', [run, name])).single['payload_json'] as String) as Map;
    final effective = await effectiveSegmentation(s, card, await stage('extract'), await stage('time'));
    // 事件按段序写入，段范围就是有效切段（rebuild.dart）
    final keys = [for (final e in await s.q('SELECT event_key FROM events WHERE card_id=? ORDER BY ordinal', [card['id']])) e['event_key'] as String];
    return (input: cardPersonInputFromExtract(effective.extract), evidenceKeys: keys, segments: effective.spans);
  }

  @override
  Future<void> cardChanged(Store s, String cardId) => rebuildProjection(s, cardId);

  @override
  Future<void> sharedChanged(Store s, String cardId, List<RevokedRow> revoked) {
    final affected = AffectedCards()..cards.add(cardId);
    for (final r in revoked) { affected.collect(r.table, r.row); }
    return affected.rebuild(s);
  }
}
