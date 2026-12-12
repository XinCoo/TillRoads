// 校验 Dart 侧 content_hash 与后端 core/index.mjs 逐字节一致。
//
// 期望值由 Node 端真实调用 core.normalizeQuestionText 生成（见文件末尾注释里的
// 生成脚本），不是手写猜的 —— 任何一侧改了归一化规则，这里立刻红。

import 'package:flutter_test/flutter_test.dart';
import 'package:tillroad_app/local/question_hash.dart';

void main() {
  group('normalizeQuestionText 与后端等价', () {
    test('选择题：题干 + 对象数组选项', () {
      expect(
        normalizeQuestionText(
          '下列哪个是全等三角形判定定理？',
          <Map<String, String>>[
            <String, String>{'key': 'A', 'text': 'SSA'},
            <String, String>{'key': 'B', 'text': 'SAS'},
          ],
          null,
        ),
        'fc2404dabed09fe7186fa575f3a17ae3e2da94fdcbb6ebd33f106f107a231a60',
      );
    });

    test('首尾空白与公式', () {
      expect(
        normalizeQuestionText(' 计算：1+1=？ ', null, 'a+b'),
        '733023d20237cb99dcc835aa4220eed5448423c425d2c3bf881ea2d35f306197',
      );
    });

    test('判断题：无选项无公式', () {
      expect(
        normalizeQuestionText('判断题：全等三角形面积相等。', null, null),
        '861ac23d635366889a6e8aabe1b9be17844b3c7fd8b7fb5c834d8b46deb263c7',
      );
    });

    test('空数组选项等价于 null 选项', () {
      expect(
        normalizeQuestionText('填空：直角三角形的斜边平方等于两直角边平方和', <Object?>[], ''),
        '5bfdfb9a64f2b0a33176c823f8e651985eb4d8cd2a16988bc7a6ee6aaa506ac1',
      );
    });

    test('选项目录（Map）按 key 排序后参与 hash', () {
      expect(
        normalizeQuestionText(
          '选项顺序无关：',
          <String, String>{'B': '二', 'A': '一'},
          null,
        ),
        'b64db313ea563d6f523b5ae11cc4716316ce6aa71ced2781ff5b49cdc8ba0aa5',
      );
    });

    test('字符串数组选项', () {
      expect(
        normalizeQuestionText(
          '选项字符串数组',
          <String>['A. 甲', 'B. 乙'],
          null,
        ),
        'bdd601ccc7643cf3758bb998c2604495cde695ef2d2ed00c86f4fbceadfaa407',
      );
    });

    test('全角标点全部映射为半角、全角空格被删除', () {
      expect(
        normalizeQuestionText('全角标点，。！？；：（）【】《》、　测试', null, null),
        'c1e56e8f915db0e362b8417948c15ff81faa145936254f854a736076bb31e4c3',
      );
    });

    test('标点差异与空白差异不改变 hash（同一题的不同书写）', () {
      final String a = normalizeQuestionText('判断题:全等三角形面积相等。', null, null);
      final String b = normalizeQuestionText('  判断题：全等三角形面积相等.  ', null, null);
      expect(a, b);
    });

    test('选项内容不同则 hash 不同', () {
      expect(
        normalizeQuestionText('同一题干', <Map<String, String>>[
          <String, String>{'key': 'A', 'text': '甲'},
        ], null),
        isNot(normalizeQuestionText('同一题干', <Map<String, String>>[
          <String, String>{'key': 'A', 'text': '乙'},
        ], null)),
      );
    });

    test('输出形态：64 位小写 hex', () {
      final String h = normalizeQuestionText('任意题干', null, null);
      expect(h.length, 64);
      expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(h), isTrue);
    });

    test('questionContentHash 便捷入口与 normalizeQuestionText 一致', () {
      expect(
        questionContentHash(' 计算：1+1=？ ', formula: 'a+b'),
        '733023d20237cb99dcc835aa4220eed5448423c425d2c3bf881ea2d35f306197',
      );
    });
  });
}

// 期望值生成脚本（Node，D:\DSH\TillRoads 下执行）：
//   node -e "import('./core/index.mjs').then(core => { ... core.normalizeQuestionText(s,o,f) })"
// 覆盖用例：对象数组选项 / 首尾空白+公式 / 无选项 / 空数组 / Map 选项目录 /
//          字符串数组 / 全角标点 / null 选项 / 数字选项（123 -> '123'）
