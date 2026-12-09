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
  int checks = 0;
  bool newer = false;
  final calls = <String>[];
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  Future<Map<String, dynamic>> call(String m, Map<String, dynamic> a) async {
    calls.add(m);
    switch (m) {
      case 'status':
        return {
          'ok': true, 'state': state, 'k1_built_in': false, 'device_name': "Ana's MacBook Pro", 'mail_domain': 'entrox.dev',
          'trusted_until': state == 'untrusted' || state == 'pending' ? 0 : now + 6 * 86400, 'version': '1.5.3',
          'source_url': 'https://github.com/rustdesk/rustdesk',
        };
      case 'update_status':
      case 'update_check':
        if (m == 'update_check') checks++;
        final found = newer && checks > 0;
        return {
          'ok': true, 'enabled': true, 'version': '1.5.3', 'build': 202612082031, 'checking': false, 'downloading': false,
          'last_check': checks, 'error': '', 'ready': found, 'ready_version': found ? '1.5.3' : null, 'ready_build': found ? 202612090900 : null,
          'available': found ? {'version': '1.5.3', 'build': 202612090900} : null,
        };
      case 'set_server':
        return {'ok': true, 'server': {'mail_domain': 'entrox.dev'}};
      case 'username_check':
        expect(a['username'], '', reason: 'the app only asks what an admin allocated');
        return {'ok': true, 'domain': 'entrox.dev', 'current': named ? 'ana' : null, 'current_address': named ? 'ana@entrox.dev' : null};
      case 'enroll':
        expect(a['name'], "Ana's MacBook Pro", reason: 'the computer name from the form');
        expect(a['username'], '', reason: 'no username step: the admin allocates the vendor email');
        state = 'untrusted';
        return {'ok': true, 'status': 'approved', 'username': named ? 'ana' : null, 'address': named ? 'ana@entrox.dev' : null};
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
        'name': 'mac-02', 'host_id': 'host_mac02', 'registered': true, 'server_ok': true, 'mode': 'shared',
        'state': connected ? 'busy' : 'ready', 'version': '0.1.0', 'now': now,
        'links': connected ? [{'route': 'relay', 'delay_ms': 48, 'started': now - 25 * 60}] : [],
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
      await _settle(tester);
      expect(find.widgetWithText(TextField, 'zhilin'), findsNothing, reason: 'no username step');
      expect(find.text('ana@entrox.dev'), findsOneWidget, reason: 'the vendor email the admin allocated, read-only');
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
      expect(find.text('ana@entrox.dev'), findsWidgets);
      await _shot(tester, '${lang}_05_settings');
      expect(fake.calls, containsAllInOrder(['set_server', 'username_check', 'enroll', 'verify_start', 'verify_finish', 'session', 'hosts']));
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final lang in ['en', 'zh']) {
    testWidgets('user app: no vendor email yet → a note to ask the admin, no username step ($lang)', (tester) async {
      _size(tester, 1180, 860);
      DeskLang.current.value = lang;
      final fake = _FakeUser()
        ..state = 'trusted'
        ..named = false;
      DeskApi.roleForTest = 'operator';
      DeskApi.fake = fake.call;
      await tester.pumpWidget(_app(const DeskHomePage()));
      await _settle(tester);
      expect(find.text('mac-01'), findsOneWidget, reason: 'straight to the Macs, nothing to choose');
      expect(find.text(tr('no_vendor_email')), findsOneWidget);
      await _shot(tester, '${lang}_06_no_vendor_email');
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final lang in ['en', 'zh']) {
    testWidgets('user app: Settings → Check for updates says what it found ($lang)', (tester) async {
      _size(tester, 1180, 860);
      DeskLang.current.value = lang;
      final fake = _FakeUser()..state = 'trusted';
      DeskApi.roleForTest = 'operator';
      DeskApi.fake = fake.call;
      await tester.pumpWidget(_app(const DeskHomePage()));
      await _settle(tester);
      await tester.tap(find.text(tr('settings')).first);
      await _settle(tester);
      expect(find.textContaining('202612082031'), findsOneWidget, reason: 'the build this is');
      final check = lang == 'zh' ? '检查更新' : 'Check for updates';
      await tester.tap(find.text(check));
      await _settle(tester);
      expect(fake.calls, contains('update_check'));
      expect(find.text(lang == 'zh' ? '已是最新版本。' : 'Up to date.'), findsOneWidget);
      await _shot(tester, '${lang}_09_check_updates');
      // a newer build on the feed: found, then "Restart to update" right there
      fake.newer = true;
      await tester.tap(find.text(check));
      await _settle(tester);
      expect(find.text(lang == 'zh' ? '新版本 202612090900 已准备好。' : 'Build 202612090900 is ready.'), findsOneWidget);
      expect(find.text(lang == 'zh' ? '重启并更新' : 'Restart to update'), findsWidgets);
      await _shot(tester, '${lang}_10_update_ready');
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('user app: the weekly code check', (tester) async {
    _size(tester, 1180, 860);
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
    testWidgets('user app: no waiting screen; an admin-approval server shows a note; cancel goes back ($lang)', (tester) async {
      _size(tester, 1180, 860);
      DeskLang.current.value = lang;
      var approved = false;
      final fake = _FakeUser()..state = 'pending';
      DeskApi.roleForTest = 'operator';
      DeskApi.fake = (m, a) async {
        if (m == 'enroll_status') return {'ok': true, 'status': approved ? 'approved' : 'pending'};
        if (m == 'verify_start' && !approved) return {'ok': false, 'status': 403, 'error': 'not_approved'};
        if (m == 'verify_start') fake.state = 'untrusted';
        if (m == 'reset_local') fake.state = 'unenrolled';
        return fake.call(m, a);
      };
      await tester.pumpWidget(_app(const DeskHomePage()));
      await _settle(tester);
      expect(find.text('Waiting for approval'), findsNothing);
      expect(find.text(tr('verify_title')), findsOneWidget, reason: 'the code step, not a waiting screen');
      expect(find.text(tr('cancel_signup')), findsOneWidget);
      await tester.tap(find.text(tr('verify_continue')));
      await _settle(tester);
      expect(find.text(tr('needs_admin')), findsOneWidget);
      await _shot(tester, '${lang}_21_code_step_server_needs_admin');
      // the admin approves: the 10 s check sends the code by itself
      approved = true;
      await tester.pump(const Duration(seconds: 11));
      await _settle(tester);
      expect(find.text(tr('code_title')), findsOneWidget);
      expect(find.text(tr('needs_admin')), findsNothing);
      expect(find.text(tr('cancel_signup')), findsOneWidget, reason: 'cancel on the code box too');
      await _shot(tester, '${lang}_22_code_box_with_cancel');
      await tester.tap(find.text(tr('cancel_signup')));
      await _settle(tester);
      expect(find.text(tr('cancel_signup_title')), findsOneWidget);
      await _shot(tester, '${lang}_23_cancel_confirm');
      await tester.tap(find.text(tr('cancel_signup')).last);
      await _settle(tester);
      expect(find.text(tr('create')), findsOneWidget, reason: 'back on the sign-up form');
      expect(DeskApi.fake, isNotNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('user app: a deleted sign-up goes back to the sign-up form with a note', (tester) async {
    _size(tester, 1180, 860);
    final fake = _FakeUser()..state = 'pending';
    final calls = <String>[];
    DeskApi.roleForTest = 'operator';
    DeskApi.fake = (m, a) async {
      calls.add(m);
      if (m == 'enroll_status') {
        fake.state = 'unenrolled'; // the Rust side forgets the sign-up on unknown_device
        return {'ok': false, 'status': 401, 'error': 'unknown_device', 'user_message': 'gone'};
      }
      return fake.call(m, a);
    };
    await tester.pumpWidget(_app(const DeskHomePage()));
    await _settle(tester);
    await tester.pump(const Duration(seconds: 11));
    await _settle(tester);
    expect(find.text(tr('create')), findsOneWidget);
    expect(find.text(tr('signup_gone')), findsOneWidget);
    expect(calls, contains('reset_local'));
    await _shot(tester, 'en_24_signup_gone');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('user app: a new sign-up link while a sign-up is unfinished starts over with it', (tester) async {
    _size(tester, 1180, 860);
    final fake = _FakeUser()..state = 'untrusted';
    DeskApi.roleForTest = 'operator';
    DeskApi.fake = (m, a) async {
      if (m == 'reset_local') fake.state = 'unenrolled';
      return fake.call(m, a);
    };
    await tester.pumpWidget(_app(const DeskHomePage()));
    await _settle(tester);
    expect(find.text(tr('verify_title')), findsOneWidget);
    final link = 'https://info.entrox.com.cn/desk/join#c=KWA9-979H&k=med-2026-12%3ANMqkbhqYLhew2ZDDAp5Xhr0tktcojg4SR8_94E9NeS0&r=abc';
    // The link alone wipes nothing: the person is asked, and "Cancel" keeps the sign-up.
    DeskApi.inviteLink.value = DeskInviteLink.parse(link)!;
    await _settle(tester);
    expect(find.text(tr('cancel_signup_title')), findsOneWidget);
    expect(fake.calls, isNot(contains('reset_local')));
    await tester.tap(find.text(tr('cancel')).last);
    await _settle(tester);
    expect(find.text(tr('verify_title')), findsOneWidget);
    expect(fake.calls, isNot(contains('reset_local')));
    // Confirmed: starts over with the link's values, and contacts no server until asked.
    DeskApi.inviteLink.value = DeskInviteLink.parse(link)!;
    await _settle(tester);
    await tester.tap(find.text(tr('cancel_signup')).last);
    await _settle(tester);
    expect(find.text(tr('create')), findsOneWidget);
    expect(find.text(tr('key_from_link')), findsOneWidget);
    expect(fake.calls, contains('reset_local'));
    expect(fake.calls, isNot(contains('set_server')));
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
      expect(find.text('${tr('link_relay')} · 48 ms'), findsOneWidget, reason: 'route and the measured round trip');
      expect(find.text('482 913'), findsOneWidget);
      expect(find.text('615 087'), findsOneWidget, reason: 'the shared address assigned to her');
      await _shot(tester, '${lang}_12_host_connected');
      connected = false;
      await _settle(tester, 1200);
      expect(find.text('482 913'), findsNothing, reason: 'gone when the session ends');
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final lang in ['en', 'zh']) {
    testWidgets('host app: This Mac → Check for updates asks the agent and says what it found ($lang)', (tester) async {
      _size(tester, 1180, 760);
      DeskLang.current.value = lang;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      var checked = 0;
      final posts = <String>[];
      Future<String> fetch(String path) async {
        final f = _hostFeed(now, connected: false);
        if (path == '/api/status') {
          return jsonEncode({...f['status'] as Map, 'version': '0.1.3',
              'update': {'checking': false, 'requested': false, 'checked_at': checked, 'outcome': checked > 0 ? 'up_to_date' : '', 'message': 'up to date (0.1.3)'}});
        }
        return jsonEncode(f['codes']);
      }
      Future<String> post(String path) async {
        posts.add(path);
        checked = now; // the agent's next tick
        return jsonEncode({'ok': true, 'update': {'checking': false, 'requested': true, 'checked_at': 0, 'outcome': '', 'message': ''}});
      }

      await tester.pumpWidget(_app(DeskCodesPage(fetch: fetch, post: post, every: const Duration(milliseconds: 300))));
      await _settle(tester);
      expect(find.text('0.1.3'), findsOneWidget, reason: 'Host version on the This Mac panel');
      await tester.tap(find.text(tr('check_updates')));
      await _settle(tester, 900);
      expect(posts, ['/api/update-check']);
      expect(find.text(tr('upd_up_to_date')), findsOneWidget);
      await _shot(tester, '${lang}_14_host_check_updates');
      await tester.pumpWidget(const SizedBox());
      // an agent from before 0.1.3 doesn't know the request
      await tester.pumpWidget(_app(DeskCodesPage(
          key: const ValueKey('old'), fetch: fetch, post: (_) async => throw 'HTTP 404', every: const Duration(hours: 1))));
      await _settle(tester);
      await tester.tap(find.text(tr('check_updates')));
      await _settle(tester);
      expect(find.text(tr('upd_agent_old')), findsOneWidget);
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

  test('the connection route is named, with a delay only once measured', () {
    expect(deskLinkText('lan', null), tr('link_lan'));
    expect(deskLinkText('p2p', 12), '${tr('link_p2p')} · 12 ms');
    expect(deskLinkText('relay', null, why: 'strict_nat'), '${tr('link_relay')} · ${tr('link_why_strict_nat')}');
    expect(deskLinkText('', 30), '');
  });
}
