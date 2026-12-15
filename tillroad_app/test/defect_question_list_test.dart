// 批次3（m59449）验收：关联题目弹层的空选择反馈 + 正常选择回调。
//
// 背景：弹层里「关联」按钮原先在未勾选任何题时是禁用态，点下去没有任何反馈，
// 用户会以为「关联题目无响应」。修改后：只要候选题已加载，按钮就可点；
// 未勾选/全已关联时 pop 空列表，由 DefectQuestionList 弹 toast「没有可新增关联的题」。

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tillroad_app/api/defect_api.dart' show DefectLinkedQuestion, SelectableQuestion;
import 'package:tillroad_app/widgets/defect_question_list.dart';

void main() {
  const List<SelectableQuestion> candidates = <SelectableQuestion>[
    SelectableQuestion(id: 'q-1', stem: '下列关于充分条件的说法正确的是？', type: 'choice'),
    SelectableQuestion(id: 'q-2', stem: '下列各句中，没有语病的一项是？', type: 'choice'),
  ];

  Widget host({
    required Future<List<SelectableQuestion>> Function() loader,
    required void Function(List<String>) onLink,
    List<String> linked = const <String>[],
  }) {
    return CupertinoApp(
      home: Builder(
        builder: (BuildContext context) => CupertinoPageScaffold(
          child: Center(
            child: DefectQuestionList(
              questions: linked
                  .map((String id) => DefectLinkedQuestion(
                        id: 'link-$id',
                        questionId: id,
                        sort: 0,
                        stem: '题干 $id',
                        type: 'choice',
                        source: 'import',
                        difficulty: 'medium',
                        createdAt: null,
                      ))
                  .toList(growable: false),
              onReorder: (_) {},
              onRemove: (_) {},
              onLink: onLink,
              questionLoader: loader,
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('未勾选任何题点击「关联」：弹层关闭 + toast 提示，不调用 onLink',
      (WidgetTester tester) async {
    int linkCalls = 0;
    await tester.pumpWidget(host(
      loader: () async => candidates,
      onLink: (_) => linkCalls++,
    ));

    await tester.tap(find.widgetWithText(CupertinoButton, '关联题目'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // 候选题已加载并能看到。
    expect(find.text('下列关于充分条件的说法正确的是？'), findsOneWidget);

    // 不勾选任何题直接点「关联」。
    await tester.tap(find.text('关联'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(linkCalls, 0);
    expect(find.text('没有可新增关联的题'), findsOneWidget);

    // 让 toast 自动消失，避免挂在 pending timer 上。
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('没有可新增关联的题'), findsNothing);
  });

  testWidgets('勾选一道题点击「关联」：pop 出该题并回调 onLink', (WidgetTester tester) async {
    final List<List<String>> calls = <List<String>>[];
    await tester.pumpWidget(host(
      loader: () async => candidates,
      onLink: calls.add,
    ));

    await tester.tap(find.widgetWithText(CupertinoButton, '关联题目'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    await tester.tap(find.text('下列各句中，没有语病的一项是？'));
    await tester.pump();
    await tester.tap(find.text('关联(1)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(calls.length, 1);
    expect(calls.single, <String>['q-2']);
  });
}
