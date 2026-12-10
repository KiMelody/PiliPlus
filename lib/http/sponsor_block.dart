import 'dart:convert';

import 'package:PiliPlus/build_config.dart';
import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/sponsor_block_api.dart';
import 'package:PiliPlus/http/sponsor_block_server.dart';
import 'package:PiliPlus/models/common/sponsor_block/post_segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/models_new/sponsor_block/user_info.dart';
import 'package:PiliPlus/utils/accounts/account_manager/account_mgr.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;

/// https://github.com/BilibiliSponsorBlock/server
abstract final class SponsorBlock {
  static final options = Options(
    followRedirects: true,
    connectTimeout: const Duration(seconds: 6),
    receiveTimeout: const Duration(seconds: 15),
    // 不向第三方服务器发送 B 站账号信息
    extra: {AccountManager.skipBiliHeaders: true},
    // https://github.com/BilibiliSponsorBlock/server
    headers: kDebugMode
        ? null
        : {
            'origin': Constants.appName,
            'x-ext-version': BuildConfig.versionName,
          },
    validateStatus: (status) => true,
  );

  static Error getErrMsg(Response res) {
    String statusMessage = switch (res.statusCode) {
      200 => '意料之外的响应',
      400 => '参数错误',
      403 => '被自动审核机制拒绝',
      404 => '未找到数据',
      409 => '重复提交',
      429 => '提交太快（触发速率控制）',
      500 => '服务器无法获取信息',
      -1 => res.data['message'].toString(), // DioException
      _ => res.statusMessage ?? res.statusCode.toString(),
    };
    if (res.statusCode != null && res.statusCode != -1) {
      final data = res.data;
      if (res.statusCode == 200 ||
          (data is String && data.isNotEmpty && data.length < 200)) {
        statusMessage = '$statusMessage：$data';
      }
    }
    return Error(statusMessage, code: res.statusCode);
  }

  static Response _serverUnavailable() => Response(
    requestOptions: RequestOptions(path: ''),
    statusCode: -1,
    data: {'message': '无法连接空降服务器'},
  );

  static Future<Response> _send(
    Future<Response> Function(String server) request, {
    bool retry = true,
  }) async {
    final servers = await SponsorBlockServer.candidates();
    if (servers.isEmpty) {
      return _serverUnavailable();
    }
    final candidates = retry ? servers : [servers.first];
    for (var i = 0; i < candidates.length; i++) {
      final server = candidates[i];
      try {
        final res = await request(server);
        final statusCode = res.statusCode ?? -1;
        // Request 内部捕获 DioException 后返回 -1
        if (statusCode < 0 || statusCode >= 500) {
          SponsorBlockServer.markFailure(server);
          if (i == candidates.length - 1) {
            return res;
          }
          continue;
        }
        SponsorBlockServer.markSuccess(server);
        return res;
      } catch (e) {
        if (kDebugMode) {
          debugPrint('sponsorblock request failed ($server): $e');
        }
        SponsorBlockServer.markFailure(server);
        if (i == candidates.length - 1) {
          break;
        }
      }
    }
    return _serverUnavailable();
  }

  static Future<Response> _get(
    String api, {
    Map<String, dynamic>? queryParameters,
  }) => _send(
    (server) => Request().get(
      '$server/api/$api',
      queryParameters: queryParameters,
      options: options,
    ),
  );

  static Future<Response> _post(
    String api, {
    Map<String, dynamic>? queryParameters,
    Object? data,
  }) => _send(
    (server) => Request().post(
      '$server/api/$api',
      queryParameters: queryParameters,
      data: data,
      options: options,
    ),
    retry: false,
  );

  static Future<LoadingState<List<SegmentItemModel>>> getSkipSegments({
    required String bvid,
    required int cid,
  }) async {
    final res = await _get(
      SponsorBlockApi.skipSegments,
      queryParameters: {
        'videoID': bvid,
        'cid': cid,
      },
    );

    if (res.statusCode == 200) {
      if (res.data case final List list) {
        return Success(list.map((i) => SegmentItemModel.fromJson(i)).toList());
      }
    }
    return getErrMsg(res);
  }

