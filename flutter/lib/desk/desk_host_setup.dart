// Desk Gateway: the host app's own setup ("Set up this Mac"), so nobody needs Terminal.
//
// What the host app shows, from desk-agent's files and its local feed:
//   no /usr/local/bin/desk-agent          → "install the EntroDesk Host package first"
//   agent.toml without a host_id          → the setup form (Mac code, server, options)
//   enrolled, the feed isn't answering    → "Restart agent" (and says so when another program holds its port)
//   "Sign out this Mac" (codes screen, restart screen) → `desk-agent signout`, back to the setup form
//   enrolled and answering                → the codes screen (desk_codes_page.dart)
// "Register this Mac" runs `desk-agent enroll …` as root through the standard macOS administrator
// prompt (osascript `do shell script … with administrator privileges`; the app never sees the
// password), then restarts the agent's launchd job (label from host-app.json) and waits for it.
// Setup links (entrodesk-host://enroll?c=CODE&k=K1, https://<portal>/desk/mac#n=NAME&c=CODE) open
// this screen filled in; the same text pasted into the code box is split up the same way.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'desk_api.dart';
import 'desk_codes_page.dart';
import 'desk_ui.dart';

// ------------------------------------------------------------------ rules (as desk-agent / the server check them)

/// The Mac's name, as the server requires it (mediator check_host_name): `mac-03`.
final deskMacNameRule = RegExp(r'^[a-z0-9][a-z0-9-]{1,30}$');

/// A Mac code as the admin site shows it (`ABCD-2345`, spaces and dashes allowed).
final deskMacCodeRule = RegExp(r'^[A-Za-z0-9][A-Za-z0-9 -]{3,40}$');

/// A macOS short user name.
final deskOpsUserRule = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}$');

final _ridRule = RegExp(r'^(\d{6,12}|[a-zA-Z0-9_-]{6,32})$');
final _k1Rule = RegExp(r'^[A-Za-z0-9_:,.=+/-]{8,400}$');
final _labelRule = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,120}$');

/// A computer name as a Mac name the server accepts, the same way desk-agent makes one
/// (`mac_name_from`): lowercase a-z, 0-9 and '-', at most 31, no '-' at either end; "mac" if nothing is left.
String deskSuggestMacName(String computerName) {
  var s = computerName.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+'), '');
  if (s.length > 31) s = s.substring(0, 31);
  s = s.replaceAll(RegExp(r'-+$'), '');
  return deskMacNameRule.hasMatch(s) ? s : 'mac';
}

// ------------------------------------------------------------------ the administrator prompt

/// The AppleScript behind "Register this Mac". Every value arrives as an argv item and goes into
/// the shell command through `quoted form of`, so nothing typed into the form is ever shell or
/// AppleScript syntax. argv: 1 = launchd label of desk-agent, 2… = `desk-agent enroll` arguments.
/// [program], [launchctl], [admin] exist for the quoting test (which can't ask for a password).
String deskEnrollScript({String program = '/usr/local/bin/desk-agent', String launchctl = '/bin/launchctl', bool admin = true}) => '''
on run argv
  set lbl to item 1 of argv
  set cmd to quoted form of "$program" & " enroll"
  repeat with i from 2 to (count of argv)
    set cmd to cmd & " " & quoted form of (item i of argv)
  end repeat
  set cmd to cmd & " && { $launchctl kickstart -k " & quoted form of ("system/" & lbl) & " || $launchctl bootstrap system " & quoted form of ("/Library/LaunchDaemons/" & lbl & ".plist") & " || true; } >/dev/null 2>&1"
  do shell script cmd${admin ? ' with administrator privileges' : ''}
end run
''';

/// "Restart agent": kickstart desk-agent's job, or load it if launchd doesn't have it.
String deskRestartScript({String launchctl = '/bin/launchctl', bool admin = true}) => '''
on run argv
  set lbl to item 1 of argv
  do shell script "$launchctl kickstart -k " & quoted form of ("system/" & lbl) & " || $launchctl bootstrap system " & quoted form of ("/Library/LaunchDaemons/" & lbl & ".plist")${admin ? ' with administrator privileges' : ''}
end run
''';

/// "Sign out this Mac": `desk-agent signout [--local]` (tells the server, sets agent.toml and the key
/// aside), then the agent's job restarts and waits for a new code.
String deskSignoutScript({String program = '/usr/local/bin/desk-agent', String launchctl = '/bin/launchctl', bool admin = true}) => '''
on run argv
  set lbl to item 1 of argv
  set cmd to quoted form of "$program" & " signout"
  repeat with i from 2 to (count of argv)
    set cmd to cmd & " " & quoted form of (item i of argv)
  end repeat
  set cmd to cmd & " && { $launchctl kickstart -k " & quoted form of ("system/" & lbl) & " || true; } >/dev/null 2>&1"
  do shell script cmd${admin ? ' with administrator privileges' : ''}
end run
''';

