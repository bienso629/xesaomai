import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:app_tai_xe/screens/carriers_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';

AppState _makeState({required String username, required List<String> roles}) {
  final state = AppState();
  state.currentUsername = username;
  state.currentFullName = 'Test $username';
  state.userRoles = roles;
  return state;
}

void main() {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
  });

  test('phân quyền truy cập và xóa Đơn vị vận chuyển chuẩn xác', () {
    expect(
      CarriersScreen.canAccess(
        _makeState(username: 'dp', roles: ['dispatcher']),
      ),
      isTrue,
    );
    expect(
      CarriersScreen.canAccess(_makeState(username: 'tx', roles: ['driver'])),
      isFalse,
    );
    expect(
      CarriersScreen.canDelete(
        _makeState(username: 'dp', roles: ['dispatcher']),
      ),
      isFalse,
    );
    expect(
      CarriersScreen.canDelete(_makeState(username: 'ql', roles: ['manager'])),
      isTrue,
    );
    expect(
      CarriersScreen.canDelete(_makeState(username: 'admin', roles: [])),
      isTrue,
    );
  });

  testWidgets(
    'hiển thị nhiều nhóm Zalo OA, thêm đơn vị gắn nhiều nhóm và ẩn nút Xóa với điều phối',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      Map<String, dynamic>? savedPayload;
      final carriers = <Map<String, dynamic>>[
        {
          'id': 1,
          'code': 'DV01',
          'name': 'Huy Hoàng',
          'contact_person': 'Anh Hoàng',
          'phone': '0909111222',
          'is_active': true,
          'order_count': 109,
          'zalo_groups': [
            {'group_id': 'g1', 'group_name': 'HUY HOANG - NHOM 1'},
            {'group_id': 'g2', 'group_name': 'HUY HOANG - NHOM 2'},
          ],
        },
      ];
      bool synced = false;
      final zaloGroups = <Map<String, dynamic>>[
        {'group_id': 'g1', 'name': 'HUY HOANG - NHOM 1', 'member_count': 10},
        {'group_id': 'g2', 'name': 'HUY HOANG - NHOM 2', 'member_count': 8},
      ];

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: _makeState(username: 'dieuphoi_1', roles: ['dispatcher']),
          child: MaterialApp(
            home: Scaffold(
              body: CarriersScreen(
                fetchCarriers: () async => carriers,
                fetchZaloGroups: () async => [
                  ...zaloGroups,
                  if (synced)
                    {
                      'group_id': 'g3',
                      'name': 'NHAT KHANG - SAO MAI',
                      'member_count': 15,
                    },
                ],
                syncZaloGroups: () async {
                  synced = true;
                  return {'ok': true, 'data': {}};
                },
                saveCarrier: ({id, required data}) async {
                  savedPayload = data;
                  return {'success': true, 'data': data};
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Huy Hoàng'), findsOneWidget);
      expect(find.text('HUY HOANG - NHOM 1'), findsOneWidget);
      expect(find.text('HUY HOANG - NHOM 2'), findsOneWidget);
      expect(find.byKey(const ValueKey('carrier_edit_1')), findsOneWidget);
      expect(find.byKey(const ValueKey('carrier_delete_1')), findsNothing);

      // Mở dialog Thêm đơn vị -> không còn ô nhập tay/nút Thêm nhóm, phải đồng bộ về
      await tester.tap(find.text('Thêm đơn vị'));
      await tester.pumpAndSettle();

      expect(find.text('Thêm nhóm'), findsNothing);
      expect(find.text('Nhập thêm Group ID thủ công...'), findsNothing);
      expect(
        find.byKey(const ValueKey('carrier_sync_zalo_groups_button')),
        findsOneWidget,
      );
      expect(find.text('NHAT KHANG - SAO MAI'), findsNothing);

      // Bấm Đồng bộ nhóm Zalo OA -> xuất hiện nhóm mới g3
      await tester.tap(
        find.byKey(const ValueKey('carrier_sync_zalo_groups_button')),
      );
      await tester.pumpAndSettle();
      expect(synced, isTrue);
      expect(find.text('NHAT KHANG - SAO MAI'), findsOneWidget);

      await tester.enterText(
        find.widgetWithText(TextFormField, 'Tên đơn vị vận chuyển *'),
        'Nhật Khang',
      );
      await tester.tap(
        find.widgetWithText(CheckboxListTile, 'NHAT KHANG - SAO MAI'),
      );
      await tester.tap(
        find.widgetWithText(CheckboxListTile, 'HUY HOANG - NHOM 2'),
      );
      await tester.pumpAndSettle();

      expect(find.text('Nhóm Zalo OA liên kết (2)'), findsOneWidget);

      await tester.tap(find.widgetWithText(ElevatedButton, 'Thêm đơn vị').last);
      await tester.pumpAndSettle();

      expect(savedPayload, isNotNull);
      expect(savedPayload!['name'], 'Nhật Khang');
      final savedGroups = (savedPayload!['zalo_groups'] as List)
          .map((e) => (e as Map)['group_id'])
          .toList();
      expect(savedGroups, containsAll(['g3', 'g2']));
    },
  );

  testWidgets('không dùng phân trang bấm nút và tự động tải thêm khi cuộn', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1440, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final carriers = List<Map<String, dynamic>>.generate(
      25,
      (i) => {
        'id': i + 1,
        'code': 'DV${(i + 1).toString().padLeft(2, '0')}',
        'name': 'Đơn vị ${i + 1}',
        'is_active': true,
        'order_count': i,
        'zalo_groups': const [],
      },
    );

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: _makeState(username: 'admin', roles: ['admin']),
        child: MaterialApp(
          home: Scaffold(
            body: CarriersScreen(
              fetchCarriers: () async => carriers,
              fetchZaloGroups: () async => const [],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.first_page), findsNothing);
    expect(find.byIcon(Icons.last_page), findsNothing);
    expect(find.textContaining('Trang '), findsNothing);
    expect(find.text('Số dòng:'), findsNothing);
    expect(find.text('Đơn vị 1'), findsOneWidget);
    expect(find.text('Đơn vị 25'), findsNothing);

    await tester.drag(find.byType(ListView).first, const Offset(0, -1800));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView).first, const Offset(0, -1800));
    await tester.pumpAndSettle();

    expect(find.text('Đơn vị 25'), findsOneWidget);
  });
}
