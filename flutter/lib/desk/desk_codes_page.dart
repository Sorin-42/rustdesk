// Desk Gateway: the host app's home screen (replaces RustDesk's ID/password panel on the Mac workers).
//
// From desk-agent's local feed on 127.0.0.1:8765:
//   /api/status  this Mac: name, registered, server reachable, who is connected
//   /api/codes   the connected person's codes only (their own address, then shared addresses
//                assigned to them), last 7 days
//   /api/m/<id>  one message as plain text
// Nobody connected: the Mac's status only. When the session ends, the person's codes disappear.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'desk_host_setup.dart';
import 'desk_ui.dart';

/// desk-agent's local feed. Its address is desk-agent's `mail_viewer` (default 127.0.0.1:8765); a Mac that
/// moves it sets DESK_AGENT_FEED for the host app. Only a loopback http address is accepted.
final String _feed = () {
  final o = (Platform.environment['DESK_AGENT_FEED'] ?? '').trim();
  final u = Uri.tryParse(o);
  if (u != null && u.scheme == 'http' && (u.host == '127.0.0.1' || u.host == 'localhost') && u.hasPort) {
    return 'http://${u.host}:${u.port}';
  }
  return 'http://127.0.0.1:8765';
}();

typedef DeskFetch = Future<String> Function(String path);

/// "Check for updates": desk-agent 0.1.3+ answers POST /api/update-check (header X-Desk-Host: 1).
Future<String> _httpPost(String path) async {
  final r = await http.post(Uri.parse('$_feed$path'), headers: {'X-Desk-Host': '1'}).timeout(const Duration(seconds: 4));
  if (r.statusCode != 200) throw 'HTTP ${r.statusCode}';
  return utf8.decode(r.bodyBytes);
}

Future<String> _httpFetch(String path) async {
  final r = await http.get(Uri.parse('$_feed$path')).timeout(const Duration(seconds: 4));
  if (r.statusCode != 200) throw 'HTTP ${r.statusCode}';
  return utf8.decode(r.bodyBytes);
}

class DeskCodesPage extends StatefulWidget {
  final DeskFetch fetch;
  final DeskFetch post;
  final Duration every;
  final DeskHostSystem system; // "Sign out this Mac"
  const DeskCodesPage({Key? key, this.fetch = _httpFetch, this.post = _httpPost, this.every = const Duration(seconds: 3), this.system = const DeskHostSystem()})
      : super(key: key);

  @override
  State<DeskCodesPage> createState() => _DeskCodesPageState();
}

class _DeskCodesPageState extends State<DeskCodesPage> with AutomaticKeepAliveClientMixin {
  Map<String, dynamic> _st = {};
  List<Map<String, dynamic>> _ids = [];
  List<Map<String, dynamic>> _people = [];
  int _now = 0;
  String? _error;
  bool _loaded = false;
  Timer? _poll;
  bool _asked = false; // "Check for updates" pressed: show the result
  String _checkError = '';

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
      final st = jsonDecode(await widget.fetch('/api/status')) as Map<String, dynamic>;
      final v = jsonDecode(await widget.fetch('/api/codes')) as Map<String, dynamic>;
      if (!mounted) return;
      setState(() {
        _st = st;
        _ids = ((v['identities'] as List?) ?? []).whereType<Map<String, dynamic>>().toList();
        _people = ((v['connected'] as List?) ?? []).whereType<Map<String, dynamic>>().toList();
        _now = (v['now'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
        _error = null;
        _loaded = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _ids = [];
        _people = [];
        _loaded = true;
      });
    }
  }

