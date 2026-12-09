// Desk Gateway: the EntroDesk look (colours, buttons, fields, logo) and the EN / 中文 switch shared by
// the user app and the host app. One language at a time; the choice is kept in the local options
// (`desk-lang`), default: the system language.

import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/platform_model.dart';

class DeskColors {
  static const paper = Color(0xFFEDEAE3);
  static const paperLight = Color(0xFFF6F4EF);
  static const ink = Color(0xFF161514);
  static const ink2 = Color(0xFF2A2826);
  static const orange = Color(0xFFFF5A1F);
  static const orangeSoft = Color(0xFFFF7A45);
  static const orangeTint = Color(0xFFFFE8DD);
  static const orangeLine = Color(0xFFF3C9B5);
  static const border = Color(0xFFE2DED5);
  static const field = Color(0xFFC9C4B9);
  static const muted = Color(0xFF5E5A53);
  static const mutedDark = Color(0xFFBDB8AD);
  static const chip = Color(0xFFF1EEE7);
  static const green = Color(0xFF1F9D55);
  static const greenText = Color(0xFF1F7A3D);
  static const greenBright = Color(0xFF3FCF7A);
  static const amber = Color(0xFFD97706);
  static const amberText = Color(0xFF8A4B06);
  static const red = Color(0xFFB42318);
}

const deskMono = 'monospace';
const deskMonoStyle = TextStyle(fontFamily: deskMono, fontSize: 12, letterSpacing: 0.3);

/// The app's own name (DESK_APP_NAME at build time, e.g. EntroDesk).
String get deskAppName {
  try {
    return bind.mainGetAppNameSync();
  } catch (_) {
    return 'EntroDesk';
  }
}

// ------------------------------------------------------------------ language

class DeskLang {
  static const _key = 'desk-lang';
  static final ValueNotifier<String> current = ValueNotifier(_initial());

  static String _initial() {
    try {
      final saved = bind.mainGetLocalOption(key: _key);
      if (saved == 'en' || saved == 'zh') return saved;
    } catch (_) {}
    try {
      return Platform.localeName.toLowerCase().startsWith('zh') ? 'zh' : 'en';
    } catch (_) {
      return 'en';
    }
  }

  static bool get zh => current.value == 'zh';

  static void set(String lang) {
    current.value = lang;
    try {
      bind.mainSetLocalOption(key: _key, value: lang);
    } catch (_) {}
  }
}

/// `tr('key')`, or with values: `tr('key', {'name': 'mac-01'})` replaces `{name}`.
String tr(String key, [Map<String, Object?> args = const {}]) {
  final t = (DeskLang.zh ? _zh[key] : null) ?? _en[key] ?? key;
  var s = t.replaceAll('{app}', deskAppName);
  args.forEach((k, v) => s = s.replaceAll('{$k}', '${v ?? ''}'));
  return s;
}