/// What the form hands to desk-agent.
class DeskEnrollRequest {
  final String code;
  final String name; // always sent; the server keeps the admin's name for a Mac it already knows
  final String rustdeskId;
  final String opsUser;
  final String api; // empty: the one in agent.toml / built into desk-agent
  final String k1; // empty: the one built into desk-agent
  final bool noReset;
  const DeskEnrollRequest(
      {required this.code, this.name = '', required this.rustdeskId, required this.opsUser, this.api = '', this.k1 = '', this.noReset = true});

  /// The problem with this request in words (a `tr` key), or null.
  String? check() {
    if (!deskMacCodeRule.hasMatch(code.trim())) return 'err_code_format';
    if (!deskMacNameRule.hasMatch(name)) return 'err_name_format';
    if (!_ridRule.hasMatch(rustdeskId)) return 'err_no_rid';
    if (!deskOpsUserRule.hasMatch(opsUser)) return 'err_ops_user';
    if (api.isNotEmpty) {
      final u = Uri.tryParse(api);
      if (u == null || !(u.scheme == 'https' || u.scheme == 'http') || u.host.isEmpty) return 'err_server';
    }
    if (k1.isNotEmpty && !_k1Rule.hasMatch(k1)) return 'err_key';
    return null;
  }

  /// `desk-agent enroll` arguments (after the word `enroll`).
  List<String> args() => [
        '--code', code.trim(),
        '--rustdesk-id', rustdeskId,
        '--ops-user', opsUser,
        '--name', name,
        if (api.isNotEmpty) ...['--api', api.trim().replaceAll(RegExp(r'/+$'), '')],
        if (k1.isNotEmpty) ...['--k1', k1],
        noReset ? '--no-reset' : '--reset',
      ];
}

/// The osascript command line: `osascript -e <script> <label> <args…>` (no shell in between).
List<String> deskOsascriptArgs(String script, String label, List<String> args) {
  if (!_labelRule.hasMatch(label)) throw ArgumentError('bad launchd label');
  final lines = script.trim().split('\n');
  return [for (final l in lines) ...['-e', l], label, ...args];
}

class DeskAdminResult {
  final bool ok;
  final String out;
  final String err;
  const DeskAdminResult(this.ok, this.out, this.err);
  bool get cancelled => err.contains('(-128)') || err.toLowerCase().contains('user canceled');
}

/// desk-agent's error text (`desk-agent: bad_code: host code expired, used or mistyped`) → a `tr` key.
String deskEnrollErrorKey(String err) {
  final e = err.toLowerCase();
  if (e.contains('(-128)') || e.contains('user canceled')) return 'err_cancelled';
  if (e.contains('bad_code')) return 'err_bad_code';
  if (e.contains('name_required') || e.contains('bad_name')) return 'err_name_needed';
  if (e.contains('name_taken')) return 'err_name_taken';
  if (e.contains('duplicate_rustdesk_id')) return 'err_dup_rid';
  if (e.contains('duplicate_key')) return 'err_dup_key';
  if (e.contains('needs --api') || e.contains('builder error') || e.contains('relative url')) return 'err_server';
  if (e.contains('no such file') || e.contains('command not found')) return 'err_no_agent';
  if (e.contains('unsigned') || e.contains('signature')) return 'err_key';
  if (e.contains('connect') || e.contains('dns') || e.contains('timed out') || e.contains('resolve')) return 'err_unreachable';
  return 'err_other';
}

/// The words of a failed admin script, without osascript's `0:123: execution error: … (1)` wrapping.
String deskAdminDetail(String err) =>
    err.replaceFirst(RegExp(r'^.*execution error: '), '').replaceFirst(RegExp(r'\s*\(-?\d+\)\s*$'), '').replaceFirst(RegExp(r'^desk-agent: '), '').trim();

/// What answers on desk-agent's feed port.
enum DeskFeed {
  up, // desk-agent
  taken, // something else (another program holds the port)
  down, // nothing
}

/// desk-agent's /api/status always carries `connected` and `now`; anything else on the port is another program.
DeskFeed deskFeedFrom(int status, String body) {
  if (status == 200) {
    try {
      final v = jsonDecode(body);
      if (v is Map && v.containsKey('connected') && v.containsKey('now')) return DeskFeed.up;
    } catch (_) {}
  }
  return DeskFeed.taken;
}

