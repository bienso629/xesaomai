import 'package:app_tai_xe/screens/driver_arrived_zone_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _wrap(Widget child, {AppState? appState}) {
  final state = appState ?? (AppState()..selectedPlate = '50F-220.83');
  return ChangeNotifierProvider<AppState>.value(
    value: state,
    child: MaterialApp(
      home: child,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Màn 04 hiển thị đủ 3 thông tin: Giờ nhận hàng, Người nhận, Số điện thoại người nhận',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});

    await tester.pumpWidget(
      _wrap(
        const DriverArrivedZoneScreen(
          receiveHoursLabel: '07:00 – 18:00',
          receiverName: 'Nguyễn Văn Nam',
          receiverPhone: '0988.123.456',
        ),
      ),
    );
    await tester.pump();

    // 1. Giờ nhận hàng
    expect(find.text('Giờ nhận hàng'), findsOneWidget);
    expect(find.text('07:00 – 18:00'), findsOneWidget);

    // 2. Người nhận
    expect(find.text('Người nhận'), findsOneWidget);
    expect(find.text('Nguyễn Văn Nam'), findsOneWidget);

    // 3. Nút gọi người nhận hàng (gọn gàng, không lộ số điện thoại ra màn hình)
    expect(find.text('Số điện thoại người nhận'), findsNothing);
    expect(find.text('0988.123.456'), findsNothing);
    expect(find.text('Gọi người nhận hàng'), findsOneWidget);
  });

  testWidgets('Màn 04 tự động nhắc Tài xế chụp lại sau 5 phút nếu chưa chụp',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});

    await tester.pumpWidget(
      _wrap(
        const DriverArrivedZoneScreen(
          reminderDuration: Duration(seconds: 3),
        ),
      ),
    );
    await tester.pump();

    // Trước 3 giây chưa có cảnh báo quá hạn
    expect(find.text('Đã quá 5 phút vào vùng!'), findsNothing);

    // Tiến hành chờ thời gian nhắc nhở trôi qua
    await tester.pump(const Duration(seconds: 4));

    // Xuất hiện nhắc nhở SnackBar và Banner
    expect(find.text('Đã quá 5 phút vào vùng!'), findsOneWidget);
    expect(find.text('Chụp ngay'), findsOneWidget);
    expect(find.text('Đã quá 5 phút kể từ lúc vào vùng. Bấm nút cam bên dưới chụp ảnh ngay!'), findsOneWidget);
  });
}
