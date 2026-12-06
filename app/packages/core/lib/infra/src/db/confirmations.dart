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