// ------------------------------------------------------------------ setup links

/// A Mac setup link: `entrodesk-host://enroll?c=CODE[&k=K1][&n=NAME][&s=SERVER]` (opened or pasted), the
/// admin site's `https://<portal>/desk/mac#n=NAME&c=CODE&k=K1`, or its short `https://<portal>/m#CODE`
/// (one code for several Macs). Null for anything else.
class DeskHostLink {
  final String code;
  final String key;
  final String name;
  final String server;
  const DeskHostLink(this.code, {this.key = '', this.name = '', this.server = ''});

  static DeskHostLink? parse(String text) {
    final t = text.trim();
    if (!t.contains('://')) return null;
    final uri = Uri.tryParse(t);
    if (uri == null) return null;
    final app = uri.scheme.endsWith('-host') && uri.host == 'enroll';
    final web = (uri.scheme == 'https' || uri.scheme == 'http') && RegExp(r'(/desk/mac|^/m)/?$').hasMatch(uri.path);
    if (!app && !web) return null;
    final p = <String, String>{};
    try {
      p.addAll(uri.queryParameters);
      if (uri.fragment.contains('=')) {
        p.addAll(Uri.splitQueryString(uri.fragment));
      } else if (uri.fragment.isNotEmpty) {
        p['c'] = Uri.decodeComponent(uri.fragment); // /m#CODE
      }
    } catch (_) {
      return null;
    }
    final code = (p['c'] ?? p['code'] ?? '').trim();
    if (code.isEmpty || !deskMacCodeRule.hasMatch(code)) return null;
    final name = (p['n'] ?? p['name'] ?? '').trim().toLowerCase();
    return DeskHostLink(code,
        key: (p['k'] ?? p['key'] ?? '').trim(),
        name: deskMacNameRule.hasMatch(name) ? name : '',
        server: (p['s'] ?? p['server'] ?? '').trim());
  }

  /// Set when the app is opened from a setup link (DeskApi.handleLink); the gate opens the form.
  static final ValueNotifier<DeskHostLink?> opened = ValueNotifier(null);
}

// ------------------------------------------------------------------ the Mac (files, feed, prompt)

/// Everything the setup screen reads from or does to this Mac. Tests pass a fake.
class DeskHostSystem {
  static const stateDir = '/Library/Application Support/Desk';
  static const agentPath = '/usr/local/bin/desk-agent';
  static const defaultLabel = 'com.yourco.desk.agent';
  final String feed;
  const DeskHostSystem({this.feed = 'http://127.0.0.1:8765'});

  Future<bool> agentInstalled() async => File(agentPath).existsSync();

  /// The top-level `key = "value"` / `key = true` lines of agent.toml (world-readable; the key is not in it).
  Future<Map<String, String>> agentConfig() async {
    final f = File('$stateDir/agent.toml');
    if (!f.existsSync()) return {};
    return parseAgentToml(await f.readAsString());
  }

  /// host_config.json: name, mode, assigned_op from the server (written by desk-agent).
  Future<Map<String, dynamic>> hostConfig() async {
    try {
      final v = jsonDecode(await File('$stateDir/host_config.json').readAsString());
      return v is Map<String, dynamic> ? v : {};
    } catch (_) {
      return {};
    }
  }

  /// desk-agent's launchd label, as the host package recorded it.
  Future<String> agentLabel() async {
    try {
      final v = jsonDecode(await File('$stateDir/host-app.json').readAsString());
      final l = (v is Map ? v['agent_label'] : null)?.toString() ?? '';
      if (_labelRule.hasMatch(l)) return l;
    } catch (_) {}
    return defaultLabel;
  }

  Future<DeskFeed> feedState() async {
    try {
      final r = await http.get(Uri.parse('$feed/api/status')).timeout(const Duration(seconds: 3));
      return deskFeedFrom(r.statusCode, r.body);
    } on SocketException {
      return DeskFeed.down; // refused: nothing listens
    } catch (_) {
      return DeskFeed.down;
    }
  }

  Future<bool> agentAnswers() async => await feedState() == DeskFeed.up;

  /// The port of the feed, for "another program is using port 8765".
  String get feedPort => Uri.parse(feed).port.toString();

  Future<String> rustdeskId() async {
    try {
      return (await DeskApi.myId()).replaceAll(' ', '');
    } catch (_) {
      return '';
    }
  }

