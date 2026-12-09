// Desk Gateway: the user app's updates (src/desk/update.rs). The Rust side checks the signed feed,
// downloads and stages a newer build, and installs a staged build at the next start. This file is
// the banner at the top of the home screen: "EntroDesk 1.5.3 is ready. Restart to update".

import 'dart:async';

import 'package:flutter/material.dart';

import 'desk_api.dart';
import 'desk_ui.dart';

class DeskUpdate {
  /// The last `update_status` answer.
  static final ValueNotifier<Map<String, dynamic>> state = ValueNotifier(const {});
  static Timer? _timer;

  /// Starts the Rust updater (user app only) and polls its state for the banner.
  static void start() {
    if (!DeskApi.isOperator || _timer != null) return;
    refresh();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => refresh());
  }

  static void stop() {
    _timer?.cancel();
    _timer = null;
  }

  static Future<void> refresh() async {
    final r = await DeskApi.call('update_status');
    if (r.ok) state.value = Map<String, dynamic>.from(r.data);
  }

  static Future<DeskResult> check() async {
    final r = await DeskApi.call('update_check');
    if (r.ok) state.value = Map<String, dynamic>.from(r.data);
    return r;
  }

  /// Quits and restarts into the staged build (unless a remote session is open).
  static Future<DeskResult> install() => DeskApi.call('update_install');
}

const Map<String, String> _en = {
  'ready': '{app} {version} is ready. Restart to update.',
  'ready_required': 'This version of {app} is no longer supported. Restart to update to {version}.',
  'required_wait': 'This version of {app} is no longer supported. Downloading the update…',
  'required_none': 'This version of {app} is no longer supported. Please update it.',
  'failed': 'The last update to {version} didn\'t finish. You can try again.',
  'restart': 'Restart to update',
  'retry': 'Try again',
  'restarting': 'Restarting…',
  'check': 'Check for updates',
  'checking': 'Checking…',
  'build': 'Build {build}',
  'up_to_date': 'Up to date.',
  'downloading': 'Build {build} found. Downloading…',
  'ready_short': 'Build {build} is ready.',
  'check_failed': 'Couldn\'t check for updates: {error}',
  'off': 'This build has no automatic updates.',
};

const Map<String, String> _zh = {
  'ready': '{app} {version} 已准备好，重启即可更新。',
  'ready_required': '此版本的 {app} 已停止支持，请重启以更新到 {version}。',
  'required_wait': '此版本的 {app} 已停止支持，正在下载更新…',
  'required_none': '此版本的 {app} 已停止支持，请更新。',
  'failed': '上次更新到 {version} 没有完成，可以再试一次。',
  'restart': '重启并更新',
  'retry': '再试一次',
  'restarting': '正在重启…',
  'check': '检查更新',
  'checking': '正在检查…',
  'build': '版本号 {build}',
  'up_to_date': '已是最新版本。',
  'downloading': '发现新版本 {build}，正在下载…',
  'ready_short': '新版本 {build} 已准备好。',
  'check_failed': '无法检查更新：{error}',
  'off': '此版本不支持自动更新。',
};

String _t(String key, [Map<String, Object?> args = const {}]) {
  var s = (DeskLang.zh ? _zh[key] : null) ?? _en[key] ?? key;
  args.forEach((k, v) => s = s.replaceAll('{$k}', '${v ?? ''}'));
  return s;
}

/// Top of the user home screen; empty unless there is something to say.
class DeskUpdateBanner extends StatefulWidget {
  const DeskUpdateBanner({Key? key}) : super(key: key);
  @override
  State<DeskUpdateBanner> createState() => _DeskUpdateBannerState();
}

class _DeskUpdateBannerState extends State<DeskUpdateBanner> {
  bool _busy = false;
  String _note = '';

  @override
  void initState() {
    super.initState();
    DeskUpdate.start();
  }

