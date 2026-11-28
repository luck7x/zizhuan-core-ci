// 最小 JSON Schema 校验（结构化输出用）；错误文字逐条照 lab/model-contract/gemini_contract.py，便于对照。

/// 最小 JSON Schema 校验：type / enum / required / additionalProperties:false / properties / items。
List<String> schemaErrors(Object? inst, Map sch, [String path = r'$']) {
  final errs = <String>[];
  final t = sch['type'];
  if (t != null) {
    final ok = switch (t) {
      'object' => inst is Map, 'array' => inst is List, 'string' => inst is String, 'integer' => inst is int,
      'boolean' => inst is bool, 'number' => inst is num, _ => true,
    };
    if (!ok) return ['$path: expected $t, got ${_pyType(inst)}'];
  }
  if (sch['enum'] is List && !(sch['enum'] as List).contains(inst)) errs.add('$path: ${_pyRepr(inst)} not in enum');
  if (t == 'object') {
    final m = inst as Map, props = (sch['properties'] as Map?) ?? const {};
    for (final r in (sch['required'] as List?) ?? const []) {
      if (!m.containsKey(r)) errs.add('$path: missing $r');
    }
    if (sch['additionalProperties'] == false) {
      for (final k in m.keys) {
        if (!props.containsKey(k)) errs.add('$path: unexpected $k');
      }
    }
    for (final e in m.entries) {
      if (props.containsKey(e.key)) errs.addAll(schemaErrors(e.value, props[e.key] as Map, '$path.${e.key}'));
    }
  }
  if (t == 'array' && sch['items'] is Map) {
    final l = inst as List;
    for (var i = 0; i < l.length; i++) {
      errs.addAll(schemaErrors(l[i], sch['items'] as Map, '$path[$i]'));
    }
  }
  return errs;
}

String _pyType(Object? v) => switch (v) { null => 'NoneType', String() => 'str', bool() => 'bool', int() => 'int', double() => 'float', List() => 'list', Map() => 'dict', _ => '$v'.runtimeType.toString() };
String _pyRepr(Object? v) => v is String ? "'$v'" : '$v';
