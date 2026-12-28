// 边写边收的回复（SSE）拼回和一次性回复一样的整段 JSON（docs/progress-plan.md §2）：三种接口格式各自的事件 → 原来 _parse 认的那种 body。
import 'dart:convert';

/// 收到一块：[chars] 正文新增几个字；[thinking] 只是在想。
typedef OnPiece = void Function({required int chars, required bool thinking});

class StreamReply {
  StreamReply(this.onPiece);
  final OnPiece onPiece;
  final _text = StringBuffer(), _blocks = <int, Map<String, Object?>>{}, _partial = <int, StringBuffer>{};
  Object? _finish, _usage, _whole, _error;
  Map<String, Object?> _messageUsage = {};
  bool _chat = false, _messages = false;

  /// 正文写完了：看到了结束标记。没看到就断开的不算数。
  bool done = false;

  /// 后面不会再有东西了（[done] 之后可能还有一块用量）。
  bool closed = false;

  void line(String s) {
    if (!s.startsWith('data:')) return;
    final data = s.substring(5).trim();
    if (data == '[DONE]') {
      done = closed = true;
      return;
    }
    if (!data.startsWith('{')) return;
    final Object? j;
    try {
      j = jsonDecode(data);
    } on FormatException {
      return;
    }
    if (j is! Map) return;
    if (j['error'] != null || j['type'] == 'error') {
      _error = j['error'] ?? j;
      done = closed = true;
    } else if (j['choices'] is List) {
      _chatPiece(j);
    } else if (j['type'] is String) {
      _typed(j['type'] as String, j);
    }
  }

  void _piece(String text, {bool thinking = false}) {
    if (text.isNotEmpty) onPiece(chars: thinking ? 0 : text.length, thinking: thinking);
  }

  void _chatPiece(Map j) {
    _chat = true;
    if (j['usage'] is Map) _usage = j['usage'];
    final choices = j['choices'] as List;
    if (choices.isEmpty || choices.first is! Map) return;
    final choice = choices.first as Map, delta = choice['delta'] ?? choice['message'];
    if (delta is Map) {
      final text = delta['content'], think = delta['reasoning_content'] ?? delta['reasoning'];
      if (think is String) _piece(think, thinking: true);
      if (text is String) {
        _text.write(text);
        _piece(text);
      }
    }
    if (choice['finish_reason'] != null) {
      _finish = choice['finish_reason'];
      done = true; // 后面可能还有一块用量，收得到就收
    }
  }

  void _typed(String type, Map j) {
    switch (type) {
      // Messages
      case 'message_start':
        _messages = true;
        final u = (j['message'] as Map?)?['usage'];
        if (u is Map) _messageUsage = {..._messageUsage, ...u.cast<String, Object?>()};
      case 'content_block_start':
        _blocks[j['index'] as int] = {...(j['content_block'] as Map).cast<String, Object?>()};
      case 'content_block_delta':
        final d = j['delta'] as Map, i = j['index'] as int;
        final piece = d['text'] ?? d['partial_json'] ?? d['thinking'];
        if (piece is! String) return;
        (_partial[i] ??= StringBuffer()).write(piece);
        _piece(piece, thinking: d['thinking'] != null);
      case 'message_delta':
        _finish = (j['delta'] as Map?)?['stop_reason'] ?? _finish;
        final u = j['usage'];
        if (u is Map) _messageUsage = {..._messageUsage, ...u.cast<String, Object?>()};
      case 'message_stop':
        done = closed = true;
      // Responses：最后一条带着整段结果
      case 'response.output_text.delta':
        if (j['delta'] is String) _piece(j['delta'] as String);
      case 'response.reasoning_summary_text.delta':
        if (j['delta'] is String) _piece(j['delta'] as String, thinking: true);
      case 'response.completed' || 'response.incomplete' || 'response.failed':
        _whole = j['response'];
        done = closed = true;
    }
  }

  /// 拼好的整段回复；什么都没认出来 = null。
  Object? get body {
    if (_error != null) return {'error': _error};
    if (_whole != null) return _whole;
    if (_chat) {
      return {
        'choices': [
          {'message': {'role': 'assistant', 'content': _text.toString()}, 'finish_reason': _finish},
        ],
        if (_usage != null) 'usage': _usage,
      };
    }
    if (_messages) {
      return {
        'content': [for (final i in _blocks.keys.toList()..sort()) _block(_blocks[i]!, _partial[i]?.toString() ?? '')],
        'stop_reason': _finish,
        'usage': _messageUsage,
      };
    }
    return null;
  }

  static Map<String, Object?> _block(Map<String, Object?> b, String got) {
    if (b['type'] == 'text') return {...b, 'text': '${b['text'] ?? ''}$got'};
    if (b['type'] != 'tool_use' || got.trim().isEmpty) return b; // 有的渠道把整份参数放在开头那一条里
    try {
      return {...b, 'input': jsonDecode(got)};
    } on FormatException {
      return {...b, 'input': null}; // 参数不完整：当没拿到，由调用方重发
    }
  }
}