  Future<String> computerName() async {
    try {
      final r = await Process.run('/usr/sbin/scutil', ['--get', 'ComputerName']);
      return r.exitCode == 0 ? r.stdout.toString().trim() : '';
    } catch (_) {
      return '';
    }
  }

  String consoleUser() => Platform.environment['USER'] ?? '';

  Future<DeskAdminResult> runAdmin(String script, String label, List<String> args) async {
    try {
      final r = await Process.run('/usr/bin/osascript', deskOsascriptArgs(script, label, args));
      return DeskAdminResult(r.exitCode == 0, r.stdout.toString().trim(), r.stderr.toString().trim());
    } catch (e) {
      return DeskAdminResult(false, '', '$e');
    }
  }
}

Map<String, String> parseAgentToml(String s) {
  final out = <String, String>{};
  for (final line in const LineSplitter().convert(s)) {
    if (line.trimLeft().startsWith('[')) break; // tables after the top-level keys
    final m = RegExp(r'^\s*([A-Za-z0-9_]+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|(true|false|\d+))\s*$').firstMatch(line);
    if (m != null) out[m.group(1)!] = (m.group(2) ?? m.group(3) ?? '').replaceAll(r'\"', '"').replaceAll(r'\\', '\\');
  }
  return out;
}

// ------------------------------------------------------------------ the gate (host app home tab)

enum DeskHostPhase { loading, noAgent, setup, restart, ready }

/// The host app's home tab: the setup screens until desk-agent is enrolled and answering, then the codes.
class DeskHostHome extends StatefulWidget {
  final DeskHostSystem system;
  final Widget Function() ready;
  final Duration every;
  const DeskHostHome({Key? key, this.system = const DeskHostSystem(), this.ready = _codes, this.every = const Duration(seconds: 3)})
      : super(key: key);
  static Widget _codes() => const DeskCodesPage();

  /// Bumped after "Sign out this Mac" on the codes screen: the gate looks again at once.
  static final ValueNotifier<int> signedOut = ValueNotifier(0);

  @override
  State<DeskHostHome> createState() => _DeskHostHomeState();
}

