import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:app_tai_xe/widgets/inline_autocomplete_field.dart';

void main() {
  testWidgets(
    'Gợi ý autocomplete nổi đè lên, không đẩy ô bên dưới và không crash khi đóng dialog',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final ctrl = TextEditingController();
      addTearDown(ctrl.dispose);

      const options = [
        InlineAutocompleteOption(value: 'Huy Hoàng', title: 'Huy Hoàng'),
        InlineAutocompleteOption(value: 'Khanh An', title: 'Khanh An'),
        InlineAutocompleteOption(value: 'Long An', title: 'Long An'),
        InlineAutocompleteOption(value: 'Đại Sơn', title: 'Đại Sơn'),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () {
                  showDialog<void>(
                    context: context,
                    builder: (dialogCtx) => AlertDialog(
                      content: SizedBox(
                        width: 480,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            InlineAutocompleteField(
                              controller: ctrl,
                              label: 'Đơn vị vận chuyển',
                              hintText: 'Nhập đơn vị vận chuyển',
                              options: options,
                            ),
                            const SizedBox(height: 12),
                            const Text('Nơi nhận hàng'),
                          ],
                        ),
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.of(dialogCtx).pop(),
                          child: const Text('Đóng'),
                        ),
                      ],
                    ),
                  );
                },
                child: const Text('Mở hộp thoại'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Mở hộp thoại'));
      await tester.pumpAndSettle();

      final belowFinder = find.text('Nơi nhận hàng');
      final initialBelowY = tester.getTopLeft(belowFinder).dy;

      // Mở danh sách gợi ý.
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('Huy Hoàng'), findsOneWidget);
      expect(find.text('Đại Sơn'), findsOneWidget);
      // Vị trí ô bên dưới phải giữ nguyên tuyệt đối (không bị đẩy xuống).
      expect(tester.getTopLeft(belowFinder).dy, equals(initialBelowY));

      // Chọn một mục -> điền text và đóng overlay.
      await tester.tap(find.text('Huy Hoàng'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(ctrl.text, 'Huy Hoàng');
      expect(find.text('Đại Sơn'), findsNothing);

      // Mở lại gợi ý rồi đóng dialog đột ngột khi popup vẫn đang đè lên nút -> không được văng lỗi overlay.
      ctrl.clear();
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Đại Sơn'), findsOneWidget);

      Navigator.of(tester.element(find.byType(AlertDialog))).pop();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Đại Sơn'), findsNothing);
    },
  );
}
