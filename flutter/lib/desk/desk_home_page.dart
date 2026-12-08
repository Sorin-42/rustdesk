// Desk Gateway: the user app's home tab (replaces the stock ID/password home page).
//
//   unenrolled → sign-up: server, invite (or invite link), username         (UI-01)
//   pending    → waiting for the owner (only if the owner turned auto-approve off)  (UI-02)
//   untrusted  → one-time code (people with Telegram; others verify silently)  (UI-03/05)
//   trusted    → [choose username once] → Macs: Connect · View · Shelf · Notify me  (UI-04)
//   revoked    → removed                                                     (UI-06)

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:url_launcher/url_launcher.dart';

import 'desk_api.dart';
import 'desk_ui.dart';
import 'desk_update.dart';

enum _Phase { loading, unenrolled, pending, untrusted, chooseName, trusted, revoked, error }

enum _Tab { macs, settings }

class DeskHomePage extends StatefulWidget {
  const DeskHomePage({Key? key}) : super(key: key);

  @override
  State<DeskHomePage> createState() => _DeskHomePageState();
}

class _DeskHomePageState extends State<DeskHomePage> with AutomaticKeepAliveClientMixin {
  _Phase _phase = _Phase.loading;
  _Tab _tab = _Tab.macs;
  Map<String, dynamic> _status = {};
  List<DeskHost> _hosts = [];
  String _error = '';
  bool _working = false;
  String _sentTo = '';
  bool _skipName = false;
  bool _fromLink = false;
  bool _keyFromLink = false;
  bool _editKey = false;
  Timer? _poll;

  final _server = TextEditingController();
  final _key = TextEditingController();
  final _invite = TextEditingController();
  final _username = TextEditingController();
  final _code = TextEditingController();
  final _device = TextEditingController();

