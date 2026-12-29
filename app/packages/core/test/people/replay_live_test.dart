// 拿一份备份重放一遍升级（docs/经验/05-测试方法.md "两套数据"）：和 App 启动时走同一条路，用真正的请求代码重读，结果另存一份库，原备份不动。
// 只在用户同意时对真实备份用；备份和结果都只放私有目录，不进仓库。屏幕上只写数量，不写内容。
// 用 proof_live.ps1 -Test replay_live_test.dart -Db <备份或库> -Dump <存放目录>。
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/assembly/redo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/day/src/ai/day_summarizer.dart';
import 'package:zizhuan_core/day/src/day_summary_runner.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/infra/src/ai/model_route.dart' show modelAttemptListener, modelRoute;
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/people/src/ai/day_people_model.dart';
import 'package:zizhuan_core/people/src/ai/person_network_model.dart';

const _tz = 'Asia/Shanghai';

void main() {
  final env = Platform.environment, key = env['MODEL_SERVICE_API_KEY'] ?? '', url = env['PROOF_URL'] ?? '', name = env['PROOF_MODEL'] ?? '', dir = env['PROOF_DUMP'] ?? '', from = env['PROOF_DB'] ?? '';
  final skip = [key.trim(), url, name, dir, from].any((x) => x.isEmpty) ? '没有给密钥、地址、模型、备份或存放目录，不请求模型' : false;
  test('重放一份备份：升级、重读、另存', () async {
    tzdata.initializeTimeZones();
    modelRoute.concurrency = 4;
    addTearDown(modelRoute.reset);
    final attempts = <String>[], watch = Stopwatch()..start();
    modelAttemptListener = (a) => attempts.add(a.error?.name ?? '好');
    addTearDown(() => modelAttemptListener = null);
    void say(String text) => print('[proof] ${watch.elapsed.inSeconds}秒 $text');
    var bytes = File(from).readAsBytesSync();
    if (bytes[0] == 0x5A) bytes = bytes.sublist(8 + ByteData.sublistView(bytes, 4, 8).getUint32(0, Endian.little)); // .zzbak：去掉开头的说明
    final work = File('$dir/work.db')..writeAsBytesSync(bytes);
    final http = ModelHttp(streaming: true), clock = FakeClock(DateTime.now().toUtc().millisecondsSinceEpoch), s = assembledStore(assembledDb(NativeDatabase(work)), clock);
    addTearDown(http.close);
    final cfg = ModelConfig(baseUrl: url, format: ApiFormat.values.byName(env['PROOF_FORMAT'] ?? 'messages'), model: name);
    await upgradeUnderstanding(s, tzName: _tz);
    await fixUnderstanding(s, tzName: _tz);
    final bad = <String>[];
    final steps = <String, Future<JobRunResult?> Function()>{
      '认人': dayPeopleRunner(s, ModelDayPeople(http, cfg, key: key)).runNext,
      '他她': dayPronounsRunner(s, pronounsModel(http, cfg, key: key, model: name)).runNext,
      '记账': dayNotesRunner(s, dayNotesModel(http, cfg, key: key, model: name)).runNext,
      '来龙去脉': pairStoryRunner(s, pairStoryModel(http, cfg, key: key, model: name), web: peopleWebModel(http, cfg, key: key, model: name)).runNext,
      '当天': DaySummaryRunner(s, ModelDaySummarizer(http, cfg, key: key, model: name, v2: true)).runNext,
      '画像': personPortraitRunner(s, portraitModel(http, cfg, key: key, model: name), selfModel: selfPortraitModel(http, cfg, key: key, model: name),
          proof: portraitProofModel(http, cfg, key: key, model: name), tzName: _tz).runNext,
    };
    for (var idle = 0; idle < 4;) {
      final moved = await pumpRedo(s, tzName: _tz);
      final did = await Future.wait([
        for (final MapEntry(key: step, value: next) in steps.entries)
          for (var w = 0; w < (step == '画像' ? 4 : 2); w++)
            () async {
              final r = await next();
              if (r != null && r != JobRunResult.done && r != JobRunResult.superseded && !(step == '当天' && r == JobRunResult.waiting)) bad.add('$step ${r.name}');
              return r;
            }(),
      ]);
      idle = moved || did.any((r) => r != null) ? 0 : idle + 1;
      if (idle > 1) clock.ms += 600000;
    }
    say('做完，没成 $bad；请求 ${attempts.length} 次，出错 ${attempts.where((a) => a != '好').toList()}');
    for (final r in await s.q('SELECT part, COUNT(*) AS n, SUM(done_utc_ms IS NOT NULL) AS d, SUM(error IS NOT NULL) AS e FROM redo_days GROUP BY part')) {
      say('${r['part']} ${r['n']} 天，做完 ${r['d']}，没成 ${r['e']}');
    }
    final out = File('$dir/after.db');
    if (out.existsSync()) out.deleteSync();
    await s.db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
    await s.db.close();
    work.renameSync(out.path);
    say('存好 ${out.lengthSync()} 字节');
  }, timeout: const Timeout(Duration(minutes: 20)), skip: skip);
}
