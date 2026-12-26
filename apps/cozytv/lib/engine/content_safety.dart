import 'dart:async';

import 'cozy_engine.dart';
import 'models.dart';

/// Explicit adult markers only. Soft genres commonly present on mainstream
/// MacCMS sites ("伦理片", "理论片", "福利", "三级") are deliberately excluded
/// so normal sources are not removed wholesale.
const _blockedNameTerms = [
  '🔞',
  '18禁',
  '18🈲',
  '无码',
  '無碼',
  '有码',
  '有碼',
  '色情',
  '情色',
  '色欲',
  '成人',
  '性爱',
  '性愛',
  '做爱',
  '做愛',
  '约炮',
  '約炮',
  '乱伦',
  '亂倫',
  '强奸',
  '強姦',
  '迷奸',
  '迷姦',
  '自拍偷拍',
  '偷拍自拍',
  '探花',
  '黑料',
  '老色逼',
  '黄色仓库',
  '黃色倉庫',
  '麻豆传媒',
  '麻豆傳媒',
  '麻豆视频',
  '麻豆視頻',
  '91制片厂',
  '91製片廠',
  '91精品',
  '91-精品',
  '番号',
  '番號',
  '女优',
  '女優',
  'av女优',
  'av女優',
  'porn',
  'hentai',
  'xxx',
  '大奶子',
  '欲女',
  'sm调教',
  'sm調教',
];

const _blockedCategoryTerms = [
  '日本无码',
  '日本有码',
  '中字无码',
  '中字有码',
  '无码',
  '無碼',
  '有码',
  '有碼',
  '欧美性爱',
  '性爱',
  '性愛',
  '做爱',
  '做愛',
  '自拍偷拍',
  '偷拍自拍',
  '探花系列',
  '探花',
  '黑料事件',
  '黑料',
  '都市激情',
  '人妻纵情',
  '激情动漫',
  'sm调教',
  'sm調教',
  'sm虐恋',
  '门事件',
  '抖阴',
  '麻豆传媒',
  '麻豆傳媒',
  '91制片厂',
  '91製片廠',
  '蜜桃影像',
  '糖心vlog',
  '女同系列',
  '男同系列',
  'av解说',
  '素人搭讪',
  '黑丝诱惑',
  '约炮',
  '約炮',
  '乱伦',
  '亂倫',
  '强奸',
  '強姦',
  '迷奸',
  '迷姦',
  '自慰',
  '口交',
  '肛交',
  '群交',
  '兽交',
  '换妻',
  '性奴',
  '女优',
  '女優',
];

final _standaloneAv = RegExp(r'(?<![a-z])av(?![a-z])', caseSensitive: false);

String _compact(String value) =>
    value.toLowerCase().replaceAll(RegExp(r'[\s|｜]+'), '');

/// Returns a reason when the source name itself is a clear adult marker.
String? cozySourceNameSafety(CozySource source) =>
    cozySourceNameSafetyText(source.name);

/// User-facing neutral status; never exposes adult keywords or rule details.
const cozySafetyRejection = '不符合收录条件';

String? cozySourceNameSafetyText(String name) {
  final text = _compact(name);
  if (text.isEmpty) return null;
  for (final term in _blockedNameTerms) {
    if (text.contains(term)) return cozySafetyRejection;
  }
  if (_standaloneAv.hasMatch(text)) return cozySafetyRejection;
  return null;
}

/// Returns a reason when a source's categories contain explicit adult content.
String? cozyCategorySafetyReason(Iterable<String> categories) {
  for (final category in categories) {
    final text = _compact(category);
    if (text.isEmpty) continue;
    for (final term in _blockedCategoryTerms) {
      if (text.contains(term)) return cozySafetyRejection;
    }
    if (_standaloneAv.hasMatch(text)) return cozySafetyRejection;
  }
  return null;
}

/// Checks name first, then probes categories for MacCMS JSON/XML sources.
/// Network/format failures are ignored so transient errors never flag a
/// normal source.
Future<String?> cozyProbeSourceSafety(
  CozyEngine engine,
  CozySource source, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final nameReason = cozySourceNameSafety(source);
  if (nameReason != null) return nameReason;
  if (!source.supported ||
      source.isCloudCatalog ||
      source.isWebRule ||
      source.isNetease ||
      source.isScript ||
      (source.type != 0 && source.type != 1)) {
    return null;
  }
  try {
    final categories = await engine.categories(source).timeout(timeout);
    return cozyCategorySafetyReason(categories);
  } catch (_) {
    return null;
  }
}

class CozySafetyScreenResult {
  const CozySafetyScreenResult({required this.allowed, required this.blocked});
  final List<CozySource> allowed;
  final List<({CozySource source, String reason})> blocked;
}

/// Screens sources before manual import. Name hits are rejected offline;
/// API sources are checked against their category list in parallel.
Future<CozySafetyScreenResult> cozyScreenSources(
  CozyEngine engine,
  Iterable<CozySource> sources, {
  Duration timeout = const Duration(seconds: 5),
  int concurrency = 6,
}) async {
  final allowed = <CozySource>[];
  final blocked = <({CozySource source, String reason})>[];
  final pending = <CozySource>[];
  for (final source in sources) {
    final reason = cozySourceNameSafety(source);
    if (reason != null) {
      blocked.add((source: source, reason: reason));
      continue;
    }
    if (source.supported &&
        !source.isCloudCatalog &&
        !source.isWebRule &&
        !source.isNetease &&
        !source.isScript &&
        (source.type == 0 || source.type == 1)) {
      pending.add(source);
    } else {
      allowed.add(source);
    }
  }
  final results = List<String?>.filled(pending.length, null);
  var next = 0;
  Future<void> worker() async {
    while (next < pending.length) {
      final index = next++;
      final source = pending[index];
      try {
        final categories = await engine.categories(source).timeout(timeout);
        results[index] = cozyCategorySafetyReason(categories);
      } catch (_) {
        results[index] = null;
      }
    }
  }

  final workerCount = concurrency < pending.length
      ? concurrency
      : pending.length;
  await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);
  for (var i = 0; i < pending.length; i++) {
    final reason = results[i];
    if (reason == null) {
      allowed.add(pending[i]);
    } else {
      blocked.add((source: pending[i], reason: reason));
    }
  }
  return CozySafetyScreenResult(allowed: allowed, blocked: blocked);
}