  // live username check
  Timer? _debounce;
  String _checkState = ''; // '' | checking | available | taken | bad
  String _mailDomain = '';
  String _serverChecked = '';
  int _checkSeq = 0;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    DeskUpdate.start();
    DeskApi.inviteLink.addListener(_onLink);
    _refresh().then((_) => _onLink());
    _poll = Timer.periodic(const Duration(seconds: 10), (_) => _tick());
    _invite.addListener(_onInviteChanged);
  }

  @override
  void dispose() {
    DeskUpdate.stop();
    DeskApi.inviteLink.removeListener(_onLink);
    _poll?.cancel();
    _debounce?.cancel();
    for (final c in [_server, _key, _invite, _username, _code, _device]) {
      c.dispose();
    }
    super.dispose();
  }

  // ---------------------------------------------------------------- invite links
  /// entrodesk://join?server=…&code=… (opened from the link) or the same pasted into the invite box.
  void _onLink() {
    final link = DeskApi.inviteLink.value;
    if (link == null || !mounted) return;
    // Still loading: keep it until we know this device is not enrolled (_refresh calls back here).
    if (_phase == _Phase.loading) return;
    DeskApi.inviteLink.value = null;
    // An enrolled app ignores invite links: they never switch its server.
    if (_phase != _Phase.unenrolled) return;
    setState(() {
      if (link.server.isNotEmpty) _server.text = link.server;
      if (link.code.isNotEmpty) _invite.text = link.code;
      if (link.key.isNotEmpty) {
        _key.text = link.key;
        _keyFromLink = true;
        _editKey = false;
      }
      _fromLink = true;
    });
    _scheduleCheck();
  }

  void _onInviteChanged() {
    final link = DeskInviteLink.parse(_invite.text);
    if (link != null) {
      // a pasted link: split it into the boxes
      WidgetsBinding.instance.addPostFrameCallback((_) {
        setState(() {
          if (link.server.isNotEmpty) _server.text = link.server;
          if (link.key.isNotEmpty) {
            _key.text = link.key;
            _keyFromLink = true;
            _editKey = false;
          }
          _invite.text = link.code;
          _fromLink = true;
        });
        _scheduleCheck();
      });
    }
  }

  // ---------------------------------------------------------------- state
  _Phase _phaseOf(String s) {
    switch (s) {
      case 'unenrolled':
        return _Phase.unenrolled;
      case 'pending':
        return _Phase.pending;
      case 'untrusted':
        return _Phase.untrusted;
      case 'trusted':
        return _Phase.trusted;
      case 'revoked':
        return _Phase.revoked;
    }
    return _Phase.error;
  }

  String get _usernameNow => (_status['username'] ?? '').toString();
  String get _addressNow {
    final a = (_status['address'] ?? '').toString();
    return a.isNotEmpty ? a : _usernameNow;
  }

  Future<void> _refresh() async {
    final s = await DeskApi.status();
    if (!mounted) return;
    var phase = _phaseOf((s['state'] ?? '').toString());
    if (phase == _Phase.trusted) {
      final ses = await DeskApi.session();
      if (!mounted) return;
      if (ses.ok) {
        _status = ses.data;
        await _loadHosts();
      } else {
        final again = await DeskApi.status();
        phase = _phaseOf((again['state'] ?? '').toString());
        _status = again.data;
        if (phase == _Phase.trusted) _error = ses.message;
      }
    } else {
      _status = s.data;
    }
    if (phase == _Phase.trusted && _usernameNow.isEmpty && !_skipName && _status['operator'] is Map) {
      phase = _Phase.chooseName;
    }
    if (_server.text.isEmpty) {
      final api = (_status['api'] ?? '').toString();
      _server.text = api.isNotEmpty ? api : (_status['api_built_in'] ?? '').toString();
    }
    if (_key.text.isEmpty) _key.text = (_status['k1'] ?? '').toString();
    if (_device.text.isEmpty) _device.text = (_status['device_name'] ?? '').toString();
    if (_mailDomain.isEmpty) _mailDomain = (_status['mail_domain'] ?? '').toString();
    if (!mounted) return;
    setState(() => _phase = phase);
  }

  Future<void> _loadHosts() async {
    final r = await DeskApi.hosts();
    if (!mounted) return;
    setState(() {
      if (r.ok) {
        _hosts = ((r['hosts'] as List?) ?? []).whereType<Map<String, dynamic>>().map(DeskHost.fromJson).toList();
        if ((r['address'] ?? '').toString().isNotEmpty) _status['address'] = r['address'];
        if ((r['username'] ?? '').toString().isNotEmpty) _status['username'] = r['username'];
        _error = '';
      } else {
        _error = r.message;
        if (['expired', 'untrusted', 'unknown', 'revoked', 'lockdown'].contains(r.error)) _refresh();
      }
    });
  }

  Future<void> _tick() async {
    if (_working || !mounted) return;
    if (_phase == _Phase.pending) {
      final r = await DeskApi.enrollStatus();
      if (!mounted) return;
      if (r['status'] == 'approved') {
        await _run(_continueVerify);
      } else if (r['status'] == 'denied' || r.error == 'revoked') {
        _refresh();
      }
    } else if (_phase == _Phase.trusted) {
      _loadHosts();
    }
  }

  Future<void> _run(Future<void> Function() f) async {
    setState(() {
      _working = true;
      _error = '';
    });
    try {
      await f();
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  // ---------------------------------------------------------------- actions
  bool get _needKey => _status['k1_built_in'] == false;

  /// Check the server once per address (its answer must be signed with the Desk key).
  Future<DeskResult?> _ensureServer() async {
    final url = _server.text.trim();
    final key = _needKey ? _key.text.trim() : '';
    if (url.isEmpty || (_needKey && key.isEmpty)) return null;
    final memo = '$url|$key';
    if (memo == _serverChecked) return DeskResult({'ok': true});
    final s = await DeskApi.setServer(url, key);
    if (s.ok) {
      _serverChecked = memo;
      final info = s['server'];
      if (info is Map) _mailDomain = (info['mail_domain'] ?? '').toString();
    }
    return s;
  }

  void _scheduleCheck() {
    _debounce?.cancel();
    final u = _username.text.trim().toLowerCase();
    if (u.isEmpty) {
      setState(() => _checkState = '');
      return;
    }
    if (!RegExp(r'^[a-z0-9][a-z0-9._-]{1,30}[a-z0-9]$').hasMatch(u) || u.contains('..')) {
      setState(() => _checkState = 'bad');
      return;
    }
    setState(() => _checkState = 'checking');
    _debounce = Timer(const Duration(milliseconds: 450), () => _check(u));
  }

  Future<void> _check(String u) async {
    final seq = ++_checkSeq;
    if (_invite.text.trim().isEmpty || _server.text.trim().isEmpty) {
      if (mounted) setState(() => _checkState = '');
      return;
    }
    final s = await _ensureServer();
    if (s == null || !s.ok) {
      if (mounted && seq == _checkSeq) setState(() => _checkState = '');
      return;
    }
    final r = await DeskApi.usernameCheck(_invite.text.trim(), u);
    if (!mounted || seq != _checkSeq) return;
    setState(() {
      if (!r.ok) {
        _checkState = '';
        return;
      }
      if ((r['domain'] ?? '').toString().isNotEmpty) _mailDomain = r['domain'].toString();
      final current = (r['current'] ?? '').toString();
      if (current.isNotEmpty && _username.text.trim().isEmpty) _username.text = current;
      _checkState = r['available'] == true ? 'available' : (r['reason'] == 'bad_username' ? 'bad' : 'taken');
    });
  }

  Future<void> _signup() => _run(() async {
        final s = await _ensureServer();
        if (s == null) {
          _error = tr(_server.text.trim().isEmpty ? 'server' : 'key');
          return;
        }
        if (!s.ok) {
          _error = s.message;
          return;
        }
        final r = await DeskApi.enroll(_invite.text.trim(), _device.text.trim(), _username.text.trim());
        if (!r.ok) {
          _error = r.message;
          if (r.error == 'username_taken') _checkState = 'taken';
          return;
        }
        _invite.clear();
        if (r['status'] == 'approved') {
          await _continueVerify();
        } else {
          await _refresh();
        }
      });

  /// Approved (the invite is the approval): the one-time code is emailed now and the code step shows.
  Future<void> _continueVerify() async {
    final v = await DeskApi.verifyStart();
    if (v.ok && v['verified'] == true) {
      await _refresh();
      return;
    }
    await _refresh();
    if (v.ok) {
      _sentTo = (v['sent_to'] ?? '').toString();
    } else {
      _error = v.message;
    }
  }

  Future<void> _sendCode() => _run(() async {
        final r = await DeskApi.verifyStart();
        if (!r.ok) {
          _error = r.message;
          return;
        }
        if (r['verified'] == true) {
          await _refresh();
          return;
        }
        _sentTo = (r['sent_to'] ?? '').toString();
      });

  Future<void> _verify() => _run(() async {
        final r = await DeskApi.verifyFinish(_code.text.replaceAll(' ', ''));
        if (!r.ok) {
          _error = r.message;
          return;
        }
        _code.clear();
        _sentTo = '';
        await _refresh();
      });

  Future<void> _saveUsername() => _run(() async {
        final r = await DeskApi.setUsername(_username.text.trim());
        if (!r.ok) {
          _error = r.message;
          return;
        }
        _status['username'] = r['username'];
        _status['address'] = r['address'];
        await _refresh();
      });

  Future<void> _open(DeskHost h, String perm) async {
    // The session io_loop asks the mediator for a ticket with this permission.
    await bind.mainSetPeerOption(id: h.rustdeskId, key: 'desk-perm', value: perm == 'view' ? 'view' : '');
    if (!mounted) return;
    connect(context, h.rustdeskId, isFileTransfer: perm == 'files');
  }

  Future<void> _notify(DeskHost h) => _run(() async {
        final r = await DeskApi.notify(h.hostId);
        if (r.ok) {
          showToast(tr('notify_ok', {'name': h.name}));
        } else {
          _error = r.message;
        }
      });

  /// For a domain move the mediator didn't announce in time: accepted only if the new address
  /// answers with the same Desk signature, so this computer stays enrolled.
  Future<void> _changeServer() async {
    final ctl = TextEditingController(text: (_status['api'] ?? '').toString());
    final keyCtl = TextEditingController(text: (_status['k1'] ?? '').toString());
    final url = await showDialog<String>(
        context: context,
        builder: (c) => Theme(
              data: deskTheme(c),
              child: AlertDialog(
                backgroundColor: Colors.white,
                title: Text(tr('server')),
                content: SizedBox(
                  width: 420,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    TextField(
                        controller: ctl,
                        autofocus: true,
                        keyboardType: TextInputType.url,
                        decoration: deskInput(hint: tr('server_hint')),
                        onSubmitted: (v) => Navigator.pop(c, v)),
                    if (_needKey) ...[
                      const SizedBox(height: 12),
                      TextField(controller: keyCtl, style: deskMonoStyle, decoration: deskInput(hint: tr('key_hint'), helper: tr('key_help'))),
                    ],
                  ]),
                ),
                actions: [
                  DeskButton(tr('cancel'), primary: false, onPressed: () => Navigator.pop(c)),
                  DeskButton(tr('save'), onPressed: () => Navigator.pop(c, ctl.text)),
                ],
              ),
            ));
    final key = keyCtl.text.trim();
    ctl.dispose();
    keyCtl.dispose();
    if (url == null || url.trim().isEmpty) return;
    await _run(() async {
      final r = await DeskApi.setServer(url.trim(), _needKey ? key : '');
      if (!r.ok) {
        _error = r.message;
        return;
      }
      showToast(tr('server_saved', {'url': r['api_url']}));
      await _refresh();
    });
  }

  Future<void> _signout() async {
    final yes = await showDialog<bool>(
        context: context,
        builder: (c) => Theme(
              data: deskTheme(c),
              child: AlertDialog(
                backgroundColor: Colors.white,
                title: Text(tr('signout_q')),
                content: Text(tr('signout_body')),
                actions: [
                  DeskButton(tr('cancel'), primary: false, onPressed: () => Navigator.pop(c, false)),
                  DeskButton(tr('signout'), onPressed: () => Navigator.pop(c, true)),
                ],
              ),
            ));
    if (yes != true) return;
    await _run(() async {
      await DeskApi.signout();
      _hosts = [];
      _serverChecked = '';
      await _refresh();
    });
  }

  // ---------------------------------------------------------------- views
  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Theme(
      data: deskTheme(context),
      child: DeskLangScope(builder: (context) {
        Widget body;
        switch (_phase) {
          case _Phase.loading:
            body = const Center(child: CircularProgressIndicator(color: DeskColors.orange));
            break;
          case _Phase.unenrolled:
            return _splitScreen(_signupForm());
          case _Phase.pending:
            return _splitScreen(_pendingView());
          case _Phase.untrusted:
            return _splitScreen(_verifyView());
          case _Phase.chooseName:
            return _splitScreen(_chooseNameView());
          case _Phase.revoked:
            return _splitScreen(_revokedView());
          case _Phase.error:
            return _splitScreen(_errorView());
          case _Phase.trusted:
            body = _homeView();
            break;
        }
        return Scaffold(backgroundColor: DeskColors.paperLight, body: body);
      }),
    );
  }

  // ---- sign-up layout: dark brand panel left, form right
  Widget _splitScreen(Widget form) => Scaffold(
        backgroundColor: DeskColors.paper,
        body: LayoutBuilder(builder: (context, c) {
          final wide = c.maxWidth >= 760;
          final right = Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 20, 0),
              child: Row(children: [
                if (!wide) ...[const DeskLogo(size: 26), const SizedBox(width: 10), Text(deskAppName, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700))],
                const Spacer(),
                const DeskLangSwitch(),
              ]),
            ),
            Expanded(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
                  child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 440), child: form),
                ),
              ),
            ),
            if (!wide) Padding(padding: const EdgeInsets.only(bottom: 10), child: _credit(onDark: false)),
          ]);
          if (!wide) return right;
          return Row(children: [
            Container(
              width: (c.maxWidth * 0.38).clamp(300.0, 420.0),
              color: DeskColors.ink,
              padding: const EdgeInsets.fromLTRB(44, 48, 36, 32),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  const DeskLogo(),
                  const SizedBox(width: 12),
                  Text(deskAppName, style: const TextStyle(color: DeskColors.paper, fontSize: 20, fontWeight: FontWeight.w700, letterSpacing: -0.3)),
                ]),
                const Spacer(),
                Text(tr('hero'),
                    style: const TextStyle(color: DeskColors.paper, fontSize: 34, height: 1.15, fontWeight: FontWeight.w700, letterSpacing: -0.6)),
                const Spacer(),
                _credit(onDark: true),
              ]),
            ),
            Expanded(child: right),
          ]);
        }),
      );

  /// Credit to RustDesk, and where to get this app's source (AGPL-3.0 section 13).
  Widget _credit({required bool onDark}) {
    final src = (_status['source_url'] ?? '').toString();
    final style = TextStyle(fontFamily: deskMono, fontSize: 11, color: onDark ? const Color(0xFF9C978C) : DeskColors.muted);
    return Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
      Text('${tr('credit')} · ', style: style),
      if (src.isNotEmpty)
        InkWell(
          onTap: () => launchUrl(Uri.parse(src)),
          child: Text(tr('source'),
              style: style.copyWith(color: onDark ? DeskColors.paper : DeskColors.ink, decoration: TextDecoration.underline)),
        ),
    ]);
  }

  Widget _heading(String title, [String? sub]) => Padding(
        padding: const EdgeInsets.only(bottom: 20),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700, letterSpacing: -0.4)),
          if (sub != null && sub.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(sub, style: const TextStyle(fontSize: 14, color: DeskColors.muted, height: 1.4)),
          ],
        ]),
      );

  Widget _errorLine() => _error.isEmpty
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.only(top: 14),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(color: const Color(0xFFFDECEA), borderRadius: BorderRadius.circular(10)),
            child: Text(_error, style: const TextStyle(color: DeskColors.red, fontSize: 13)),
          ),
        );

  Widget _wideButton(String label, VoidCallback? onPressed) =>
      SizedBox(width: double.infinity, child: DeskButton(label, onPressed: onPressed, busy: _working, height: 48));

  Widget _signupForm() {
    final u = _username.text.trim().toLowerCase();
    final addr = u.isEmpty ? '' : (_mailDomain.isEmpty ? u : '$u@$_mailDomain');
    final (String txt, Color col) = switch (_checkState) {
      'available' => (tr('avail'), DeskColors.greenText),
      'taken' => (tr('taken'), DeskColors.red),
      'bad' => (tr('bad_username'), DeskColors.red),
      'checking' => (tr('checking'), DeskColors.muted),
      _ => ('', DeskColors.muted),
    };
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _heading(tr('join'), _fromLink ? tr('link_filled') : tr('join_sub')),
      DeskLabeled(
          tr('server'),
          TextField(
            controller: _server,
            keyboardType: TextInputType.url,
            style: const TextStyle(fontSize: 16),
            decoration: deskInput(hint: tr('server_hint'), helper: tr('server_from_admin')),
            onChanged: (_) => _scheduleCheck(),
          )),
      const SizedBox(height: 18),
      DeskLabeled(
          tr('invite'),
          TextField(
            controller: _invite,
            autofocus: _invite.text.isEmpty,
            style: const TextStyle(fontFamily: deskMono, fontSize: 18, letterSpacing: 3),
            decoration: deskInput(hint: tr('invite_hint')).copyWith(hintStyle: const TextStyle(fontSize: 14, letterSpacing: 0, color: Color(0xFF9C978C))),
            onChanged: (_) => _scheduleCheck(),
          )),
      if (_needKey && _keyFromLink && !_editKey && _key.text.trim().isNotEmpty) ...[
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
          decoration: BoxDecoration(color: DeskColors.chip, borderRadius: BorderRadius.circular(10), border: Border.all(color: DeskColors.border)),
          child: Row(children: [
            const Icon(Icons.check_circle, size: 18, color: DeskColors.greenText),
            const SizedBox(width: 8),
            Text(tr('key_from_link'), style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            const SizedBox(width: 10),
            Expanded(
                child: Text(_key.text.trim().split(',').first,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: deskMonoStyle.copyWith(color: DeskColors.muted))),
            TextButton(onPressed: () => setState(() => _editKey = true), child: Text(tr('edit'), style: const TextStyle(color: DeskColors.muted))),
          ]),
        ),
      ] else if (_needKey) ...[
        const SizedBox(height: 18),
        DeskLabeled(
            tr('key'),
            TextField(
              controller: _key,
              style: deskMonoStyle.copyWith(fontSize: 14),
              decoration: deskInput(hint: tr('key_hint'), helper: tr('key_help')),
              onChanged: (_) => _scheduleCheck(),
            )),
      ],
      const SizedBox(height: 18),
      DeskLabeled(
        tr('username'),
        TextField(
          controller: _username,
          style: const TextStyle(fontSize: 16),
          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[A-Za-z0-9._-]')), LengthLimitingTextInputFormatter(32)],
          decoration: deskInput(hint: 'zhilin'),
          onChanged: (_) => _scheduleCheck(),
          onSubmitted: (_) => _signup(),
        ),
        below: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(tr('username_note'), style: const TextStyle(fontSize: 13, color: DeskColors.muted)),
          const SizedBox(height: 2),
          Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
            Text(addr.isEmpty ? (_mailDomain.isEmpty ? 'username' : 'username@$_mailDomain') : addr,
                style: TextStyle(fontFamily: deskMono, fontSize: 13, fontWeight: FontWeight.w600, color: addr.isEmpty ? DeskColors.muted : DeskColors.ink)),
            const SizedBox(width: 8),
            Text(txt, style: TextStyle(fontSize: 13, color: col)),
          ]),
        ]),
      ),
      const SizedBox(height: 18),
      DeskLabeled(
          tr('device_name'),
          TextField(
            controller: _device,
            style: const TextStyle(fontSize: 16),
            inputFormatters: [LengthLimitingTextInputFormatter(80)],
            decoration: deskInput(helper: tr('device_help')),
          )),
      const SizedBox(height: 22),
      _wideButton(tr('create'), (_checkState == 'taken' || _checkState == 'bad' || u.isEmpty) ? null : _signup),
      _errorLine(),
    ]);
  }

  Widget _chooseNameView() {
    final u = _username.text.trim().toLowerCase();
    final dom = _mailDomain;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _heading(tr('choose_title'), tr('choose_sub')),
      DeskLabeled(
        tr('username'),
        TextField(
          controller: _username,
          autofocus: true,
          style: const TextStyle(fontSize: 16),
          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[A-Za-z0-9._-]')), LengthLimitingTextInputFormatter(32)],
          decoration: deskInput(hint: 'zhilin'),
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) => _saveUsername(),
        ),
        below: Text(u.isEmpty ? (dom.isEmpty ? 'username' : 'username@$dom') : (dom.isEmpty ? u : '$u@$dom'),
            style: const TextStyle(fontFamily: deskMono, fontSize: 13, fontWeight: FontWeight.w600)),
      ),
      const SizedBox(height: 22),
      _wideButton(tr('choose_save'), u.length < 3 ? null : _saveUsername),
      const SizedBox(height: 8),
      Center(
        child: TextButton(
          onPressed: _working
              ? null
              : () {
                  _skipName = true;
                  setState(() => _phase = _Phase.trusted);
                },
          child: Text(tr('later'), style: const TextStyle(color: DeskColors.muted)),
        ),
      ),
      _errorLine(),
    ]);
  }

  Widget _pendingView() {
    final link = (_status['link'] ?? '').toString();
    final showLink = link.startsWith('http') || link.startsWith('/start');
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _heading(tr('pending_title'), tr('pending_sub')),
      if (showLink) ...[
        Text(tr('pending_tg'), style: const TextStyle(fontSize: 13)),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
          decoration: BoxDecoration(color: Colors.white, border: Border.all(color: DeskColors.border), borderRadius: BorderRadius.circular(10)),
          child: Row(children: [
            Expanded(child: SelectableText(link, style: deskMonoStyle)),
            IconButton(
              tooltip: tr('copy'),
              icon: const Icon(Icons.copy, size: 18),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: link));
                showToast(tr('copied'));
              },
            ),
          ]),
        ),
        const SizedBox(height: 18),
      ],
      const ClipRRect(
          borderRadius: BorderRadius.all(Radius.circular(4)),
          child: LinearProgressIndicator(color: DeskColors.orange, backgroundColor: DeskColors.border)),
      _errorLine(),
    ]);
  }

  Widget _verifyView() {
    final expired = ((_status['trusted_until'] ?? 0) as num) > 0;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _sentTo.isEmpty
          ? _heading(tr(expired ? 'verify_again' : 'verify_title'), tr(expired ? 'verify_due' : 'verify_sub'))
          : _heading(tr('code_title'), tr('code_sub')),
      if (_sentTo.isEmpty)
        _wideButton(tr('verify_continue'), _sendCode)
      else ...[
        Text(tr('code_sent', {'to': _sentTo}), style: deskMonoStyle),
        const SizedBox(height: 12),
        TextField(
          controller: _code,
          autofocus: true,
          keyboardType: TextInputType.number,
          style: const TextStyle(fontFamily: deskMono, fontSize: 24, letterSpacing: 8),
          decoration: deskInput(hint: tr('code')),
          onSubmitted: (_) => _verify(),
        ),
        const SizedBox(height: 16),
        _wideButton(tr('verify'), _verify),
        TextButton(onPressed: _working ? null : _sendCode, child: Text(tr('resend'), style: const TextStyle(color: DeskColors.muted))),
      ],
      _errorLine(),
    ]);
  }

  Widget _revokedView() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _heading(tr('revoked_title'), tr('revoked_sub')),
        _wideButton(
            tr('start_over'),
            () => _run(() async {
                  await DeskApi.resetLocal();
                  await _refresh();
                })),
      ]);

  Widget _errorView() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _heading(tr('error_title'), (_status['user_message'] ?? _status['error'] ?? '').toString()),
        _wideButton(tr('retry'), () => _run(_refresh)),
      ]);

  // ---- home: dark sidebar + Macs / Settings
  Widget _homeView() {
    final op = (_status['operator'] is Map) ? _status['operator'] as Map : {};
    return Row(children: [
      _sidebar(op),
      Expanded(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(32, 20, 24, 0),
            child: Row(children: [
              if (_error.isNotEmpty)
                Expanded(child: Text(_error, style: const TextStyle(color: DeskColors.red, fontSize: 13)))
              else
                const Spacer(),
              const DeskLangSwitch(),
            ]),
          ),
          const DeskUpdateBanner(),
          Expanded(child: _tab == _Tab.macs ? _macsPanel() : _settingsPanel(op)),
        ]),
      ),
    ]);
  }

  Widget _sidebar(Map op) {
    Widget item(_Tab t, IconData icon, String label) {
      final on = _tab == t;
      return Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Material(
          color: on ? DeskColors.ink2 : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _tab = t),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(children: [
                Icon(icon, size: 18, color: on ? Colors.white : const Color(0xFFD6D1C6)),
                const SizedBox(width: 10),
                Text(label, style: TextStyle(fontSize: 14, fontWeight: on ? FontWeight.w600 : FontWeight.w400, color: on ? Colors.white : const Color(0xFFD6D1C6))),
              ]),
            ),
          ),
        ),
      );
    }

    final name = (op['name'] ?? '').toString();
    return Container(
      width: 220,
      color: DeskColors.ink,
      padding: const EdgeInsets.fromLTRB(14, 20, 14, 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 18),
          child: Row(children: [
            const DeskLogo(size: 28),
            const SizedBox(width: 10),
            Flexible(child: Text(deskAppName, overflow: TextOverflow.ellipsis, style: const TextStyle(color: DeskColors.paper, fontSize: 17, fontWeight: FontWeight.w700))),
          ]),
        ),
        item(_Tab.macs, Icons.desktop_mac_outlined, tr('macs')),
        item(_Tab.settings, Icons.settings_outlined, tr('settings')),
        const Spacer(),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: DeskColors.ink2, borderRadius: BorderRadius.circular(10)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(_usernameNow.isNotEmpty ? _usernameNow : name,
                style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 13)),
            if (_usernameNow.isNotEmpty) ...[
              const SizedBox(height: 2),
              SelectableText(_addressNow, style: const TextStyle(fontFamily: deskMono, color: DeskColors.mutedDark, fontSize: 11)),
              const SizedBox(height: 4),
              Text(tr('addr_note'), style: const TextStyle(color: DeskColors.mutedDark, fontSize: 11, height: 1.4)),
            ] else ...[
              const SizedBox(height: 4),
              Text(tr('no_username'), style: const TextStyle(color: DeskColors.mutedDark, fontSize: 11)),
              InkWell(
                onTap: () => setState(() {
                  _skipName = false;
                  _phase = _Phase.chooseName;
                }),
                child: Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(tr('pick_now'), style: const TextStyle(color: DeskColors.orangeSoft, fontSize: 12, fontWeight: FontWeight.w600)),
                ),
              ),
            ],
          ]),
        ),
      ]),
    );
  }

  Widget _macsPanel() {
    final ready = _hosts.where((h) => h.ready).length;
    return ListView(
      padding: const EdgeInsets.fromLTRB(32, 14, 32, 28),
      children: [
        Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Text(tr('your_macs'), style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700, letterSpacing: -0.4)),
          const SizedBox(width: 8),
          IconButton(
              tooltip: tr('refresh'),
              onPressed: _working ? null : () => _run(_loadHosts),
              icon: const Icon(Icons.refresh, size: 18, color: DeskColors.muted)),
          const Spacer(),
          Text(tr('n_available', {'n': ready}), style: const TextStyle(fontSize: 13, color: DeskColors.muted)),
        ]),
        const SizedBox(height: 14),
        if (_hosts.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 60),
            child: Center(child: Text(tr('no_macs'), style: const TextStyle(color: DeskColors.muted))),
          )
        else
          ..._hosts.map(_macCard),
      ],
    );
  }

  Widget _macCard(DeskHost h) {
    late Color dot;
    late String right;
    late Color rightColor;
    late String line;
    switch (h.status) {
      case 'ready':
        dot = DeskColors.green;
        right = tr('ready');
        rightColor = DeskColors.greenText;
        line = '';
        break;
      case 'busy':
        dot = DeskColors.amber;
        right = tr('in_use');
        rightColor = DeskColors.amberText;
        line = h.busyIsMe ? tr('you_connected') : tr('in_use_by', {'who': h.busyBy ?? '—'});
        break;
      case 'getting_ready':
        dot = const Color(0xFF7C8A99);
        right = tr('getting_ready');
        rightColor = DeskColors.muted;
        line = '';
        break;
      case 'needs_wipe':
        dot = const Color(0xFF7C8A99);
        right = tr('reassigned');
        rightColor = DeskColors.muted;
        line = '';
        break;
      default:
        dot = const Color(0xFFB9B4AA);
        right = tr('offline');
        rightColor = DeskColors.muted;
        line = '';
    }
    final canOpen = h.ready || (h.busy && h.busyIsMe);
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14), border: Border.all(color: DeskColors.border)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          DeskStatusDot(dot),
          const SizedBox(width: 10),
          Flexible(child: Text(h.name, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700))),
          const SizedBox(width: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(color: DeskColors.chip, borderRadius: BorderRadius.circular(6)),
            child: Text(tr(h.mode == 'dedicated' ? 'dedicated' : (h.mode == 'unassigned' ? 'unassigned_short' : 'shared')),
                style: const TextStyle(fontFamily: deskMono, fontSize: 11, color: DeskColors.muted)),
          ),
          const Spacer(),
          Text(right, style: TextStyle(fontSize: 13, color: rightColor)),
        ]),
        if (line.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(line, style: const TextStyle(fontSize: 13, color: DeskColors.muted)),
        ],
        if (canOpen || h.busy) ...[
          const SizedBox(height: 12),
          Wrap(spacing: 8, runSpacing: 8, children: [
            if (canOpen) DeskButton(tr('connect'), onPressed: () => _open(h, 'control')),
            // The Shelf is part of a session: the mediator only gives files tickets to the holder.
            if (h.busy && h.busyIsMe) DeskButton('Shelf', primary: false, icon: Icons.inventory_2_outlined, onPressed: () => _open(h, 'files')),
            if (h.busy && !h.busyIsMe && h.canView) DeskButton(tr('view'), primary: false, onPressed: () => _open(h, 'view')),
            if (h.busy && !h.busyIsMe) DeskButton(tr('notify'), primary: false, onPressed: _working ? null : () => _notify(h)),
          ]),
        ],
      ]),
    );
  }

  Widget _settingsPanel(Map op) {
    Widget row(String k, Widget v) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(children: [
            SizedBox(width: 140, child: Text(k, style: const TextStyle(fontSize: 13, color: DeskColors.muted))),
            Expanded(child: v),
          ]),
        );
    Widget card(String title, List<Widget> children) => Container(
          margin: const EdgeInsets.only(bottom: 16),
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14), border: Border.all(color: DeskColors.border)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            ...children,
          ]),
        );
    final days = (_status['days_left'] ?? 0).toString();
    return ListView(padding: const EdgeInsets.fromLTRB(32, 14, 32, 28), children: [
      Text(tr('settings'), style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700, letterSpacing: -0.4)),
      const SizedBox(height: 16),
      card(tr('account'), [
        row(tr('name'), Text((op['name'] ?? '').toString(), style: const TextStyle(fontWeight: FontWeight.w600))),
        row(tr('username'), Text(_usernameNow.isEmpty ? '—' : _usernameNow, style: const TextStyle(fontWeight: FontWeight.w600))),
        row(tr('address'), SelectableText(_usernameNow.isEmpty ? '—' : _addressNow, style: deskMonoStyle.copyWith(fontSize: 13))),
      ]),
      card(tr('this_computer'), [
        row(tr('server'), SelectableText((_status['api'] ?? '').toString(), style: deskMonoStyle.copyWith(fontSize: 13))),
        row('', Text(tr('verified_days', {'n': days}), style: const TextStyle(fontSize: 13, color: DeskColors.muted))),
        const SizedBox(height: 6),
        Wrap(spacing: 8, runSpacing: 8, children: [
          DeskButton(tr('server_addr'), primary: false, onPressed: _working ? null : _changeServer),
          DeskButton(tr('advanced'), primary: false, onPressed: () => DesktopTabPage.onAddSetting()),
          DeskButton(tr('signout'), primary: false, onPressed: _working ? null : _signout),
        ]),
      ]),
      card(tr('about'), [
        Text('$deskAppName · ${tr('version', {'v': (_status['version'] ?? '').toString()})}', style: const TextStyle(fontSize: 13)),
        const SizedBox(height: 6),
        _credit(onDark: false),
      ]),
    ]);
  }
}
