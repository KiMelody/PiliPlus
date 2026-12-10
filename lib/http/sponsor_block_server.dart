import 'dart:async';

import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/utils/accounts/account_manager/account_mgr.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;

/// 社区维护的空降助手节点列表与自动故障切换。
abstract final class SponsorBlockServer {
  static const _cacheTtl = Duration(hours: 12);
  static const _failCooldown = Duration(minutes: 5);
  static const _fallbackServers = [
    HttpString.sponsorBlockBaseUrl,
    'https://bsb.mugendaimewtype.com',
    'https://bsb.nkbe.top',
  ];

  static List<String>? _servers;
  static Future<List<String>>? _loading;
  static String? _active;
  static final Map<String, DateTime> _failedAt = {};

  static String? get active => _active;

  /// 手动配置优先；自动模式按“上次成功节点 → 未失败节点 → 全部节点”排序。
  static Future<List<String>> candidates() async {
    final manual = Pref.blockServer.trim().replaceFirst(RegExp(r'/+$'), '');
    if (manual.isNotEmpty) {
      _active = manual;
      return [manual];
    }

    final servers = await _load();
    final now = DateTime.now();
    final ordered = <String>[];
    final active = _active;
    if (active != null && servers.contains(active)) {
      ordered.add(active);
    }
    for (final server in servers) {
      if (server == active) continue;
      final failedAt = _failedAt[server];
      if (failedAt != null && now.difference(failedAt) < _failCooldown) {
        continue;
      }
      ordered.add(server);
    }
    if (ordered.isEmpty) {
      ordered.addAll(servers);
    }
    return ordered;
  }

  static void markSuccess(String server) {
    _active = server;
    _failedAt.remove(server);
  }

  static void markFailure(String server) {
    _failedAt[server] = DateTime.now();
    if (_active == server) {
      _active = null;
    }
  }

  static void reset() {
    _active = null;
    _failedAt.clear();
    _servers = null;
  }

  static Future<List<String>> _load() {
    final servers = _servers;
    if (servers != null) {
      return Future.value(servers);
    }
    return _loading ??= _doLoad().whenComplete(() => _loading = null);
  }

  static Future<List<String>> _doLoad() async {
    final cached = Pref.blockServerCache;
    if (cached != null &&
        DateTime.now().millisecondsSinceEpoch - cached.$1 <
            _cacheTtl.inMilliseconds) {
      return _servers = cached.$2;
    }

    try {
      final res = await Request().get(
        HttpString.sponsorBlockServersUrl,
        options: Options(
          connectTimeout: const Duration(seconds: 6),
          receiveTimeout: const Duration(seconds: 10),
          validateStatus: (status) => status == 200,
          // 不向第三方服务器发送 B 站账号信息
          extra: {AccountManager.skipBiliHeaders: true},
        ),
      );
      final servers = _parse(res.data);
      if (servers.isNotEmpty) {
        await Pref.setBlockServerCache(servers);
        return _servers = servers;
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('failed to load sponsorblock servers: $e');
      }
    }
    return _servers = cached?.$2 ?? _fallbackServers;
  }

  static List<String> _parse(dynamic data) {
    if (data is! Map) return const [];
    final list = data['servers'];
    if (list is! List) return const [];

    final primaries = <String>[];
    final mirrors = <String>[];
    final seen = <String>{};
    for (final item in list) {
      if (item is! Map) continue;
      final url = item['url'];
      if (url is! String) continue;
      final server = _normalize(url);
      if (server == null || !seen.add(server)) continue;
      (item['role'] == 'primary' ? primaries : mirrors).add(server);
    }
    return [...primaries, ...mirrors];
  }

  static String? _normalize(String raw) {
    final value = raw.trim();
    if (value.isEmpty) return null;
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !(uri.isScheme('http') || uri.isScheme('https')) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    return '${uri.scheme}://${uri.authority}';
  }
}
