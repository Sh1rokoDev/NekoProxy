import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nekoproxy/app/app_scope.dart';
import 'package:nekoproxy/app/theme.dart';
import 'package:nekoproxy/data/app_storage.dart';
import 'package:nekoproxy/domain/config_compiler.dart';
import 'package:nekoproxy/domain/models.dart';
import 'package:nekoproxy/features/tools/advanced_page.dart';
import 'package:nekoproxy/features/tools/config_page.dart';
import 'package:nekoproxy/state/app_controller.dart';

void main() {
  testWidgets('高级配置内容直接承接标题栏留白，不重复增加顶部间距', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1230, 835));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = AppController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light, Colors.teal),
        home: AppScope(controller: controller, child: const ConfigPage()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('覆盖'));
    await tester.pumpAndSettle();
    final format = find.ancestor(
      of: find.text('格式化'),
      matching: find.byType(OutlinedButton),
    );
    expect(
      tester.getRect(format).top,
      closeTo(tester.getRect(find.byType(AppBar)).bottom, 0.01),
    );
  });

  test('旧路由扩展不再生效，完整配置草稿保留', () async {
    final prior = AppSnapshot.empty().toJson()
      ..['version'] = 2
      ..['advancedJson'] = {
        'log': {'level': 'info'},
      }
      ..['customConfig'] = '{"outbounds":[]}'
      ..['useCustomConfig'] = true;
    final controller = AppController()
      ..snapshot = AppSnapshot.fromJson(prior)
      ..storage = _MemoryStorage(fail: true);
    addTearDown(controller.dispose);
    expect(controller.snapshot.advancedConfigMode, AdvancedConfigMode.off);
    expect(controller.snapshot.customConfig, prior['customConfig']);
    await expectLater(
      controller.saveAdvancedConfig(AdvancedConfigMode.override, '{}'),
      throwsFormatException,
    );
    await expectLater(
      controller.saveAdvancedConfig(
        AdvancedConfigMode.override,
        '{"outbounds":[]}',
      ),
      throwsStateError,
    );
    expect(controller.snapshot.advancedConfigMode, AdvancedConfigMode.off);
    expect(controller.snapshot.customConfig, prior['customConfig']);
  });

  testWidgets('窄屏可启用完整 JSON，再切回托管路由', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final storage = _MemoryStorage();
    final controller = AppController()..storage = storage;
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: AppScope(controller: controller, child: const ConfigPage()),
      ),
    );
    expect(find.text('扩展'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('覆盖'));
    await tester.pumpAndSettle();
    final editor = find.byType(TextField);
    await tester.enterText(editor, '{"outbounds":[]}');
    expect(storage.writes, 0);
    await tester.tap(find.text('保存并应用'));
    await tester.pumpAndSettle();
    expect(storage.writes, 1);
    expect(controller.snapshot.advancedConfigMode, AdvancedConfigMode.override);
    expect(find.text('载入完整配置'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存并应用'));
    await tester.pumpAndSettle();
    expect(storage.writes, 2);
    expect(controller.snapshot.advancedConfigMode, AdvancedConfigMode.off);
    expect(controller.snapshot.customConfig, '{"outbounds":[]}');
    expect(tester.takeException(), isNull);
  });
  testWidgets('配置预览和剪贴板共用脱敏结果，真实配置不受影响', (tester) async {
    final controller = _ConfigController();
    addTearDown(controller.dispose);
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });

    await tester.pumpWidget(
      MaterialApp(
        home: AppScope(controller: controller, child: const AdvancedPage()),
      ),
    );
    final open = find.text('查看生成配置');
    await tester.ensureVisible(open);
    await tester.tap(open);
    await tester.pumpAndSettle();
    final preview = tester
        .widget<SelectableText>(find.byType(SelectableText))
        .data;
    expect(preview, contains('fixture-node'));
    expect(preview, contains('<已隐藏>'));
    for (final value in _secretValues) {
      expect(preview, isNot(contains(value)));
      expect(controller.config.encoded, contains(value));
    }
    await tester.tap(find.text('复制脱敏配置'));
    await tester.pump();
    expect(copied, preview);
  });

  testWidgets('覆写编辑器确认后载入完整配置，拒绝保存脱敏预览', (tester) async {
    final controller = _ConfigController();
    final storage = controller.memoryStorage;
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: AppScope(controller: controller, child: const ConfigPage()),
      ),
    );
    await tester.tap(find.text('覆盖'));
    await tester.pumpAndSettle();
    final editor = find.byType(TextField);
    final load = find.text('载入完整配置');
    final prior = tester.widget<TextField>(editor).controller?.text;

    await tester.tap(load);
    await tester.pumpAndSettle();
    expect(find.textContaining('编辑器将显示节点密码和私钥'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(editor).controller?.text, prior);

    await tester.tap(load);
    await tester.pumpAndSettle();
    await tester.tap(find.text('载入'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(editor).controller?.text,
      controller.config.encoded,
    );
    expect(storage.writes, 0);
    expect(controller.snapshot.customConfig, prior);
    final save = find.text('保存并应用');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(storage.writes, 1);
    expect(controller.snapshot.customConfig, controller.config.encoded);
    ScaffoldMessenger.of(tester.element(editor))
      ..clearSnackBars()
      ..removeCurrentSnackBar();

    await tester.enterText(editor, jsonEncode(controller.config.redactedJson));
    await tester.tap(save);
    await tester.pump();
    expect(find.textContaining('脱敏占位符'), findsOneWidget);
    expect(controller.snapshot.customConfig, controller.config.encoded);
  });

  testWidgets('长 JSON 只在文本框内滚动，键盘弹出时文本框随页面缩小', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    tester.view.devicePixelRatio = 1;
    addTearDown(() => tester.binding.setSurfaceSize(null));
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    final controller = AppController();
    addTearDown(controller.dispose);
    final lines = List.generate(120, (index) => '  "field$index": $index');
    controller.snapshot.customConfig = '{\n${lines.join(',\n')}\n}';
    await tester.pumpWidget(
      MaterialApp(
        home: AppScope(controller: controller, child: const ConfigPage()),
      ),
    );

    final editor = find.byType(TextField);
    final scrollable = find.descendant(
      of: editor,
      matching: find.byType(Scrollable),
    );
    final toolbar = find.text('格式化');
    final save = find.text('保存并应用');
    for (final tab in ['覆盖']) {
      await tester.tap(find.text(tab));
      await tester.pumpAndSettle();
      final bounds = tester.getRect(editor);
      final toolbarPosition = tester.getTopLeft(toolbar);
      final savePosition = tester.getTopLeft(save);
      expect(bounds.bottom, lessThan(savePosition.dy));
      expect(find.byType(Scrollable), findsOneWidget);
      final scroll = tester.state<ScrollableState>(scrollable).position;
      expect(scroll.maxScrollExtent, greaterThan(0));

      await tester.drag(editor, const Offset(0, -120));
      await tester.pumpAndSettle();
      expect(scroll.pixels, greaterThan(0));
      expect(tester.getRect(editor), bounds);
      expect(tester.getTopLeft(toolbar), toolbarPosition);
      expect(tester.getTopLeft(save), savePosition);
    }

    final heightWithoutKeyboard = tester.getSize(editor).height;
    await tester.tap(editor);
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    await tester.pumpAndSettle();
    expect(tester.getSize(editor).height, lessThan(heightWithoutKeyboard));
    expect(tester.getSize(editor).height, greaterThan(0));
    expect(
      tester.getBottomLeft(editor).dy,
      lessThan(tester.getTopLeft(save).dy),
    );
    expect(tester.getBottomLeft(save).dy, lessThan(380));
    expect(tester.takeException(), isNull);
  });
}

