import 'package:example/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('首页提供三种支付入口', (tester) async {
    await tester.pumpWidget(const MyApp());
    for (final label in ['发起微信支付', '发起支付宝支付', '购买商品 (iOS)']) {
      expect(find.widgetWithText(ElevatedButton, label), findsOneWidget);
    }
  });
}
