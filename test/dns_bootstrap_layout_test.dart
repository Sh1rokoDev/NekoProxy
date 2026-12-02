import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nekoproxy/app/app_scope.dart';
import 'package:nekoproxy/app/theme.dart';
import 'package:nekoproxy/features/tools/dns_page.dart';
import 'package:nekoproxy/state/app_controller.dart';

void main() {
  testWidgets('引导解析整行可折叠，字段随窗口宽度和字号重排', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 1100);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final controller = AppController();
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

    final card = find.byType(ExpansionTile);
    final title = find.text('引导解析');
    final description = find.text('DNS 服务器与代理节点的域名解析');
    final fields = find.descendant(of: card, matching: find.byType(TextField));
    final resolver = find.widgetWithText(TextField, 'DNS 服务器域名解析');
    final resolverIp = find.widgetWithText(TextField, '引导 DNS 的连接 IP');
    expect(fields, findsNothing);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(fields, findsNWidgets(10));
    expect(find.text('引导服务器'), findsOneWidget);
    expect(find.text('上游 DNS 连接 IP'), findsOneWidget);
    expect(find.text('备用服务器'), findsOneWidget);
    expect(tester.getTopLeft(resolverIp).dy, tester.getTopLeft(resolver).dy);
    expect(
      tester.getTopLeft(resolverIp).dx,
      greaterThan(tester.getTopLeft(resolver).dx),
    );

    await tester.enterText(resolver, '192.0.2.53');
    await tester.tap(description);
    await tester.pumpAndSettle();
    expect(fields, findsNothing);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(resolver).controller?.text, '192.0.2.53');

    tester.view.physicalSize = const Size(320, 900);
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    await tester.pumpAndSettle();
    expect(fields, findsNWidgets(10));
    expect(tester.getTopLeft(resolverIp).dx, tester.getTopLeft(resolver).dx);
    expect(
      tester.getTopLeft(resolverIp).dy,
      greaterThan(tester.getBottomLeft(resolver).dy),
    );
    expect(tester.takeException(), isNull);
  });
}
