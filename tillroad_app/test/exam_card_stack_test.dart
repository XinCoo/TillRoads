// 回归测试（m41653）：卡片堆叠时非当前卡的文字必须可见。
//
// 这条测试锁的是两个真实 bug：
//   1. 堆叠态第 2/3 层原先渲染的是 `_emptyShell()`（只有一个渐变背景盒子），
//      压根没有文字，所以「背景在、文字没有」；
//   2. 层是按 profile 顺序 add 进 Stack 的，与堆叠深度无关：当前卡（默认 index 0）
//      先画，后面两层的不透明卡壳后画，正好把当前卡的文字整块盖住。
// 因此断言分两部分：每层都得有文字 + 当前卡必须是 Stack 里最后画的那张卡。
import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tillroad_app/widgets/exam_card_stack.dart';
import 'package:tillroad_app/widgets/exam_flip_card.dart';

List<Map<String, Object?>> _profiles(int n) {
  return <Map<String, Object?>>[
    for (int i = 0; i < n; i++)
      <String, Object?>{
        'id': 'p$i',
        'target_label': '考试$i',
        'exam_date': '2027-01-0${i + 1}',
      },
  ];
}

/// 把 `ExamCardStack` 挂到一个固定 390×844 的屏幕里。
Future<void> _pumpStack(
  WidgetTester tester,
  List<Map<String, Object?>> profiles,
) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    CupertinoApp(
      home: CupertinoPageScaffold(
        child: Center(
          child: SizedBox(
            width: 334,
            child: ExamCardStack(
              profiles: profiles,
              daysUntil: (Object? examDate) => 30,
              onEdit: (Map<String, Object?> profile) {},
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// 找出承载卡片层的那个 `Stack`（内部进度条也会用 Stack，不能直接取第一个）。
Stack _cardStackWidget(WidgetTester tester) {
  for (final Element element in find.byType(Stack).evaluate()) {
    final Stack stack = element.widget as Stack;
    final bool holdsSlots = stack.children
        .any((Widget child) => child.key == const ValueKey<String>('slot-0'));
    if (holdsSlots) return stack;
  }
  fail('没找到承载卡片层的 Stack');
}

/// 某一层在 Stack.children 里的下标（越大越后画，即越靠上）。
int _paintIndex(Stack stack, String slotKey) {
  final String target = 'slot-$slotKey';
  for (int i = 0; i < stack.children.length; i++) {
    if (stack.children[i].key == ValueKey<String>(target)) return i;
  }
  fail('Stack 里没有 $target');
}

double? _opacityOf(WidgetTester tester, String label) {
  final Finder wrapper = find.ancestor(
    of: find.text(label),
    matching: find.byType(AnimatedOpacity),
  );
  // 单卡走的是 `n == 1` 的直筒分支，本来就不套 AnimatedOpacity——返回 null。
  if (wrapper.evaluate().isEmpty) return null;
  return tester.widget<AnimatedOpacity>(wrapper.first).opacity;
}

void main() {
  testWidgets('3 张卡堆叠时每一层都有文字', (WidgetTester tester) async {
    await _pumpStack(tester, _profiles(3));

    for (int i = 0; i < 3; i++) {
      expect(
        find.text('考试$i'),
        findsOneWidget,
        reason: '第 $i 层的标题必须画出来（不能是空壳）',
      );
      // 倒计时数字与「天」也必须在该层里，而不只是标题。
      expect(
        find.descendant(
          of: find.byKey(ValueKey<String>('slot-$i')),
          matching: find.text('30'),
        ),
        findsOneWidget,
        reason: '第 $i 层的倒计时必须画出来',
      );
    }
  });

  testWidgets('非当前卡淡化而不是隐藏', (WidgetTester tester) async {
    await _pumpStack(tester, _profiles(3));

    // 设计意图是「后面几层淡一点」，不是「完全没有文字」。
    expect(_opacityOf(tester, '考试0'), 1.0, reason: '当前卡不淡化');
    expect(_opacityOf(tester, '考试1'), closeTo(0.6, 1e-9));
    expect(_opacityOf(tester, '考试2'), closeTo(0.6, 1e-9));
  });

  testWidgets('当前卡最后绘制，不会被后面的层盖住文字', (
    WidgetTester tester,
  ) async {
    await _pumpStack(tester, _profiles(3));
    final Stack stack = _cardStackWidget(tester);

    final int top = _paintIndex(stack, '0'); // _index 默认 0
    final int second = _paintIndex(stack, '1');
    final int third = _paintIndex(stack, '2');

    expect(top, greaterThan(second), reason: '当前卡必须画在第 2 层之上');
    expect(top, greaterThan(third), reason: '当前卡必须画在第 3 层之上');
    expect(second, greaterThan(third), reason: '第 2 层必须画在第 3 层之上');
  });

  testWidgets('展开态每张卡都可交互且不淡化', (WidgetTester tester) async {
    await _pumpStack(tester, _profiles(3));

    await tester.tap(find.text('展开全部（3）'));
    await tester.pumpAndSettle();

    for (int i = 0; i < 3; i++) {
      expect(find.text('考试$i'), findsOneWidget);
      expect(_opacityOf(tester, '考试$i'), 1.0, reason: '展开态第 $i 层不淡化');
    }
    // 展开后不再有堆叠层差：三张卡等高竖排，两两不重叠。
    final Rect r0 = tester.getRect(find.byType(ExamFlipCard).at(0));
    final Rect r1 = tester.getRect(find.byType(ExamFlipCard).at(1));
    expect(r1.top, greaterThanOrEqualTo(r0.bottom), reason: '展开态卡片不应重叠');
  });

  testWidgets('单卡不堆叠、不显示展开按钮', (WidgetTester tester) async {
    await _pumpStack(tester, _profiles(1));

    expect(find.text('考试0'), findsOneWidget);
    // 单卡不堆叠：没有缩放/淡化层，`n == 1` 直接走直筒分支。
    expect(_opacityOf(tester, '考试0'), isNull);
    expect(find.text('展开全部（1）'), findsNothing);
  });

  testWidgets('4 张卡时第 3 层露出「+N」', (WidgetTester tester) async {
    await _pumpStack(tester, _profiles(4));

    // 4 张卡只画 3 层，第 4 张完全隐藏（占位用空壳），并挂「+1」。
    expect(find.text('+1'), findsOneWidget);
    expect(find.text('考试3'), findsNothing);
    // 第 3 层仍然要有文字，徽标不能把它顶掉。
    expect(find.text('考试2'), findsOneWidget);
  });
}
