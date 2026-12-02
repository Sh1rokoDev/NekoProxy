import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nekoproxy/app/app.dart';
import 'package:nekoproxy/app/app_scope.dart';
import 'package:nekoproxy/app/theme.dart';
import 'package:nekoproxy/app/widgets.dart';
import 'package:nekoproxy/data/app_storage.dart';
import 'package:nekoproxy/domain/models.dart';
import 'package:nekoproxy/features/tools/advanced_page.dart';
import 'package:nekoproxy/features/tools/dns_page.dart';
import 'package:nekoproxy/features/tools/ingress_page.dart';
import 'package:nekoproxy/features/tools/tools_page.dart';
import 'package:nekoproxy/runtime/android_runtime.dart';
import 'package:nekoproxy/runtime/runtime_client.dart';
import 'package:nekoproxy/state/app_controller.dart';

void main() {
  testWidgets('DNS 编辑和查询均保留草稿，点击保存后统一提交', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 1100);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final storage = _MemoryStorage(AppPaths.forDirectory('.'));
    final controller = _DnsController()..storage = storage;
    controller.snapshot.subscriptions.add(
      Subscription(
        id: 'fixture',
        name: '测试',
        nodes: [
          ProxyNode(
            id: 'dns-test',
            name: '东京节点',
            tag: 'dns-test',
            outbound: {'type': 'socks'},
          ),
        ],
      ),
    );
    addTearDown(controller.dispose);
    final initialDns = controller.settings.dnsOrDefault.toJson();
    await tester.pumpWidget(
      AppScope(
        controller: controller,
        child: const MaterialApp(home: DnsPage()),
      ),
    );
    final row = find.widgetWithText(SwitchRow, 'DNS 遵循路由');
    expect(tester.widget<SwitchRow>(row).value, isFalse);
    await tester.tap(find.descendant(of: row, matching: find.byType(Switch)));
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchRow>(row).value, isTrue);
    expect(storage.writes, 0);
    final textFields = find.byType(TextField);
    await tester.enterText(textFields.first, '192.0.2.53');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(storage.writes, 0);
    await tester.enterText(textFields.at(1), '192.0.2.54');
    await tester.tap(textFields.first);
    await tester.pumpAndSettle();
    expect(storage.writes, 0);
    final strategy = find.byType(DropdownButtonFormField<String>);
    await tester.tap(strategy);
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅 IPv4').last);
    await tester.pumpAndSettle();
    expect(find.text('仅 IPv4').hitTestable(), findsOneWidget);
    expect(controller.settings.dnsOrDefault.toJson(), initialDns);
    final save = find.widgetWithText(FloatingActionButton, '保存并应用');
    final savePosition = tester.getTopLeft(save);
    await tester.enterText(textFields.at(1), '192.0.2.55');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('暂无域名分流规则'), findsOneWidget);
    expect(find.text('查询使用已保存的 DNS 配置。'), findsNothing);
    final query = find.widgetWithText(OutlinedButton, '查询');
    final domain = find.widgetWithText(TextField, '测试域名');
    final scrollView = find.byType(SingleChildScrollView);
    final scroll = tester
        .state<ScrollableState>(
          find
              .descendant(of: scrollView, matching: find.byType(Scrollable))
              .first,
        )
        .position;
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pump();
    expect(tester.getTopLeft(save), savePosition);
    expect(
      tester.getBottomRight(query).dy,
      lessThan(tester.getTopLeft(save).dy),
    );
    expect(tester.getCenter(query).dy, closeTo(tester.getCenter(domain).dy, 1));
    expect(
      tester.getRect(query).left,
      greaterThan(tester.getRect(domain).right),
    );
    await tester.enterText(domain, 'probe.example');
    await tester.pumpAndSettle();
    await tester.ensureVisible(query);
    await tester.tap(query);
    await tester.pumpAndSettle();
    expect(controller.queriedHost, 'probe.example');
    expect(controller.queriedDns, initialDns);
    expect(controller.settings.dnsOrDefault.toJson(), initialDns);
    expect(storage.writes, 0);
    final outbound = find.text('出口节点');
    final node = find.widgetWithText(SelectableText, '东京节点');
    expect(
      tester.getTopLeft(node).dx,
      greaterThan(tester.getTopLeft(outbound).dx),
    );
    expect(find.text('代理 DNS'), findsWidgets);
    expect(find.text('解析地址'), findsOneWidget);
    expect(
      find.widgetWithText(SelectableText, '192.0.2.10\n2001:db8::10'),
      findsOneWidget,
    );
    expect(find.text('沿用原设置'), findsNothing);
    expect(find.text('统一直连'), findsNothing);

    tester.view.physicalSize = const Size(360, 1100);
    await tester.pumpAndSettle();
    await tester.ensureVisible(node);
    expect(
      tester.getRect(query).top,
      greaterThan(tester.getRect(domain).bottom),
    );
    expect(tester.getSize(query).width, tester.getSize(domain).width);
    expect(
      tester.getTopLeft(node).dy,
      greaterThan(tester.getBottomLeft(outbound).dy),
    );

    await tester.tap(save);
    await tester.pumpAndSettle();
    final saved = {
      ...initialDns,
      'directServer': '192.0.2.53',
      'proxyServer': '192.0.2.55',
      'strategy': 'ipv4_only',
      'upstreamRouting': 'followRules',
    };
    expect(storage.writes, 1);
    expect(storage.saved?.settings.dnsOrDefault.toJson(), saved);
    expect(controller.settings.dnsOrDefault.toJson(), saved);
    expect(find.text('解析地址'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('运行参数和本地监听页的悬浮操作随窗口适配并固定在底部', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(640, 460);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final controller = AppController();
    addTearDown(controller.dispose);
    final save = find.widgetWithText(FloatingActionButton, '保存并应用');
    final preview = find.widgetWithText(FloatingActionButton, '查看生成配置');

    void expectPreviewAboveSave() {
      final previewBounds = tester.getRect(preview);
      final saveBounds = tester.getRect(save);
      expect(previewBounds.bottom, lessThan(saveBounds.top));
      expect(previewBounds.right, saveBounds.right);
      expect(preview.hitTestable(), findsOneWidget);
    }

    for (final page in [const AdvancedPage(), const IngressPage()]) {
      tester.view.physicalSize = const Size(640, 460);
      await tester.pumpWidget(
        AppScope(
          controller: controller,
          child: MaterialApp(home: page),
        ),
      );
      await tester.pumpAndSettle();
      final position = tester.getTopLeft(save);
      if (page is AdvancedPage) {
        expectPreviewAboveSave();
      }

      final scrollView = find.byType(SingleChildScrollView);
      expect(tester.getRect(scrollView).bottom, 460);
      final scroll = tester
          .state<ScrollableState>(
            find
                .descendant(of: scrollView, matching: find.byType(Scrollable))
                .first,
          )
          .position;
      await tester.dragFrom(
        Offset(48, tester.getCenter(save).dy),
        const Offset(0, -120),
      );
      await tester.pumpAndSettle();
      expect(scroll.pixels, greaterThan(0));
      expect(tester.getTopLeft(save), position);
      expect(save.hitTestable(), findsOneWidget);

      tester.view.physicalSize = const Size(320, 460);
      await tester.pumpAndSettle();
      expect(save.hitTestable(), findsOneWidget);
      if (page is AdvancedPage) {
        expectPreviewAboveSave();
      }
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('运行参数和本地监听设置仅在点击保存后写入', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final storage = _MemoryStorage(AppPaths.forDirectory('.'));
    final controller = _NonAndroidController()..storage = storage;
    addTearDown(controller.dispose);

    Future<void> open(Widget page) => tester.pumpWidget(
      AppScope(
        controller: controller,
        child: MaterialApp(home: page),
      ),
    );

    Future<void> edit(String label, String value, String toggle) async {
      await tester.enterText(find.widgetWithText(TextField, label), value);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.tap(find.widgetWithText(SwitchRow, toggle));
      await tester.pumpAndSettle();
    }

    final save = find.widgetWithText(FloatingActionButton, '保存并应用');
    final initialAdvanced = controller.settings.advancedOrDefault.toJson();
    await open(const AdvancedPage());
    await edit('测速 URL', 'https://test.example/', '切换时中断现有入站连接');
    expect(storage.writes, 0);
    expect(controller.settings.advancedOrDefault.toJson(), initialAdvanced);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(storage.writes, 1);
    expect(
      storage.saved?.settings.advancedOrDefault.urlTestUrl,
      'https://test.example/',
    );
    expect(
      storage.saved?.settings.advancedOrDefault.interruptExistingConnections,
      isNot(initialAdvanced['interruptExistingConnections']),
    );

    final initialInbound = controller.settings.inboundOrDefault.toJson();
    await open(const IngressPage());
    await edit('混合端口（HTTP + SOCKS）', '2088', '允许局域网访问');
    expect(storage.writes, 1);
    expect(controller.settings.inboundOrDefault.toJson(), initialInbound);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(storage.writes, 2);
    expect(storage.saved?.settings.inboundOrDefault.localPort, 2088);
    expect(storage.saved?.settings.inboundOrDefault.allowLan, isTrue);
  });

  testWidgets('离开 DNS 页面会丢弃引导和规则草稿', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 1100);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final storage = _MemoryStorage(AppPaths.forDirectory('.'));
    final controller = _DnsController()..storage = storage;
    addTearDown(controller.dispose);
    const original = DnsRule(
      match: DnsMatch.domain,
      value: 'original.example',
      target: DnsTarget.direct,
    );
    controller.settings.dnsOrDefault.rules = [original];
    final initial = controller.settings.dnsOrDefault.toJson();
    await tester.pumpWidget(
      AppScope(
        controller: controller,
        child: const MaterialApp(home: SizedBox.shrink()),
      ),
    );
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));

    Future<void> open() async {
      navigator.push<void>(MaterialPageRoute(builder: (_) => const DnsPage()));
      await tester.pumpAndSettle();
    }

    Future<void> confirmRule(String value) async {
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, '匹配值'), value);
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
    }

    await open();
    final bootstrap = find
        .descendant(
          of: find.byType(ExpansionTile),
          matching: find.byType(ListTile),
        )
        .first;
    await tester.tap(bootstrap);
    await tester.pumpAndSettle();
    final bootstrapServer = find.widgetWithText(TextField, 'DNS 服务器域名解析');
    await tester.enterText(bootstrapServer, '192.0.2.53');
    await tester.tap(bootstrap);
    await tester.pumpAndSettle();
    expect(storage.writes, 0);

    final add = find.widgetWithText(TextButton, '新增规则');
    await tester.ensureVisible(add);
    await tester.tap(add);
    await confirmRule('added.example');
    expect(find.text('added.example'), findsOneWidget);

    final originalRow = find.widgetWithText(ListTile, original.value);
    await tester.ensureVisible(originalRow);
    await tester.tap(find.text(original.value));
    await confirmRule('edited.example');
    final editedRow = find.widgetWithText(ListTile, 'edited.example');
    await tester.ensureVisible(editedRow);
    await tester.tap(
      find.descendant(of: editedRow, matching: find.byTooltip('域名规则操作')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.text('edited.example'), findsNothing);
    expect(controller.settings.dnsOrDefault.toJson(), initial);
    expect(storage.writes, 0);

    navigator.pop();
    await tester.pumpAndSettle();
    await open();
    expect(find.text('added.example'), findsNothing);
    expect(originalRow, findsOneWidget);
    expect(controller.settings.dnsOrDefault.toJson(), initial);
    expect(storage.writes, 0);
  });

  testWidgets('DNS 规则单行展示，窄屏放大时仍可切换和拖动排序', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 1000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    const custom = DnsRule(
      match: DnsMatch.domainSuffix,
      value: 'long-domain-name-to-exercise-the-narrow-rule-list.example',
      target: DnsTarget.custom,
      server: 'https://long-dns-resolver-name.example/dns-query',
    );
    const inactive = DnsRule(
      match: DnsMatch.domain,
      value: 'inactive.example',
      target: DnsTarget.proxy,
      enabled: false,
    );
    final storage = _MemoryStorage(AppPaths.forDirectory('.'));
    final controller = _DnsController()
      ..storage = storage
      ..matchedRule = 1;
    controller.settings.dnsOrDefault.rules = [custom, inactive];
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      AppScope(
        controller: controller,
        child: MaterialApp(
          theme: buildAppTheme(Brightness.light, Colors.teal),
          darkTheme: buildAppTheme(Brightness.dark, Colors.teal),
          home: const DnsPage(),
        ),
      ),
    );

    final customRow = find.widgetWithText(ListTile, custom.value);
    final inactiveRow = find.widgetWithText(ListTile, inactive.value);
    final target = find.text('自定义 DNS');
    final match = find.text('域名后缀');
    final value = find.descendant(
      of: customRow,
      matching: find.text(custom.value),
    );
    final customSwitch = find.descendant(
      of: customRow,
      matching: find.byType(Switch),
    );
    final inactiveSwitch = find.descendant(
      of: inactiveRow,
      matching: find.byType(Switch),
    );
    expect(find.text('按列表顺序匹配，使用首条命中规则指定的 DNS。'), findsNothing);
    expect(find.byTooltip('自定义 DNS · ${custom.server}'), findsOne);
    expect(tester.getCenter(target).dx, lessThan(tester.getCenter(match).dx));
    expect(tester.getCenter(match).dx, lessThan(tester.getCenter(value).dx));
    expect(tester.getCenter(target).dy, closeTo(tester.getCenter(value).dy, 1));
    expect(tester.getCenter(match).dy, closeTo(tester.getCenter(value).dy, 1));
    expect(tester.widget<Switch>(customSwitch).value, isTrue);
    expect(tester.widget<Switch>(inactiveSwitch).value, isFalse);
    expect(find.text('未验证'), findsNothing);

    final host = find.widgetWithText(TextField, '测试域名');
    final query = find.text('查询');
    await tester.ensureVisible(query);
    await tester.enterText(host, custom.value);
    await tester.tap(query);
    await tester.pumpAndSettle();
    expect(find.text('命中规则'), findsOne);
    expect(find.text('已验证'), findsNothing);

    tester.view.physicalSize = const Size(320, 800);
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    await tester.pumpAndSettle();

    final add = find.widgetWithText(TextButton, '新增规则');
    await tester.ensureVisible(add);
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(find.text('新增 DNS 规则'), findsOne);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    final menu = find.descendant(
      of: customRow,
      matching: find.byTooltip('域名规则操作'),
    );
    expect(tester.widget<Text>(value).maxLines, 1);
    expect(tester.widget<Text>(value).overflow, TextOverflow.ellipsis);
    expect(
      tester.getCenter(customSwitch).dx,
      greaterThan(tester.getCenter(menu).dx),
    );
    await tester.ensureVisible(customSwitch);
    await tester.tap(customSwitch);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(customSwitch).value, isFalse);
    expect(controller.settings.dnsOrDefault.rules.first.enabled, isTrue);
    expect(storage.writes, 0);

    await tester.ensureVisible(menu);
    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(find.text('停用'), findsNothing);
    expect(find.text('上移'), findsNothing);
    expect(find.text('下移'), findsNothing);
    expect(find.text('编辑'), findsOne);
    expect(find.text('删除'), findsOne);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    final customHandle = find.descendant(
      of: customRow,
      matching: find.byIcon(Icons.drag_indicator_rounded),
    );
    final inactiveHandle = find.descendant(
      of: inactiveRow,
      matching: find.byIcon(Icons.drag_indicator_rounded),
    );
    final roundedDragRow = find.ancestor(
      of: customRow,
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is ClipRRect &&
            widget.borderRadius ==
                const BorderRadius.all(Radius.circular(12)) &&
            widget.clipBehavior == Clip.antiAlias,
      ),
    );
    Future<void> dragFirstRuleBelowSecond() async {
      await Scrollable.ensureVisible(
        tester.element(customHandle),
        alignment: 0.4,
      );
      await tester.pumpAndSettle();
      expect(roundedDragRow, findsNothing);
      expect(customHandle.hitTestable(), findsOne);
      final start = tester.getCenter(customHandle);
      final end = Offset(start.dx, tester.getCenter(inactiveHandle).dy + 16);
      final gesture = await tester.startGesture(start);
      for (var step = 1; step <= 10; step++) {
        await gesture.moveTo(start + (end - start) * (step / 10));
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(roundedDragRow, findsOne);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(roundedDragRow, findsNothing);
    }

    storage.fail = true;
    await dragFirstRuleBelowSecond();
    expect(find.text('Bad state: test save failure'), findsNothing);
    expect(
      tester.getCenter(inactiveHandle).dy,
      lessThan(tester.getCenter(customHandle).dy),
    );
    expect(
      controller.settings.dnsOrDefault.rules.map((rule) => rule.toJson()),
      [custom.toJson(), inactive.toJson()],
    );
    expect(storage.writes, 0);

    final save = find.widgetWithText(FloatingActionButton, '保存并应用');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.text('Bad state: test save failure'), findsOne);
    expect(storage.saved, isNull);
    expect(
      controller.settings.dnsOrDefault.rules.map((rule) => rule.toJson()),
      [custom.toJson(), inactive.toJson()],
    );
    expect(tester.widget<Switch>(customSwitch).value, isFalse);
    expect(
      tester.getCenter(inactiveHandle).dy,
      lessThan(tester.getCenter(customHandle).dy),
    );

    storage.fail = false;
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(storage.writes, 1);
    expect(
      storage.saved?.settings.dnsOrDefault.rules.map((rule) => rule.toJson()),
      [
        inactive.toJson(),
        {...custom.toJson(), 'enabled': false},
      ],
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('DNS 非规则模式灰化规则开关，命中规则的测试结果显示提示', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 1000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    const rule = DnsRule(
      match: DnsMatch.domainSuffix,
      value: 'rule-mode.example',
      target: DnsTarget.direct,
    );
    final storage = _MemoryStorage(AppPaths.forDirectory('.'));
    final controller = _DnsController()
      ..storage = storage
      ..matchedRule = 1;
    controller.settings
      ..splitMode = SplitMode.direct
      ..dnsOrDefault.rules = [rule];
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      AppScope(
        controller: controller,
        child: MaterialApp(
          theme: buildAppTheme(Brightness.light, Colors.teal),
          darkTheme: buildAppTheme(Brightness.dark, Colors.teal),
          home: const DnsPage(),
        ),
      ),
    );

    final ruleRow = find.widgetWithText(ListTile, rule.value);
    final toggle = find.descendant(of: ruleRow, matching: find.byType(Switch));
    final scheme = Theme.of(tester.element(ruleRow)).colorScheme;
    expect(find.text('DNS分流规则'), findsOneWidget);
    expect(find.text('规则模式下开启 DNS 分流时生效。'), findsNothing);
    expect(find.text('未启用规则模式，DNS分流规则不生效'), findsNothing);
    expect(tester.widget<Switch>(toggle).value, isTrue);
    expect(tester.widget<Switch>(toggle).onChanged, isNotNull);
    expect(
      tester.widget<Switch>(toggle).activeThumbColor,
      scheme.onSurfaceVariant,
    );
    expect(
      tester.widget<Switch>(toggle).activeTrackColor,
      scheme.surfaceContainerHighest,
    );

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(toggle).value, isFalse);
    expect(controller.settings.dnsOrDefault.rules.single.enabled, isTrue);
    expect(storage.writes, 0);

    await tester.enterText(find.widgetWithText(TextField, '测试域名'), rule.value);
    controller.settings.dnsOrDefault.dnsRouting = false;
    controller.notifyListeners();
    await tester.pumpAndSettle();
    final query = find.widgetWithText(OutlinedButton, '查询');
    await tester.ensureVisible(query);
    await tester.tap(query);
    await tester.pumpAndSettle();
    final warning = find.text('未启用规则模式，DNS分流规则不生效');
    expect(warning, findsNothing);

    controller.settings.dnsOrDefault.dnsRouting = true;
    controller.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(query);
    await tester.pumpAndSettle();
    expect(warning, findsOneWidget);
    expect(find.text('命中规则'), findsOneWidget);

    controller.settings.splitMode = SplitMode.rule;
    controller.notifyListeners();
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(toggle).activeThumbColor, isNull);
    expect(tester.widget<Switch>(toggle).activeTrackColor, isNull);

    await tester.tap(query);
    await tester.pumpAndSettle();
    expect(warning, findsNothing);
    expect(find.text('命中规则'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('DNS 非规则模式未返回规则索引时仍提示本应命中的规则', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 1000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    const rule = DnsRule(
      match: DnsMatch.domainSuffix,
      value: 'cc.cd',
      target: DnsTarget.proxy,
    );
    final controller = _DnsController()
      ..storage = _MemoryStorage(AppPaths.forDirectory('.'))
      ..matchedRule = null;
    controller.settings
      ..splitMode = SplitMode.direct
      ..dnsOrDefault.rules = [rule];
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      AppScope(
        controller: controller,
        child: MaterialApp(home: const DnsPage()),
      ),
    );

    await tester.enterText(find.widgetWithText(TextField, '测试域名'), 'cc.cd');
    final query = find.widgetWithText(OutlinedButton, '查询');
    await tester.ensureVisible(query);
    await tester.tap(query);
    await tester.pumpAndSettle();

    expect(find.text('命中规则'), findsNothing);
    expect(find.text('未启用规则模式，DNS分流规则不生效'), findsOneWidget);

    controller.settings.splitMode = SplitMode.rule;
    controller.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(query);
    await tester.pumpAndSettle();
    expect(find.text('未启用规则模式，DNS分流规则不生效'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('旧设置和无效的界面缩放使用默认值，合法档位可以往返保存', () {
    expect(AppSettings.fromJson({}).uiScalePercent, 100);
    for (final value in [0, 126, 101, '115']) {
      expect(
        AppSettings.fromJson({'uiScalePercent': value}).uiScalePercent,
        100,
      );
    }
    final settings = AppSettings(uiScalePercent: 115);
    expect(AppSettings.fromJson(settings.toJson()).uiScalePercent, 115);
  });

  testWidgets('主题入口打开居中弹窗，深浅、强调色和缩放保存并更新应用', (tester) async {
    final storage = _MemoryStorage(AppPaths.forDirectory('.'));
    final controller = _NonAndroidController()..storage = storage;
    addTearDown(controller.dispose);
    await tester.pumpWidget(NekoProxyApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('更多'));
    await tester.pumpAndSettle();

    final button = find.widgetWithText(TextButton, '主题');
    final buttonWidth = tester.getSize(button).width;
    await tester.tap(button);
    await tester.pumpAndSettle();

    final dialog = find.byType(Dialog);
    final panel = find
        .descendant(of: dialog, matching: find.byType(Material))
        .first;
    final navigator = find.byType(Navigator);
    final pageCenter = tester.getCenter(navigator);
    final pageWidth = tester.getSize(navigator).width;
    expect(tester.getCenter(panel), pageCenter);
    expect(tester.getSize(panel).width, lessThan(400));
    expect(tester.getSize(panel).height, lessThan(260));
    final mode = find.byType(SlidingSegmentedControl<ThemePreference>);
    final modeControl = tester.widget<SlidingSegmentedControl<ThemePreference>>(
      mode,
    );
    expect(modeControl.selected, ThemePreference.system);
    expect(modeControl.axis, Axis.horizontal);
    void expectSharedSegmentStyle() {
      final scheme = Theme.of(tester.element(panel)).colorScheme;
      expect(Theme.of(tester.element(mode)).colorScheme, scheme);
      expect(modeControl.cornerRadius, 16);
      final highlight = find.descendant(
        of: mode,
        matching: find.byKey(const ValueKey('segment-highlight')),
      );
      expect(
        (tester
                    .widget<DecoratedBox>(
                      find
                          .descendant(
                            of: highlight,
                            matching: find.byType(DecoratedBox),
                          )
                          .first,
                    )
                    .decoration
                as BoxDecoration)
            .color,
        scheme.secondaryContainer,
      );
      expect(
        _contrastRatio(scheme.onSecondaryContainer, scheme.secondaryContainer),
        greaterThanOrEqualTo(4.5),
      );
    }

    expectSharedSegmentStyle();
    final holding = await tester.startGesture(
      tester.getCenter(find.text('跟随系统')),
    );
    await tester.pumpAndSettle();
    expectSharedSegmentStyle();
    await holding.cancel();
    await tester.pumpAndSettle();
    for (final icon in [
      Icons.monitor_outlined,
      Icons.light_mode_outlined,
      Icons.dark_mode_outlined,
    ]) {
      expect(
        find.descendant(of: mode, matching: find.byIcon(icon)),
        findsOneWidget,
      );
    }
    final swatchRow = tester.getCenter(find.bySemanticsLabel('青')).dy;
    for (final name in ['青', '蓝', '紫', '红', '绿']) {
      final swatch = find.bySemanticsLabel(name);
      expect(swatch, findsOneWidget);
      expect(tester.getCenter(swatch).dy, swatchRow);
    }
    for (final name in ['靛', '玫红', '橙', '橄榄', '石墨']) {
      expect(find.bySemanticsLabel(name), findsNothing);
    }

    await tester.tap(find.text('深色'));
    await tester.pumpAndSettle();
    expect(storage.saved?.settings.theme, ThemePreference.dark);
    expect(Theme.of(tester.element(panel)).brightness, Brightness.dark);
    expectSharedSegmentStyle();

    await tester.tap(find.bySemanticsLabel('蓝'));
    await tester.pumpAndSettle();
    expect(storage.saved?.settings.seedColor, 0xFF2563EB);
    expect(find.byType(Dialog), findsOneWidget);

    final slider = find.byType(Slider);
    final writes = storage.writes;
    final gesture = await tester.startGesture(tester.getCenter(slider));
    await gesture.moveBy(Offset(tester.getSize(slider).width / 2, 0));
    await tester.pump();
    expect(find.text('125%'), findsOneWidget);
    expect(storage.writes, writes);
    expect(controller.settings.uiScalePercent, 100);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(storage.writes, writes + 1);
    expect(storage.saved?.settings.uiScalePercent, 125);
    expect(MediaQuery.sizeOf(tester.element(panel)).width, pageWidth / 1.25);
    expect(tester.getCenter(panel), pageCenter);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(tester.getRect(button).width, closeTo(buttonWidth * 1.25, 0.01));
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(slider).value, 125);
  });

  testWidgets('窄屏放大时主题控件仍可用，保存失败可重试', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 520);
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final storage = _MemoryStorage(AppPaths.forDirectory('.'))..fail = true;
    final controller = _NonAndroidController()..storage = storage;
    controller.settings
      ..uiScalePercent = 125
      ..seedColor = 0xFF4F46E5;
    addTearDown(controller.dispose);
    await tester.pumpWidget(NekoProxyApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('更多'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '主题'));
    await tester.pumpAndSettle();
    final mode = tester.widget<SlidingSegmentedControl<ThemePreference>>(
      find.byType(SlidingSegmentedControl<ThemePreference>),
    );
    expect(mode.axis, Axis.vertical);
    await tester.tap(find.text('深色'));
    await tester.pumpAndSettle();
    expect(controller.settings.theme, ThemePreference.system);
    expect(find.text('主题设置保存失败，请重试。'), findsOneWidget);

    storage.fail = false;
    await tester.tap(find.text('深色'));
    await tester.pumpAndSettle();
    expect(storage.saved?.settings.theme, ThemePreference.dark);
    expect(storage.saved?.settings.seedColor, 0xFF4F46E5);
    expect(find.text('主题设置保存失败，请重试。'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('安卓常规设置可切换并保存 CPU 唤醒锁', (tester) async {
    final paths = AppPaths.forDirectory('.');
    final storage = _MemoryStorage(paths);
    final controller = _AndroidController()
      ..storage = storage
      ..runtime = AndroidRuntimeClient(paths);
    addTearDown(controller.dispose);
    const channel = MethodChannel('nekoproxy/runtime');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final applied = <bool>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'setCpuWakeLockEnabled');
      applied.add(call.arguments as bool);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(
      AppScope(
        controller: controller,
        child: const MaterialApp(home: Scaffold(body: ToolsPage())),
      ),
    );
    final label = find.text('获取 CPU 唤醒锁');
    expect(find.text('代理运行时保持 CPU 唤醒，可能增加耗电'), findsNothing);
    final y = tester.getCenter(label).dy;
    expect(y, greaterThan(tester.getCenter(find.text('启动时自动连接')).dy));
    expect(y, lessThan(tester.getCenter(find.text('规则集自动更新')).dy));
    expect(AppSettings.fromJson({}).cpuWakeLockEnabled, isFalse);

    for (final enabled in [true, false]) {
      await tester.tap(label);
      await tester.pumpAndSettle();
      expect(controller.settings.cpuWakeLockEnabled, enabled);
      expect(storage.saved?.settings.cpuWakeLockEnabled, enabled);
    }
    expect(applied, [true, false]);
  });

  testWidgets('其他平台不显示 CPU 唤醒锁开关', (tester) async {
    final controller = _NonAndroidController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      AppScope(
        controller: controller,
        child: const MaterialApp(home: Scaffold(body: ToolsPage())),
      ),
    );
    expect(find.text('获取 CPU 唤醒锁'), findsNothing);
  });
}

class _AndroidController extends AppController {
  @override
  bool get isAndroid => true;
}

class _DnsController extends _NonAndroidController {
  String? queriedHost;
  Map<String, dynamic>? queriedDns;
  int? matchedRule;

  @override
  Future<DnsProbeResult> testDns(String host) async {
    queriedHost = host;
    queriedDns = settings.dnsOrDefault.toJson();
    return DnsProbeResult.fromJson({
      'server': 'dns-proxy',
      'outbound': 'node-dns-test',
      'rule': matchedRule,
      'ips': ['192.0.2.10', '2001:db8::10'],
    });
  }
}

class _NonAndroidController extends AppController {
  @override
  bool get isAndroid => false;
}

class _MemoryStorage extends AppStorage {
  _MemoryStorage(super.paths);

  AppSnapshot? saved;
  int writes = 0;
  bool fail = false;

  @override
  Future<void> save(AppSnapshot snapshot) async {
    if (fail) throw StateError('test save failure');
    writes++;
    saved = AppSnapshot.fromJson(snapshot.toJson());
  }
}

double _contrastRatio(Color foreground, Color background) {
  final foregroundLuminance = foreground.computeLuminance();
  final backgroundLuminance = background.computeLuminance();
  final lighter = math.max(foregroundLuminance, backgroundLuminance);
  final darker = math.min(foregroundLuminance, backgroundLuminance);
  return (lighter + 0.05) / (darker + 0.05);
}
