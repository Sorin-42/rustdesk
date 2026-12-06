// Desk Gateway: the host app's home screen. Vendor verification codes for the people who use this Mac, from
// desk-agent's local feed (http://127.0.0.1:8765/api/codes: mail the portal received for their addresses,
// last 7 days). Read only; whoever is in the remote session sees it in this window and can copy a code.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

const _feed = 'http://127.0.0.1:8765';
const _mono = TextStyle(fontFamily: 'monospace', fontSize: 12, letterSpacing: 0.4);

typedef DeskFetch = Future<String> Function(String path);

Future<String> _httpFetch(String path) async {
  final r = await http.get(Uri.parse('$_feed$path')).timeout(const Duration(seconds: 4));
  if (r.statusCode != 200) throw 'HTTP ${r.statusCode}';
  return utf8.decode(r.bodyBytes);
}

String _ago(int ts, int now) {
  final a = now - ts;
  if (a < 60) return 'just now · 刚刚';
  if (a < 3600) return '${a ~/ 60} min ago · ${a ~/ 60} 分钟前';
  if (a < 86400) return '${a ~/ 3600} h ago · ${a ~/ 3600} 小时前';
  return '${a ~/ 86400} d ago · ${a ~/ 86400} 天前';
}

class DeskCodesPage extends StatefulWidget {
  final DeskFetch fetch;
  final Duration every;
  const DeskCodesPage({Key? key, this.fetch = _httpFetch, this.every = const Duration(seconds: 3)}) : super(key: key);

  @override
  State<DeskCodesPage> createState() => _DeskCodesPageState();
}

class _DeskCodesPageState extends State<DeskCodesPage> with AutomaticKeepAliveClientMixin {
  List<Map<String, dynamic>> _ids = [];
  int _now = 0;
  String? _error;
  bool _loaded = false;
  Timer? _poll;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _load();
    _poll = Timer.periodic(widget.every, (_) => _load());
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final v = jsonDecode(await widget.fetch('/api/codes')) as Map<String, dynamic>;
      if (!mounted) return;
      setState(() {
        _ids = ((v['identities'] as List?) ?? []).cast<Map<String, dynamic>>();
        _now = (v['now'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
        _error = null;
        _loaded = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loaded = true;
      });
    }
  }

  void _copy(String code) {
    Clipboard.setData(ClipboardData(text: code));
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('Copied $code · 已复制'), duration: const Duration(seconds: 2)));
  }

  Future<void> _open(Map<String, dynamic> m) async {
    String text;
    try {
      final v = jsonDecode(await widget.fetch('/api/m/${Uri.encodeComponent('${m['id']}')}')) as Map<String, dynamic>;
      text = (v['text'] ?? '').toString();
    } catch (e) {
      text = 'Could not open this message · 无法打开此邮件 ($e)';
    }
    if (!mounted) return;
    showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
              title: Text((m['subject'] ?? '').toString(), style: const TextStyle(fontSize: 16)),
              content: SizedBox(
                  width: 560,
                  child: SingleChildScrollView(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('${m['from'] ?? ''}', style: _mono),
                    const SizedBox(height: 10),
                    SelectableText(text),
                  ]))),
              actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close · 关闭'))],
            ));
  }

  Widget _codeChip(BuildContext context, Map<String, dynamic> m, {bool big = false}) {
    final code = m['code']?.toString();
    if (code == null || code.isEmpty) return const SizedBox.shrink();
    final low = m['code_confidence'] != 'high';
    return InkWell(
      onTap: () => _copy(code),
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: big ? 14 : 8, vertical: big ? 6 : 2),
        decoration: BoxDecoration(
            color: low ? Colors.grey.shade600 : const Color(0xFFFF4F00), borderRadius: BorderRadius.circular(6)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(code,
              style: TextStyle(
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.w700,
                  fontSize: big ? 30 : 15,
                  letterSpacing: big ? 4 : 2,
                  color: Colors.white)),
          SizedBox(width: big ? 10 : 6),
          Icon(Icons.copy, size: big ? 18 : 13, color: Colors.white70),
        ]),
      ),
    );
  }

  Widget _identity(BuildContext context, Map<String, dynamic> g) {
    final msgs = ((g['messages'] as List?) ?? []).cast<Map<String, dynamic>>();
    final latest = msgs.isNotEmpty ? msgs.first : <String, dynamic>{};
    final name = (g['name'] ?? '').toString();
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.only(bottom: 14),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(name.isEmpty ? '—' : name, style: theme.textTheme.titleLarge),
              const SizedBox(height: 2),
              SelectableText((g['address'] ?? '').toString(), style: _mono.copyWith(color: theme.hintColor)),
            ])),
            _codeChip(context, latest, big: true),
          ]),
          if (latest.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('${_ago((latest['received_at'] as num?)?.toInt() ?? 0, _now)} · ${latest['from'] ?? ''}',
                style: TextStyle(fontSize: 12, color: theme.hintColor)),
            Text('${latest['subject'] ?? ''}', maxLines: 1, overflow: TextOverflow.ellipsis),
            if (latest['verified'] != true)
              const Text('⚠ sender not verified (SPF/DKIM) · 发件人未验证',
                  style: TextStyle(fontSize: 12, color: Colors.red, fontWeight: FontWeight.w600)),
          ],
          if (msgs.isNotEmpty)
            Theme(
              data: theme.copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: EdgeInsets.zero,
                title: Text('${msgs.length} message(s), last 7 days · 近 7 天 ${msgs.length} 封',
                    style: TextStyle(fontSize: 13, color: theme.hintColor)),
                children: msgs
                    .map((m) => ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: _codeChip(context, m),
                          title: Text('${m['subject'] ?? ''}', maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text('${_ago((m['received_at'] as num?)?.toInt() ?? 0, _now)} · ${m['from'] ?? ''}',
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          onTap: () => _open(m),
                        ))
                    .toList(),
              ),
            ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = Theme.of(context);
    Widget body;
    if (!_loaded) {
      body = const Center(child: CircularProgressIndicator());
    } else if (_error != null && _ids.isEmpty) {
      body = Text('The Desk agent on this Mac isn\'t answering yet · 本机 Desk 代理暂无响应\n($_error)',
          style: TextStyle(color: theme.hintColor));
    } else if (_ids.isEmpty) {
      body = Text('No vendor codes in the last 7 days · 近 7 天没有验证码邮件', style: TextStyle(color: theme.hintColor));
    } else {
      body = Column(children: _ids.map((g) => _identity(context, g)).toList());
    }
    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(28, 24, 28, 24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Vendor codes · 供应商验证码', style: theme.textTheme.headlineSmall),
              const SizedBox(height: 4),
              Text('Codes sent to the addresses below, last 7 days. Click a code to copy it. · '
                  '发往以下地址的验证码（近 7 天），点击验证码即可复制。',
                  style: TextStyle(fontSize: 13, color: theme.hintColor)),
              const SizedBox(height: 18),
              body,
            ]),
          ),
        ),
      ),
    );
  }
}