const Map<String, String> _en = {
  // host setup (desk_host_setup.dart)
  'mode_unassigned': 'Not set up yet — your admin will assign this Mac',
  'unassigned_short': 'Not assigned',
  'setup_title': 'Set up this Mac',
  'setup_sub': 'Enter the Mac code from your admin site (or paste the setup link). Your admin chooses who uses this Mac.',
  'setup_from_link': 'Filled in from your setup link. Check the server address, then register.',
  'from_admin': 'From your admin',
  'mac_code': 'Mac code',
  'mac_code_help': 'Paste the code or the whole setup link.',
  'server_help': 'The address your admin gave you.',
  'server_key': 'Server key',
  'key_from_setup_link': 'From your setup link',
  'mac_name': 'Mac name',
  'mac_name_help': 'From this computer\'s name; lowercase letters, digits and dashes. If your admin already named this Mac, that name is used.',
  'rid': 'RustDesk ID',
  'rid_note': 'This Mac\'s ID, filled in automatically.',
  'rid_missing': 'Not available yet. Wait a few seconds; the app is still starting.',
  'ops_user': 'Desktop account',
  'ops_user_help': 'The macOS account people work in (you, by default).',
  'register': 'Register this Mac',
  'admin_prompt_note': 'macOS asks for an administrator password.',
  'no_agent': 'The Desk agent isn\'t installed on this Mac. Install the EntroDesk Host package first, then open this app again.',
  'check_again': 'Check again',
  'restart_sub': 'This Mac is registered{name}, but its agent isn\'t answering. Restart it (macOS asks for an administrator password).',
  'restart_agent': 'Restart agent',
  'setup_again': 'Set up again',
  'restart_failed': 'Could not restart the agent:',
  'port_taken': 'Another program on this Mac is using port {port}, which the Desk agent needs for this screen. Quit that program (or restart the Mac); the agent tries the port again every 10 seconds.',
  'mac_signout': 'Sign out this Mac',
  'mac_signout_q': 'Sign out this Mac{name}?',
  'mac_signout_body': 'The server stops using this Mac and anyone connected is disconnected. Its registration is set aside on this Mac, and the setup screen shows again so it can be registered with a new Mac code. macOS asks for an administrator password.',
  'mac_signout_failed': 'Could not sign out:',
  'mac_signout_unreachable': 'The server couldn\'t be reached, so nothing changed:',
  'mac_signout_local': 'Sign out on this Mac only',
  'restart_no_answer': 'The agent hasn\'t answered yet. It may need a few more seconds; the log is /Library/Logs/Desk/agent.log.',
  'done_title': 'Registered',
  'done_sub': 'This Mac is now {name}.',
  'mode_dedicated_to': 'Dedicated · {who}',
  'mode_shared_long': 'Shared (everyone your admin chose)',
  'continue': 'Continue',
  'err_cancelled': 'Cancelled. Nothing was changed.',
  'err_bad_code': 'That code didn\'t work: it is mistyped, already used or expired. Ask your admin for a new one.',
  'err_name_needed': 'The server needs this Mac\'s name as your admin entered it.',
  'err_name_taken': 'Another Mac already has that name.',
  'err_dup_rid': 'Another Mac is registered with this RustDesk ID (a cloned Mac?).',
  'err_dup_key': 'This Mac\'s key belongs to another Mac (a cloned Mac?).',
  'err_server': 'Check the server address.',
  'err_no_agent': 'The Desk agent isn\'t installed. Install the EntroDesk Host package first.',
  'err_key': 'The server didn\'t prove who it is (wrong server address or key).',
  'err_unreachable': 'Could not reach the server. Check the address and this Mac\'s network.',
  'err_other': 'Registration failed.',
  'err_code_format': 'Enter the Mac code from your admin site.',
  'err_name_format': 'Mac name: lowercase letters, digits and dashes (e.g. mac-03).',
  'err_no_rid': 'The RustDesk ID isn\'t available yet. Wait a few seconds and try again.',
  'err_ops_user': 'Enter the macOS account name (short name).',
  // sign-up
  'hero': 'Your Mac in the cloud',
  'credit': 'Based on RustDesk · AGPL-3.0 · thank you, RustDesk',
  'source': 'Source',
  'join': 'Join {app}',
  'join_sub': 'Opened from an invite link? Everything below is already filled in.',
  'server': 'Server address',
  'server_hint': 'desk.example.com',
  'server_from_admin': 'Your admin gives you this address.',
  'key': 'Server public key',
  'key_hint': 'med-2026-12:AbC…',
  'key_help': 'From the person who invited you (k1.pub)',
  'invite': 'Invite code',
  'invite_hint': 'ABCD-EFGH, or paste your sign-up link',
  'username': 'Choose a username',
  'username_note': 'Codes sent to this address show on the Mac you use:',
  'avail': '✓ available',
  'taken': '✗ taken',
  'checking': 'checking…',
  'bad_username': 'letters, digits, . _ - (3-32)',
  'create': 'Create my account',
  'link_filled': 'Filled in from your invite link.',
  // choose username (existing people)
  'choose_title': 'Choose your username',
  'choose_sub': 'Pick it once: it becomes your address for verification codes. It can\'t be changed later.',
  'choose_save': 'Save username',
  'later': 'Later',
  // pending / verify / revoked / error
  'needs_admin': 'This server still needs an admin to approve sign-ups. Send the code once it\'s approved; this page checks by itself.',
  'cancel_signup': 'Cancel sign-up / start over',
  'cancel_signup_title': 'Cancel this sign-up?',
  'cancel_signup_sub': 'This computer forgets the sign-up and goes back to the sign-up form. You\'ll need an invite (or sign-up link) again.',
  'signup_gone': 'This sign-up no longer exists on the server (it was removed or declined). Sign up again with a new invite.',
  'copy': 'Copy',
  'copied': 'Copied',
  'verify_title': 'Verify this computer',
  'verify_again': 'Verify again',
  'verify_sub': 'We\'ll email you a one-time code.',
  'verify_due': 'Your weekly check is due. We\'ll email you a one-time code.',
  'code_title': 'Enter the code we sent',
  'code_sub': 'Check your email: the code works for 5 minutes.',
  'device_name': 'Computer name',
  'device_help': 'How this computer shows up for your admin. You can change it.',
  'key_from_link': 'Key from your invite',
  'edit': 'Edit',
  'verify_continue': 'Continue',
  'send_code': 'Send code',
  'code_sent': 'We sent a 6-digit code to {to}',
  'code': 'Code',
  'verify': 'Verify',
  'resend': 'Send a new code',
  'revoked_title': 'Removed from {app}',
  'revoked_sub': 'This computer can no longer open Macs. Ask the owner for a new invite.',
  'start_over': 'Start over',
  'error_title': 'Can\'t reach {app}',
  'retry': 'Try again',
  // home
  'macs': 'Macs',
  'settings': 'Settings',
  'addr_note': 'Codes to this address show on the Mac you\'re connected to.',
  'no_vendor_email': 'No vendor email yet — ask your admin',
  'vendor_email_admin': 'Set by your admin on the web portal.',
  'your_macs': 'Your Macs',
  'n_available': '{n} available',
  'ready': 'Ready',
  'in_use': 'In use',
  'in_use_by': 'In use by {who}',
  'you_connected': 'You are connected · use Shelf to move files',
  'unavailable': 'Not available',
  'offline': 'Offline',
  'connect': 'Connect',
  'view': 'View',
  'notify': 'Notify me when free',
  'notify_ok': 'We\'ll tell you when {name} is free.',
  'no_macs': 'No Macs yet. Ask the owner to share one.',
  'dedicated': 'DEDICATED',
  'shared': 'SHARED',
  'refresh': 'Refresh',
  'verified_days': 'Verified · {n} days left',
  // settings
  'account': 'Account',
  'name': 'Name',
  'address': 'Vendor email',
  'this_computer': 'This computer',
  'server_addr': 'Server address…',
  'signout': 'Sign out this computer',
  'signout_q': 'Sign out this computer?',
  'signout_body': 'You will need a new invite from the owner to use {app} here again.',
  'cancel': 'Cancel',
  'save': 'Save',
  'server_saved': 'Server: {url}',
  'language': 'Language',
  'about': 'About',
  'version': 'Version {v}',
  'advanced': 'Advanced settings',
  // host
  'host_name': '{app} Host',
  'online': 'Online · registered',
  'not_registered': 'Not registered',
  'server_down': 'Server unreachable',
  'agent_down': 'The Desk agent on this Mac isn\'t answering yet',
  'is_connected': '{name} is connected',
  'link_lan': 'Direct connection (same network)',
  'link_p2p': 'Direct connection (P2P)',
  'link_relay': 'Through the relay server',
  'link_why_strict_nat': 'P2P tried; a router blocks it (strict NAT)',
  'link_why_no_answer': 'P2P tried; no answer in time',
  'link_why_forced': 'relay set in settings',
  'link_why_not_tried': 'P2P not tried',
  'since': 'since {t} · ends when they disconnect',
  'your_codes': 'Your codes',
  'copy_code': 'Copy code',
  'full_email': 'Show full email',
  'close': 'Close',
  'no_codes': 'No codes yet. Mail sent to {addr} shows up here within seconds.',
  'no_codes_plain': 'No codes yet.',
  'not_verified': '⚠ sender not verified (SPF/DKIM)',
  'this_mac': 'This Mac',
  'host_version': 'Host version',
  'check_updates': 'Check for updates',
  'upd_checking': 'Checking…',
  'upd_up_to_date': 'Up to date.',
  'upd_waiting': 'A newer version is ready; it installs once nobody is connected.',
  'upd_installed': 'Updated. The Host restarts in a moment.',
  'upd_off': 'Updates aren\'t set up for this Mac.',
  'upd_error': 'Couldn\'t check for updates:',
  'upd_agent_old': 'This Mac\'s Host is too old to check from here; it updates itself within 6 hours.',
  'mode': 'Mode',
  'mode_shared': 'Shared',
  'mode_dedicated': 'Dedicated',
  'server_conn': 'Server',
  'connected': 'Connected',
  'not_connected': 'Not connected',
  'host_note': 'Only the connected person\'s codes show here. When nobody is connected this screen shows the Mac\'s status only.',
  'nobody': 'Nobody is connected',
  'nobody_sub': 'Waiting for someone to connect from the {app} app.',
  'just_now': 'just now',
  'min_ago': '{n} min ago',
  'h_ago': '{n} h ago',
  'd_ago': '{n} d ago',
  'open_msg_fail': 'Could not open this message',
};

