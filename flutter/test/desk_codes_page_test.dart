// Desk Gateway: the host app's screen, against a fake desk-agent feed (/api/status, /api/codes, /api/m/<id>).
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/desk/desk_codes_page.dart';
import 'package:flutter_hbb/desk/desk_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = 1796500000;
  final person = {'operator': 'op_ana', 'name': 'Ana Li', 'username': 'ana', 'address': 'ana@example.com', 'since': now - 600};
  Map<String, dynamic> status(bool on) => {'name': 'mac-01', 'registered': true, 'server_ok': true, 'screen_ok': false, 'mode': 'shared', 'connected': on ? [person] : []};
  Map<String, dynamic> codes(bool on) => {
        'days': 7,
        'now': now,
        'connected': on ? [person] : [],
        'identities': on
            ? [
                {
                  'address': 'ana@example.com', 'name': 'Ana Li', 'shared': false,
                  'messages': [
                    {'id': 'm_2', 'from': 'no-reply@vendor.example', 'subject': 'Your code', 'received_at': now - 120, 'code': '246810', 'code_confidence': 'high', 'verified': true},
                    {'id': 'm_1', 'from': 'no-reply@vendor.example', 'subject': 'Old code', 'received_at': now - 7200, 'code': '111111', 'code_confidence': 'high', 'verified': true},
                  ]
                },
                {
                  'address': 'team@example.com', 'name': 'Team', 'shared': true,
                  'messages': [
                    {'id': 'm_3', 'from': 'x@spoof.example', 'subject': 'Login', 'received_at': now - 30, 'code': '4821', 'code_confidence': 'low', 'verified': false},
                  ]
                },
              ]
            : [],
      };

  setUp(() => DeskLang.current.value = 'en');

  testWidgets('the connected person: banner, newest code big, older below, shared card, full email', (tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final asked = <String>[];
    Future<String> fetch(String path) async {
      asked.add(path);
      if (path == '/api/status') return jsonEncode(status(true));
      if (path == '/api/codes') return jsonEncode(codes(true));
      return jsonEncode({'text': 'Your verification code is 111111'});
    }

    await tester.pumpWidget(MaterialApp(home: DeskCodesPage(fetch: fetch, every: const Duration(hours: 1))));
    await tester.pump();
    expect(find.text('Ana Li is connected'), findsOneWidget);
    expect(find.text('246 810'), findsOneWidget);
    expect(find.text('111 111'), findsOneWidget);
    expect(find.text('4821'), findsOneWidget);
    expect(find.text('Shared'), findsNWidgets(2), reason: 'the shared card and the Mac mode');
    expect(find.textContaining('not verified'), findsOneWidget);
    expect(find.text('Not allowed'), findsOneWidget, reason: 'screen recording in the This Mac panel');
    await tester.tap(find.text('Old code'));
    await tester.pumpAndSettle();
    expect(asked, contains('/api/m/m_1'));
    expect(find.text('Your verification code is 111111'), findsOneWidget);
  });

  testWidgets('nobody connected: the Mac status only, no codes', (tester) async {
    Future<String> fetch(String path) async => jsonEncode(path == '/api/status' ? status(false) : codes(false));
    await tester.pumpWidget(MaterialApp(home: DeskCodesPage(fetch: fetch, every: const Duration(hours: 1))));
    await tester.pump();
    expect(find.text(tr('nobody')), findsOneWidget);
    expect(find.text('246 810'), findsNothing);
    expect(find.text('mac-01'), findsWidgets);
  });

  testWidgets('says so when the agent is not answering', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: DeskCodesPage(fetch: (_) async => throw 'connection refused', every: const Duration(hours: 1))));
    await tester.pump();
    expect(find.textContaining(tr('agent_down')), findsWidgets);
  });
}
