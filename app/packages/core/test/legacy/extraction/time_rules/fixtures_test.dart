// 用 pi 独立写出的期望值（fixtures.yaml）逐条核对实现；打印全部不一致并写报告到 <仓库>/tmp/time-rules/report.txt。
import 'dart:io';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:yaml/yaml.dart';
import 'package:zizhuan_core/legacy/extraction/src/domain/time_rules.dart';

DateTime? _t(Object? v) => v == null || '$v'.isEmpty ? null : DateTime.parse('${'$v'.length == 10 ? '${v}T00:00' : v}Z');
String _snake(String s) => s.replaceAllMapped(RegExp('[A-Z]'), (m) => '_${m[0]!.toLowerCase()}');

void main() {
  final f = File('test/legacy/extraction/time_rules/fixtures.yaml');
  if (!f.existsSync()) return;
  tzdata.initializeTimeZones();
  final cases = loadYaml(f.readAsStringSync()) as YamlList;
  final report = StringBuffer();
  var fails = 0;
  for (final k in cases) {
    final e = k['expect'] as YamlMap;
    final b = '${k['boundary'] ?? '04:00'}'.split(':');
    final c = TimeContext(_t(k['input_local'])!,
        tzName: '${k['tz'] ?? 'Asia/Shanghai'}',
        boundaryMin: int.parse(b[0]) * 60 + int.parse(b[1]),
        tense: Tense.values.byName('${k['tense'] ?? 'unknown'}'));
    final exprs = k['exprs'] as YamlList?;
    final r = exprs == null ? resolveTime('${k['expr']}', c) : resolveEvent([for (final x in exprs) '$x'], c);
    final diffs = <String>[];
    void cmp(String what, Object? want, Object? got) {
      if (want != null && '$want'.isNotEmpty && '$want' != '$got') diffs.add('$what 期望 $want 实际 $got');
    }

    cmp('status', e['status'], r.status.name);
    if (r.status != Status.unresolved || e['start'] != null) {
      cmp('start', _t(e['start']), r.span?.start);
      cmp('end', _t(e['end']), r.span?.end);
    }
    cmp('precision', e['precision'], r.precision == null ? null : _snake(r.precision!.name));
    cmp('anchor', e['anchor_policy'], r.anchor == null ? null : _snake(r.anchor!.name));
    final wantC = (e['candidates'] as YamlList?)?.map((x) => _t(x['start'])).toSet() ?? {};
    if (wantC.isNotEmpty) cmp('candidates', wantC.toList()..sort(), (r.candidates.map((x) => x.start).toList()..sort()));
    final line = '${diffs.isEmpty ? 'ok  ' : 'DIFF'} ${k['id']} ${k['expr'] ?? k['exprs']} @${k['input_local']} ${k['tense']}'
        '${diffs.isEmpty ? '' : '\n      ${diffs.join('\n      ')}\n      实际：$r${'${k['doc_gap'] ?? ''}'.isEmpty ? '' : '\n      doc_gap：${k['doc_gap']}'}'}';
    report.writeln(line);
    if (diffs.isNotEmpty) fails++;
  }
  report.writeln('\n共 ${cases.length} 条，不一致 $fails 条');
  final out = File('../../../tmp/time-rules/report.txt')..createSync(recursive: true);
  out.writeAsStringSync(report.toString());
  print(report);
  test('fixtures 全部一致', () => expect(fails, 0, reason: '见 tmp/time-rules/report.txt'));
}