const _secretValues = [
  'fixture-password',
  'fixture-user',
  'fixture-uuid',
  'fixture-auth',
  'fixture-key',
  'fixture-preshared',
  'fixture-bearer',
  'fixture-cookie',
  'fixture-url-login',
  'fixture-url-token',
  'fixture-url-path-token',
];

class _ConfigController extends AppController {
  _ConfigController() {
    storage = memoryStorage;
    snapshot
      ..useCustomConfig = true
      ..customConfig = '{"outbounds":[]}';
  }

  final memoryStorage = _MemoryStorage();

  late final config = CompiledConfig(
    json: _json,
    encoded: jsonEncode(_json),
    warnings: const [],
    nodeTags: const {},
    proxyGroupTag: 'proxy',
    custom: true,
  );

  static const _json = <String, dynamic>{
    'inbounds': [
      {
        'users': [
          {'password': 'fixture-password', 'username': 'fixture-user'},
        ],
        'auth_password': 'fixture-auth',
      },
    ],
    'outbounds': [
      {
        'tag': 'fixture-node',
        'uuid': 'fixture-uuid',
        'headers': {
          'Authorization': 'fixture-bearer',
          'Cookie': ['fixture-cookie'],
        },
      },
    ],
    'endpoints': [
      {
        'private_key': 'fixture-key',
        'peers': [
          {'pre_shared_key': 'fixture-preshared'},
        ],
      },
    ],
    'route': {
      'rule_set': [
        {'url': 'https://fixture-url-login@example.invalid/rules'},
        {'url': 'https://example.invalid/rules?access=fixture-url-token'},
        {'url': 'https://example.invalid/fixture-url-path-token/rules'},
      ],
    },
  };

  @override
  Future<CompiledConfig> compileForExport() async => config;
}

class _MemoryStorage extends AppStorage {
  _MemoryStorage({this.fail = false}) : super(AppPaths.forDirectory('.'));

  final bool fail;
  int writes = 0;

  @override
  Future<void> save(AppSnapshot snapshot) async {
    if (fail) throw StateError('保存失败');
    writes++;
  }
}
