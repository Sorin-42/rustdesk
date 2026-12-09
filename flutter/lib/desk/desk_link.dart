// How the user app's session reached the Mac: direct on the same network, direct P2P, or through
// the relay server (and why P2P didn't work), plus the round trip measured during the session.
// Shown in the session tab's tooltip. Never an address.
import 'package:get/get.dart';

import 'desk_api.dart';
import 'desk_ui.dart';

class DeskLink {
  static final RxMap<String, Map<String, dynamic>> routes = <String, Map<String, dynamic>>{}.obs;
  static final RxMap<String, int> delays = <String, int>{}.obs;

  /// After the connection is set up (the Rust side recorded its route).
  static Future<void> refresh(String peer) async {
    if (!DeskApi.isOperator || peer.isEmpty) return;
    try {
      final r = await DeskApi.call('route', {'peer': peer});
      if ((r['route'] ?? '').toString().isNotEmpty) routes[peer] = r.data;
    } catch (_) {}
  }

  /// The in-session round trip (the quality monitor's "delay", in ms), about every second.
  static void delay(String peer, String? ms) {
    final v = int.tryParse((ms ?? '').replaceAll(RegExp(r'[^0-9]'), ''));
    if (peer.isEmpty || v == null || v <= 0) return;
    if (delays[peer] != v) delays[peer] = v;
  }

  static String text(String peer) {
    final r = routes[peer];
    if (r == null) return '';
    return deskLinkText((r['route'] ?? '').toString(), delays[peer], why: (r['why'] ?? '').toString());
  }

  static void forget(String peer) {
    routes.remove(peer);
    delays.remove(peer);
  }
}
