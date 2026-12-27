// 认人结果里，哪些名字直接改、哪些先问（docs/autobiography-plan.md §7.1 A3）。纯函数。
import '../domain/day_people_check.dart';
import '../domain/identity.dart';
import '../domain/model_refs.dart' show withoutRefs;
import '../domain/sounds_like.dart';
import '../knowledge/archive.dart';

/// 一个写法怎么处理。[state]：applied 改进正文；asked、proposed 正文不动，只记下来等用户点。
typedef NameFix = ({String heard, String written, String personId, String sure, String reason, String state});

/// [kept]：这张卡里用户改回去过的写法；[old]：0.7 之前写的卡，正文一律不动，等用户过目。
/// - 直接改：AI 说是听错的，该写的字确实是这个人的名字或别名（只叫名、不带姓的也行），听起来也像，而且拿得准；或者 AI 认出是 TA、没说听错，但读音和 TA 的名字一样、字不一样。
/// - 先问：AI 说不准；听起来不像，或者写的只是名字里的几个字（"苏宁"可能是漏听了"苏以宁"，也可能就是商店，真模型测试里改错过）；写的字正好是另一个人的名字，或用户说过"不是人"；AI 当成新人物，但读音和认识的某一个人一样。
List<NameFix> planNameFixes(PersonArchive archive, List<FoundPerson> found, {Set<String> kept = const {}, bool old = false}) {
  final rejected = archive.rejected.toSet();
  const named = isNameOf;
  final out = <NameFix>[];
  for (final f in found) {
    final key = normalizePersonText(f.name);
    if (kept.contains(key)) continue;
    void add(ArchivePerson p, String written, String sure, String reason, {required bool ask}) => out.add((
          heard: f.name, written: written, personId: p.id, sure: sure, reason: reason, state: old ? 'proposed' : ask ? 'asked' : 'applied'));
    final p = archive.byId[f.hint];
    if (p != null) {
      if (named(p, key)) continue; // 本来就是 TA 的名字、别名
      // 听起来一样的写法最准（"林玉桐"→"林语桐"，"玉桐"→"语桐"，不多姓也不少姓）；没有就用 AI 说的，但只认档案里的，它自己编的不用
      final forms = _forms(p);
      final written = forms.where((n) => soundsSame(f.name, n)).firstOrNull ?? forms.where((n) => normalizePersonText(n) == normalizePersonText(f.shouldBe)).firstOrNull;
      if (written == null) continue;
      final sounds = misheardOf(f.name, written);
      if (!sounds && _calledBy(key, p.name)) continue; // "老沈""野哥"是叫法，不是听错（真模型测试里被换成过全名）
      final other = archive.people.any((x) => x.id != p.id && (named(x, key) || x.heard.contains(f.name)));
      add(p, written, f.sure.isEmpty ? 'likely' : f.sure, withoutRefs(f.reason), ask: f.sure == 'unsure' || !sounds || other || rejected.contains(key));
    } else if (f.hint.isEmpty && !archive.people.any((x) => named(x, key))) {
      final same = [for (final x in archive.people) if (_forms(x).where((n) => soundsSame(f.name, n)).firstOrNull case final n?) (x, n)];
      if (same.length == 1) add(same.single.$1, same.single.$2, 'unsure', '读音和「${same.single.$2}」一样', ask: true);
    }
  }
  return out;
}

/// [key]（规范化的写法）本来就是这个人的名字、别名，或只叫名不带姓。
bool isNameOf(ArchivePerson p, String key) => _forms(p).any((n) => normalizePersonText(n) == key);

/// "老 / 小 / 阿"或"哥 / 姐 / 老师"这类字加上名字里的字：平常的叫法。
bool _calledBy(String key, String name) {
  final bare = key.replaceFirst(RegExp(r'^[老小阿大]'), '').replaceFirst(RegExp(r'(?:老师|师傅|师父|同学|主任|经理|哥|姐|弟|妹|叔|姨|总|工|导)$'), '');
  return bare.isNotEmpty && bare != key && bare.runes.every(name.runes.toSet().contains);
}

/// AI 只标了名、漏了前面的姓（"梦书瑶"只标"书瑶"）：前面那个字听着就是（或本来就是）TA 的姓时，补一条连姓的，免得只改一半。
List<Map> withSurnames(PersonArchive archive, String text, List<Map> raw) => [
      for (final r in raw) ...[
        r,
        if (archive.byId[r['hint']] case final p? when (r['name'] as String).isNotEmpty && (r['name'] as String).runes.length == p.name.runes.length - 1)
          for (var i = text.indexOf(r['name'] as String, 1); i > 0; i = text.indexOf(r['name'] as String, i + 1))
            if (text.substring(i - 1, i + (r['name'] as String).length) case final full when full == p.name || soundsSame(full, p.name))
              {...r, 'name': full, if (r['should_be'] != null) 'should_be': p.name},
      ],
    ];

/// 这个人可以怎么写：名字、别名、只叫名不带姓的（三个字以上的名字；两个字的只剩一个字，不像在叫人）。
List<String> _forms(ArchivePerson p) {
  final name = normalizePersonText(p.name), n = name.runes.length;
  return [p.name, ...p.aliases, if (n > 2 && RegExp(r'^[\u4e00-\u9fff]+$').hasMatch(name)) String.fromCharCodes(name.runes.skip(n > 3 ? 2 : 1))];
}
