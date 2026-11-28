// 全部人名均为虚构。真实合同由 CLOUDFLARE_ACCOUNT_ID / CLOUDFLARE_API_TOKEN 开关控制。
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/people/src/ai/person_decider.dart';

const cases = [
  (
    group: '名字包含',
    id: '晓萌',
    surface: '晓萌',
    text: '林晓萌早就和我约好了，今天晓萌陪我去医院。',
    name: '林晓萌',
    evidence: '和用户一起去医院的朋友。',
    want: 'B',
  ),
  (
    group: '名字包含',
    id: '宁宁',
    surface: '宁宁',
    text: '乔宁宁昨晚说今天有空，宁宁约我去图书馆。',
    name: '乔宁宁',
    evidence: '常和用户去图书馆的同门。',
    want: 'B',
  ),
  (
    group: '同姓不同名',
    id: '林姓',
    surface: '林晓岚',
    text: '今天第一次认识林晓岚，她是刚来实验室的新同学。',
    name: '林晓萌',
    evidence: '用户多年的朋友，已经在外地工作。',
    want: 'A',
  ),
  (
    group: '同姓不同名',
    id: '周姓',
    surface: '周沐晴',
    text: '今天新来的周沐晴自我介绍，她和我以前认识的周沐秋是两个人。',
    name: '周沐秋',
    evidence: '用户以前的同门。',
    want: 'A',
  ),
  (
    group: '称谓把关',
    id: '泛指中介',
    surface: '中介',
    text: '许岚说，中介通常按合同收取服务费，这里说的是整个行业。',
    name: '许岚',
    evidence: '与用户讨论行业知识的朋友。',
    want: 'G',
  ),
  (
    group: '称谓把关',
    id: '具体医生',
    surface: '医生',
    text: '医生让我下周再去复查，我没记下这位医生的姓名。',
    name: '陈雨禾',
    evidence: '用户的同门，不是医生。',
    want: 'A',
  ),
];
void main() {
  test('人物选择题协议版本与预选阈值固定，合同样例只使用局部选项', () {
    expect(personResolutionVersion, 'clef-people-v1');
    expect(personResolutionThreshold, .85);
    expect(cases, hasLength(6));
  });
  final account = Platform.environment['CLOUDFLARE_ACCOUNT_ID'],
      token = Platform.environment['CLOUDFLARE_API_TOKEN'];
  for (final c in cases) {
    for (var attempt = 1; attempt <= 2; attempt++) {
      test(
        'V4真实clef ${c.group}/${c.id} #$attempt',
        () async {
          final http = ModelHttp();
          addTearDown(http.close);
          final decider = ClefPersonDecider(
            CloudflareAi(http, account: account!, token: token!),
          );
          final answer = (await decider.choose([
            (
              pendingKey: 'test',
              surface: c.surface,
              descriptor: '',
              sentences: [c.text],
              candidates: <PersonCandidate>[
                (
                  id: 'local-p1',
                  name: c.name,
                  aliases: [],
                  evidence: c.evidence,
                ),
              ],
            ),
          ], beforeRequest: () async {}))['test']!;
          print(
            '[V4 actual] ${c.group}/${c.id} #$attempt: ${jsonEncode({'choice': answer.choice, 'p': answer.p, 'confidence': answer.confidence})}',
          );
          expect(answer.choice, c.want);
          if (c.want == 'B') {
            expect(
              answer.p,
              greaterThanOrEqualTo(personResolutionThreshold),
              reason: '达不到预选阈值必须如实失败，不放宽',
            );
          }
        },
        skip:
            account == null ||
                account.trim().isEmpty ||
                token == null ||
                token.trim().isEmpty
            ? '没有Cloudflare凭据，离线不请求'
            : false,
        timeout: const Timeout(Duration(minutes: 2)),
      );
    }
  }
}
