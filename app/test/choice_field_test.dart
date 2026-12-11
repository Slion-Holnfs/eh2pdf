import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:eh2pdf_app/ui/choice_field.dart';

void main() {
  testWidgets('selects option and syncs dynamic controlled value updates', (
    WidgetTester tester,
  ) async {
    String? current = 'org';
    final List<String?> seen = <String?>[];
    late StateSetter outerSetState;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(24),
            child: StatefulBuilder(
              builder: (BuildContext context, StateSetter setState) {
                outerSetState = setState;
                return ChoiceField<String>(
                  initialValue: current,
                  decoration: const InputDecoration(labelText: '归档画质'),
                  items: const <DropdownMenuItem<String>>[
                    DropdownMenuItem<String>(value: 'org', child: Text('原图归档')),
                    DropdownMenuItem<String>(
                      value: 'res',
                      child: Text('重采样归档'),
                    ),
                  ],
                  onChanged: (String? v) {
                    seen.add(v);
                    setState(() => current = v);
                  },
                );
              },
            ),
          ),
        ),
      ),
    );

    expect(find.text('原图归档'), findsOneWidget);

    await tester.tap(find.byType(ChoiceField<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重采样归档').last);
    await tester.pumpAndSettle();

    expect(current, 'res');
    expect(seen, <String?>['res']);
    expect(find.text('重采样归档'), findsOneWidget);

    // Dynamic update from parent (including an unmatched value) must not throw.
    outerSetState(() => current = 'missing_value');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('重采样归档'), findsNothing);

    outerSetState(() => current = 'org');
    await tester.pumpAndSettle();
    expect(find.text('原图归档'), findsOneWidget);
  });

  testWidgets('supports nullable option value distinctly from dismissal', (
    WidgetTester tester,
  ) async {
    String? current = 'custom';
    int changeCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(24),
            child: StatefulBuilder(
              builder: (BuildContext context, StateSetter setState) {
                return ChoiceField<String?>(
                  value: current,
                  decoration: const InputDecoration(labelText: '代理模式'),
                  items: const <DropdownMenuItem<String?>>[
                    DropdownMenuItem<String?>(value: null, child: Text('跟随全局')),
                    DropdownMenuItem<String?>(
                      value: 'custom',
                      child: Text('自定义代理'),
                    ),
                  ],
                  onChanged: (String? v) {
                    changeCalls++;
                    setState(() => current = v);
                  },
                );
              },
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ChoiceField<String?>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('跟随全局').last);
    await tester.pumpAndSettle();

    expect(changeCalls, 1);
    expect(current, isNull);
    expect(find.text('跟随全局'), findsOneWidget);

    await tester.tap(find.byType(ChoiceField<String?>));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(changeCalls, 1);
    expect(current, isNull);
  });

  testWidgets(
    'cancels on outside tap without changing value and restores focus',
    (WidgetTester tester) async {
      final FocusNode focusNode = FocusNode();
      addTearDown(focusNode.dispose);
      int calls = 0;
      String? current = 'a';

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.fromLTRB(48, 120, 48, 48),
              child: ChoiceField<String>(
                focusNode: focusNode,
                initialValue: current,
                decoration: const InputDecoration(labelText: 'EH 账号'),
                items: const <DropdownMenuItem<String>>[
                  DropdownMenuItem<String>(value: 'a', child: Text('账号 A')),
                  DropdownMenuItem<String>(value: 'b', child: Text('账号 B')),
                ],
                onChanged: (String? v) {
                  calls++;
                  current = v;
                },
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.byType(ChoiceField<String>));
      await tester.pumpAndSettle();
      expect(find.text('账号 B'), findsOneWidget);

      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();

      expect(find.text('账号 B'), findsNothing);
      expect(calls, 0);
      expect(current, 'a');
      expect(focusNode.hasFocus, isTrue);
    },
  );

  testWidgets('does not open when disabled or ignores disabled items', (
    WidgetTester tester,
  ) async {
    String? picked = 'a';

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              children: <Widget>[
                ChoiceField<String>(
                  key: const ValueKey<String>('disabled_flag'),
                  enabled: false,
                  initialValue: 'a',
                  decoration: const InputDecoration(labelText: '已禁用'),
                  items: const <DropdownMenuItem<String>>[
                    DropdownMenuItem<String>(value: 'a', child: Text('禁选项 A')),
                    DropdownMenuItem<String>(value: 'b', child: Text('禁选项 B')),
                  ],
                  onChanged: (String? v) => picked = v,
                ),
                const SizedBox(height: 12),
                ChoiceField<String>(
                  key: const ValueKey<String>('null_callback'),
                  initialValue: 'a',
                  decoration: const InputDecoration(labelText: '只读'),
                  items: const <DropdownMenuItem<String>>[
                    DropdownMenuItem<String>(value: 'a', child: Text('只读项 A')),
                    DropdownMenuItem<String>(value: 'b', child: Text('只读项 B')),
                  ],
                  onChanged: null,
                ),
                const SizedBox(height: 12),
                ChoiceField<String>(
                  key: const ValueKey<String>('disabled_entry'),
                  initialValue: 'a',
                  decoration: const InputDecoration(labelText: '部分禁用'),
                  items: const <DropdownMenuItem<String>>[
                    DropdownMenuItem<String>(value: 'a', child: Text('可用项 A')),
                    DropdownMenuItem<String>(
                      value: 'b',
                      enabled: false,
                      child: Text('不可选项 B'),
                    ),
                  ],
                  onChanged: (String? v) => picked = v,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byKey(const ValueKey<String>('disabled_flag')));
    await tester.pumpAndSettle();
    expect(find.text('禁选项 B'), findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('null_callback')));
    await tester.pumpAndSettle();
    expect(find.text('只读项 B'), findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('disabled_entry')));
    await tester.pumpAndSettle();
    expect(find.text('不可选项 B'), findsOneWidget);

    await tester.tap(find.text('不可选项 B'));
    await tester.pumpAndSettle();
    expect(picked, 'a');
    // Menu stays open when tapping a disabled entry; close cleanly.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
  });

  testWidgets(
    'supports keyboard open, navigation, Enter/Space select, Escape cancel, and focus restoration',
    (WidgetTester tester) async {
      final FocusNode focusNode = FocusNode();
      addTearDown(focusNode.dispose);
      String? current = 'a';

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(24),
              child: StatefulBuilder(
                builder: (BuildContext context, StateSetter setState) {
                  return ChoiceField<String>(
                    focusNode: focusNode,
                    value: current,
                    decoration: const InputDecoration(labelText: '日志等级'),
                    items: const <DropdownMenuItem<String>>[
                      DropdownMenuItem<String>(value: 'a', child: Text('调试')),
                      DropdownMenuItem<String>(value: 'b', child: Text('信息')),
                      DropdownMenuItem<String>(value: 'c', child: Text('警告')),
                    ],
                    onChanged: (String? v) => setState(() => current = v),
                  );
                },
              ),
            ),
          ),
        ),
      );

      focusNode.requestFocus();
      await tester.pump();
      expect(focusNode.hasFocus, isTrue);

      // Space opens menu; Escape dismisses without changing selection and restores focus.
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(find.text('信息'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('信息'), findsNothing);
      expect(current, 'a');
      expect(focusNode.hasFocus, isTrue);

      // Enter opens menu, ArrowDown moves focus, Enter selects and restores focus.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(current, 'b');
      expect(find.text('信息'), findsOneWidget);
      expect(focusNode.hasFocus, isTrue);
    },
  );

  testWidgets('respects MediaQuery.disableAnimationsOf', (
    WidgetTester tester,
  ) async {
    String mode = 'auto';
    String? quality = 'org';

    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) {
          return MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: child!,
          );
        },
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(24),
            child: StatefulBuilder(
              builder: (BuildContext context, StateSetter setState) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    TextButton(
                      onPressed: () => setState(
                        () => mode = mode == 'auto' ? 'archive' : 'auto',
                      ),
                      child: const Text('切换模式'),
                    ),
                    ChoiceSectionTransition(
                      child: mode == 'archive'
                          ? Column(
                              key: const ValueKey<String>('mode_archive'),
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: <Widget>[
                                ChoiceField<String>(
                                  value: quality,
                                  decoration: const InputDecoration(
                                    labelText: '归档画质',
                                  ),
                                  items: const <DropdownMenuItem<String>>[
                                    DropdownMenuItem<String>(
                                      value: 'org',
                                      child: Text('原图归档'),
                                    ),
                                    DropdownMenuItem<String>(
                                      value: 'res',
                                      child: Text('重采样归档'),
                                    ),
                                  ],
                                  onChanged: (String? v) {
                                    if (v != null) {
                                      setState(() => quality = v);
                                    }
                                  },
                                ),
                              ],
                            )
                          : const SizedBox(
                              key: ValueKey<String>('mode_auto'),
                              width: double.infinity,
                              height: 0,
                            ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );

    final Finder section = find.byType(ChoiceSectionTransition);
    expect(
      find.descendant(of: section, matching: find.byType(AnimatedSize)),
      findsNothing,
    );

    await tester.tap(find.text('切换模式'));
    await tester.pump();
    expect(find.text('原图归档'), findsOneWidget);
    expect(
      find.descendant(of: section, matching: find.byType(AnimatedSize)),
      findsNothing,
    );
    final Finder field = find.byType(ChoiceField<String>);
    expect(
      tester
          .widget<AnimatedRotation>(
            find.descendant(of: field, matching: find.byType(AnimatedRotation)),
          )
          .duration,
      Duration.zero,
    );
    expect(
      tester
          .widget<AnimatedSwitcher>(
            find.descendant(of: field, matching: find.byType(AnimatedSwitcher)),
          )
          .duration,
      Duration.zero,
    );

    await tester.tap(find.byType(ChoiceField<String>));
    await tester.pump();
    expect(find.text('重采样归档'), findsOneWidget);

    await tester.tap(find.text('重采样归档').last);
    await tester.pump();
    await tester.pump();
    expect(quality, 'res');
  });

  testWidgets(
    'handles long text, long lists, compact rows, and narrow/wide viewports without overflow',
    (WidgetTester tester) async {
      addTearDown(tester.view.reset);

      for (final Size viewport in const <Size>[
        Size(320, 480),
        Size(1200, 800),
      ]) {
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;

        int? selected = 25;
        String? compactAccount = 'account_very_long_name_for_header_pill_test';
        final List<DropdownMenuItem<int>> longItems =
            List<DropdownMenuItem<int>>.generate(
              40,
              (int i) => DropdownMenuItem<int>(
                value: i,
                child: Text('超长选项标题 #$i - 用于验证宽屏与窄屏下的文本截断和长列表滚动约束不溢出'),
              ),
            );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListView(
                padding: const EdgeInsets.all(16),
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      const Expanded(
                        child: Text(
                          '从站点导入',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      StatefulBuilder(
                        builder: (BuildContext context, StateSetter setState) {
                          return ChoiceField<String>(
                            compact: true,
                            isExpanded: false,
                            isDense: true,
                            value: compactAccount,
                            items: <DropdownMenuItem<String>>[
                              DropdownMenuItem<String>(
                                value: 'account_very_long_name_for_header_pill_test',
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(maxWidth: 150),
                                  child: Text(
                                    'account_very_long_name_for_header_pill_test',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ),
                              DropdownMenuItem<String>(
                                value: 'second_account',
                                child: Text('second_account'),
                              ),
                            ],
                            onChanged: (String? v) =>
                                setState(() => compactAccount = v),
                          );
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 160),
                  StatefulBuilder(
                    builder: (BuildContext context, StateSetter setState) {
                      return ChoiceField<int>(
                        value: selected,
                        decoration: const InputDecoration(labelText: '长列表选择'),
                        items: longItems,
                        onChanged: (int? v) => setState(() => selected = v),
                      );
                    },
                  ),
                  const SizedBox(height: 300),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.tap(find.byType(ChoiceField<int>));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final Finder nextItem = find.textContaining('#26').last;
        await tester.ensureVisible(nextItem);
        await tester.pumpAndSettle();
        await tester.tap(nextItem);
        await tester.pumpAndSettle();

        expect(selected, 26);
        expect(tester.takeException(), isNull);
      }
    },
  );
}
