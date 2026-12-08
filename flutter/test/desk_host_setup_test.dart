// Desk Gateway: the host app's setup screen ("Set up this Mac") — link parsing, the administrator
// prompt's argument quoting, and the screen states against a fake Mac.
//
// With DESK_SHOTS=<dir> it also writes each screen as a PNG (2x, macOS system fonts):
//   DESK_SHOTS=/path/to/dir flutter test test/desk_host_setup_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/desk/desk_codes_page.dart';
import 'package:flutter_hbb/desk/desk_host_setup.dart';
import 'package:flutter_hbb/desk/desk_ui.dart';
import 'package:flutter_test/flutter_test.dart';

final _shots = Platform.environment['DESK_SHOTS'] ?? '';
final _root = GlobalKey();

Future<void> _font(String family, List<String> files) async {
  final l = FontLoader(family);
  var any = false;
  for (final f in files) {
    final file = File(f);
    if (!file.existsSync()) continue;
    l.addFont(Future.value(ByteData.view(Uint8List.fromList(file.readAsBytesSync()).buffer)));
    any = true;
  }
  if (any) await l.load();
}

Future<void> _loadFonts() async {
  final flutterRoot = Platform.environment['FLUTTER_ROOT'] ?? '';
  final mf = '$flutterRoot/bin/cache/artifacts/material_fonts';
  await _font('Roboto', ['$mf/Roboto-Regular.ttf', '$mf/Roboto-Medium.ttf', '$mf/Roboto-Bold.ttf', '$mf/Roboto-Light.ttf']);
  await _font('MaterialIcons', ['$mf/MaterialIcons-Regular.otf']);
  await _font('DeskCJK', ['/System/Library/Fonts/Hiragino Sans GB.ttc', '/System/Library/Fonts/STHeiti Medium.ttc']);
  await _font('DeskSym', ['/System/Library/Fonts/Apple Symbols.ttf']);
  await _font('monospace', ['/System/Library/Fonts/Menlo.ttc', '/System/Library/Fonts/SFNSMono.ttf']);
}

Widget _app(Widget home) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: 'Roboto', fontFamilyFallback: const ['DeskCJK', 'DeskSym']),
      // around the navigator, so dialogs are in the screenshots too
      builder: (context, child) => RepaintBoundary(key: _root, child: child),
      home: home,
    );

