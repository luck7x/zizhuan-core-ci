// 一天整理条目的稳定身份（docs/day-layer-plan.md §4.2，D3a）：纯函数的正反例。
import 'package:test/test.dart';
import 'package:zizhuan_core/day/src/scenes/scene_identity.dart';

SceneSpan s(int a, int b, [String card = 'c1']) => (card: card, start: a, end: b);
OldScene old(String id, List<SceneSpan> src, {bool active = true, List<SceneSpan> stale = const [], bool edited = false, String kind = 'timeline'}) =>
    OldScene(id, kind, active: active, sources: src, staleSources: stale, hasOverrides: edited);
NewScene fresh(List<SceneSpan> src, {String kind = 'timeline'}) => NewScene(kind, src);

void main() {
  group('分数', () {
    test('同卡重叠与相邻区间先合并；多卡求总交集 ÷ 总并集，只在一边的卡也计入并集', () {
      expect(mergeSpans([s(5, 8), s(0, 3), s(3, 5), s(10, 12)]), {'c1': [(0, 8), (10, 12)]});
      expect(spanScore([s(0, 10)], [s(0, 10)]), 1.0);
      expect(spanScore([s(0, 10)], [s(0, 10), s(0, 10, 'c2')]), 0.5);
      expect(spanScore([s(0, 10)], [s(20, 30)]), 0.0);
      expect(spanScore([], []), 0.0);
    });

    test('失效来源计入并集、不计入交集：不能靠失效来源抬高分数', () {
      expect(spanScore([s(0, 4)], [s(0, 4)]), 1.0);
      expect(spanScore([s(0, 4)], [s(0, 4)], [s(4, 10)]), 0.4);
    });
  });

  group('继承', () {
    test('同来源重跑：全部保留原 id，没有 gone', () {
      final m = matchScenes([old('A', [s(0, 10)]), old('B', [s(10, 20)])], [fresh([s(10, 20)]), fresh([s(0, 10)])]);
      expect(m.inherited, ['B', 'A']);
      expect(m.gone, isEmpty);
      expect(m.review, isEmpty);
    });

    test('调用方已把来源搬到新坐标（正文改动后平移）：照样继承', () {
      final m = matchScenes([old('A', [s(3, 13)])], [fresh([s(3, 13)])]);
      expect(m.inherited, ['A']);
    });

    test('不同种类不配对', () {
      final m = matchScenes([old('A', [s(0, 10)], kind: 'plan')], [fresh([s(0, 10)])]);
      expect(m.inherited, [null]);
      expect(m.gone, {'A'});
    });

    test('多卡来源：分数 0.5 恰好继承', () {
      final m = matchScenes([old('A', [s(0, 10), s(0, 10, 'c2')])], [fresh([s(0, 10)])]);
      expect(m.inherited, ['A']);
    });

    test('分数不到 0.5：新建，旧的 gone', () {
      final m = matchScenes([old('A', [s(0, 10)])], [fresh([s(0, 4)])]);
      expect(m.inherited, [null]);
      expect(m.gone, {'A'});
    });
  });

  group('互为最优与并列', () {
    test('新甲的最优是 A，但 A 的最优是新乙：A 给乙，甲新建（不出现"甲先占 A"）', () {
      final m = matchScenes([old('A', [s(0, 10)])], [fresh([s(0, 6)]), fresh([s(0, 9)])]);
      expect(m.inherited, [null, 'A']);
    });

    test('两个旧条目来源相同、分数并列：都不继承', () {
      final m = matchScenes([old('A', [s(0, 10)]), old('B', [s(0, 10)])], [fresh([s(0, 10)])]);
      expect(m.inherited, [null]);
      expect(m.gone, {'A', 'B'});
    });

    test('两个新条目抢同一个旧条目且分数并列：都不继承', () {
      final m = matchScenes([old('A', [s(0, 10)])], [fresh([s(0, 10)]), fresh([s(0, 10)])]);
      expect(m.inherited, [null, null]);
    });
  });

  group('拆合', () {
    test('85 / 15 不对称拆分：没有人工修改时主分支继承', () {
      final m = matchScenes([old('A', [s(0, 100)])], [fresh([s(0, 85)]), fresh([s(85, 100)])]);
      expect(m.inherited, ['A', null]);
      expect(m.review, isEmpty);
    });

    test('85 / 15 不对称拆分：有人工修改时不继承，修改转 needs_review', () {
      final m = matchScenes([old('A', [s(0, 100)], edited: true)], [fresh([s(0, 85)]), fresh([s(85, 100)])]);
      expect(m.inherited, [null, null]);
      expect(m.gone, {'A'});
      expect(m.review, {'A'});
    });

    test('只拆出不到一成：不算被拆，带修改且分数 ≥ 0.8 照样继承', () {
      final m = matchScenes([old('A', [s(0, 100)], edited: true)], [fresh([s(0, 95)]), fresh([s(95, 100)])]);
      expect(m.inherited, ['A', null]);
      expect(m.review, isEmpty);
    });

    test('两条合成一条：分数并列不继承；带修改的转 needs_review', () {
      final m = matchScenes([old('A', [s(0, 50)], edited: true), old('B', [s(50, 100)])], [fresh([s(0, 100)])]);
      expect(m.inherited, [null]);
      expect(m.gone, {'A', 'B'});
      expect(m.review, {'A'});
    });

    test('原本就重叠的两条带修改原样重跑：不是拆合，都继承', () {
      final m = matchScenes([old('A', [s(0, 10)], edited: true), old('B', [s(5, 15)], edited: true)], [fresh([s(0, 10)]), fresh([s(5, 15)])]);
      expect(m.inherited, ['A', 'B']);
      expect(m.review, isEmpty);
    });

    test('带修改的 active 与同源的 gone 并存，原样重跑：active 继承，修改照用', () {
      final m = matchScenes([old('A', [s(0, 10)], edited: true), old('G', [s(0, 10)], active: false)], [fresh([s(0, 10)])]);
      expect(m.inherited, ['A']);
      expect(m.review, isEmpty);
      expect(m.recovered, isEmpty);
    });

    test('合并了别的旧条目的新条目，不能继承带修改的旧条目（即使分数够）', () {
      final m = matchScenes([old('A', [s(0, 90)], edited: true), old('B', [s(90, 100)])], [fresh([s(0, 100)])]);
      expect(m.inherited, [null]);
      expect(m.review, {'A'});
    });
  });

  group('人工保护', () {
    test('分数在 0.5–0.8：没有修改继承，有修改不继承', () {
      expect(matchScenes([old('A', [s(0, 10)])], [fresh([s(0, 7)])]).inherited, ['A']);
      final m = matchScenes([old('A', [s(0, 10)], edited: true)], [fresh([s(0, 7)])]);
      expect(m.inherited, [null]);
      expect(m.review, {'A'});
    });

    test('带修改的旧条目有失效来源：分数够也不继承', () {
      final m = matchScenes([old('A', [s(0, 9)], stale: [s(9, 10)], edited: true)], [fresh([s(0, 9)])]);
      expect(m.inherited, [null]);
      expect(m.review, {'A'});
    });

    test('来源大部分失效：剩下的一小段即使和新条目完全相同，分数也上不去', () {
      final m = matchScenes([old('A', [s(0, 2)], stale: [s(2, 10)])], [fresh([s(0, 2)])]);
      expect(m.inherited, [null]);
    });
  });

  group('active 与 gone', () {
    test('先配 active，再用剩下的新条目找回 gone；active 优先', () {
      final m = matchScenes([old('G', [s(0, 10)], active: false), old('A', [s(0, 10)])], [fresh([s(0, 10)])]);
      expect(m.inherited, ['A']);
      expect(m.gone, isEmpty, reason: 'G 本来就是 gone，不算本次变 gone');
    });

    test('找回 gone：id 继承；带修改的列入 recovered，修改要逐条核对，不自动恢复', () {
      final m = matchScenes([old('G', [s(0, 10)], active: false, edited: true)], [fresh([s(0, 10)])]);
      expect(m.inherited, ['G']);
      expect(m.recovered, {'G'});
      expect(m.review, isEmpty);
    });

    test('找回 gone 也要过人工保护门槛', () {
      final m = matchScenes([old('G', [s(0, 10)], active: false, edited: true)], [fresh([s(0, 7)])]);
      expect(m.inherited, [null]);
      expect(m.recovered, isEmpty);
      expect(m.review, {'G'});
    });
  });

  test('锚点核对：锚点与条目当前来源的分数', () {
    expect(anchorScore([s(0, 10)], [s(0, 10)]), 1.0);
    expect(anchorScore([s(0, 10)], [s(0, 5)]), 0.5);
  });
}