const Map<String, String> _zh = {
  // host setup (desk_host_setup.dart)
  'mode_unassigned': '尚未设置——管理员稍后会分配这台 Mac',
  'unassigned_short': '未分配',
  'setup_title': '设置这台 Mac',
  'setup_sub': '输入管理后台给出的 Mac 代码（或粘贴设置链接）。这台 Mac 的使用者由管理员设定。',
  'setup_from_link': '已从设置链接填写。确认服务器地址后注册。',
  'from_admin': '来自管理员',
  'mac_code': 'Mac 代码',
  'mac_code_help': '粘贴代码或整个设置链接。',
  'server_help': '管理员给你的地址。',
  'server_key': '服务器公钥',
  'key_from_setup_link': '来自设置链接',
  'mac_name': 'Mac 名称',
  'mac_name_help': '取自这台电脑的名称；小写字母、数字和短横线。如果管理员已经为这台 Mac 命名，则使用管理员的名称。',
  'rid': 'RustDesk ID',
  'rid_note': '这台 Mac 的 ID，自动填写。',
  'rid_missing': '暂时没有。应用仍在启动，请稍等几秒。',
  'ops_user': '桌面账户',
  'ops_user_help': '使用者工作的 macOS 账户（默认是你）。',
  'register': '注册这台 Mac',
  'admin_prompt_note': 'macOS 会要求输入管理员密码。',
  'no_agent': '这台 Mac 还没有安装 Desk 代理。请先安装 EntroDesk Host 安装包，然后重新打开本应用。',
  'check_again': '重新检查',
  'restart_sub': '这台 Mac 已注册{name}，但代理没有响应。请重启它（macOS 会要求输入管理员密码）。',
  'restart_agent': '重启代理',
  'setup_again': '重新设置',
  'restart_failed': '无法重启代理：',
  'port_taken': '本机另一个程序占用了端口 {port}，Desk 代理需要它来显示此界面。请退出该程序（或重启 Mac）；代理每 10 秒会重试一次。',
  'mac_signout': '退出此 Mac',
  'mac_signout_q': '退出此 Mac{name}？',
  'mac_signout_body': '服务器将停止使用这台 Mac，已连接的人会被断开。本机的注册信息会被保留备份，并重新显示设置界面，可用新的 Mac 代码重新注册。macOS 会要求输入管理员密码。',
  'mac_signout_failed': '无法退出：',
  'mac_signout_unreachable': '无法连接服务器，未做任何更改：',
  'mac_signout_local': '仅在本机退出',
  'restart_no_answer': '代理还没有响应，可能还需要几秒。日志：/Library/Logs/Desk/agent.log。',
  'done_title': '已注册',
  'done_sub': '这台 Mac 现在是 {name}。',
  'mode_dedicated_to': '专用 · {who}',
  'mode_shared_long': '共享（管理员选定的所有人）',
  'continue': '继续',
  'err_cancelled': '已取消，没有做任何更改。',
  'err_bad_code': '代码无效：输错、已使用或已过期。请向管理员要一个新的。',
  'err_name_needed': '服务器需要管理员填写的这台 Mac 的名称。',
  'err_name_taken': '已有另一台 Mac 使用这个名称。',
  'err_dup_rid': '已有另一台 Mac 使用这个 RustDesk ID（克隆的 Mac？）。',
  'err_dup_key': '这台 Mac 的密钥属于另一台 Mac（克隆的 Mac？）。',
  'err_server': '请检查服务器地址。',
  'err_no_agent': '没有安装 Desk 代理。请先安装 EntroDesk Host 安装包。',
  'err_key': '服务器无法证明身份（服务器地址或公钥不对）。',
  'err_unreachable': '无法连接服务器。请检查地址和这台 Mac 的网络。',
  'err_other': '注册失败。',
  'err_code_format': '请输入管理后台给出的 Mac 代码。',
  'err_name_format': 'Mac 名称：小写字母、数字和短横线（例如 mac-03）。',
  'err_no_rid': 'RustDesk ID 暂时没有，请稍等几秒再试。',
  'err_ops_user': '请输入 macOS 账户名（短名称）。',
  'hero': '你的云端 Mac',
  'credit': '基于 RustDesk · AGPL-3.0 · 感谢 RustDesk',
  'source': '源代码',
  'join': '加入 {app}',
  'join_sub': '通过邀请链接打开？下面的内容已自动填好。',
  'server': '服务器地址',
  'key': '服务器公钥',
  'key_help': '由邀请你的人提供（k1.pub）',
  'invite': '邀请码',
  'invite_hint': 'ABCD-EFGH，或粘贴注册链接',
  'username': '设置用户名',
  'username_note': '发到这个地址的验证码会显示在你使用的 Mac 上：',
  'avail': '✓ 可用',
  'taken': '✗ 已被占用',
  'checking': '检查中…',
  'bad_username': '字母、数字、. _ -（3-32 位）',
  'create': '创建账号',
  'link_filled': '已根据邀请链接填好。',
  'choose_title': '设置你的用户名',
  'choose_sub': '只需设置一次：它会成为你接收验证码的地址，之后不能修改。',
  'choose_save': '保存用户名',
  'later': '以后再说',
  'needs_admin': '此服务器仍需管理员批准注册。批准后即可发送验证码，此页面会自动检查。',
  'cancel_signup': '取消注册 / 重新开始',
  'cancel_signup_title': '取消此次注册？',
  'cancel_signup_sub': '此电脑将忘记这次注册并返回注册页面，之后需要重新使用邀请码（或注册链接）。',
  'signup_gone': '此注册在服务器上已不存在（已被删除或拒绝），请用新的邀请重新注册。',
  'copy': '复制',
  'copied': '已复制',
  'verify_title': '验证此电脑',
  'verify_again': '请重新验证',
  'verify_sub': '我们会通过邮件发送一次性验证码。',
  'verify_due': '每周需要验证一次，我们会通过邮件发送一次性验证码。',
  'server_from_admin': '服务器地址由管理员提供。',
  'code_title': '输入验证码',
  'code_sub': '请查看邮件，验证码 5 分钟内有效。',
  'device_name': '电脑名称',
  'device_help': '管理员看到的这台电脑的名称，可以修改。',
  'key_from_link': '公钥已从邀请链接获取',
  'edit': '修改',
  'verify_continue': '继续',
  'send_code': '发送验证码',
  'code_sent': '6 位验证码已发送到 {to}',
  'code': '验证码',
  'verify': '验证',
  'resend': '重新发送',
  'revoked_title': '已被移出 {app}',
  'revoked_sub': '此电脑已无法使用，请向管理员索取新的邀请码。',
  'start_over': '重新开始',
  'error_title': '无法连接 {app}',
  'retry': '重试',
  'macs': '电脑',
  'settings': '设置',
  'addr_note': '发到这个地址的验证码会显示在你连接的 Mac 上。',
  'no_vendor_email': '暂未分配供应商邮箱，请联系管理员',
  'vendor_email_admin': '由管理员在网页后台分配。',
  'your_macs': '我的 Mac',
  'n_available': '{n} 台可用',
  'ready': '空闲',
  'in_use': '使用中',
  'in_use_by': '{who} 正在使用',
  'you_connected': '你正在使用 · 用 Shelf 传文件',
  'unavailable': '暂不可用',
  'offline': '离线',
  'connect': '连接',
  'view': '观看',
  'notify': '空闲时通知我',
  'notify_ok': '{name} 空闲时会通知你。',
  'no_macs': '暂无可用的 Mac，请联系管理员。',
  'dedicated': '专属',
  'shared': '共享',
  'refresh': '刷新',
  'verified_days': '已验证 · 剩余 {n} 天',
  'account': '账号',
  'name': '名字',
  'address': '供应商邮箱',
  'this_computer': '本电脑',
  'server_addr': '服务器地址…',
  'signout': '退出此电脑',
  'signout_q': '退出此电脑？',
  'signout_body': '此电脑需要新的邀请码才能再次使用 {app}。',
  'cancel': '取消',
  'save': '保存',
  'server_saved': '服务器：{url}',
  'language': '语言',
  'about': '关于',
  'version': '版本 {v}',
  'advanced': '高级设置',
  'host_name': '{app} Host',
  'online': '在线 · 已注册',
  'not_registered': '未注册',
  'server_down': '无法连接服务器',
  'agent_down': '本机 Desk 代理暂无响应',
  'is_connected': '{name} 正在使用',
  'link_lan': '直连（同一网络）',
  'link_p2p': '直连（P2P）',
  'link_relay': '经中继服务器',
  'link_why_strict_nat': '已尝试 P2P；路由器不允许（严格 NAT）',
  'link_why_no_answer': '已尝试 P2P；未及时响应',
  'link_why_forced': '设置为使用中继',
  'link_why_not_tried': '未尝试 P2P',
  'since': '{t} 开始 · 断开后结束',
  'your_codes': '你的验证码',
  'copy_code': '复制验证码',
  'full_email': '查看完整邮件',
  'close': '关闭',
  'no_codes': '还没有验证码。发到 {addr} 的邮件几秒内会显示在这里。',
  'no_codes_plain': '还没有验证码。',
  'not_verified': '⚠ 发件人未验证（SPF/DKIM）',
  'this_mac': '本机',
  'host_version': 'Host 版本',
  'check_updates': '检查更新',
  'upd_checking': '正在检查…',
  'upd_up_to_date': '已是最新版本。',
  'upd_waiting': '新版本已就绪，无人连接时自动安装。',
  'upd_installed': '已更新，Host 稍后会自动重启。',
  'upd_off': '本机未配置自动更新。',
  'upd_error': '无法检查更新：',
  'upd_agent_old': '本机的 Host 版本过旧，无法在这里检查；它会在 6 小时内自动更新。',
  'mode': '模式',
  'mode_shared': '共享',
  'mode_dedicated': '专属',
  'server_conn': '服务器',
  'connected': '已连接',
  'not_connected': '未连接',
  'host_note': '这里只显示当前连接者的验证码。无人连接时只显示本机状态。',
  'nobody': '当前无人连接',
  'nobody_sub': '等待有人从 {app} 应用连接。',
  'just_now': '刚刚',
  'min_ago': '{n} 分钟前',
  'h_ago': '{n} 小时前',
  'd_ago': '{n} 天前',
  'open_msg_fail': '无法打开此邮件',
};

