// 当天页想法区的任务状态（docs/thoughts-plan.md §5 T4d、T5）：没排过、改动标记、重新找、等额度、成功（含零条）。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/thoughts/src/jobs/day_thoughts_jobs.dart';
import 'package:zizhuan_core/thoughts/src/read/day_status.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 28, 4).millisecondsSinceEpoch), newId: sequentialIds('t'));
  });
  tearDown(() => db.close());

  test('没排过 → 空；写卡片标改动；重新找 → 排队；等额度；成功（零条）清掉改动', () async {
    expect(await readThoughtDayStatus(s, '2026-01-01'),
        isA<ThoughtDayStatus>().having((x) => x.jobState, 'job', isNull).having((x) => x.doneUtcMs, 'done', isNull).having((x) => x.changed, 'changed', isFalse));
    final c = await cardCommands(s).writeCard('今天想明白了一件事。', autoAnalyze: false);
    final date = (await s.q('SELECT record_date FROM cards WHERE id=?', [c])).single['record_date'] as String;
    var st = await readThoughtDayStatus(s, date);
    expect((st.jobState, st.changed), (null, true));

    expect(await rerunDayThoughts(s, date), isTrue);
    expect((await readThoughtDayStatus(s, date)).jobState, 'queued');

    await s.x("UPDATE processing_jobs SET state='retry_wait', last_error_class='quota', next_attempt_utc_ms=? WHERE kind=?", [s.now + 1000, dayThoughtsKind]);
    st = await readThoughtDayStatus(s, date);
    expect((st.jobState, st.errorClass, st.nextAttemptUtcMs), ('retry_wait', 'quota', s.now + 1000));

    await s.x("UPDATE processing_jobs SET state='done', last_error_class=NULL, next_attempt_utc_ms=NULL, finished_utc_ms=? WHERE kind=?", [s.now, dayThoughtsKind]);
    await s.x('UPDATE thought_days SET done_hash=?, done_utc_ms=?, candidates=0, dirty_utc_ms=NULL WHERE logical_date=?', ['h', s.now, date]);
    st = await readThoughtDayStatus(s, date);
    expect((st.jobState, st.doneUtcMs, st.candidates, st.changed), ('done', s.now, 0, false));
  });
}
