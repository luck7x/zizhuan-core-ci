import 'package:test/test.dart';
import 'package:zizhuan_core/base/src/text/text_mapping.dart';

void main() {
  const old = '晚上和小张吃火锅。他说下周五去面试。';
  TextAnchor at(String t, String sub) => TextAnchor.at(t, t.indexOf(sub), t.indexOf(sub) + sub.length);

  test('前面插入：位置整体后移', () {
    final m = TextMapping(old, '周四$old');
    expect(m.map(0), 2);
    expect(m.mapRange(0, 9), (2, 11));
    final a = m.remap(at(old, '小张'))!;
    expect((a.start, a.end, a.text), (5, 7, '小张'));
  });
  test('段内改了一个字：身份区间照样搬过去（文字变了），覆盖锚点不受影响', () {
    final m = TextMapping(old, '晚上和小张吃烤肉。他说下周五去面试。');
    expect(m.mapRange(0, 9), (0, 9));
    expect(m.remap(at(old, '小张'))!.start, 3);
  });
  test('整段删掉：区间为空', () {
    final m = TextMapping(old, '他说下周五去面试。');
    expect(m.mapRange(0, 9), isNull);
    expect(m.mapRange(9, 18), (0, 9));
  });
  test('被改的文字没了 → null（needs_review）', () {
    expect(TextMapping(old, '晚上和老李吃火锅。他说下周五去面试。').remap(at(old, '小张')), isNull);
  });
  test('整句挪了位置：靠 前文+文字+后文 唯一找到', () {
    final m = TextMapping('甲乙丙。和小张吃饭。丁戊己。', '丁戊己。甲乙丙。和小张吃饭。');
    final a = m.remap(at('甲乙丙。和小张吃饭。丁戊己。', '小张'))!;
    expect('丁戊己。甲乙丙。和小张吃饭。'.substring(a.start, a.end), '小张');
  });
  // 下面三条：被改的文字随所在句子一起被挪走（diff 对齐的是另一大段不变的文字），按位置搬不过去，才轮到 ②③
  const tail = '一二三四五六七八九十甲乙丙丁戊己庚辛。';
  test('② 之外：文字唯一但前后文完全变了（相似度 < 0.6）→ null', () {
    const o = '今天和小张去看电影了。$tail', n = '$tail明年再找小张聚聚吧。';
    final m = TextMapping(o, n);
    expect(m.mapRange(o.indexOf('小张'), o.indexOf('小张') + 2), isNull, reason: '前提：按位置搬不过去');
    expect(m.remap(at(o, '小张')), isNull);
  });
  test('③ 文字唯一且前后文大体还在（相似度 ≥ 0.6）→ 找到', () {
    const o = '今天和小张去看电影了。$tail', n = '$tail今天和小张去看电影。';
    final m = TextMapping(o, n);
    expect(m.mapRange(o.indexOf('小张'), o.indexOf('小张') + 2), isNull);
    final a = m.remap(at(o, '小张'))!;
    expect(n.substring(a.start, a.end), '小张');
  });
  test('文字在新正文里出现两次且按位置搬不过去 → null', () {
    const o = '今天和小张去看电影了。$tail', n = '$tail小张说小张不来。';
    expect(TextMapping(o, n).remap(at(o, '小张')), isNull);
  });
  test('按位置对得上且文字相同 → 直接沿用，不看前后文（06 §2.4 第一步）', () {
    expect(TextMapping('今天和小张去看电影了。', '小张：明年见。').remap(at('今天和小张去看电影了。', '小张')), isNotNull);
  });
  test('右端后面紧挨着新插入的文字：不算进区间', () {
    expect(TextMapping('和小张吃饭。', '和小张吃饭。然后回家。').mapRange(0, 6), (0, 6));
    expect(TextMapping('和小张吃饭。', '先上课。和小张吃饭。').mapRange(0, 6), (4, 10));
  });
  test('替换要算进区间：整段替换、替换开头、替换结尾；相邻的另一段不受影响', () {
    expect(TextMapping('吃饭', '睡觉').mapRange(0, 2), (0, 2), reason: '整段换掉不是删除');
    final head = TextMapping('吃饭了。他走了。', '睡觉了。他走了。');
    expect(head.mapRange(0, 4), (0, 4));
    expect(head.mapRange(4, 8), (4, 8));
    final tail = TextMapping('我们去吃饭。他走了。', '我们去喝下午茶。他走了。');
    expect(tail.mapRange(0, 6), (0, 8));
    expect(tail.mapRange(6, 10), (8, 12));
    expect(TextMapping('吃饭。他走了。', '他走了。').mapRange(0, 3), isNull, reason: '纯删除才是空');
  });
}
