// 本地 content_hash 归一化（Dart 侧）
// ---------------------------------------------------------------------------
// 必须与后端 `core/index.mjs` 的 `normalizeQuestionText(stem, options, formula)`
// 逐字节等价，否则「同一道题」在本地与云端会算出两个不同的 content_hash：
// 本地判重就会漏掉云端已有的题，同步回云端时又会被 unique 索引拦下。
//
// 后端算法（core/index.mjs）：
//   1. stem / stableOptions(options) / formula 三段各自做标点归一
//   2. 三段直接拼接（无分隔符）
//   3. 去掉所有空白（\s+ -> ''）
//   4. sha256(utf8) -> 64 位小写 hex
//
// 标点归一表只映射 15 个字符（FULLWIDTH_MAP）：
//   ，-> ,    。-> .    ！-> !    ？-> ?    ；-> ;    ：-> :
//   （-> (    ）-> )    【-> [    】-> ]    《-> <    》-> >
//   、-> ,    全角空格 -> 删除（映射成空串，不是半角空格！）
//
// stableOptions(options)：
//   null          -> ''
//   数组          -> JSON.stringify(数组每个元素；对象元素先按 key 排序重建)
//   其它对象      -> JSON.stringify(按 key 排序重建的对象)
//   标量          -> String(options)
//
// JS 的 JSON.stringify 与 Dart 的 jsonEncode 在本题的数据形状（字符串 / 数字 /
// 布尔 / null / 对象 / 数组）上输出一致，差异只在对象 key 顺序 —— 所以这里用
// `_stableJson` 按 key 排序自己序列化，避免依赖 Map 的插入序。
// ---------------------------------------------------------------------------

import 'dart:convert';

import 'sha256.dart';

/// 全角 -> 半角标点映射（与后端 FULLWIDTH_MAP 完全一致，共 15 项）。
const Map<String, String> kFullwidthPunctMap = <String, String>{
  '，': ',', '。': '.', '！': '!', '？': '?', '；': ';', '：': ':',
  '（': '(', '）': ')', '【': '[', '】': ']', '《': '<', '》': '>',
  '、': ',', '　': '',
};

final RegExp _punctRe = RegExp('[，。！？；：（）【】《》、　]');
final RegExp _spaceRe = RegExp(r'\s+');

/// 标点归一：把全角标点换成半角，全角空格直接删掉。
String normalizePunctForHash(String? s) {
  if (s == null || s.isEmpty) return '';
  return s.replaceAllMapped(
    _punctRe,
    (Match m) => kFullwidthPunctMap[m[0]] ?? m[0]!,
  );
}

/// 去空白（与后端 `replace(/\s+/g, '')` 等价）。
String _stripSpaces(String s) => s.replaceAll(_spaceRe, '');

/// 稳定序列化：对象按 key 升序重建后 jsonEncode，与 JS 的
/// `JSON.stringify(stableSortObj(obj))` 输出一致。
String _stableJson(Object? value) {
  if (value == null) return '';
  if (value is Map) {
    final List<String> keys = value.keys.map((Object? k) => k.toString()).toList()..sort();
    final Map<String, Object?> sorted = <String, Object?>{};
    for (final String k in keys) {
      sorted[k] = value[k];
    }
    return jsonEncode(sorted);
  }
  if (value is List) return jsonEncode(value);
  return value.toString();
}

/// 对齐后端 `stableOptions(options)`。
///
/// 注意：后端对**数组**会先对每个对象元素做 stableSortObj，再 JSON.stringify；
/// 而 `jsonEncode` 不会给嵌套 Map 排序，所以这里逐元素重建。
String stableOptionsForHash(Object? options) {
  if (options == null) return '';
  if (options is List) {
    final List<Object?> normalized = <Object?>[];
    for (final Object? o in options) {
      if (o is Map) {
        final List<String> keys =
            o.keys.map((Object? k) => k.toString()).toList()..sort();
        final Map<String, Object?> sorted = <String, Object?>{};
        for (final String k in keys) {
          sorted[k] = o[k];
        }
        normalized.add(sorted);
      } else {
        normalized.add(o);
      }
    }
    return jsonEncode(normalized);
  }
  if (options is Map) return _stableJson(options);
  return options.toString();
}

/// 与后端 `core/index.mjs` 的 `normalizeQuestionText` 逐字节等价。
///
/// 返回 64 位小写 hex。
String normalizeQuestionText(
  String? stem, [
  Object? options,
  String? formula,
]) {
  final String joined = normalizePunctForHash(stem) +
      normalizePunctForHash(stableOptionsForHash(options)) +
      normalizePunctForHash(formula);
  return Sha256.hex(_stripSpaces(joined));
}

/// 便捷入口：只用题干算 hash（没有选项/公式的填空题、主观题都走这个）。
String questionContentHash(String stem, {Object? options, String? formula}) =>
    normalizeQuestionText(stem, options, formula);
