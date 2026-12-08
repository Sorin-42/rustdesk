// Desk Gateway: thin wrapper over the `desk_call` FFI (src/desk/operator.rs `call_json`).
//
// Every call runs in Rust (signed requests, K1-verified answers, device key) and returns JSON.
// Errors come back as {"ok": false, "error": "...", "user_message": "..."}.

import 'dart:convert';

import 'package:flutter_hbb/models/platform_model.dart';

class DeskResult {
  final Map<String, dynamic> data;
  DeskResult(this.data);

  bool get ok => data['ok'] == true;
  String get error => (data['error'] ?? '').toString();
  String get message =>
      (data['user_message'] ?? data['message'] ?? data['error'] ?? '').toString();
  dynamic operator [](String k) => data[k];
}

class DeskApi {
  static String? _role;

  /// "operator", "host" or "" for a stock build.
  static String get role {
    try {
      return _role ??= bind.deskRole();
    } catch (_) {
      return _role = '';
    }
  }

  static bool get isOperator => role == 'operator';
  static bool get isHost => role == 'host';

  static Future<DeskResult> call(String method,
      [Map<String, dynamic> args = const {}]) async {
    try {
      final raw = await bind.deskCall(method: method, args: jsonEncode(args));
      final v = jsonDecode(raw);
      if (v is Map<String, dynamic>) return DeskResult(v);
      return DeskResult({'ok': false, 'error': 'bad_answer'});
    } catch (e) {
      return DeskResult({'ok': false, 'error': 'ffi', 'user_message': '$e'});
    }
  }

  static Future<DeskResult> status() => call('status');
  /// The mediator's address (entered here, never built in) and its signed server info.
  static Future<DeskResult> server() => call('server');
  /// [key]: the server's public key (`kid:b64url`), only for builds without one built in.
  static Future<DeskResult> setServer(String url, [String key = '']) =>
      call('set_server', {'url': url, 'key': key});
  static Future<DeskResult> enroll(String invite, String name) =>
      call('enroll', {'invite': invite, 'name': name});
  static Future<DeskResult> enrollStatus() => call('enroll_status');
  static Future<DeskResult> verifyStart() => call('verify_start');
  static Future<DeskResult> verifyFinish(String code) =>
      call('verify_finish', {'code': code});
  static Future<DeskResult> session() => call('session');
  static Future<DeskResult> hosts() => call('hosts');
  static Future<DeskResult> notify(String hostId) =>
      call('notify', {'host_id': hostId});
  static Future<DeskResult> signout() => call('signout');
  static Future<DeskResult> resetLocal() => call('reset_local');
}

/// One Mac as the mediator lists it (GET /v1/hosts).
class DeskHost {
  final String hostId;
  final String name;
  final String rustdeskId;
  final String mode; // shared | dedicated
  final bool mine;
  final String status; // ready | busy | offline | getting_ready | needs_wipe | enrolling
  final String? busyBy;
  final bool busyIsMe;
  final bool canView;

  DeskHost.fromJson(Map<String, dynamic> j)
      : hostId = (j['host_id'] ?? '').toString(),
        name = (j['name'] ?? '').toString(),
        rustdeskId = (j['rustdesk_id'] ?? '').toString(),
        mode = (j['mode'] ?? 'shared').toString(),
        mine = j['mine'] == true,
        status = (j['status'] ?? 'offline').toString(),
        busyBy = j['busy_by']?.toString(),
        busyIsMe = j['busy_is_me'] == true,
        canView = j['can_view'] == true;

  bool get ready => status == 'ready';
  bool get busy => status == 'busy';
}
