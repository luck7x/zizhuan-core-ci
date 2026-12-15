// 模型输出里的编号（2026-12-15）：档案里的人 P1、P2……，"我" ME，证据 e1、e2……。有的模型写成"P6 林晓""e2（请客）"，
// 校验时只取开头的编号（实测 deepseek-v4.1-flash 会这样写，按原样对不上会把整条证据丢掉）。
String refOf(Object? raw, {String prefix = 'P'}) {
  if (raw is! String) return '';
  final m = RegExp('^\\s*(ME|$prefix\\d+)(?![0-9])').firstMatch(raw);
  return m?.group(1) ?? raw.trim();
}
