// Desk Gateway: the Desk screens (user app sign-up → code → home → settings; host app with and without
// someone connected), in English and Chinese, against fake answers at the API boundary.
//
// Checks the flows; with DESK_SHOTS=<dir> it also writes each screen as a PNG (2x, macOS system fonts):
//   DESK_SHOTS=/path/to/dir flutter test test/desk_screens_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/desk/desk_api.dart';
import 'package:flutter_hbb/desk/desk_codes_page.dart';
import 'package:flutter_hbb/desk/desk_home_page.dart';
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
      home: RepaintBoundary(key: _root, child: home),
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

/// A user app on its way from sign-up to the Macs list.
class _FakeUser {
  String state = 'unenrolled';
  bool named = true;
  final calls = <String>[];
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  Future<Map<String, dynamic>> call(String m, Map<String, dynamic> a) async {
    calls.add(m);
    switch (m) {
      case 'status':
        return {
          'ok': true, 'state': state, 'k1_built_in': false, 'device_name': "Ana's MacBook Pro", 'mail_domain': 'entrox.dev',
          'trusted_until': state == 'untrusted' ? 0 : now + 6 * 86400, 'version': '1.5.3',
          'source_url': 'https://github.com/rustdesk/rustdesk',
        };
      case 'set_server':
        return {'ok': true, 'server': {'mail_domain': 'entrox.dev'}};
      case 'username_check':
        final u = (a['username'] ?? '').toString();
        final taken = u == 'bo.wu';
        return {'ok': true, 'available': !taken, 'reason': taken ? 'username_taken' : '', 'domain': 'entrox.dev', 'address': '$u@entrox.dev'};
      case 'enroll':
        expect(a['name'], "Ana's MacBook Pro", reason: 'the computer name from the form');
        state = 'untrusted';
        return {'ok': true, 'status': 'approved', 'username': a['username'], 'address': '${a['username']}@entrox.dev'};
      case 'verify_start':
        return {'ok': true, 'challenge_id': 'ch_1', 'channel': 'email', 'sent_to': 'a***@corp.example', 'expires_in': 300};
      case 'verify_finish':
        state = 'trusted';
        return {'ok': true, 'trusted_until': now + 7 * 86400};
      case 'session':
        return {
          'ok': true, 'trusted_until': now + 6 * 86400, 'days_left': 6, 'version': '1.5.3',
          'operator': {'id': 'op_ana_li', 'name': 'Ana Li', 'shared': true},
          'username': named ? 'ana' : '', 'address': named ? 'ana@entrox.dev' : '',
        };
      case 'hosts':
        return {
          'ok': true, 'username': named ? 'ana' : '', 'address': named ? 'ana@entrox.dev' : '', 'name': 'Ana Li',
          'hosts': [
            {'host_id': 'host_mac01', 'name': 'mac-01', 'mode': 'dedicated', 'mine': true, 'status': 'ready', 'rustdesk_id': '412889301', 'can_view': true},
            {'host_id': 'host_mac02', 'name': 'mac-02', 'mode': 'shared', 'status': 'busy', 'busy_by': 'Bo Wu', 'rustdesk_id': '412889302', 'can_view': true},
            {'host_id': 'host_mac03', 'name': 'mac-03', 'mode': 'shared', 'status': 'ready', 'rustdesk_id': '412889303'},
            {'host_id': 'host_mac04', 'name': 'mac-04', 'mode': 'shared', 'status': 'offline', 'rustdesk_id': '412889304'},
          ],
        };
    }
    return {'ok': true};
  }
}

Map<String, dynamic> _hostFeed(int now, {required bool connected}) => {
      'status': {
        'name': 'mac-02', 'host_id': 'host_mac02', 'registered': true, 'server_ok': true, 'screen_ok': true, 'mode': 'shared',
        'state': connected ? 'busy' : 'ready', 'version': '0.1.0', 'now': now,
        'connected': connected ? [{'operator': 'op_ana_li', 'name': 'Ana Li', 'username': 'ana', 'address': 'ana@entrox.dev', 'since': now - 25 * 60}] : [],
      },
      'codes': {
        'days': 7, 'now': now,
        'connected': connected ? [{'operator': 'op_ana_li', 'name': 'Ana Li', 'username': 'ana', 'address': 'ana@entrox.dev', 'since': now - 25 * 60}] : [],
        'identities': connected
            ? [
                {
                  'address': 'ana@entrox.dev', 'name': 'Ana Li', 'username': 'ana', 'operator': 'op_ana_li', 'shared': false,
                  'messages': [
                    {'id': 'm_3', 'from': 'no-reply@github.com', 'subject': 'Your GitHub launch code', 'received_at': now - 40, 'code': '482913', 'code_confidence': 'high', 'verified': true},
                    {'id': 'm_2', 'from': 'account@figma.com', 'subject': 'Figma sign-in code', 'received_at': now - 3 * 3600, 'code': '730214', 'code_confidence': 'high', 'verified': true},
                  ],
                },
                {
                  'address': 'team@entrox.dev', 'name': 'Team vendors', 'shared': true, 'operators': ['op_ana_li', 'op_bo_wu'],
                  'messages': [
                    {'id': 'm_1', 'from': 'verify@aws.amazon.com', 'subject': 'AWS verification code', 'received_at': now - 9 * 60, 'code': '615087', 'code_confidence': 'high', 'verified': true},
                  ],
                },
              ]
            : [],
      },
    };