  void _copy(String code) {
    Clipboard.setData(ClipboardData(text: code));
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text('${tr('copied')} $code'), duration: const Duration(seconds: 2)));
  }

  Future<void> _open(Map<String, dynamic> m) async {
    String text;
    try {
      final v = jsonDecode(await widget.fetch('/api/m/${Uri.encodeComponent('${m['id']}')}')) as Map<String, dynamic>;
      text = (v['text'] ?? '').toString();
    } catch (e) {
      text = '${tr('open_msg_fail')} ($e)';
    }
    if (!mounted) return;
    showDialog(
        context: context,
        builder: (ctx) => Theme(
              data: deskTheme(ctx),
              child: AlertDialog(
                backgroundColor: Colors.white,
                title: Text((m['subject'] ?? '').toString(), style: const TextStyle(fontSize: 16)),
                content: SizedBox(
                    width: 560,
                    child: SingleChildScrollView(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('${m['from'] ?? ''}', style: deskMonoStyle),
                      const SizedBox(height: 10),
                      SelectableText(text),
                    ]))),
                actions: [DeskButton(tr('close'), primary: false, onPressed: () => Navigator.pop(ctx))],
              ),
            ));
  }

  // ---------------------------------------------------------------- pieces
  String _initials(String name) {
    final parts = name.trim().split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) return parts.first.characters.take(2).toString().toUpperCase();
    return (parts.first.characters.first + parts.last.characters.first).toUpperCase();
  }

  String _clock(int ts) {
    final d = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
    return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }

  String _spaced(String code) {
    if (code.length == 6 && RegExp(r'^\d+$').hasMatch(code)) return '${code.substring(0, 3)} ${code.substring(3)}';
    return code;
  }

  Widget _topBar() {
    final registered = _st['registered'] == true;
    final serverOk = _st['server_ok'] == true;
    final (String txt, Color dot) = _error != null
        ? (tr('agent_down'), DeskColors.amber)
        : !registered
            ? (tr('not_registered'), DeskColors.amber)
            : serverOk
                ? (tr('online'), DeskColors.greenBright)
                : (tr('server_down'), DeskColors.amber);
    return Container(
      height: 64,
      color: DeskColors.ink,
      padding: const EdgeInsets.symmetric(horizontal: 28),
      child: Row(children: [
        const DeskLogo(size: 28),
        const SizedBox(width: 14),
        Text(deskAppName.endsWith('Host') ? deskAppName.replaceAll(RegExp(r'Host$'), ' Host') : deskAppName,
            maxLines: 1, style: const TextStyle(color: DeskColors.paper, fontSize: 17, fontWeight: FontWeight.w700)),
        const SizedBox(width: 14),
        Expanded(
          child: Text((_st['name'] ?? '').toString(),
              maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontFamily: deskMono, fontSize: 12, color: DeskColors.mutedDark)),
        ),
        const SizedBox(width: 12),
        DeskStatusDot(dot, size: 9),
        const SizedBox(width: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 260),
          child: Text(txt, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: DeskColors.paper, fontSize: 13)),
        ),
        const SizedBox(width: 18),
        const DeskLangSwitch(onDark: true),
      ]),
    );
  }

  Widget _banner(Map<String, dynamic> p) {
    final name = (p['name'] ?? '').toString();
    final addr = (p['address'] ?? '').toString();
    final since = (p['since'] as num?)?.toInt();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 18),
      decoration: const BoxDecoration(color: DeskColors.orangeTint, border: Border(bottom: BorderSide(color: DeskColors.orangeLine))),
      child: Row(children: [
        Container(
          width: 44,
          height: 44,
          alignment: Alignment.center,
          decoration: const BoxDecoration(color: DeskColors.ink, shape: BoxShape.circle),
          child: Text(_initials(name), style: const TextStyle(color: DeskColors.orangeSoft, fontWeight: FontWeight.w700, fontSize: 17)),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr('is_connected', {'name': name}), style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
            if (since != null) Text(tr('since', {'t': _clock(since)}), style: const TextStyle(fontSize: 13, color: Color(0xFF5E3A26))),
            if (_linkLine().isNotEmpty) Text(_linkLine(), key: const Key('desk-link'), style: const TextStyle(fontSize: 13, color: Color(0xFF5E3A26))),
          ]),
        ),
        if (addr.isNotEmpty) SelectableText(addr, style: const TextStyle(fontFamily: deskMono, fontSize: 13)),
      ]),
    );
  }

  /// "Direct (same network) · 12 ms" for the newest session; the delay only once it was measured.
  String _linkLine() {
    final links = ((_st['links'] as List?) ?? []).whereType<Map<String, dynamic>>().toList();
    if (links.isEmpty) return '';
    return deskLinkText(links.last['route']?.toString() ?? '', (links.last['delay_ms'] as num?)?.toInt());
  }

  /// The newest code big (dark card), then the last few messages for this address.
  Widget _addressBlock(Map<String, dynamic> g, {required bool first}) {
    final msgs = ((g['messages'] as List?) ?? []).whereType<Map<String, dynamic>>().toList();
    if (msgs.isEmpty) return const SizedBox.shrink();
    final latest = msgs.first;
    final code = (latest['code'] ?? '').toString();
    final shared = g['shared'] == true;
    final from = (latest['from'] ?? '').toString();
    final subject = (latest['subject'] ?? '').toString();
    final when = deskAgo((latest['received_at'] as num?)?.toInt() ?? 0, _now);
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (shared || !first)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(children: [
              if (shared)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  margin: const EdgeInsets.only(right: 8),
                  decoration: BoxDecoration(color: DeskColors.ink, borderRadius: BorderRadius.circular(6)),
                  child: Text(DeskLang.zh ? '共享' : 'Shared', style: const TextStyle(color: DeskColors.paper, fontSize: 11, fontWeight: FontWeight.w600)),
                ),
              Flexible(
                child: Text(
                    [if ((g['name'] ?? '').toString().isNotEmpty && shared) g['name'], g['address']].join(' · '),
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontFamily: deskMono, fontSize: 12, color: DeskColors.muted)),
              ),
            ]),
          ),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(color: DeskColors.ink, borderRadius: BorderRadius.circular(16)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text([if (subject.isNotEmpty) subject, if (from.isNotEmpty) from, when].join(' · '),
                maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, color: DeskColors.mutedDark)),
            const SizedBox(height: 10),
            if (code.isNotEmpty)
              InkWell(
                onTap: () => _copy(code),
                child: Text(_spaced(code),
                    style: TextStyle(
                        fontFamily: deskMono,
                        fontSize: 60,
                        height: 1.05,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 10,
                        color: latest['code_confidence'] == 'high' || latest['code_confidence'] == null ? DeskColors.orangeSoft : DeskColors.mutedDark)),
              )
            else
              Text(subject, style: const TextStyle(fontSize: 22, color: DeskColors.paper)),
            if (latest['verified'] != true)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(tr('not_verified'), style: const TextStyle(fontSize: 12, color: Color(0xFFFF8A80), fontWeight: FontWeight.w600)),
              ),
            const SizedBox(height: 14),
            Wrap(spacing: 10, runSpacing: 8, children: [
              if (code.isNotEmpty) DeskButton(tr('copy_code'), onPressed: () => _copy(code)),
              DeskButton(tr('full_email'), primary: false, onDark: true, onPressed: () => _open(latest)),
            ]),
          ]),
        ),
        ...msgs.skip(1).take(4).map((m) => Container(
              margin: const EdgeInsets.only(top: 10),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12), border: Border.all(color: DeskColors.border)),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => _open(m),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                  child: Row(children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text((m['subject'] ?? m['from'] ?? '').toString(),
                            maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                        Text('${deskAgo((m['received_at'] as num?)?.toInt() ?? 0, _now)} · ${m['from'] ?? ''}',
                            maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12, color: DeskColors.muted)),
                      ]),
                    ),
                    if ((m['code'] ?? '').toString().isNotEmpty)
                      InkWell(
                        onTap: () => _copy(m['code'].toString()),
                        child: Text(_spaced(m['code'].toString()),
                            style: const TextStyle(fontFamily: deskMono, fontSize: 20, fontWeight: FontWeight.w600, letterSpacing: 3)),
                      ),
                  ]),
                ),
              ),
            )),
      ]),
    );
  }

  Future<void> _checkUpdates() async {
    setState(() {
      _asked = true;
      _checkError = '';
    });
    try {
      final v = jsonDecode(await widget.post('/api/update-check')) as Map<String, dynamic>;
      if (mounted && v['update'] is Map) setState(() => _st = {..._st, 'update': v['update']});
    } catch (e) {
      if (mounted) setState(() => _checkError = '$e'.contains('404') ? tr('upd_agent_old') : '${tr('upd_error')} $e');
    }
  }

  Widget _updateLine() {
    final u = _st['update'] is Map ? _st['update'] as Map : const {};
    final busy = u['checking'] == true || u['requested'] == true;
    String note = '';
    Color color = DeskColors.muted;
    if (_checkError.isNotEmpty) {
      (note, color) = (_checkError, DeskColors.red);
    } else if (busy && _asked) {
      note = tr('upd_checking');
    } else if (_asked && ((u['checked_at'] ?? 0) as num) > 0) {
      final msg = (u['message'] ?? '').toString();
      (note, color) = switch (u['outcome']) {
        'up_to_date' => (tr('upd_up_to_date'), DeskColors.greenText),
        'waiting' => (tr('upd_waiting'), DeskColors.ink),
        'installed' => (tr('upd_installed'), DeskColors.ink),
        'off' => (tr('upd_off'), DeskColors.muted),
        _ => ('${tr('upd_error')} $msg', DeskColors.red),
      };
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      DeskButton(tr('check_updates'), primary: false, busy: busy && _asked, onPressed: _checkUpdates),
      if (note.isNotEmpty) ...[
        const SizedBox(height: 6),
        Text(note, style: TextStyle(fontSize: 12, color: color, height: 1.4)),
      ],
    ]);
  }

  Widget _thisMac() {
    Widget row(String k, String v, [Color? c]) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(children: [
            Expanded(child: Text(k, style: const TextStyle(fontSize: 13, color: DeskColors.muted))),
            Flexible(child: Text(v, textAlign: TextAlign.right, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: c ?? DeskColors.ink))),
          ]),
        );
    final mode = (_st['mode'] ?? '').toString();
    final assigned = (_st['assigned_op'] ?? '').toString();
    return SizedBox(
      width: 300,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(tr('this_mac'), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12), border: Border.all(color: DeskColors.border)),
          child: Column(children: [
            row(tr('name'), (_st['name'] ?? '—').toString()),
            row(tr('mode'),
                mode == 'dedicated' ? '${tr('mode_dedicated')}${assigned.isNotEmpty ? ' · ${assigned.replaceFirst('op_', '')}' : ''}' : (mode == 'unassigned' ? tr('mode_unassigned') : (mode.isEmpty ? '—' : tr('mode_shared')))),
            row(tr('server_conn'), _st['server_ok'] == true ? tr('connected') : tr('not_connected'),
                _st['server_ok'] == true ? DeskColors.greenText : DeskColors.red),
            row(tr('host_version'), (_st['version'] ?? '—').toString()),
          ]),
        ),
        const SizedBox(height: 12),
        Text(tr('host_note'), style: const TextStyle(fontSize: 12, color: DeskColors.muted, height: 1.5)),
        const SizedBox(height: 14),
        _updateLine(),
        const SizedBox(height: 10),
        DeskButton(tr('mac_signout'), primary: false, onPressed: () async {
          if (await deskSignOutMac(context, widget.system, name: (_st['name'] ?? '').toString())) DeskHostHome.signedOut.value++;
        }),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Theme(
      data: deskTheme(context),
      child: DeskLangScope(builder: (context) {
        final person = _people.isNotEmpty ? _people.first : null;
        Widget main;
        if (!_loaded) {
          main = const Center(child: CircularProgressIndicator(color: DeskColors.orange));
        } else if (person == null) {
          main = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr('nobody'), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700, letterSpacing: -0.3)),
            const SizedBox(height: 6),
            Text(_error != null ? '${tr('agent_down')} ($_error)' : tr('nobody_sub'), style: const TextStyle(fontSize: 14, color: DeskColors.muted)),
          ]);
        } else {
          final addr = (person['address'] ?? '').toString();
          main = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr('your_codes'), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700, letterSpacing: -0.3)),
            const SizedBox(height: 14),
            if (_ids.isEmpty)
              Text(addr.isNotEmpty ? tr('no_codes', {'addr': addr}) : tr('no_codes_plain'), style: const TextStyle(fontSize: 14, color: DeskColors.muted))
            else
              for (var i = 0; i < _ids.length; i++) _addressBlock(_ids[i], first: i == 0 && _ids[i]['shared'] != true),
          ]);
        }
        return Scaffold(
          backgroundColor: DeskColors.paperLight,
          body: Column(children: [
            _topBar(),
            if (person != null) _banner(person),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(28, 24, 28, 24),
                child: LayoutBuilder(builder: (context, c) {
                  if (c.maxWidth < 760) {
                    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [main, const SizedBox(height: 24), _thisMac()]);
                  }
                  return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Expanded(child: main),
                    const SizedBox(width: 24),
                    _thisMac(),
                  ]);
                }),
              ),
            ),
          ]),
        );
      }),
    );
  }
}
