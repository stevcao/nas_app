import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nas_app/main.dart';

void main() {
  testWidgets('phone connection form validates missing NAS address', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(375, 667));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const NasApp());
    expect(find.text('连接 NAS'), findsOneWidget);
    await tester.tap(find.text('检查连接'));
    await tester.pump();
    expect(find.text('请输入NAS 地址'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('desktop connection view fits wide window', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1050, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const NasApp());
    expect(find.text('访问局域网中的个人空间与共享文件。'), findsOneWidget);
    await tester.enterText(
      find.byType(TextFormField),
      'http://192.168.1.10:8090',
    );
    await tester.pump();
    expect(find.textContaining('明文发送'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