String deskAgo(int ts, int now) {
  final a = now - ts;
  if (a < 60) return tr('just_now');
  if (a < 3600) return tr('min_ago', {'n': a ~/ 60});
  if (a < 86400) return tr('h_ago', {'n': a ~/ 3600});
  return tr('d_ago', {'n': a ~/ 86400});
}

/// Rebuilds [builder] when the language changes.
class DeskLangScope extends StatelessWidget {
  final WidgetBuilder builder;
  const DeskLangScope({Key? key, required this.builder}) : super(key: key);
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<String>(
      valueListenable: DeskLang.current, builder: (c, _, __) => builder(c));
}

/// EN | 中文, top right of every Desk screen.
class DeskLangSwitch extends StatelessWidget {
  final bool onDark;
  const DeskLangSwitch({Key? key, this.onDark = false}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    Widget seg(String code, String label) {
      final on = DeskLang.current.value == code;
      return Semantics(
        button: true,
        selected: on,
        label: label,
        child: InkWell(
          onTap: () => DeskLang.set(code),
          child: Container(
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            alignment: Alignment.center,
            // on the dark bar the chosen language is the light segment; on paper, the dark one
            color: onDark ? (on ? DeskColors.paper : Colors.transparent) : (on ? DeskColors.ink : Colors.white),
            child: Text(label,
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: onDark ? (on ? DeskColors.ink : DeskColors.mutedDark) : (on ? Colors.white : DeskColors.ink))),
          ),
        ),
      );
    }

