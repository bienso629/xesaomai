import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:app_tai_xe/widgets/center_loading_overlay.dart';

void main() {
  testWidgets(
    'runWithLoadingDialog hiển thị loading, chặn bấm lặp và tự gỡ sau khi hoàn tất',
    (WidgetTester tester) async {
      final completer = Completer<String>();
      int callCount = 0;
      String? result;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  result = await runWithLoadingDialog(
                    context,
                    () {
                      callCount++;
                      return completer.future;
                    },
                    message: 'Đang lưu thay đổi đơn hàng...',
                  );
                },
                child: const Text('Lưu thay đổi'),
              ),
            ),
          ),
        ),
      );

      // Bấm lần 1 -> hiện overlay loading
      await tester.tap(find.text('Lưu thay đổi'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('Đang lưu thay đổi đơn hàng...'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(callCount, 1);

      // Xác nhận có Material ancestor và không bị gạch chân đôi vàng của WidgetsApp.
      final msgFinder = find.text('Đang lưu thay đổi đơn hàng...');
      expect(
        find.ancestor(of: msgFinder, matching: find.byType(Material)),
        findsWidgets,
      );
      final msgWidget = tester.widget<Text>(msgFinder);
      expect(msgWidget.style?.decoration, TextDecoration.none);

      // Cố tình bấm lặp lần 2 khi đang loading -> bị barrier chặn, không gọi thêm
      await tester.tap(find.text('Lưu thay đổi'), warnIfMissed: false);
      await tester.pump();
      expect(callCount, 1);

      // Hoàn tất tác vụ -> tự gỡ overlay loading và trả kết quả đúng
      completer.complete('ok');
      await tester.pumpAndSettle();

      expect(find.text('Đang lưu thay đổi đơn hàng...'), findsNothing);
      expect(result, 'ok');
      expect(callCount, 1);
    },
  );

  testWidgets('runWithLoadingDialog vẫn tự gỡ overlay khi tác vụ phát sinh lỗi', (
    WidgetTester tester,
  ) async {
    Object? caught;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                try {
                  await runWithLoadingDialog<void>(
                    context,
                    () async {
                      await Future<void>.delayed(
                        const Duration(milliseconds: 20),
                      );
                      throw StateError('boom');
                    },
                    message: 'Đang xóa dữ liệu...',
                  );
                } catch (e) {
                  caught = e;
                }
              },
              child: const Text('Xóa'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Xóa'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('Đang xóa dữ liệu...'), findsNothing);
    expect(caught, isA<StateError>());
  });
}
