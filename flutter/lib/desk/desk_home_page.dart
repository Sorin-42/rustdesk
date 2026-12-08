// Desk Gateway: the operator's home tab (replaces the stock ID/password home page).
//
//   unenrolled → invite code            (UI-01)
//   pending    → wait for the owner     (UI-02)
//   untrusted  → one-time code          (UI-03, also day 30 / UI-05)
//   trusted    → Your Mac / Shared list (UI-04) → Connect · View · Shelf · Notify me
//   revoked    → removed                (UI-06)

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:url_launcher/url_launcher.dart';

import 'desk_api.dart';

enum _Phase { loading, unenrolled, pending, untrusted, trusted, revoked, error }

const _mono = TextStyle(fontFamily: 'monospace', fontSize: 12, letterSpacing: 0.4);

/// The app's own name (DESK_APP_NAME at build time, e.g. EntroDesk), for the texts below.
String get _app {
  try {
    return bind.mainGetAppNameSync();
  } catch (_) {
    return 'EntroDesk';
  }
}

class DeskHomePage extends StatefulWidget {
  const DeskHomePage({Key? key}) : super(key: key);

  @override
  State<DeskHomePage> createState() => _DeskHomePageState();
}

class _DeskHomePageState extends State<DeskHomePage>
    with AutomaticKeepAliveClientMixin {
  _Phase _phase = _Phase.loading;
  Map<String, dynamic> _status = {};
  List<DeskHost> _hosts = [];
  String _error = '';
  bool _working = false;
  String _sentTo = '';
  Timer? _poll;

  final _server = TextEditingController();
  final _key = TextEditingController();
  final _invite = TextEditingController();
  final _name = TextEditingController();
  final _code = TextEditingController();

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _refresh();
    _poll = Timer.periodic(const Duration(seconds: 10), (_) => _tick());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _server.dispose();
    _key.dispose();
    _invite.dispose();
    _name.dispose();
    _code.dispose();
    super.dispose();
  }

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
        // Expired / revoked / offline: ask the status again (it was updated on disk).
        final again = await DeskApi.status();
        phase = _phaseOf((again['state'] ?? '').toString());
        _status = again.data;
        if (phase == _Phase.trusted) {
          _error = ses.message;
        }
      }
    } else {
      _status = s.data;
    }
    if (_name.text.isEmpty) _name.text = (_status['device_name'] ?? '').toString();
    if (_server.text.isEmpty) {
      final api = (_status['api'] ?? '').toString();
      _server.text = api.isNotEmpty ? api : (_status['api_built_in'] ?? '').toString();
    }
    if (_key.text.isEmpty) _key.text = (_status['k1'] ?? '').toString();
    if (!mounted) return;
    setState(() => _phase = phase);
  }

  Future<void> _loadHosts() async {
    final r = await DeskApi.hosts();
    if (!mounted) return;
    setState(() {
      if (r.ok) {
        _hosts = ((r['hosts'] as List?) ?? [])
            .whereType<Map<String, dynamic>>()
            .map(DeskHost.fromJson)
            .toList();
        _error = '';
      } else {
        _error = r.message;
        if (['expired', 'untrusted', 'unknown', 'revoked', 'lockdown']
            .contains(r.error)) {
          _refresh();
        }
      }
    });
  }

  Future<void> _tick() async {
    if (_working || !mounted) return;
    if (_phase == _Phase.pending) {
      final r = await DeskApi.enrollStatus();
      if (!mounted) return;
      if (r['status'] == 'approved') {
        setState(() => _phase = _Phase.untrusted);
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
  Future<void> _enroll() => _run(() async {
        // The server address is checked first: its answer must be signed with the Desk key.
        final s = await DeskApi.setServer(
            _server.text.trim(), _needKey ? _key.text.trim() : '');
        if (!s.ok) {
          _error = s.message;
          return;
        }
        _server.text = (s['api_url'] ?? _server.text).toString();
        final r = await DeskApi.enroll(_invite.text.trim(), _name.text.trim());
        if (!r.ok) {
          _error = r.message;
          return;
        }
        _invite.clear();
        await _refresh();
      });

  Future<void> _sendCode() => _run(() async {
        final r = await DeskApi.verifyStart();
        if (!r.ok) {
          _error = r.message;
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

  Future<void> _open(DeskHost h, String perm) async {
    // The session io_loop asks the mediator for a ticket with this permission.
    await bind.mainSetPeerOption(
        id: h.rustdeskId, key: 'desk-perm', value: perm == 'view' ? 'view' : '');
    if (!mounted) return;
    connect(context, h.rustdeskId, isFileTransfer: perm == 'files');
  }

  Future<void> _notify(DeskHost h) => _run(() async {
        final r = await DeskApi.notify(h.hostId);
        if (r.ok) {
          showToast('We\'ll tell you when ${h.name} is free. / 空闲时通知你。');
        } else {
          _error = r.message;
        }
      });

  /// For a domain move the mediator didn't announce in time: the new address is accepted only if
  /// it answers with the same Desk signature, so this computer stays enrolled.
  Future<void> _changeServer() async {
    final ctl = TextEditingController(text: (_status['api'] ?? '').toString());
    final keyCtl = TextEditingController(text: (_status['k1'] ?? '').toString());
    final url = await showDialog<String>(
        context: context,
        builder: (c) => AlertDialog(
              title: const Text('Server address / 服务器地址'),
              content: Column(mainAxisSize: MainAxisSize.min, children: [
                TextField(
                  controller: ctl,
                  autofocus: true,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                      labelText: 'Server address / 服务器地址',
                      hintText: 'desk-api.example.com'),
                  onSubmitted: (v) => Navigator.pop(c, v),
                ),
                if (_needKey) ...[
                  const SizedBox(height: 12),
                  _keyField(keyCtl),
                ],
              ]),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(c),
                    child: const Text('Cancel / 取消')),
                TextButton(
                    onPressed: () => Navigator.pop(c, ctl.text),
                    child: const Text('Save / 保存')),
              ],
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
      showToast('Server: ${r['api_url']} / 已更新');
      await _refresh();
    });
  }

  Future<void> _signout() async {
    final yes = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
              title: const Text('Sign out this computer? / 退出此电脑？'),
              content: Text(
                  'You will need a new invite from the owner to use $_app here again.\n此电脑需要新的邀请码才能再次使用 $_app。'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(c, false),
                    child: const Text('Cancel / 取消')),
                TextButton(
                    onPressed: () => Navigator.pop(c, true),
                    child: const Text('Sign out / 退出')),
              ],
            ));
    if (yes != true) return;
    await _run(() async {
      await DeskApi.signout();
      _hosts = [];
      await _refresh();
    });
  }

  // ---------------------------------------------------------------- views
  @override
  Widget build(BuildContext context) {
    super.build(context);
    Widget body;
    switch (_phase) {
      case _Phase.loading:
        body = const Center(child: CircularProgressIndicator());
        break;
      case _Phase.unenrolled:
        body = _card(_enrollView());
        break;
      case _Phase.pending:
        body = _card(_pendingView());
        break;
      case _Phase.untrusted:
        body = _card(_verifyView());
        break;
      case _Phase.trusted:
        body = _hostsView();
        break;
      case _Phase.revoked:
        body = _card(_revokedView());
        break;
      case _Phase.error:
        body = _card(_errorView());
        break;
    }
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
          child: Column(children: [Expanded(child: body), _creditLine()])),
    );
  }

  /// Credit to RustDesk, and where to get this app's source (AGPL-3.0 section 13).
  Widget _creditLine() {
    final src = (_status['source_url'] ?? '').toString();
    final style = Theme.of(context).textTheme.bodySmall;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
      child: Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text('Based on RustDesk, free software under the AGPL-3.0. Thank you, RustDesk.',
              style: style),
          if (src.isNotEmpty)
            TextButton(
              onPressed: () => launchUrl(Uri.parse(src)),
              child: const Text('Source code / 源代码'),
            ),
        ],
      ),
    );
  }

  Widget _card(Widget child) => Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                color: Theme.of(context).cardColor,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Theme.of(context).dividerColor),
              ),
              child: child,
            ),
          ),
        ),
      );

  Widget _title(String en, String zh) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(en, style: Theme.of(context).textTheme.titleLarge),
          Text(zh, style: Theme.of(context).textTheme.bodySmall),
        ]),
      );

  Widget _errorLine() => _error.isEmpty
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Text(_error,
              style: TextStyle(color: Theme.of(context).colorScheme.error)),
        );

  Widget _primary(String label, VoidCallback? onPressed) => SizedBox(
        width: double.infinity,
        child: ElevatedButton(
          onPressed: _working ? null : onPressed,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: _working
                ? const SizedBox(
                    width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : Text(label),
          ),
        ),
      );

  /// Builds without DESK_K1_KEYS: the person enters the server's public key (from the owner,
  /// `deskctl init` / k1.pub). It's kept only once the server's signed answer matches it.
  bool get _needKey => _status['k1_built_in'] == false;

  Widget _keyField(TextEditingController c) => TextField(
        controller: c,
        style: _mono,
        decoration: const InputDecoration(
            labelText: 'Server public key / 服务器公钥',
            hintText: 'med-2026-12:AbC…',
            helperText: 'From the owner (k1.pub) / 由管理员提供',
            border: OutlineInputBorder()),
      );

  Widget _enrollView() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _title('Join $_app', '加入 $_app'),
          Text(
              _needKey
                  ? 'Enter your $_app server, its public key and the invite code the owner sent you.\n输入 $_app 服务器地址、公钥和管理员发给你的邀请码。'
                  : 'Enter your $_app server and the invite code the owner sent you.\n输入 $_app 服务器地址和管理员发给你的邀请码。'),
          const SizedBox(height: 16),
          TextField(
            controller: _server,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
                labelText: 'Server address / 服务器地址',
                hintText: 'desk-api.example.com',
                border: OutlineInputBorder()),
          ),
          if (_needKey) ...[
            const SizedBox(height: 12),
            _keyField(_key),
          ],
          const SizedBox(height: 12),
          TextField(
            controller: _invite,
            autofocus: true,
            decoration: const InputDecoration(
                labelText: 'Invite code / 邀请码', border: OutlineInputBorder()),
            onSubmitted: (_) => _enroll(),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _name,
            decoration: const InputDecoration(
                labelText: 'This computer\'s name / 电脑名称',
                border: OutlineInputBorder()),
          ),
          const SizedBox(height: 16),
          _primary('Join / 加入', _enroll),
          _errorLine(),
        ],
      );

  Widget _pendingView() {
    final link = (_status['link'] ?? '').toString();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _title('Waiting for approval', '等待管理员批准'),
        const Text(
            'The owner has been asked to approve this computer. This page moves on by itself.\n已通知管理员，批准后此页面会自动继续。'),
        if (link.isNotEmpty) ...[
          const SizedBox(height: 16),
          const Text('Link your Telegram so codes reach you: / 绑定 Telegram 以接收验证码：'),
          const SizedBox(height: 6),
          Row(children: [
            Expanded(child: SelectableText(link, style: _mono)),
            IconButton(
              tooltip: 'Copy / 复制',
              icon: const Icon(Icons.copy, size: 18),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: link));
                showToast('Copied / 已复制');
              },
            ),
          ]),
        ],
        const SizedBox(height: 16),
        const LinearProgressIndicator(),
        _errorLine(),
      ],
    );
  }

  Widget _verifyView() {
    final expired = ((_status['trusted_until'] ?? 0) as num) > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _title(expired ? 'Verify again' : 'Verify this computer',
            expired ? '请重新验证' : '验证此电脑'),
        Text(expired
            ? 'Your monthly check is due. We\'ll send a one-time code.\n每月一次验证，我们会发送一次性验证码。'
            : 'We\'ll send a one-time code to your Telegram.\n我们会将一次性验证码发到你的 Telegram。'),
        const SizedBox(height: 16),
        if (_sentTo.isEmpty)
          _primary('Send code / 发送验证码', _sendCode)
        else ...[
          Text('Code sent to $_sentTo / 已发送', style: _mono),
          const SizedBox(height: 12),
          TextField(
            controller: _code,
            autofocus: true,
            keyboardType: TextInputType.number,
            style: const TextStyle(fontSize: 22, letterSpacing: 6),
            decoration: const InputDecoration(
                labelText: 'Code / 验证码', border: OutlineInputBorder()),
            onSubmitted: (_) => _verify(),
          ),
          const SizedBox(height: 16),
          _primary('Verify / 验证', _verify),
          TextButton(
              onPressed: _working ? null : _sendCode,
              child: const Text('Send a new code / 重新发送')),
        ],
        _errorLine(),
      ],
    );
  }

  Widget _revokedView() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _title('Removed from $_app', '已被移出 $_app'),
          const Text(
              'This computer can no longer open Macs. Ask the owner for a new invite.\n此电脑已无法使用，请向管理员索取新的邀请码。'),
          const SizedBox(height: 16),
          _primary('Start over / 重新开始', () => _run(() async {
                await DeskApi.resetLocal();
                await _refresh();
              })),
        ],
      );

  Widget _errorView() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _title('Can\'t reach $_app', '无法连接 $_app'),
          Text((_status['user_message'] ?? _status['error'] ?? '').toString()),
          const SizedBox(height: 16),
          _primary('Try again / 重试', () => _run(_refresh)),
        ],
      );

  Widget _hostsView() {
    final op = (_status['operator'] is Map) ? _status['operator'] as Map : {};
    final days = (_status['days_left'] ?? 0).toString();
    final mine = _hosts.where((h) => h.mine).toList();
    final shared = _hosts.where((h) => !h.mine && h.mode == 'shared').toList();
    final other = _hosts.where((h) => !h.mine && h.mode != 'shared').toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 12, 8),
          child: Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text((op['name'] ?? _app).toString(),
                    style: Theme.of(context).textTheme.titleLarge),
                Text('VERIFIED · $days DAYS LEFT / 剩余 $days 天', style: _mono),
              ]),
            ),
            IconButton(
                tooltip: 'Refresh / 刷新',
                onPressed: _working ? null : () => _run(_loadHosts),
                icon: const Icon(Icons.refresh)),
            PopupMenuButton<String>(
              onSelected: (v) {
                if (v == 'server') _changeServer();
                if (v == 'signout') _signout();
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'server', child: Text('Server address… / 服务器地址…')),
                PopupMenuItem(value: 'signout', child: Text('Sign out this computer / 退出此电脑')),
              ],
            ),
          ]),
        ),
        if (_error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Text(_error,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ),
        Expanded(
          child: _hosts.isEmpty
              ? const Center(
                  child: Text('No Macs yet. Ask the owner to share one.\n暂无可用的 Mac。',
                      textAlign: TextAlign.center))
              : ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                  children: [
                    if (mine.isNotEmpty) ..._section('YOUR MAC · 你的 Mac', mine),
                    if (shared.isNotEmpty) ..._section('SHARED · 共享', shared),
                    if (other.isNotEmpty) ..._section('OTHER MACS · 其他', other),
                  ],
                ),
        ),
      ],
    );
  }

  List<Widget> _section(String label, List<DeskHost> hosts) => [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
          child: Text(label, style: _mono.copyWith(fontWeight: FontWeight.bold)),
        ),
        ...hosts.map(_hostTile),
      ];

  Widget _dot(Color c) => Container(
      width: 9, height: 9, decoration: BoxDecoration(color: c, shape: BoxShape.circle));

  Widget _hostTile(DeskHost h) {
    final scheme = Theme.of(context).colorScheme;
    late Color color;
    late String line;
    switch (h.status) {
      case 'ready':
        color = Colors.green;
        line = 'Ready / 空闲';
        break;
      case 'busy':
        color = Colors.orange;
        line = h.busyIsMe
            ? 'You are connected · Shelf moves files / 你正在使用 · 用 Shelf 传文件'
            : 'In use by ${h.busyBy ?? 'someone'} / 使用中';
        break;
      case 'getting_ready':
        color = Colors.blueGrey;
        line = 'Getting ready for the next person… / 准备中…';
        break;
      case 'needs_wipe':
        color = Colors.blueGrey;
        line = 'Being reassigned / 重新分配中';
        break;
      default:
        color = scheme.outline;
        line = 'Offline / 离线';
    }
    final canOpen = h.ready || (h.busy && h.busyIsMe);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Theme.of(context).dividerColor),
      ),
      child: Row(children: [
        _dot(color),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Flexible(
                  child: Text(h.name,
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                      overflow: TextOverflow.ellipsis)),
              const SizedBox(width: 8),
              Text(h.mode == 'dedicated' ? 'DEDICATED' : 'SHARED', style: _mono.copyWith(fontSize: 10)),
            ]),
            const SizedBox(height: 2),
            Text(line, style: Theme.of(context).textTheme.bodySmall),
          ]),
        ),
        const SizedBox(width: 8),
        Wrap(spacing: 6, children: [
          if (canOpen)
            ElevatedButton(
                onPressed: () => _open(h, 'control'),
                child: const Text('Connect / 连接')),
          // The Shelf is part of a session: the mediator only gives files tickets to the holder.
          if (h.busy && h.busyIsMe)
            OutlinedButton.icon(
                onPressed: () => _open(h, 'files'),
                icon: const Icon(Icons.inventory_2_outlined, size: 16),
                label: const Text('Shelf')),
          if (h.busy && !h.busyIsMe && h.canView)
            OutlinedButton(
                onPressed: () => _open(h, 'view'), child: const Text('View / 观看')),
          if (h.busy && !h.busyIsMe)
            TextButton(
                onPressed: _working ? null : () => _notify(h),
                child: const Text('Notify me / 空闲时通知')),
        ]),
      ]),
    );
  }
}