    return ValueListenableBuilder<String>(
      valueListenable: DeskLang.current,
      builder: (_, __, ___) => Container(
        decoration: BoxDecoration(
          border: Border.all(color: onDark ? const Color(0xFF4A4743) : DeskColors.field),
          borderRadius: BorderRadius.circular(8),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(7),
          child: Row(mainAxisSize: MainAxisSize.min, children: [seg('en', 'EN'), seg('zh', '中文')]),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------ pieces

class DeskLogo extends StatelessWidget {
  final double size;
  const DeskLogo({Key? key, this.size = 36}) : super(key: key);
  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: DeskColors.orange, borderRadius: BorderRadius.circular(size / 4)),
        child: Icon(Icons.desktop_mac_outlined, size: size * 0.56, color: DeskColors.ink),
      );
}

class DeskButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  final bool busy;
  final bool primary;
  final bool onDark;
  final double height;
  final IconData? icon;
  const DeskButton(this.label,
      {Key? key, this.onPressed, this.busy = false, this.primary = true, this.onDark = false, this.height = 40, this.icon})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    final fg = primary ? DeskColors.ink : (onDark ? DeskColors.paper : DeskColors.ink);
    final child = busy
        ? SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: fg))
        : Row(mainAxisSize: MainAxisSize.min, children: [
            if (icon != null) ...[Icon(icon, size: 16, color: fg), const SizedBox(width: 6)],
            Text(label, style: TextStyle(fontWeight: primary ? FontWeight.w700 : FontWeight.w500, fontSize: 14, color: fg)),
          ]);
    return SizedBox(
      height: height,
      child: TextButton(
        onPressed: busy ? null : onPressed,
        style: TextButton.styleFrom(
          backgroundColor: primary ? DeskColors.orange : (onDark ? Colors.transparent : Colors.white),
          disabledBackgroundColor: primary ? DeskColors.orange.withOpacity(0.55) : null,
          foregroundColor: fg,
          padding: const EdgeInsets.symmetric(horizontal: 18),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(9),
            side: primary ? BorderSide.none : BorderSide(color: onDark ? const Color(0xFF4A4743) : DeskColors.field),
          ),
        ),
        child: child,
      ),
    );
  }
}