class _DeskHostHomeState extends State<DeskHostHome> with AutomaticKeepAliveClientMixin {
  DeskHostPhase _phase = DeskHostPhase.loading;
  Map<String, String> _agent = {};
  DeskHostLink? _link;
  bool _forced = false; // a setup link opened on an enrolled Mac: set it up again
  bool _restarting = false;
  String _restartErr = '';
  DeskFeed _feed = DeskFeed.down;
  Timer? _poll;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    DeskHostLink.opened.addListener(_onLink);
    DeskHostHome.signedOut.addListener(_afterSignOut);
    _onLink();
    _check();
    _poll = Timer.periodic(widget.every, (_) => _check());
  }

  @override
  void dispose() {
    DeskHostLink.opened.removeListener(_onLink);
    DeskHostHome.signedOut.removeListener(_afterSignOut);
    _poll?.cancel();
    super.dispose();
  }

  void _onLink() {
    final l = DeskHostLink.opened.value;
    if (l == null || !mounted) return;
    DeskHostLink.opened.value = null;
    setState(() {
      _link = l;
      _forced = true;
      _phase = DeskHostPhase.setup;
    });
  }

  void _afterSignOut() {
    if (!mounted) return;
    setState(() {
      _forced = false;
      _link = null;
      _agent = {};
      _restartErr = '';
      _phase = DeskHostPhase.loading;
    });
    _check();
  }

  Future<void> _signOut() async {
    if (await deskSignOutMac(context, widget.system, name: _agent['name'] ?? '')) _afterSignOut();
  }

  Future<void> _check() async {
    if (_forced || _restarting) return;
    final s = widget.system;
    final installed = await s.agentInstalled();
    final agent = installed ? await s.agentConfig() : <String, String>{};
    final enrolled = (agent['host_id'] ?? '').isNotEmpty;
    final feed = enrolled ? await s.feedState() : DeskFeed.down;
    final answers = feed == DeskFeed.up;
    if (!mounted || _forced) return;
    final phase = !installed
        ? DeskHostPhase.noAgent
        : !enrolled
            ? DeskHostPhase.setup
            : answers
                ? DeskHostPhase.ready
                : DeskHostPhase.restart;
    // a form being filled in stays (the poll only moves it on once the Mac is enrolled)
    if (phase == _phase && phase != DeskHostPhase.loading) {
      if (feed != _feed) setState(() => _feed = feed);
      return;
    }
    // the form (being filled in, or showing "Registered") moves on itself (onDone)
    if (_phase == DeskHostPhase.setup && phase != DeskHostPhase.noAgent) return;
    setState(() {
      _agent = agent;
      _feed = feed;
      _phase = phase;
    });
  }

  Future<void> _restart() async {
    setState(() {
      _restarting = true;
      _restartErr = '';
    });
    final label = await widget.system.agentLabel();
    final r = await widget.system.runAdmin(deskRestartScript(), label, const []);
    var feed = DeskFeed.down;
    if (r.ok) {
      // another program on the port won't go away by waiting
      for (var i = 0; i < 20 && feed == DeskFeed.down; i++) {
        feed = await widget.system.feedState();
        if (feed == DeskFeed.down) await Future.delayed(const Duration(milliseconds: 750));
      }
    }
    final up = feed == DeskFeed.up;
    if (!mounted) return;
    setState(() {
      _restarting = false;
      if (r.ok) _feed = feed;
      _restartErr = r.cancelled
          ? tr('err_cancelled')
          : (!r.ok
              ? '${tr('restart_failed')} ${deskAdminDetail(r.err)}'
              : (up ? '' : (feed == DeskFeed.taken ? tr('port_taken', {'port': widget.system.feedPort}) : tr('restart_no_answer'))));
      if (up) _phase = DeskHostPhase.ready;
    });
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (_phase == DeskHostPhase.ready) return widget.ready();
    return Theme(
      data: deskTheme(context),
      child: DeskLangScope(builder: (context) {
        Widget body;
        switch (_phase) {
          case DeskHostPhase.loading:
          case DeskHostPhase.ready:
            body = const Center(child: CircularProgressIndicator(color: DeskColors.orange));
            break;
          case DeskHostPhase.noAgent:
            body = _card(
              icon: Icons.download_outlined,
              title: tr('setup_title'),
              text: tr('no_agent'),
              actions: [DeskButton(tr('check_again'), primary: false, onPressed: _check)],
            );
            break;
          case DeskHostPhase.restart:
            body = _card(
              icon: Icons.restart_alt,
              title: tr('agent_down'),
              text: tr('restart_sub', {'name': (_agent['name'] ?? '').isEmpty ? '' : ' (${_agent['name']})'}),
              error: _restartErr.isNotEmpty ? _restartErr : (_feed == DeskFeed.taken ? tr('port_taken', {'port': widget.system.feedPort}) : ''),
              actions: [
                DeskButton(tr('restart_agent'), busy: _restarting, onPressed: _restart),
                DeskButton(tr('setup_again'), primary: false, onPressed: () => setState(() => _forced = true)),
                DeskButton(tr('mac_signout'), primary: false, onPressed: _restarting ? null : _signOut),
              ],
            );
            if (_forced) body = _form();
            break;
          case DeskHostPhase.setup:
            body = _form();
            break;
        }
        return Scaffold(
          backgroundColor: DeskColors.paperLight,
          body: Column(children: [deskHostTopBar(_phase == DeskHostPhase.noAgent ? tr('not_registered') : null), Expanded(child: body)]),
        );
      }),
    );
  }

  Widget _form() => DeskHostSetupForm(
        key: ValueKey(_link),
        system: widget.system,
        link: _link,
        agent: _agent,
        onCancel: (_agent['host_id'] ?? '').isNotEmpty
            ? () => setState(() {
                  _forced = false;
                  _link = null;
                  _phase = DeskHostPhase.loading;
                  _check();
                })
            : null,
        onDone: () => setState(() {
          _forced = false;
          _link = null;
          _phase = DeskHostPhase.ready;
        }),
      );

  Widget _card({required IconData icon, required String title, required String text, String error = '', List<Widget> actions = const []}) =>
      SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(28, 40, 28, 28),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Container(
              padding: const EdgeInsets.all(28),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16), border: Border.all(color: DeskColors.border)),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(icon, size: 30, color: DeskColors.orange),
                const SizedBox(height: 12),
                Text(title, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700, letterSpacing: -0.3)),
                const SizedBox(height: 8),
                Text(text, style: const TextStyle(fontSize: 14, color: DeskColors.muted, height: 1.5)),
                if (error.isNotEmpty) ...[const SizedBox(height: 12), Text(error, style: const TextStyle(fontSize: 13, color: DeskColors.red))],
                const SizedBox(height: 20),
                Wrap(spacing: 10, runSpacing: 8, children: actions),
              ]),
            ),
          ),
        ),
      );
}

