// 阶段6-B · B1/B2：练习配置页考试目标选择器与文案精简的纯逻辑验收。
//
// B1 核心决策（默认值优先级 + 切换隔离）已提取成顶层纯函数：
//   · resolvePracticeProfileId —— 初始目标优先级 + 校验在列表内；
//   · shouldResetSelectionOnProfileChange —— 切目标时是否清空科目/考点。
// 这里直接喂造的 profiles 列表断言，不依赖 widget/本地库。
// B2 的文案精简是删减型改动，靠源码 grep 佐证（见交付报告）。

import 'package:flutter_test/flutter_test.dart';
import 'package:tillroad_app/pages/practice_config_page.dart'
    show resolvePracticeProfileId, shouldResetSelectionOnProfileChange;

void main() {
  final List<Map<String, Object?>> profiles = <Map<String, Object?>>[
    <String, Object?>{'id': 'profile-A', 'target_label': '国考'},
    <String, Object?>{'id': 'profile-B', 'target_label': '省考'},
    <String, Object?>{'id': 'profile-C', 'target_label': '事业编'},
  ];

  group('B1 默认目标优先级与校验', () {
    test('传入参数优先于全局值与第一张卡', () {
      expect(
        resolvePracticeProfileId(
          initial: 'profile-b-from-arg',
          globalCurrent: 'profile-c-global',
          profiles: <Map<String, Object?>>[
            <String, Object?>{'id': 'profile-b'},
            <String, Object?>{'id': 'profile-c'},
          ],
        ),
        'profile-b',
      );
      // 用真实列表验证优先级：显式带入在列表内时胜出。
      expect(
        resolvePracticeProfileId(
          initial: 'profile-B',
          globalCurrent: 'profile-C',
          profiles: profiles,
        ),
        'profile-B',
      );
    });

    test('传入参数不在列表内 → 回落全局当前目标（若在列表内）', () {
      expect(
        resolvePracticeProfileId(
          initial: '已删除的目标',
          globalCurrent: 'profile-B',
          profiles: profiles,
        ),
        'profile-B',
      );
    });

    test('显式/全局都不在列表 → 回落第一张卡', () {
      expect(
        resolvePracticeProfileId(
          initial: null,
          globalCurrent: '已删除',
          profiles: profiles,
        ),
        'profile-A');
    });

    test('全局值优先于第一张卡；传入为空串视为未传', () {
      expect(
        resolvePracticeProfileId(
          initial: '  ',
          globalCurrent: 'profile-C',
          profiles: profiles,
        ),
        'profile-C',
      );
    });

    test('目标列表为空 → null（无目标空态）', () {
      expect(
        resolvePracticeProfileId(
          initial: 'anything',
          globalCurrent: 'anything',
          profiles: const <Map<String, Object?>>[],
        ),
        isNull,
      );
    });
  });

  group('B1 切换目标隔离', () {
    test('切到不同目标 → 需清空科目/考点；选同一目标 → 不重复清空', () {
      expect(shouldResetSelectionOnProfileChange('profile-B', 'profile-A'), isTrue);
      expect(shouldResetSelectionOnProfileChange('profile-A', 'profile-A'), isFalse);
      expect(shouldResetSelectionOnProfileChange('profile-B', null), isTrue);
    });
  });
}
