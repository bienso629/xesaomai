import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:app_tai_xe/widgets/assign_order_approve_dialog.dart';

void main() {
  testWidgets(
    'AssignOrderOnApproveDialog prioritizes "Chỉ Duyệt (Chưa gắn đơn)" as primary button',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(900, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AssignOrderOnApproveDialog(
              inspectionRecord: const {
                'id': 101,
                'driver_id': 7,
                'driver_name': 'Đinh Mậu Quang',
                'driver_phone': '0908207809',
                'plate_number': '50E-477.23',
              },
              reviewNote: '',
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final onlyApproveText = find.text('Chỉ Duyệt (Chưa gắn đơn)');
      final assignAndApproveText = find.text('Duyệt & Gắn Đơn Hàng');
      final cancelText = find.text('Hủy');
      expect(onlyApproveText, findsOneWidget);
      expect(assignAndApproveText, findsOneWidget);
      expect(cancelText, findsOneWidget);

      final primaryButtonFinder = find.ancestor(
        of: onlyApproveText,
        matching: find.bySubtype<ElevatedButton>(),
      );
      final secondaryButtonFinder = find.ancestor(
        of: assignAndApproveText,
        matching: find.byType(OutlinedButton),
      );

      expect(primaryButtonFinder, findsOneWidget);
      expect(secondaryButtonFinder, findsOneWidget);

      final primaryBtn = tester.widget<ElevatedButton>(primaryButtonFinder);
      final secondaryBtn = tester.widget<OutlinedButton>(secondaryButtonFinder);

      // Nút chính luôn bấm được ngay cả khi chưa chọn đơn hàng, màu xanh chủ đạo duyệt
      expect(primaryBtn.onPressed, isNotNull);
      expect(
        primaryBtn.style?.backgroundColor?.resolve(<WidgetState>{}),
        Colors.green.shade700,
      );
      expect(
        primaryBtn.style?.foregroundColor?.resolve(<WidgetState>{}),
        Colors.white,
      );

      // Nút phụ bị vô hiệu hóa khi chưa có đơn hàng được chọn
      expect(secondaryBtn.onPressed, isNull);

      // Chiều cao chuẩn 36px theo Style Guide
      final primaryRect = tester.getRect(primaryButtonFinder);
      final secondaryRect = tester.getRect(secondaryButtonFinder);
      expect(primaryRect.height, 36.0);
      expect(secondaryRect.height, 36.0);

      // Thứ tự trong footer: Hủy -> Duyệt & Gắn Đơn Hàng -> Chỉ Duyệt (Chưa gắn đơn)
      final footerWrapFinder = find.ancestor(
        of: primaryButtonFinder,
        matching: find.byType(Wrap),
      );
      final footerWrap = tester.widget<Wrap>(footerWrapFinder);
      expect(footerWrap.children.length, 3);
      expect(
        find.descendant(
          of: find.byWidget(footerWrap.children[0]),
          matching: cancelText,
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byWidget(footerWrap.children[1]),
          matching: assignAndApproveText,
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byWidget(footerWrap.children[2]),
          matching: onlyApproveText,
        ),
        findsOneWidget,
      );
    },
  );
}