  static Future<LoadingState<void>> voteOnSponsorTime({
    required String uuid,
    int? type,
    SegmentType? category,
  }) async {
    assert((type == null) != (category == null));
    final res = await _post(
      SponsorBlockApi.voteOnSponsorTime,
      queryParameters: {
        'UUID': uuid,
        'type': ?type,
        'category': ?category?.serverName,
        'userID': Pref.blockUserID,
      },
    );
    return res.statusCode == 200 ? const Success(null) : getErrMsg(res);
  }

  static Future<LoadingState<void>> viewedVideoSponsorTime(String uuid) async {
    final res = await _post(
      SponsorBlockApi.viewedVideoSponsorTime,
      data: {'UUID': uuid},
    );
    return res.statusCode == 200 ? const Success(null) : getErrMsg(res);
  }

  static Future<LoadingState<void>> uptimeStatus() async {
    final servers = await SponsorBlockServer.candidates();
    for (final server in servers) {
      try {
        final res = await Request().get(
          '$server/api/${SponsorBlockApi.uptimeStatus}',
          options: options,
        );
        if (res.statusCode == 200 &&
            res.data is String &&
            Utils.isStringNumeric(res.data)) {
          SponsorBlockServer.markSuccess(server);
          return const Success(null);
        }
        SponsorBlockServer.markFailure(server);
      } catch (_) {
        SponsorBlockServer.markFailure(server);
      }
    }
    return const Error('无法连接空降服务器');
  }

  static Future<LoadingState<UserInfo>> userInfo(
    List<String> query, {
    String? userId,
  }) async {
    final res = await _get(
      SponsorBlockApi.userInfo,
      queryParameters: {
        'userID': userId ?? Pref.blockUserID,
        'values': jsonEncode(query),
      },
    );
    if (res.statusCode == 200) {
      return Success(UserInfo.fromJson(res.data));
    }
    return getErrMsg(res);
  }

  static Future<LoadingState<List<SegmentItemModel>>> postSkipSegments({
    required String bvid,
    required int cid,
    required double videoDuration,
    required List<PostSegmentModel> segments,
  }) async {
    final res = await _post(
      SponsorBlockApi.skipSegments,
      data: {
        'videoID': bvid,
        'cid': cid.toString(),
        'userID': Pref.blockUserID,
        'userAgent': kDebugMode
            ? Constants.userAgent
            : '${Constants.appName}/${BuildConfig.versionName}',
        'videoDuration': videoDuration,
        'segments': segments
            .map(
              (item) => {
                'segment': [item.segment.first, item.segment.second],
                'category': item.category.serverName,
                'actionType': item.actionType.name,
              },
            )
            .toList(),
      },
    );

    if (res.statusCode == 200) {
      if (res.data case final List list) {
        return Success(list.map((i) => SegmentItemModel.fromJson(i)).toList());
      }
    }
    return getErrMsg(res);
  }

  /// {
  ///   "bvID": string,     // B站视频BVID
  ///   "cid": string,      // 视频CID
  ///   "ytbID": string,    // YouTube视频ID
  ///   "UUID": string,     // 绑定记录的UUID（不是视频中片段的UUID，是绑定记录本身的UUID）
  ///   "votes": int,       // 绑定记录的投票数
  ///   "locked": int,      // 绑定记录是否锁定
  /// }
  /// TODO: show port video info dialog
  static Future<LoadingState<String>> getPortVideo({
    required String bvid,
    required int cid,
  }) async {
    final res = await _get(
      SponsorBlockApi.portVideo,
      queryParameters: {
        'videoID': bvid,
        'cid': cid.toString(),
      },
    );

    if (res.statusCode == 200) {
      if (res.data case final Map<String, dynamic> data) {
        if (data['ytbID'] case String ytbId) {
          return Success(ytbId);
        }
      }
    }
    return getErrMsg(res);
  }

  static Future<LoadingState<String>> postPortVideo({
    required String bvid,
    required int cid,
    required String ytbId,
    required int videoDuration,
  }) async {
    final res = await _post(
      SponsorBlockApi.portVideo,
      data: {
        'bvID': bvid,
        'cid': cid.toString(),
        'ytbID': ytbId,
        'userID': Pref.blockUserID,
        'biliDuration': videoDuration,
      },
    );

    if (res.statusCode == 200) {
      if (res.data case final Map<String, dynamic> data) {
        if (data['UUID'] case String uuid) {
          return Success(uuid);
        }
      }
    }
    return getErrMsg(res);
  }
}