  Future<void> _install() async {
    setState(() {
      _busy = true;
      _note = '';
    });
    final r = await DeskUpdate.install();
    if (!mounted) return;
    if (r.ok && r['quitting'] == true) {
      setState(() => _note = _t('restarting'));
      return; // the app quits in a moment
    }
    setState(() {
      _busy = false;
      _note = r.ok ? (r['message'] ?? '').toString() : r.message;
    });
    DeskUpdate.refresh();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: DeskLang.current,
      builder: (_, __, ___) => ValueListenableBuilder<Map<String, dynamic>>(
        valueListenable: DeskUpdate.state,
        builder: (context, s, _) => _banner(s),
      ),
    );
  }

  Widget _banner(Map<String, dynamic> s) {
    if (s['enabled'] != true) return const SizedBox.shrink();
    final ready = s['ready'] == true;
    final required = s['required'] == true;
    final failed = s['failed'] == true;
    final available = s['available'] is Map ? s['available'] as Map : null;
    if (!ready && !required && _note.isEmpty) return const SizedBox.shrink();

    final app = deskAppName;
    String label(Object? version, Object? build) {
      final v = (version ?? '').toString();
      final b = (build ?? '').toString();
      if (v.isEmpty) return b.isEmpty ? '' : '(build $b)';
      return b.isEmpty ? v : '$v (build $b)';
    }

    final readyLabel = label(s['ready_version'], s['ready_build']);
    String text;
    if (ready && failed) {
      text = _t('failed', {'version': readyLabel});
    } else if (ready) {
      text = _t(required ? 'ready_required' : 'ready', {'app': app, 'version': readyLabel});
    } else if (required) {
      text = _t(available != null ? 'required_wait' : 'required_none', {'app': app});
    } else {
      text = '';
    }

    final strong = required;
    final bg = strong ? const Color(0xFFFDECEA) : DeskColors.orangeTint;
    final line = strong ? DeskColors.red : DeskColors.orangeLine;
    final fg = strong ? DeskColors.red : DeskColors.ink;

    return Padding(
      padding: const EdgeInsets.fromLTRB(32, 16, 24, 0),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: line),
        ),
        child: Row(children: [
          Icon(strong ? Icons.error_outline : Icons.system_update_alt, size: 20, color: fg),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              if (text.isNotEmpty)
                Text(text, style: TextStyle(fontSize: 13, fontWeight: strong ? FontWeight.w700 : FontWeight.w600, color: fg)),
              if (_note.isNotEmpty)
                Padding(
                  padding: EdgeInsets.only(top: text.isEmpty ? 0 : 4),
                  child: Text(_note, style: const TextStyle(fontSize: 12, color: DeskColors.muted)),
                ),
            ]),
          ),
          if (ready) ...[
            const SizedBox(width: 12),
            DeskButton(failed ? _t('retry') : _t('restart'), height: 34, busy: _busy, onPressed: _install),
          ],
        ]),
      ),
    );
  }
}

/// Settings → About: the build this is, and "Check for updates" that checks now and says what it found.
class DeskUpdateCheck extends StatefulWidget {
  const DeskUpdateCheck({Key? key}) : super(key: key);
  @override
  State<DeskUpdateCheck> createState() => _DeskUpdateCheckState();
}

class _DeskUpdateCheckState extends State<DeskUpdateCheck> {
  bool _busy = false;
  bool _asked = false;

  Future<void> _check() async {
    setState(() {
      _busy = true;
      _asked = true;
    });
    final before = (DeskUpdate.state.value['last_check'] ?? 0) as num;
    final r = await DeskUpdate.check();
    // the check runs on the updater thread: wait for it to finish (or download), at most a minute
    if (r.ok && r['enabled'] != false) {
      for (var i = 0; i < 60 && mounted; i++) {
        final s = DeskUpdate.state.value;
        if (s['checking'] != true && ((s['last_check'] ?? 0) as num) > before) break;
        await Future.delayed(const Duration(seconds: 1));
        await DeskUpdate.refresh();
      }
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _install() async {
    setState(() => _busy = true);
    final r = await DeskUpdate.install();
    if (!mounted) return;
    setState(() => _busy = false);
    if (!(r.ok && r['quitting'] == true)) DeskUpdate.refresh();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<String>(
        valueListenable: DeskLang.current,
        builder: (_, __, ___) => ValueListenableBuilder<Map<String, dynamic>>(
          valueListenable: DeskUpdate.state,
          builder: (context, s, _) => _body(s),
        ),
      );

  Widget _body(Map<String, dynamic> s) {
    final on = s['enabled'] == true;
    final build = (s['build'] ?? '').toString();
    final ready = s['ready'] == true;
    final available = s['available'] is Map ? s['available'] as Map : null;
    final error = (s['error'] ?? '').toString();
    String note = '';
    Color color = DeskColors.muted;
    if (!on && s.isNotEmpty) {
      note = _t('off');
    } else if (_busy && s['downloading'] != true) {
      note = _t('checking');
    } else if (ready) {
      note = _t('ready_short', {'build': s['ready_build']});
      color = DeskColors.ink;
    } else if (s['downloading'] == true || (available != null && error.isEmpty)) {
      note = _t('downloading', {'build': available?['build'] ?? ''});
    } else if (_asked && error.isNotEmpty) {
      note = _t('check_failed', {'error': error});
      color = DeskColors.red;
    } else if (_asked) {
      note = _t('up_to_date');
      color = DeskColors.greenText;
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (build.isNotEmpty && build != '0') Text(_t('build', {'build': build}), style: deskMonoStyle.copyWith(fontSize: 12, color: DeskColors.muted)),
      const SizedBox(height: 8),
      Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
        if (ready)
          DeskButton(s['failed'] == true ? _t('retry') : _t('restart'), busy: _busy, onPressed: _install)
        else
          DeskButton(_t('check'), primary: false, busy: _busy, onPressed: on ? _check : null),
        if (note.isNotEmpty) Text(note, style: TextStyle(fontSize: 13, color: color)),
      ]),
    ]);
  }
}