/// "Sign out this Mac": asks first, then runs `desk-agent signout` through the administrator prompt.
/// When the server can't be reached it says so and offers "Sign out on this Mac only". True when signed out.
Future<bool> deskSignOutMac(BuildContext context, DeskHostSystem system, {String name = ''}) async {
  final done = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => Theme(data: deskTheme(c), child: DeskLangScope(builder: (c) => _DeskSignOutDialog(system: system, name: name))));
  return done == true;
}

class _DeskSignOutDialog extends StatefulWidget {
  final DeskHostSystem system;
  final String name;
  const _DeskSignOutDialog({required this.system, required this.name});
  @override
  State<_DeskSignOutDialog> createState() => _DeskSignOutDialogState();
}

class _DeskSignOutDialogState extends State<_DeskSignOutDialog> {
  bool _busy = false;
  String _error = '';
  bool _offerLocal = false;

  Future<void> _go({bool local = false}) async {
    setState(() {
      _busy = true;
      _error = '';
    });
    final label = await widget.system.agentLabel();
    final r = await widget.system.runAdmin(deskSignoutScript(), label, local ? const ['--local'] : const []);
    if (!mounted) return;
    if (r.ok) {
      Navigator.pop(context, true);
      return;
    }
    setState(() {
      _busy = false;
      if (r.cancelled) {
        _error = tr('err_cancelled');
      } else {
        final detail = deskAdminDetail(r.err);
        final unreachable = deskEnrollErrorKey(r.err) == 'err_unreachable' || detail.contains("server wasn't told");
        _offerLocal = !local && unreachable;
        final why = detail.replaceFirst(RegExp(r"\s*\(the server wasn't told.*\)$"), '');
        _error = '${tr(unreachable && !local ? 'mac_signout_unreachable' : 'mac_signout_failed')} $why';
      }
    });
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        backgroundColor: Colors.white,
        title: Text(tr('mac_signout_q', {'name': widget.name.isEmpty ? '' : ' ${widget.name}'})),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr('mac_signout_body'), style: const TextStyle(fontSize: 14, height: 1.5)),
            if (_error.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(_error, key: const ValueKey('mac_signout_error'), style: const TextStyle(fontSize: 13, color: DeskColors.red)),
            ],
          ]),
        ),
        actions: [
          DeskButton(tr('cancel'), primary: false, onPressed: _busy ? null : () => Navigator.pop(context, false)),
          if (_offerLocal) DeskButton(tr('mac_signout_local'), primary: false, onPressed: _busy ? null : () => _go(local: true)),
          DeskButton(tr('mac_signout'), busy: _busy, onPressed: _busy ? null : () => _go()),
        ],
      );
}

/// The dark bar of the host screens (same look as the codes screen).
Widget deskHostTopBar([String? status]) => Container(
      height: 64,
      color: DeskColors.ink,
      padding: const EdgeInsets.symmetric(horizontal: 28),
      child: Row(children: [
        const DeskLogo(size: 28),
        const SizedBox(width: 14),
        Expanded(
          child: Text(deskAppName.endsWith('Host') ? deskAppName.replaceAll(RegExp(r'Host$'), ' Host') : deskAppName,
              maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: DeskColors.paper, fontSize: 17, fontWeight: FontWeight.w700)),
        ),
        if (status != null) ...[
          const DeskStatusDot(DeskColors.amber, size: 9),
          const SizedBox(width: 8),
          Text(status, style: const TextStyle(color: DeskColors.paper, fontSize: 13)),
          const SizedBox(width: 18),
        ],
        const DeskLangSwitch(onDark: true),
      ]),
    );

// ------------------------------------------------------------------ the form

class DeskHostSetupForm extends StatefulWidget {
  final DeskHostSystem system;
  final DeskHostLink? link;
  final Map<String, String> agent;
  final VoidCallback onDone;
  final VoidCallback? onCancel;
  const DeskHostSetupForm({Key? key, required this.system, this.link, this.agent = const {}, required this.onDone, this.onCancel})
      : super(key: key);

  @override
  State<DeskHostSetupForm> createState() => _DeskHostSetupFormState();
}

class _DeskHostSetupFormState extends State<DeskHostSetupForm> {
  final _code = TextEditingController();
  final _name = TextEditingController();
  final _server = TextEditingController();
  final _ops = TextEditingController();
  String _key = '';
  String _rid = '';
  String _computer = '';
  bool _noReset = true;
  bool _fromLink = false;
  bool _busy = false;
  String _error = '';
  String _detail = '';
  Map<String, dynamic>? _done; // host_config.json after enrolling

