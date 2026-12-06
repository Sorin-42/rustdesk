// Desk Gateway: the host app's vendor codes page, against a fake desk-agent feed.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/desk/desk_codes_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = 1796500000;
  final feed = {
    'days': 7,
    'now': now,
    'identities': [
      {
        'address': 'shop@desk.example.com',
        'name': 'Ana Li / 李安娜',
        'messages': [
          {'id': 'm_2', 'from': 'no-reply@vendor.example', 'subject': 'Your code', 'received_at': now - 120, 'code': '246810', 'code_confidence': 'high', 'verified': true},
          {'id': 'm_1', 'from': 'no-reply@vendor.example', 'subject': 'Old code', 'received_at': now - 7200, 'code': '111111', 'code_confidence': 'high', 'verified': true},
        ]
      },
      {
        'address': 'lab@desk.example.com',
        'name': '',
        'messages': [
          {'id': 'm_3', 'from': 'x@spoof.example', 'subject': 'Login', 'received_at': now - 30, 'code': '4821', 'code_confidence': 'low', 'verified': false},
        ]
      },
    ]
  };

  testWidgets('shows each identity with its latest code, name and address', (tester) async {
    final asked = <String>[];
    Future<String> fetch(String path) async {
      asked.add(path);
      if (path == '/api/codes') return jsonEncode(feed);
      return jsonEncode({'text': 'Your verification code is 246810'});
    }

    await tester.pumpWidget(MaterialApp(home: DeskCodesPage(fetch: fetch, every: const Duration(hours: 1))));
    await tester.pump();
    expect(find.text('Ana Li / 李安娜'), findsOneWidget);
    expect(find.text('shop@desk.example.com'), findsOneWidget);
    expect(find.text('246810'), findsOneWidget);
    expect(find.text('111111'), findsNothing, reason: 'older messages are folded away');
    expect(find.text('4821'), findsOneWidget);
    expect(find.textContaining('sender not verified'), findsOneWidget);
    expect(find.textContaining('2 min ago'), findsOneWidget);

    await tester.tap(find.textContaining('2 message(s)'));
    await tester.pumpAndSettle();
    expect(find.text('111111'), findsOneWidget);
    await tester.tap(find.text('Old code'));
    await tester.pumpAndSettle();
    expect(asked, contains('/api/m/m_1'));
    expect(find.text('Your verification code is 246810'), findsOneWidget);
  });

  testWidgets('says so when the agent is not answering', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: DeskCodesPage(fetch: (_) async => throw 'refused', every: const Duration(hours: 1))));
    await tester.pump();
    expect(find.textContaining('isn\'t answering'), findsOneWidget);
  });
}
