import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:app_tai_xe/screens/main_navigation_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';

AppState _createAdminState() {
  return AppState()
    ..currentUsername = 'admin'
    ..currentFullName = 'Quản trị viên'
    ..userRoles = ['admin'];
}

Widget _wrapApp(AppState state) {
  return ChangeNotifierProvider<AppState>.value(
    value: state,
    child: const MaterialApp(home: MainNavigationScreen()),
  );
}

void main() {
  testWidgets(
    'Chế độ mặc định sidebar đổi theo kích thước màn hình khi chưa lưu',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // Màn rộng (1440px): mặc định Đầy đủ (300px).
      tester.view.physicalSize = const Size(1440, 900);
      await tester.pumpWidget(_wrapApp(_createAdminState()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(
        find.byWidgetPredicate((w) => w is SizedBox && w.width == 300),
        findsOneWidget,
      );
      expect(find.text('ĐIỀU HÀNH & TÀI XẾ'), findsOneWidget);

      // Thu về laptop vừa (1280px): mặc định Chỉ icon (68px).
      tester.view.physicalSize = const Size(1280, 720);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);
      expect(
        find.byWidgetPredicate((w) => w is SizedBox && w.width == 68),
        findsOneWidget,
      );
      expect(find.text('ĐIỀU HÀNH & TÀI XẾ'), findsNothing);
      expect(find.byTooltip('Bản đồ Giám sát GPS'), findsOneWidget);

      // Thu về tablet ngang hẹp (900px): mặc định Ẩn, có nút bật trên AppBar.
      tester.view.physicalSize = const Size(900, 700);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is SizedBox &&
              (w.width == 68 || w.width == 270 || w.width == 300),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byTooltip('Chế độ hiển thị thanh điều hướng'),
        ),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Desktop left sidebar chuyển đủ 3 chế độ, lưu SharedPreferences theo breakpoint và khôi phục khi mở lại',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(_wrapApp(_createAdminState()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);

      // Ở 1280x720 (medium), mặc định Chỉ icon (68px); cuộn nhẹ để kiểm tra các icon cuối danh sách.
      expect(
        find.byWidgetPredicate((w) => w is SizedBox && w.width == 68),
        findsOneWidget,
      );
      expect(find.text('Công ty CP TM Xi Măng Sao Mai'), findsNothing);
      expect(find.byTooltip('Bản đồ Giám sát GPS'), findsOneWidget);
      expect(find.byTooltip('Đăng xuất tài khoản'), findsOneWidget);

      final compactList = find.byType(ListView).first;
      final compactScrollable = find.descendant(
        of: compactList,
        matching: find.byType(Scrollable),
      );
      await tester.scrollUntilVisible(
        find.byTooltip('Đơn vị vận chuyển'),
        200,
        scrollable: compactScrollable,
      );
      expect(find.byTooltip('Đơn vị vận chuyển'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byTooltip('Cấu hình'),
        200,
        scrollable: compactScrollable,
      );
      expect(find.byTooltip('Cấu hình'), findsOneWidget);

      // Ở chế độ Chỉ icon, menu Cấu hình mở popup đầy đủ theo quyền admin.
      await tester.tap(find.byTooltip('Cấu hình'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Cấu hình Nhắc nhở nền'), findsOneWidget);
      expect(find.text('Cấu hình Zalo OA'), findsOneWidget);
      expect(find.text('Cấu hình Vai trò & Quyền'), findsOneWidget);
      expect(find.text('Cấu hình Proxy AI'), findsOneWidget);
      expect(find.text('Download Hình ảnh'), findsOneWidget);

      // Đóng popup Cấu hình.
      await tester.tapAt(const Offset(900, 360));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // Chuyển sang chế độ Đầy đủ trên medium (300px vì >= 1200).
      await tester.tap(find.byTooltip('Chế độ hiển thị thanh điều hướng'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.text('Đầy đủ'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(
        find.byWidgetPredicate((w) => w is SizedBox && w.width == 300),
        findsOneWidget,
      );
      expect(find.text('Công ty CP TM Xi Măng Sao Mai'), findsOneWidget);

      // Cuộn lên kiểm tra tiêu đề nhóm đầu rồi cuộn xuống kiểm tra mục con Cấu hình.
      final sidebarList = find.byType(ListView).first;
      final sidebarScrollable = find.descendant(
        of: sidebarList,
        matching: find.byType(Scrollable),
      );
      await tester.scrollUntilVisible(
        find.text('ĐIỀU HÀNH & TÀI XẾ'),
        -200,
        scrollable: sidebarScrollable,
      );
      expect(find.text('ĐIỀU HÀNH & TÀI XẾ'), findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('Cấu hình'),
        200,
        scrollable: sidebarScrollable,
      );
      await tester.tap(find.text('Cấu hình'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.scrollUntilVisible(
        find.text('Download Hình ảnh'),
        200,
        scrollable: sidebarScrollable,
      );
      expect(find.text('Download Hình ảnh'), findsOneWidget);

      // Đổi sang màn rộng (1440px, wide) rồi đặt Ẩn để kiểm tra lưu riêng từng nhóm.
      tester.view.physicalSize = const Size(1440, 900);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      // Wide chưa từng chọn nên vẫn mặc định Đầy đủ.
      expect(
        find.byWidgetPredicate((w) => w is SizedBox && w.width == 300),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Chế độ hiển thị thanh điều hướng'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.text('Ẩn'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.byWidgetPredicate(
          (w) => w is SizedBox && (w.width == 68 || w.width == 300),
        ),
        findsNothing,
      );

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString(
          MainNavigationScreen.sidebarPrefKeyForBreakpoint('medium'),
        ),
        'expanded',
      );
      expect(
        prefs.getString(
          MainNavigationScreen.sidebarPrefKeyForBreakpoint('wide'),
        ),
        'hidden',
      );

      // Đóng app rồi mở lại: phải tự khôi phục đúng chế độ đã lưu cho từng kích thước.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      tester.view.physicalSize = const Size(1440, 900);
      await tester.pumpWidget(_wrapApp(_createAdminState()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      // Wide đã lưu là hidden nên khởi động lên phải ẩn sẵn, có nút bật trên AppBar.
      expect(
        find.byWidgetPredicate(
          (w) => w is SizedBox && (w.width == 68 || w.width == 300),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byTooltip('Chế độ hiển thị thanh điều hướng'),
        ),
        findsOneWidget,
      );

      // Thu về 1280px (medium): đã lưu là expanded nên tự hiện Đầy đủ (300px).
      tester.view.physicalSize = const Size(1280, 720);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        find.byWidgetPredicate((w) => w is SizedBox && w.width == 300),
        findsOneWidget,
      );
      expect(find.text('ĐIỀU HÀNH & TÀI XẾ'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