void main() {
  setUpAll(_loadFonts);
  tearDown(() {
    DeskApi.fake = null;
    DeskLang.current.value = 'en';
  });

  for (final lang in ['en', 'zh']) {
    testWidgets('user app: sign-up link → code → Macs → settings ($lang)', (tester) async {
      _size(tester, 1180, 860);
      DeskLang.current.value = lang;
      final fake = _FakeUser();
      DeskApi.roleForTest = 'operator';
      DeskApi.fake = fake.call;
      await tester.pumpWidget(_app(const DeskHomePage()));
      await _settle(tester);
      // opened from the web sign-up link: code and server key filled in, no server address in it
      DeskApi.inviteLink.value = DeskInviteLink.parse('https://info.entrox.com.cn/desk/join#c=KWA9-979H&k=med-2026-12%3ANMqkbhqYLhew2ZDDAp5Xhr0tktcojg4SR8_94E9NeS0&r=abc')!;
      await _settle(tester);
      expect(find.text(tr('key_from_link')), findsOneWidget);
      expect(find.text("Ana's MacBook Pro"), findsOneWidget, reason: 'computer name prefilled');
      await _shot(tester, '${lang}_01_signup_from_link');
      await tester.enterText(find.widgetWithText(TextField, 'desk.example.com'), 'desk.entrox.dev');
      await tester.enterText(find.widgetWithText(TextField, 'zhilin').first, 'ana');
      await _settle(tester);
      expect(find.text('ana@entrox.dev'), findsOneWidget);
      expect(find.text(tr('avail')), findsOneWidget);
      await _shot(tester, '${lang}_02_signup_filled');
      await tester.tap(find.text(tr('create')));
      await _settle(tester);
      expect(find.text(tr('code_title')), findsOneWidget);
      expect(find.textContaining('a***@corp.example'), findsOneWidget);
      await tester.enterText(find.byType(TextField).first, '482913');
      await _settle(tester, 200);
      await _shot(tester, '${lang}_03_code_step');
      await tester.tap(find.text(tr('verify')).last);
      await _settle(tester);
      expect(find.text('mac-01'), findsOneWidget);
      await _shot(tester, '${lang}_04_macs');
      await tester.tap(find.text(tr('settings')).first);
      await _settle(tester);
      await _shot(tester, '${lang}_05_settings');
      expect(fake.calls, containsAllInOrder(['set_server', 'username_check', 'enroll', 'verify_start', 'verify_finish', 'session', 'hosts']));
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('user app: someone from before chooses a username; the weekly code check', (tester) async {
    _size(tester, 1180, 860);
    final fake = _FakeUser()
      ..state = 'trusted'
      ..named = false;
    DeskApi.roleForTest = 'operator';
    DeskApi.fake = fake.call;
    await tester.pumpWidget(_app(const DeskHomePage()));
    await _settle(tester);
    expect(find.text(tr('choose_title')), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'ana');
    await _shot(tester, 'en_06_choose_username');
    await tester.pumpWidget(const SizedBox());
    // seven days later: the code step again
    final again = _FakeUser()..state = 'untrusted';
    DeskApi.fake = (m, a) async {
      final v = await again.call(m, a);
      return m == 'status' ? {...v, 'trusted_until': again.now - 60} : v;
    };
    await tester.pumpWidget(_app(const DeskHomePage(key: ValueKey('again'))));
    await _settle(tester);
    expect(find.text(tr('verify_again')), findsOneWidget);
    await _shot(tester, 'en_07_weekly_check');
    await tester.pumpWidget(const SizedBox());
  });

  for (final lang in ['en', 'zh']) {
    testWidgets('host app: nobody connected, then only the connected person\'s codes ($lang)', (tester) async {
      _size(tester, 1180, 760);
      DeskLang.current.value = lang;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      var connected = false;
      Future<String> fetch(String path) async {
        final f = _hostFeed(now, connected: connected);
        if (path == '/api/status') return jsonEncode(f['status']);
        if (path == '/api/codes') return jsonEncode(f['codes']);
        return jsonEncode({'text': 'Your GitHub launch code is 482913.'});
      }

      await tester.pumpWidget(_app(DeskCodesPage(fetch: fetch, every: const Duration(milliseconds: 500))));
      await _settle(tester);
      expect(find.text(tr('nobody')), findsOneWidget);
      expect(find.text('482913'), findsNothing);
      await _shot(tester, '${lang}_11_host_nobody_connected');
      connected = true;
      await _settle(tester, 1200);
      expect(find.text(tr('is_connected', {'name': 'Ana Li'})), findsOneWidget);
      expect(find.text('482 913'), findsOneWidget);
      expect(find.text('615 087'), findsOneWidget, reason: 'the shared address assigned to her');
      await _shot(tester, '${lang}_12_host_connected');
      connected = false;
      await _settle(tester, 1200);
      expect(find.text('482 913'), findsNothing, reason: 'gone when the session ends');
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('narrow windows lay out without overflow (sign-up, Macs, host)', (tester) async {
    _size(tester, 720, 900);
    final fake = _FakeUser();
    DeskApi.roleForTest = 'operator';
    DeskApi.fake = fake.call;
    await tester.pumpWidget(_app(const DeskHomePage()));
    await _settle(tester);
    expect(find.text(tr('create')), findsOneWidget);
    await _shot(tester, 'en_08_signup_narrow');
    await tester.pumpWidget(const SizedBox());
    fake.state = 'trusted';
    await tester.pumpWidget(_app(const DeskHomePage(key: ValueKey('home'))));
    await _settle(tester);
    expect(find.text('mac-01'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    Future<String> fetch(String path) async {
      final f = _hostFeed(now, connected: true);
      return jsonEncode(path == '/api/status' ? f['status'] : f['codes']);
    }
    await tester.pumpWidget(_app(DeskCodesPage(fetch: fetch, every: const Duration(hours: 1))));
    await _settle(tester);
    expect(find.text('482 913'), findsOneWidget);
    await _shot(tester, 'en_13_host_narrow');
    await tester.pumpWidget(const SizedBox());
  });
}
