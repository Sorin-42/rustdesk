// Desk Gateway: thin wrapper over the `desk_call` FFI (src/desk/operator.rs `call_json`).
//
// Every call runs in Rust (signed requests, K1-verified answers, device key) and returns JSON.
// Errors come back as {"ok": false, "error": "...", "user_message": "..."}.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'desk_host_setup.dart';

/// An invite link: `entrodesk://join?c=ABCD-EFGH&k=kid:b64` (the
/// scheme is the app's name in lower case), or the same as an https link with a `/join` path.
class DeskInviteLink {
  final String server;
  final String code;
  final String key;
  DeskInviteLink(this.server, this.code, [this.key = '']);

  /// entrodesk://join?c=CODE&k=K1 (app link), https://<portal>/desk/join#c=CODE&k=K1[&r=…] (web sign-up
  /// link), or the older entrodesk://join?server=…&code=…[&key=…]. The server address is not in new links:
  /// the admin tells people; a key from a link only works with the server it belongs to (K1 check).
  static DeskInviteLink? parse(String text) {
    final t = text.trim();
    if (!t.contains('://')) return null;
    final uri = Uri.tryParse(t);
    if (uri == null) return null;
    final isJoin = uri.host == 'join' || uri.path.endsWith('/join') || uri.path == 'join';
    if (!isJoin) return null;
    final p = <String, String>{};
    try {
      p.addAll(uri.queryParameters);
      if (uri.fragment.contains('=')) p.addAll(Uri.splitQueryString(uri.fragment));
    } catch (_) {
      return null;
    }
    final code = (p['c'] ?? p['code'] ?? '').trim();
    if (code.isEmpty) return null;
    return DeskInviteLink((p['server'] ?? '').trim(), code, (p['k'] ?? p['key'] ?? '').trim());
  }
}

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

  /// Set when the app is opened from an invite link (common.dart handleUriLink); the sign-up
  /// screen fills in the server and invite code from it.
  static final ValueNotifier<DeskInviteLink?> inviteLink = ValueNotifier(null);

  /// For handleUriLink: true when [uri] was an invite link (consumed here).
  static bool handleLink(Uri uri) {
    if (isHost) {
      // entrodesk-host://enroll?c=… (the admin site's "Open in EntroDesk Host"): the setup screen
      final l = DeskHostLink.parse(uri.toString());
      if (l == null) return false;
      DeskHostLink.opened.value = l;
      return true;
    }
    if (!isOperator) return false;
    final link = DeskInviteLink.parse(uri.toString());
    if (link == null) return false;
    inviteLink.value = link;
    return true;
  }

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

  /// Tests only: answer the app's calls without the Rust side (screens are rendered against this).
  @visibleForTesting
  static Future<Map<String, dynamic>> Function(String method, Map<String, dynamic> args)? fake;
  @visibleForTesting
  static set roleForTest(String r) => _role = r;

  static Future<DeskResult> call(String method,
      [Map<String, dynamic> args = const {}]) async {
    if (fake != null) return DeskResult(await fake!(method, args));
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
  /// This device's RustDesk ID (the host setup screen fills it in).
  static Future<String> myId() => bind.mainGetMyId();
  /// The mediator's address (entered here, never built in) and its signed server info.
  static Future<DeskResult> server() => call('server');
  /// [key]: the server's public key (`kid:b64url`), only for builds without one built in.
  static Future<DeskResult> setServer(String url, [String key = '']) =>
      call('set_server', {'url': url, 'key': key});
  static Future<DeskResult> enroll(String invite, String name, [String username = '']) =>
      call('enroll', {'invite': invite, 'name': name, 'username': username});
  /// Sign-up: is [username] free for the person [invite] is for?
  static Future<DeskResult> usernameCheck(String invite, String username) =>
      call('username_check', {'invite': invite, 'username': username});
  /// People enrolled before usernames: choose one, once.
  static Future<DeskResult> setUsername(String username) =>
      call('set_username', {'username': username});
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
  final String status; // ready | busy | offline | enrolling (anything else: shown as not available)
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