InputDecoration deskInput({String? hint, String? helper}) => InputDecoration(
      hintText: hint,
      helperText: helper,
      helperMaxLines: 2,
      isDense: true,
      filled: true,
      fillColor: Colors.white,
      hintStyle: const TextStyle(color: Color(0xFF9C978C)),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: DeskColors.field)),
      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: DeskColors.orange, width: 2)),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
    );

/// Label above a field, as in the mockups.
class DeskLabeled extends StatelessWidget {
  final String label;
  final Widget child;
  final Widget? below;
  const DeskLabeled(this.label, this.child, {Key? key, this.below}) : super(key: key);
  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(label, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: DeskColors.ink)),
        const SizedBox(height: 6),
        child,
        if (below != null) ...[const SizedBox(height: 6), below!],
      ]);
}

/// Light text theme for the paper backgrounds (the app may run in dark mode).
ThemeData deskTheme(BuildContext context) {
  final base = Theme.of(context);
  return base.copyWith(
    brightness: Brightness.light,
    scaffoldBackgroundColor: DeskColors.paperLight,
    colorScheme: base.colorScheme.copyWith(brightness: Brightness.light, primary: DeskColors.orange, onPrimary: DeskColors.ink, surface: Colors.white, onSurface: DeskColors.ink),
    textTheme: base.textTheme.apply(bodyColor: DeskColors.ink, displayColor: DeskColors.ink),
    textSelectionTheme: const TextSelectionThemeData(cursorColor: DeskColors.ink, selectionColor: Color(0x55FF5A1F)),
    dividerColor: DeskColors.border,
  );
}

class DeskStatusDot extends StatelessWidget {
  final Color color;
  final double size;
  const DeskStatusDot(this.color, {Key? key, this.size = 10}) : super(key: key);
  @override
  Widget build(BuildContext context) =>
      Container(width: size, height: size, decoration: BoxDecoration(color: color, shape: BoxShape.circle));
}

/// The connection route in words, plus the measured round trip when there is one (never an address).
String deskLinkText(String route, int? delayMs, {String why = ''}) {
  final name = switch (route) { 'lan' => tr('link_lan'), 'p2p' => tr('link_p2p'), 'relay' => tr('link_relay'), _ => '' };
  if (name.isEmpty) return '';
  final parts = [name];
  if (route == 'relay' && why.isNotEmpty) parts.add(tr('link_why_$why'));
  if (delayMs != null && delayMs > 0) parts.add('$delayMs ms');
  return parts.join(' · ');
}
