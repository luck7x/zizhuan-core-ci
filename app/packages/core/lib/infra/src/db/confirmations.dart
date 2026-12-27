// 待确认（pending_confirmations）的公共写入。待确认由人物、事件线等流程各自创建；这里只放与卡片生命周期相关的收尾。
import 'store.dart';

/// 撤销确认：把当时处理掉的待确认重新打开；是否还有效由随后的重建决定。在调用方的事务里。
Future<void> reopenConfirmations(Store s, Iterable<String> ids) async {
  for (final id in ids) {
    await s.x("UPDATE pending_confirmations SET state='open', resolved_utc_ms=NULL WHERE id=?", [id]);
  }
}

/// 卡片被删除时，它仍打开的待确认一律过期。在调用方的事务里。
Future<void> expireOpenConfirmations(Store s, String cardId) => s.x(
  "UPDATE pending_confirmations SET state='expired', resolved_utc_ms=? WHERE card_id=? AND state='open'",
  [s.now, cardId],
);

/// 名字校对把这张卡里的写法换掉了：处理过的人物待确认里的称呼跟着换（之后按称呼延续当时确认的人）。还开着的由重建重新生成。在调用方的事务里。
Future<void> respellHandledPersons(Store s, String cardId, {required String fromNorm, required String alias, required String aliasNorm}) => s.x(
  "UPDATE pending_confirmations SET payload_json=json_set(payload_json, '\$.alias', ?, '\$.alias_norm', ?) WHERE card_id=? AND state<>'open' "
  "AND kind IN ('new_person','person_choice') AND json_extract(payload_json, '\$.alias_norm')=?",
  [alias, aliasNorm, cardId, fromNorm],
);