Future<void> _settle(WidgetTester tester, [int ms = 900]) async {
  for (var i = 0; i < ms ~/ 100; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _shot(WidgetTester tester, String name) async {
  await _settle(tester, 300);
  if (_shots.isEmpty) return;
  final rb = tester.renderObject(find.byKey(_root)) as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final ui.Image img = await rb.toImage(pixelRatio: 2);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    Directory(_shots).createSync(recursive: true);
    File('$_shots/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

void _size(WidgetTester tester, double w, double h) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(w, h);
  addTearDown(tester.view.reset);
}

/// A Mac as the setup screen sees it.
class _FakeMac extends DeskHostSystem {
  bool installed = true;
  Map<String, String> agent = {};
  bool answers = false;
  bool portTaken = false; // another program answers on 8765
  String signoutErr = ''; // desk-agent's stderr when `signout` (without --local) should fail
  String enrollErr = ''; // desk-agent's stderr when the enroll should fail
  Map<String, dynamic> hostCfg = {'name': 'mac-07', 'mode': 'dedicated', 'assigned_op': 'op_zhilin'};
  final runs = <List<String>>[];
  _FakeMac();

  @override
  Future<bool> agentInstalled() async => installed;
  @override
  Future<Map<String, String>> agentConfig() async => agent;
  @override
  Future<Map<String, dynamic>> hostConfig() async => hostCfg;
  @override
  Future<String> agentLabel() async => 'com.entrox.desk.agent';
  @override
  Future<DeskFeed> feedState() async => answers ? DeskFeed.up : (portTaken ? DeskFeed.taken : DeskFeed.down);
  @override
  Future<String> rustdeskId() async => '412889307';
  @override
  Future<String> computerName() async => "Zhilin's Mac mini";
  @override
  String consoleUser() => 'zhilin';
  @override
  Future<DeskAdminResult> runAdmin(String script, String label, List<String> args) async {
    runs.add([label, ...args]);
    if (script.contains(' enroll"')) {
      if (enrollErr.isNotEmpty) return DeskAdminResult(false, '', '0:1: execution error: $enrollErr (1)');
      agent = {'host_id': 'host_mac07', 'name': 'mac-07', 'api_url': 'https://desk.example.com'};
      answers = true;
      return const DeskAdminResult(true, 'Enrolled as mac-07 host_mac07 (dedicated, op_zhilin).', '');
    }
    if (script.contains(' signout"')) {
      if (signoutErr.isNotEmpty && !args.contains('--local')) return DeskAdminResult(false, '', '0:1: execution error: $signoutErr (1)');
      agent = {'api_url': agent['api_url'] ?? ''}; // agent.toml set aside; the agent waits for a code
      return const DeskAdminResult(true, 'Signed out mac-01.', '');
    }
    if (portTaken) return const DeskAdminResult(true, '', ''); // restarted, but the port is still held
    answers = true; // restart
    return const DeskAdminResult(true, '', '');
  }
}

void main() {
  setUpAll(_loadFonts);
  tearDown(() => DeskLang.current.value = 'en');

  group('setup links', () {
    test('app link, admin-site link, pasted code', () {
      final batch = DeskHostLink.parse('https://portal.example/m#c=WXYZ-2345&b=1');
      expect(batch!.code, 'WXYZ-2345', reason: 'batch link: one code, several Macs');
      expect(DeskHostLink.parse('https://portal.example/m#WXYZ-2345')!.code, 'WXYZ-2345');
      final a = DeskHostLink.parse('entrodesk-host://enroll?c=ABCD-2345&k=med-2026-12:4uwIdLt7k4zl0IR');
      expect(a!.code, 'ABCD-2345');
      expect(a.key, 'med-2026-12:4uwIdLt7k4zl0IR');
      expect(a.name, '');
      final w = DeskHostLink.parse('  https://admin.example.com/desk/mac#n=mac-07&c=WXYZ2345  ');
      expect([w!.code, w.name, w.key], ['WXYZ2345', 'mac-07', '']);
      expect(DeskHostLink.parse('https://admin.example.com/desk/mac/#c=WXYZ2345&s=https://desk.example.com')!.server, 'https://desk.example.com');
      // the short link for a code that sets up several Macs
      expect(DeskHostLink.parse('https://admin.example.com/m#BTCH-7788')!.code, 'BTCH-7788');
      expect(DeskHostLink.parse('https://admin.example.com/m#c=BTCH7788&k=kid:abcdefgh')!.key, 'kid:abcdefgh');
      expect(DeskHostLink.parse('https://admin.example.com/xm#BTCH7788'), isNull);
      // not setup links
      expect(DeskHostLink.parse('ABCD-2345'), isNull);
      expect(DeskHostLink.parse('entrodesk://join?c=ABCD-2345'), isNull);
      expect(DeskHostLink.parse('https://admin.example.com/desk/join#c=ABCD2345'), isNull);
      expect(DeskHostLink.parse('entrodesk-host://enroll?c='), isNull);
      // a name that breaks the rule is dropped, not passed on
      expect(DeskHostLink.parse('entrodesk-host://enroll?c=ABCD2345&n=Mac%2007;rm')!.name, '');
      // a code with shell characters is no code
      expect(DeskHostLink.parse("entrodesk-host://enroll?c=AB'CD"), isNull);
    });

    test('agent.toml, name suggestion', () {
      final t = parseAgentToml('api_url = "https://desk.example.com"\nk1 = "a:b"\nname = "mac-01"\nhost_id = "host_mac01"\nno_reset = true\nheartbeat_secs = 30\nallow_apps = ["Finder"]\n\n[extra]\nhost_id = "x"\n');
      expect(t['host_id'], 'host_mac01');
      expect(t['no_reset'], 'true');
      expect(t['api_url'], 'https://desk.example.com');
      expect(t.containsKey('allow_apps'), isFalse);
      // same as desk-agent's mac_name_from
      expect(deskSuggestMacName("Zhilin's Mac mini"), 'zhilin-s-mac-mini');
      expect(deskSuggestMacName('  --MAC 03--  '), 'mac-03');
      expect(deskSuggestMacName('办公室'), 'mac');
      expect(deskSuggestMacName('a' * 40).length, 31);
      expect(deskSuggestMacName('abcdefghijklmnopqrstuvwxyz1234 5678'), 'abcdefghijklmnopqrstuvwxyz1234');
    });
  });

  group('administrator prompt', () {
    test('arguments for desk-agent enroll', () {
      const r = DeskEnrollRequest(code: ' ABCD-2345 ', name: 'zhilin-s-mac-mini', rustdeskId: '412889307', opsUser: 'zhilin', api: 'https://desk.example.com/');
      expect(r.check(), isNull);
      expect(r.args(), ['--code', 'ABCD-2345', '--rustdesk-id', '412889307', '--ops-user', 'zhilin', '--name', 'zhilin-s-mac-mini', '--api', 'https://desk.example.com']);
      expect(r.args(), isNot(contains('--no-reset')), reason: 'nothing is reset between people any more');
      const named = DeskEnrollRequest(code: 'ABCD2345', name: 'mac-07', rustdeskId: '412889307', opsUser: 'zhilin', k1: 'kid:abcdefgh');
      expect(named.args(), containsAllInOrder(['--name', 'mac-07', '--k1', 'kid:abcdefgh']));
      expect(const DeskEnrollRequest(code: 'AB', name: 'mac-01', rustdeskId: '412889307', opsUser: 'z').check(), 'err_code_format');
      expect(const DeskEnrollRequest(code: 'ABCD2345', rustdeskId: '412889307', opsUser: 'z').check(), 'err_name_format', reason: 'a name is always sent');
      expect(const DeskEnrollRequest(code: 'ABCD2345', name: 'Mac 07', rustdeskId: '412889307', opsUser: 'z').check(), 'err_name_format');
      expect(const DeskEnrollRequest(code: 'ABCD2345', name: 'mac-01', rustdeskId: '', opsUser: 'z').check(), 'err_no_rid');
      expect(const DeskEnrollRequest(code: 'ABCD2345', name: 'mac-01', rustdeskId: '412889307', opsUser: 'z; reboot').check(), 'err_ops_user');
      expect(const DeskEnrollRequest(code: 'ABCD2345', name: 'mac-01', rustdeskId: '412889307', opsUser: 'z', api: 'desk.example.com').check(), 'err_server');
      expect(() => deskOsascriptArgs(deskRestartScript(), 'x"; do shell script "id', []), throwsArgumentError);
      final a = deskOsascriptArgs(deskEnrollScript(), 'com.entrox.desk.agent', r.args());
      expect(a.where((x) => x == '-e').length, deskEnrollScript().trim().split('\n').length);
      expect(a.sublist(a.length - 11), ['com.entrox.desk.agent', ...r.args()]);
      expect(deskEnrollScript(), contains('with administrator privileges'));
      expect(deskRestartScript(), contains('with administrator privileges'));
    });

    test('every value reaches the command as one argument, never as shell syntax (osascript, no admin)', () async {
      final marker = '${Directory.systemTemp.path}/desk-quote-${DateTime.now().microsecondsSinceEpoch}';
      final nasty = [
        "it's",
        'say "hi"',
        '\$(touch $marker)',
        '`touch $marker`',
        r'a\b',
        '; touch $marker && echo',
        '中文 名',
        '--name',
      ];
      // stands in for desk-agent: prints each argument it got in brackets
      final prog = File('${Directory.systemTemp.createTempSync('desk-q').path}/show-args');
      prog.writeAsStringSync('#!/bin/sh\nprintf "[%s]" "\$@"\n');
      await Process.run('/bin/chmod', ['+x', prog.path]);
      final args = deskOsascriptArgs(deskEnrollScript(program: prog.path, launchctl: '/usr/bin/true', admin: false), 'com.entrox.desk.agent', nasty);
      final r = await Process.run('/usr/bin/osascript', args);
      expect(r.exitCode, 0, reason: r.stderr.toString());
      expect(r.stdout.toString().trim(), ['enroll', ...nasty].map((x) => '[$x]').join());
      expect(File(marker).existsSync(), isFalse);
    }, skip: !Platform.isMacOS ? 'macOS only (osascript)' : false);

    test('sign out: every value one argument (osascript, no admin)', () async {
      final prog = File('${Directory.systemTemp.createTempSync('desk-q').path}/show-args');
      prog.writeAsStringSync('#!/bin/sh\nprintf "[%s]" "\$@"\n');
      await Process.run('/bin/chmod', ['+x', prog.path]);
      final r = await Process.run('/usr/bin/osascript',
          deskOsascriptArgs(deskSignoutScript(program: prog.path, launchctl: '/usr/bin/true', admin: false), 'com.entrox.desk.agent', ['--local']));
      expect(r.exitCode, 0, reason: r.stderr.toString());
      expect(r.stdout.toString().trim(), '[signout][--local]');
      expect(() => deskOsascriptArgs(deskSignoutScript(), "com.x'; touch /tmp/no", const []), throwsArgumentError);
      expect(deskSignoutScript(), contains('with administrator privileges'));
    }, skip: !Platform.isMacOS ? 'macOS only (osascript)' : false);

    test('what holds the feed port; failed prompts in words', () {
      expect(deskFeedFrom(200, jsonEncode({'name': 'mac-01', 'connected': [], 'now': 1})), DeskFeed.up);
      expect(deskFeedFrom(401, '{"error":"login required"}'), DeskFeed.taken);
      expect(deskFeedFrom(200, '{"error":"login required"}'), DeskFeed.taken);
      expect(deskFeedFrom(200, '<html>'), DeskFeed.taken);
      expect(deskAdminDetail("0:120: execution error: desk-agent: error sending request (the server wasn't told; nothing changed) (1)"),
          "error sending request (the server wasn't told; nothing changed)");
    });

    test('desk-agent errors in words', () {
      expect(deskEnrollErrorKey('desk-agent: bad_code: host code expired, used or mistyped'), 'err_bad_code');
      expect(deskEnrollErrorKey('execution error: User canceled. (-128)'), 'err_cancelled');
      expect(deskEnrollErrorKey('desk-agent: name_required: '), 'err_name_needed');
      expect(deskEnrollErrorKey('desk-agent: duplicate_rustdesk_id: another Mac already uses this RustDesk ID'), 'err_dup_rid');
      expect(deskEnrollErrorKey('sh: /usr/local/bin/desk-agent: No such file or directory'), 'err_no_agent');
      expect(deskEnrollErrorKey('desk-agent: enroll needs --api, --k1 (or a build with them) and --rustdesk-id'), 'err_server');
      expect(deskEnrollErrorKey('desk-agent: error sending request: tcp connect error'), 'err_unreachable');
    });
  });

  for (final lang in ['en', 'zh']) {
    testWidgets('host setup: form → administrator prompt → registered ($lang)', (tester) async {
      _size(tester, 1180, 1000);
      DeskLang.current.value = lang;
      final mac = _FakeMac()..agent = {'api_url': 'https://desk.example.com'};
      await tester.pumpWidget(_app(DeskHostHome(system: mac, ready: () => const Text('CODES'), every: const Duration(milliseconds: 300))));
      await _settle(tester);
      expect(find.text(tr('setup_title')), findsWidgets);
      expect(find.text('412889307'), findsOneWidget, reason: 'RustDesk ID filled in');
      expect(find.text('zhilin-s-mac-mini'), findsOneWidget, reason: "the computer's name, editable");
      expect(find.byType(Checkbox), findsNothing, reason: 'no reset option: a Mac stays as it is between people');
      await _shot(tester, '${lang}_01_setup_empty');
      // paste the admin site's link into the code box: it is split up
      await tester.enterText(find.byKey(const ValueKey('desk-mac-code')), 'https://admin.example.com/desk/mac#c=WXYZ-2345');
      await _settle(tester, 300);
      expect(find.text('WXYZ-2345'), findsOneWidget);
      await _shot(tester, '${lang}_02_setup_filled');
      await tester.ensureVisible(find.byKey(const ValueKey('desk-register')));
      await tester.tap(find.byKey(const ValueKey('desk-register')));
      await _settle(tester, 1200);
      expect(mac.runs.single,
          ['com.entrox.desk.agent', '--code', 'WXYZ-2345', '--rustdesk-id', '412889307', '--ops-user', 'zhilin', '--name', 'zhilin-s-mac-mini', '--api', 'https://desk.example.com']);
      // the server kept the admin's name for this Mac: that one is shown
      expect(find.text(tr('done_sub', {'name': 'mac-07'})), findsOneWidget);
      expect(find.text(tr('mode_dedicated_to', {'who': 'zhilin'})), findsOneWidget);
      expect(find.text('CODES'), findsNothing, reason: 'stays on "Registered" until Continue');
      await _shot(tester, '${lang}_03_registered');
      await tester.tap(find.text(tr('continue')));
      await _settle(tester, 300);
      expect(find.text('CODES'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('host setup: errors, agent missing, restart agent, opened from a link ($lang)', (tester) async {
      _size(tester, 1180, 1000);
      DeskLang.current.value = lang;
      // a used code: the error in words
      final mac = _FakeMac()
        ..agent = {'api_url': 'https://desk.example.com'}
        ..enrollErr = 'desk-agent: bad_code: host code expired, used or mistyped';
      await tester.pumpWidget(_app(DeskHostHome(system: mac, ready: () => const Text('CODES'), every: const Duration(milliseconds: 300))));
      await _settle(tester);
      await tester.enterText(find.byKey(const ValueKey('desk-mac-code')), 'ABCD2345');
      await tester.ensureVisible(find.byKey(const ValueKey('desk-register')));
      await tester.tap(find.byKey(const ValueKey('desk-register')));
      await _settle(tester, 600);
      expect(find.text(tr('err_bad_code')), findsOneWidget);
      // a name the server refuses
      await tester.enterText(find.byKey(const ValueKey('desk-mac-name')), '-bad');
      await tester.ensureVisible(find.byKey(const ValueKey('desk-register')));
      await tester.tap(find.byKey(const ValueKey('desk-register')));
      await _settle(tester, 300);
      expect(find.text(tr('err_name_format')), findsOneWidget);
      expect(mac.runs, hasLength(1), reason: 'no password prompt for a name that cannot work');
      await _shot(tester, '${lang}_04_bad_code');
      await tester.pumpWidget(const SizedBox());

      // the package isn't installed
      final none = _FakeMac()..installed = false;
      await tester.pumpWidget(_app(DeskHostHome(key: const ValueKey('none'), system: none, ready: () => const Text('CODES'))));
      await _settle(tester);
      expect(find.text(tr('no_agent')), findsOneWidget);
      await _shot(tester, '${lang}_05_no_agent');
      await tester.pumpWidget(const SizedBox());

      // enrolled, agent silent → Restart agent → codes
      final down = _FakeMac()..agent = {'host_id': 'host_mac01', 'name': 'mac-01'};
      await tester.pumpWidget(_app(DeskHostHome(key: const ValueKey('down'), system: down, ready: () => const Text('CODES'))));
      await _settle(tester);
      expect(find.text(tr('restart_agent')), findsOneWidget);
      expect(find.byKey(const ValueKey('desk-mac-code')), findsNothing, reason: 'no setup form on an enrolled Mac');
      await _shot(tester, '${lang}_06_restart_agent');
      await tester.tap(find.text(tr('restart_agent')));
      await _settle(tester, 600);
      expect(down.runs.single, ['com.entrox.desk.agent']);
      expect(find.text('CODES'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());

      // opened from entrodesk-host://enroll on a Mac that isn't set up: the form, filled in
      final fresh = _FakeMac();
      DeskHostLink.opened.value = DeskHostLink.parse('entrodesk-host://enroll?c=QRST-6789&k=med-2026-12:4uwIdLt7k4zl0IR&n=mac-09');
      await tester.pumpWidget(_app(DeskHostHome(key: const ValueKey('link'), system: fresh, ready: () => const Text('CODES'))));
      await _settle(tester);
      expect(DeskHostLink.opened.value, isNull, reason: 'taken by the screen');
      expect(find.text('QRST-6789'), findsOneWidget);
      expect(find.text('mac-09'), findsOneWidget);
      expect(find.text('med-2026-12:4uwIdLt7k4zl0IR'), findsOneWidget);
      expect(find.text(tr('setup_from_link')), findsOneWidget);
      await _shot(tester, '${lang}_07_from_link');
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final lang in ['en', 'zh']) {
    testWidgets('port held by another program; sign out this Mac ($lang)', (tester) async {
      _size(tester, 1180, 1000);
      DeskLang.current.value = lang;
      final mac = _FakeMac()
        ..agent = {'host_id': 'host_mac01', 'name': 'mac-01', 'api_url': 'https://desk.example.com'}
        ..portTaken = true;
      await tester.pumpWidget(_app(DeskHostHome(system: mac, ready: () => const Text('CODES'), every: const Duration(milliseconds: 300))));
      await _settle(tester);
      expect(find.text(tr('port_taken', {'port': '8765'})), findsOneWidget);
      await tester.tap(find.text(tr('restart_agent')));
      await _settle(tester, 600);
      expect(find.text(tr('port_taken', {'port': '8765'})), findsOneWidget, reason: 'still held after a restart');
      await _shot(tester, '${lang}_10_port_taken');
      // Sign out this Mac → confirm → back to the setup form
      await tester.tap(find.text(tr('mac_signout')));
      await _settle(tester, 300);
      expect(find.text(tr('mac_signout_q', {'name': ' mac-01'})), findsOneWidget);
      await _shot(tester, '${lang}_11_signout_confirm');
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text(tr('mac_signout'))));
      await _settle(tester);
      expect(mac.runs.last, ['com.entrox.desk.agent']);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byKey(const ValueKey('desk-mac-code')), findsOneWidget, reason: 'the setup form again');
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('sign out from the codes screen; server unreachable → this Mac only', (tester) async {
    _size(tester, 1180, 1000);
    final mac = _FakeMac()
      ..agent = {'host_id': 'host_mac01', 'name': 'mac-01', 'api_url': 'https://desk.example.com'}
      ..answers = true
      ..signoutErr = "desk-agent: error sending request: tcp connect error (the server wasn't told; nothing changed)";
    Future<String> fetch(String path) async => jsonEncode(path == '/api/status'
        ? {'name': 'mac-01', 'registered': true, 'server_ok': false, 'screen_ok': true, 'mode': 'dedicated', 'assigned_op': 'op_zhilin', 'connected': [], 'now': 1}
        : {'days': 7, 'now': 1, 'connected': [], 'identities': []});
    await tester.pumpWidget(_app(DeskHostHome(
        system: mac, ready: () => DeskCodesPage(fetch: fetch, system: mac, every: const Duration(hours: 1)), every: const Duration(milliseconds: 300))));
    await _settle(tester);
    await tester.ensureVisible(find.text(tr('mac_signout')));
    await tester.tap(find.text(tr('mac_signout')));
    await _settle(tester, 300);
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text(tr('mac_signout'))));
    await _settle(tester, 300);
    expect(find.byKey(const ValueKey('mac_signout_error')), findsOneWidget);
    expect(find.textContaining(tr('mac_signout_unreachable')), findsOneWidget);
    expect(mac.agent['host_id'], 'host_mac01', reason: 'nothing changed');
    await _shot(tester, 'en_12_signout_unreachable');
    await tester.tap(find.text(tr('mac_signout_local')));
    await _settle(tester);
    expect(mac.runs.last, ['com.entrox.desk.agent', '--local']);
    expect(find.byKey(const ValueKey('desk-mac-code')), findsOneWidget, reason: 'the setup form at once');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('host setup lays out in a narrow window', (tester) async {
    _size(tester, 640, 1100);
    final mac = _FakeMac();
    await tester.pumpWidget(_app(DeskHostHome(system: mac, ready: () => const Text('CODES'))));
    await _settle(tester);
    expect(find.text(tr('register')), findsOneWidget);
    await _shot(tester, 'en_08_setup_narrow');
    // the admin hasn't assigned it yet: said so, not an error
    mac.hostCfg = {'name': 'mac-08', 'mode': 'unassigned'};
    await tester.enterText(find.byKey(const ValueKey('desk-mac-code')), 'ABCD2345');
    await tester.ensureVisible(find.byKey(const ValueKey('desk-register')));
      await tester.tap(find.byKey(const ValueKey('desk-register')));
    await _settle(tester, 1200);
    expect(find.text(tr('mode_unassigned')), findsOneWidget);
    await _shot(tester, 'en_09_registered_unassigned');
    await tester.pumpWidget(const SizedBox());
  });
}