  @override
  void initState() {
    super.initState();
    final a = widget.agent;
    _server.text = a['api_url'] ?? '';
    _ops.text = (a['ops_user'] ?? '').isNotEmpty && a['ops_user'] != 'ops' ? a['ops_user']! : widget.system.consoleUser();
    if (a['no_reset'] == 'false' && (a['host_id'] ?? '').isNotEmpty) _noReset = false;
    final l = widget.link;
    if (l != null) _apply(l);
    _code.addListener(_onCodeChanged);
    _load();
  }

  @override
  void dispose() {
    for (final c in [_code, _name, _server, _ops]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    final rid = await widget.system.rustdeskId();
    final computer = await widget.system.computerName();
    if (!mounted) return;
    setState(() {
      _rid = rid;
      _computer = computer;
      if (_name.text.isEmpty) _name.text = deskSuggestMacName(computer);
    });
  }

  void _apply(DeskHostLink l) {
    _code.text = l.code;
    if (l.key.isNotEmpty) _key = l.key;
    if (l.server.isNotEmpty) _server.text = l.server;
    if (l.name.isNotEmpty) _name.text = l.name;
    _fromLink = true;
  }

  void _onCodeChanged() {
    final l = DeskHostLink.parse(_code.text);
    if (l == null) return;
    // a pasted link: split it into the boxes
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _apply(l));
    });
  }

  Future<void> _register() async {
    final req = DeskEnrollRequest(
      code: _code.text,
      name: _name.text.trim(),
      rustdeskId: _rid,
      opsUser: _ops.text.trim(),
      api: _server.text.trim(),
      k1: _key,
      noReset: _noReset,
    );
    final bad = req.check();
    if (bad != null) {
      setState(() {
        _error = tr(bad);
        _detail = '';
      });
      return;
    }
    if (!await widget.system.agentInstalled()) {
      setState(() => _error = tr('err_no_agent'));
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
      _detail = '';
    });
    final label = await widget.system.agentLabel();
    final r = await widget.system.runAdmin(deskEnrollScript(), label, req.args());
    if (!r.ok) {
      final k = deskEnrollErrorKey(r.err);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = tr(k);
        _detail = k == 'err_cancelled' ? '' : r.err.replaceFirst(RegExp(r'^.*execution error: '), '').trim();
        if (k == 'err_name_needed' && _name.text.isEmpty) _name.text = deskSuggestMacName(_computer);
      });
      return;
    }
    // wait for the restarted agent to answer (its heartbeat writes the server's view of this Mac)
    var up = false;
    for (var i = 0; i < 40 && !up; i++) {
      up = await widget.system.agentAnswers();
      if (!up) await Future.delayed(const Duration(milliseconds: 750));
    }
    final hc = await widget.system.hostConfig();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _done = {...hc, 'agent_up': up, 'out': r.out};
    });
  }

  String _modeText(Map<String, dynamic> hc) {
    final mode = (hc['mode'] ?? '').toString();
    final op = (hc['assigned_op'] ?? '').toString().replaceFirst('op_', '');
    if (mode == 'dedicated') return op.isNotEmpty ? tr('mode_dedicated_to', {'who': op}) : tr('mode_dedicated');
    if (mode == 'shared') return tr('mode_shared_long');
    if (mode == 'unassigned') return tr('mode_unassigned');
    return mode.isEmpty ? '—' : mode;
  }

  Widget _section(String title, List<Widget> children) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(22),
        margin: const EdgeInsets.only(bottom: 16),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14), border: Border.all(color: DeskColors.border)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
          const SizedBox(height: 14),
          ...children,
        ]),
      );

  Widget _readOnly(String label, String value, {String? note}) => DeskLabeled(
        label,
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          decoration: BoxDecoration(color: DeskColors.chip, borderRadius: BorderRadius.circular(10), border: Border.all(color: DeskColors.border)),
          child: SelectableText(value.isEmpty ? '—' : value, style: const TextStyle(fontFamily: deskMono, fontSize: 14)),
        ),
        below: note == null ? null : Text(note, style: const TextStyle(fontSize: 12, color: DeskColors.muted)),
      );

  Widget _doneView(Map<String, dynamic> hc) {
    final name = (hc['name'] ?? '').toString();
    return _section(tr('done_title'), [
      Row(children: [
        const Icon(Icons.check_circle, color: DeskColors.green, size: 22),
        const SizedBox(width: 10),
        Expanded(child: Text(tr('done_sub', {'name': name.isEmpty ? '—' : name}), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600))),
      ]),
      const SizedBox(height: 14),
      _readOnly(tr('mode'), _modeText(hc)),
      const SizedBox(height: 12),
      _readOnly(tr('between_sessions'), _noReset ? tr('kept_as_is') : tr('reset_on')),
      if (hc['agent_up'] != true) ...[
        const SizedBox(height: 12),
        Text(tr('restart_no_answer'), style: const TextStyle(fontSize: 13, color: DeskColors.amberText)),
      ],
      const SizedBox(height: 18),
      DeskButton(tr('continue'), onPressed: widget.onDone),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final done = _done;
    final ridNote = _rid.isEmpty ? tr('rid_missing') : tr('rid_note');
    final form = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(tr('setup_title'), style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700, letterSpacing: -0.4)),
      const SizedBox(height: 6),
      Text(_fromLink ? tr('setup_from_link') : tr('setup_sub'), style: const TextStyle(fontSize: 14, color: DeskColors.muted, height: 1.5)),
      const SizedBox(height: 20),
      if (done != null)
        _doneView(done)
      else ...[
        if (_error.isNotEmpty)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 16),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: const Color(0xFFFDECEA), borderRadius: BorderRadius.circular(10), border: Border.all(color: const Color(0xFFF5C2BC))),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_error, style: const TextStyle(fontSize: 14, color: DeskColors.red, fontWeight: FontWeight.w600)),
              if (_detail.isNotEmpty) ...[const SizedBox(height: 4), SelectableText(_detail, style: const TextStyle(fontFamily: deskMono, fontSize: 12, color: DeskColors.muted))],
            ]),
          ),
        _section(tr('from_admin'), [
          DeskLabeled(
            tr('mac_code'),
            TextField(
              key: const ValueKey('desk-mac-code'),
              controller: _code,
              style: const TextStyle(fontFamily: deskMono, fontSize: 18, letterSpacing: 2),
              decoration: deskInput(hint: 'ABCD-2345', helper: tr('mac_code_help')),
            ),
          ),
          const SizedBox(height: 14),
          DeskLabeled(
            tr('server'),
            TextField(
              key: const ValueKey('desk-server'),
              controller: _server,
              style: const TextStyle(fontFamily: deskMono, fontSize: 14),
              decoration: deskInput(hint: 'https://desk.example.com', helper: tr('server_help')),
            ),
          ),
          if (_key.isNotEmpty) ...[const SizedBox(height: 14), _readOnly(tr('server_key'), _key, note: tr('key_from_setup_link'))],
        ]),
        _section(tr('this_mac'), [
          DeskLabeled(
            tr('mac_name'),
            TextField(
              key: const ValueKey('desk-mac-name'),
              controller: _name,
              style: const TextStyle(fontFamily: deskMono, fontSize: 14),
              onChanged: (v) {
                final lower = v.toLowerCase().replaceAll(' ', '-');
                if (lower != v) {
                  _name.value = TextEditingValue(text: lower, selection: TextSelection.collapsed(offset: lower.length));
                }
              },
              decoration: deskInput(hint: 'mac-03', helper: tr('mac_name_help')),
            ),
          ),
          const SizedBox(height: 14),
          _readOnly(tr('rid'), _rid, note: ridNote),
          const SizedBox(height: 14),
          DeskLabeled(
            tr('ops_user'),
            TextField(
              key: const ValueKey('desk-ops-user'),
              controller: _ops,
              style: const TextStyle(fontFamily: deskMono, fontSize: 14),
              decoration: deskInput(helper: tr('ops_user_help')),
            ),
          ),
          const SizedBox(height: 10),
          InkWell(
            key: const ValueKey('desk-no-reset'),
            onTap: () => setState(() => _noReset = !_noReset),
            child: Row(children: [
              Checkbox(value: _noReset, activeColor: DeskColors.orange, onChanged: (v) => setState(() => _noReset = v ?? true)),
              Expanded(child: Text(tr('no_reset'), style: const TextStyle(fontSize: 14))),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 48),
            child: Text(_noReset ? tr('no_reset_on') : tr('no_reset_off'), style: const TextStyle(fontSize: 12, color: DeskColors.muted, height: 1.4)),
          ),
        ]),
        Wrap(spacing: 10, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
          DeskButton(tr('register'), key: const ValueKey('desk-register'), busy: _busy, height: 44, onPressed: _register),
          if (widget.onCancel != null) DeskButton(tr('cancel'), primary: false, height: 44, onPressed: _busy ? null : widget.onCancel),
          Text(tr('admin_prompt_note'), style: const TextStyle(fontSize: 12, color: DeskColors.muted)),
        ]),
      ],
    ]);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(28, 28, 28, 28),
      child: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 640), child: form)),
    );
  }
}
