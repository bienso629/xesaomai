import 'dart:io';

import 'package:app_tai_xe/screens/driver_photos_download_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

AppState _makeState({required String username, required List<String> roles}) {
  final state = AppState();
  state.currentUsername = username;
  state.currentFullName = username;
  state.userRoles = roles;
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });
  test('canAccess chi cho phep admin va manager', () {
    expect(
      DriverPhotosDownloadScreen.canAccess(
        _makeState(username: 'admin', roles: ['admin']),
      ),
      isTrue,
    );
    expect(
      DriverPhotosDownloadScreen.canAccess(
        _makeState(username: 'giamdoc_lam', roles: ['manager']),
      ),
      isTrue,
    );
    expect(
      DriverPhotosDownloadScreen.canAccess(
        _makeState(username: 'dieuphoi_tan', roles: ['dispatcher']),
      ),
      isFalse,
    );
    expect(
      DriverPhotosDownloadScreen.canAccess(
        _makeState(username: 'taixe_kimvet', roles: ['driver']),
      ),
      isFalse,
    );
  });

  testWidgets('chan giao dien doi voi vai tro dispatcher', (tester) async {
    final state = _makeState(username: 'dieuphoi_tan', roles: ['dispatcher']);
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: const MaterialApp(
          home: Scaffold(body: DriverPhotosDownloadScreen()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Không có quyền truy cập'), findsOneWidget);
    expect(find.byKey(const ValueKey('driver_photos_download_button')), findsNothing);
  });

  testWidgets('hien thi thong ke va tai goi hinh anh thanh cong cho admin', (tester) async {
    final state = _makeState(username: 'admin', roles: ['admin']);
    String? requestedCategory;
    String? downloadedPath;

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          home: Scaffold(
            body: DriverPhotosDownloadScreen(
              fetchSummary: ({
                required String category,
                String? dateFrom,
                String? dateTo,
                String? plateNumber,
                List<String>? orderSteps,
              }) async {
                requestedCategory = category;
                return {
                  'ok': true,
                  'status': 200,
                  'data': {
                    'total_files': 12,
                    'total_bytes': 10485760,
                    'missing_file_count': 1,
                    'categories': [
                      {
                        'category': 'order',
                        'label': 'Đơn hàng (B1-B4 & sự cố)',
                        'count': 12,
                        'size_bytes': 10485760,
                      },
                    ],
                  },
                };
              },
              pickSavePath: (suggested) async => '/home/test/$suggested',
              downloadZipToFile: ({
                required String savePath,
                required String category,
                String? dateFrom,
                String? dateTo,
                String? plateNumber,
                List<String>? orderSteps,
                onProgress,
                onClientCreated,
                isCancelled,
              }) async {
                downloadedPath = savePath;
                onProgress?.call(5242880, 10485760);
                onProgress?.call(10485760, 10485760);
                return {
                  'ok': true,
                  'status': 200,
                  'saved_path': savePath,
                  'received_bytes': 10485760,
                  'total_bytes': 10485760,
                  'photo_count': 12,
                };
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(requestedCategory, 'all');
    expect(find.text('12 ảnh'), findsOneWidget);
    expect(find.text('10.00 MB'), findsNWidgets(2));
    expect(find.text('1 tham chiếu'), findsOneWidget);

    final categoryHeight =
        tester.getSize(find.byKey(const ValueKey('driver_photos_category'))).height;
    final refreshBtnHeight = tester
        .getSize(find.ancestor(
          of: find.text('Cập nhật thống kê'),
          matching: find.byType(OutlinedButton),
        ))
        .height;
    expect(categoryHeight, refreshBtnHeight);
    expect(categoryHeight, 36.0);

    final tableBottom = tester.getBottomLeft(find.byType(Table)).dy;
    final downloadBtnTop = tester
        .getTopLeft(find.byKey(const ValueKey('driver_photos_download_button')))
        .dy;
    expect(downloadBtnTop, greaterThan(tableBottom));

    await tester.ensureVisible(
      find.byKey(const ValueKey('driver_photos_download_button')),
    );
    await tester.tap(find.byKey(const ValueKey('driver_photos_download_button')));
    await tester.pumpAndSettle();

    expect(downloadedPath, startsWith('/home/test/Hinh_Anh_Tai_Xe_'));
    expect(downloadedPath, endsWith('.zip'));
    expect(find.textContaining('Tệp đã lưu tại: /home/test/'), findsOneWidget);
  });

  testWidgets('chon loai don hang hien checkbox B1-B4 va truyen dung bo loc', (tester) async {
    final state = _makeState(username: 'admin', roles: ['admin']);
    final summaryCalls = <Map<String, dynamic>>[];
    List<String>? downloadedSteps;
    String? downloadedPath;

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          home: Scaffold(
            body: DriverPhotosDownloadScreen(
              fetchSummary: ({
                required String category,
                String? dateFrom,
                String? dateTo,
                String? plateNumber,
                List<String>? orderSteps,
              }) async {
                summaryCalls.add({
                  'category': category,
                  'orderSteps': orderSteps,
                });
                return {
                  'ok': true,
                  'status': 200,
                  'data': {
                    'total_files': 5,
                    'total_bytes': 1024,
                    'missing_file_count': 0,
                    'categories': [
                      {
                        'category': 'order',
                        'label': 'Đơn hàng (B1-B4 & sự cố)',
                        'count': 5,
                        'size_bytes': 1024,
                      },
                    ],
                  },
                };
              },
              pickSavePath: (suggested) async => '/home/test/$suggested',
              downloadZipToFile: ({
                required String savePath,
                required String category,
                String? dateFrom,
                String? dateTo,
                String? plateNumber,
                List<String>? orderSteps,
                onProgress,
                onClientCreated,
                isCancelled,
              }) async {
                downloadedPath = savePath;
                downloadedSteps = orderSteps;
                return {
                  'ok': true,
                  'status': 200,
                  'saved_path': savePath,
                  'received_bytes': 1024,
                  'total_bytes': 1024,
                  'photo_count': 5,
                };
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Mặc định category = 'all' -> chưa hiện hộp chọn B1-B4
    expect(find.byKey(const ValueKey('driver_photos_order_steps')), findsNothing);

    // Chuyển sang 'Đơn hàng (B1-B4 & sự cố)'
    await tester.tap(find.byKey(const ValueKey('driver_photos_category')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Đơn hàng (B1-B4 & sự cố)').last);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('driver_photos_order_steps')), findsOneWidget);
    expect(summaryCalls.last['category'], 'order');
    expect(summaryCalls.last['orderSteps'], isNull);

    // Chọn B4 trước, B2 sau -> danh sách gửi API vẫn chuẩn thứ tự ['b2', 'b4']
    await tester.tap(find.byKey(const ValueKey('driver_photos_step_b4')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('driver_photos_step_b2')));
    await tester.pumpAndSettle();

    expect(summaryCalls.last['orderSteps'], ['b2', 'b4']);

    await tester.ensureVisible(
      find.byKey(const ValueKey('driver_photos_download_button')),
    );
    await tester.tap(find.byKey(const ValueKey('driver_photos_download_button')));
    await tester.pumpAndSettle();

    expect(downloadedSteps, ['b2', 'b4']);
    expect(downloadedPath, contains('_order_b2_b4_'));

    // Bấm Bỏ chọn -> quay lại tải tất cả (orderSteps = null)
    await tester.tap(find.byKey(const ValueKey('driver_photos_clear_order_steps')));
    await tester.pumpAndSettle();
    expect(summaryCalls.last['orderSteps'], isNull);
  });

  test('resolveUniqueFilePath tranh ghi de khi trung ten file trong Downloads', () {
    final tmpDir = Directory('build/.saomai_dl_test');
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    tmpDir.createSync(recursive: true);
    try {
      final first = DriverPhotosDownloadScreen.resolveUniqueFilePath(
        tmpDir,
        'Hinh_Anh_Tai_Xe_test.zip',
      );
      expect(first, endsWith('Hinh_Anh_Tai_Xe_test.zip'));
      File(first).writeAsStringSync('zip1');

      final second = DriverPhotosDownloadScreen.resolveUniqueFilePath(
        tmpDir,
        'Hinh_Anh_Tai_Xe_test.zip',
      );
      expect(second, endsWith('Hinh_Anh_Tai_Xe_test_2.zip'));
      File(second).writeAsStringSync('zip2');

      final third = DriverPhotosDownloadScreen.resolveUniqueFilePath(
        tmpDir,
        'Hinh_Anh_Tai_Xe_test.zip',
      );
      expect(third, endsWith('Hinh_Anh_Tai_Xe_test_3.zip'));
    } finally {
      tmpDir.deleteSync(recursive: true);
    }
  });
}
