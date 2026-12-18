import 'dart:async';

import 'package:app_tai_xe/widgets/zalo_oa_group_chat_dialog.dart';
import 'package:app_tai_xe/widgets/zalo_oa_order_requests_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'ZaloOaOrderRequestsDialog displays parsed vehicle/tonnage tags and pre-fills order creation',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      Map<String, dynamic>? capturedPrefill;
      int? updatedId;
      String? updatedStatus;

      final sampleItems = <Map<String, dynamic>>[
        {
          'id': 77,
          'message_id': 3003,
          'group_id': 'fc65cca08fce66903fdf',
          'group_name': 'THÀNH HUY-TLMT-SAO MAI',
          'customer_code': 'KH_THANH_HUY',
          'customer_name': 'Thành Huy',
          'group_customers': [
            {
              'id': 1,
              'code': 'KH_THANH_HUY',
              'name': 'Thành Huy',
              'product_code': 'PCB40',
            },
          ],
          'sender_name': 'Kiều Anh',
          'clean_text':
              'Ngày mai 14/12/2026 công trường xin cấp\n+ 7h: 3 (40 tấn/xe)\nXe xi măng phục vụ khoan CDM',
          'vehicle_count': 3,
          'tonnage_per_vehicle': 40.0,
          'total_tonnage': 120.0,
          'product_hint': 'Xi măng',
          'matched_product_id': 2,
          'transport_type_hint': 'INTERNAL',
          'vehicle_plate_hint': '',
          'delivery_date_vn': '14/12/2026',
          'schedule_note': 'Khung giờ: 7h',
          'status': 'pending',
          'created_orders': const [],
          'created_orders_count': 0,
          'message_sent_at_vn': '13:03 13/12/2026',
        },
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ZaloOaOrderRequestsDialog(
              fetchOrderRequests: ({
                String status = 'pending',
                String? groupId,
                String? search,
                int limit = 10,
                int offset = 0,
              }) async {
                return {
                  'ok': true,
                  'data': {
                    'items': sampleItems,
                    'total': 1,
                    'pending_count': 1,
                    'ordered_count': 4,
                    'ignored_count': 0,
                    'groups': [
                      {
                        'group_id': 'fc65cca08fce66903fdf',
                        'name': 'THÀNH HUY-TLMT-SAO MAI',
                      },
                    ],
                  },
                };
              },
              updateOrderRequest: (id, body) async {
                updatedId = id;
                updatedStatus = body['status']?.toString();
                return {'ok': true, 'data': {}};
              },
              onCreateOrderFromRequest: (prefill) async {
                capturedPrefill = prefill;
                return {'id': 901, 'order_code': '10200'};
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('THÀNH HUY-TLMT-SAO MAI'), findsWidgets);
      expect(find.text('Số lượng: 3 xe'), findsOneWidget);
      expect(find.text('40 tấn/xe'), findsOneWidget);
      expect(find.text('Tổng: 120 tấn'), findsOneWidget);
      expect(find.text('Xi măng'), findsOneWidget);
      expect(find.text('Đã hiển thị đầy đủ 1 bản ghi'), findsOneWidget);
      expect(find.text('10 dòng/trang'), findsNothing);
      expect(find.byIcon(Icons.first_page), findsNothing);

      // Bấm "Lên đơn ngay" -> kiểm tra dữ liệu prefill truyền sang form tạo đơn
      await tester.tap(find.byKey(const ValueKey('zalo_req_create_order_btn_77')));
      await tester.pumpAndSettle();

      expect(capturedPrefill, isNotNull);
      expect(capturedPrefill!['zalo_order_request_id'], 77);
      expect(capturedPrefill!['customer_code'], 'KH_THANH_HUY');
      expect(capturedPrefill!['cargo_weight_tons'], 40.0);
      expect(capturedPrefill!['product_id'], 2);
      expect(capturedPrefill!['product_detail'], 'Xi măng');

      // Bấm "Bỏ qua" -> kiểm tra gọi API cập nhật trạng thái
      await tester.tap(find.byKey(const ValueKey('zalo_req_ignore_btn_77')));
      await tester.pumpAndSettle();
      expect(updatedId, 77);
      expect(updatedStatus, 'ignored');
    },
  );

  testWidgets(
    'ZaloOaGroupChatDialog renders detected order request strip on incoming customer message',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ZaloOaGroupChatDialog(
              autoPollInterval: null,
              fetchChatGroups: () async => {
                'ok': true,
                'data': {
                  'groups': [
                    {
                      'group_id': 'g1',
                      'name': 'TRIỆU KHÁNH-SAO MAI',
                      'message_count': 1,
                      'customers': const [],
                    },
                  ],
                  'total_messages': 1,
                },
              },
              fetchGroupMessages: (
                gid, {
                int limit = 50,
                int? beforeId,
                int? afterId,
                String? search,
              }) async =>
                  {
                    'ok': true,
                    'data': {
                      'group': {'group_id': gid, 'name': 'TRIỆU KHÁNH-SAO MAI'},
                      'messages': [
                        {
                          'id': 3001,
                          'group_id': gid,
                          'direction': 'incoming',
                          'sender_name': 'Hoa Sâm',
                          'msg_type': 'text',
                          'text_content':
                              'Triệu Khánh lấy 1 xe xi măng Insee 35 tấn - Đầu 49B 33572',
                          'sent_at_vn': '12:39 13/12/2026',
                          'attachments': const [],
                          'order_request': {
                            'id': 88,
                            'vehicle_count': 1,
                            'tonnage_per_vehicle': 35.0,
                            'total_tonnage': 35.0,
                            'product_hint': 'Xi măng Insee',
                            'vehicle_plate_hint': '49B-335.72',
                            'status': 'pending',
                          },
                        },
                      ],
                      'has_more': false,
                      'total': 1,
                    },
                  },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.text(
          'Yêu cầu đặt chuyến: 1 xe · 35 tấn/xe · Xi măng Insee · Xe: 49B-335.72',
        ),
        findsOneWidget,
      );
      expect(find.text('Chờ lên đơn'), findsOneWidget);
    },
  );

  testWidgets(
    'ZaloOaOrderRequestsDialog overrides global 480px DialogTheme on desktop and avoids overflow on narrow viewports',
    (WidgetTester tester) async {
      final sampleResponse = {
        'ok': true,
        'data': {
          'items': [
            {
              'id': 99,
              'message_id': 4001,
              'group_id': 'g99',
              'group_name': 'CÔNG TY VLXD SAO MAI - NHÓM ĐẶT HÀNG',
              'customer_code': 'KH_SAO_MAI',
              'customer_name': 'Sao Mai',
              'group_customers': const [],
              'sender_name': 'Điều phối khách',
              'clean_text': 'Ngày mai giao 2 xe xi măng 35 tấn/xe lúc 7h sáng',
              'vehicle_count': 2,
              'tonnage_per_vehicle': 35.0,
              'total_tonnage': 70.0,
              'product_hint': 'Xi măng',
              'matched_product_id': 2,
              'transport_type_hint': 'INTERNAL',
              'vehicle_plate_hint': '',
              'delivery_date_vn': '15/12/2026',
              'schedule_note': 'Khung giờ: 7h',
              'status': 'pending',
              'created_orders': const [],
              'created_orders_count': 0,
              'message_sent_at_vn': '17:15 14/12/2026',
            },
          ],
          'total': 1,
          'pending_count': 1,
          'ordered_count': 0,
          'ignored_count': 0,
          'groups': [
            {
              'group_id': 'g99',
              'name': 'CÔNG TY VLXD SAO MAI - NHÓM ĐẶT HÀNG',
            },
          ],
        },
      };

      Future<void> pumpWithSize(Size size) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('app_${size.width.toInt()}x${size.height.toInt()}'),
            theme: ThemeData(
              useMaterial3: true,
              visualDensity: VisualDensity.compact,
              inputDecorationTheme: const InputDecorationTheme(
                filled: true,
                fillColor: Colors.white,
                isDense: true,
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 12,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.all(Radius.circular(4)),
                ),
              ),
              dialogTheme: const DialogThemeData(
                constraints: BoxConstraints(minWidth: 320, maxWidth: 480),
                insetPadding: EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 24,
                ),
              ),
            ),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    key: const ValueKey('open_zalo_req_dialog_btn'),
                    onPressed: () => ZaloOaOrderRequestsDialog.show(
                      ctx,
                      fetchOrderRequests: ({
                        String status = 'pending',
                        String? groupId,
                        String? search,
                        int limit = 10,
                        int offset = 0,
                      }) async =>
                          sampleResponse,
                      onCreateOrderFromRequest: (_) async => null,
                    ),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byKey(const ValueKey('open_zalo_req_dialog_btn')));
        await tester.pumpAndSettle();
      }

      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      // Desktop 1440x900: hộp thoại quản lý phải mở rộng vượt ngưỡng 480px mặc định
      // và select box nhóm Zalo phải đúng chuẩn cao 36px đồng bộ thanh công cụ
      await pumpWithSize(const Size(1440, 900));
      final desktopDialogBox = tester.getSize(
        find.byKey(const ValueKey('zalo_oa_order_requests_dialog')),
      );
      expect(desktopDialogBox.width, greaterThan(1100.0));

      final groupSelectDecoratorHeight = tester
          .getSize(
            find.descendant(
              of: find.byKey(const ValueKey('zalo_req_group_dd_all')),
              matching: find.byType(InputDecorator),
            ),
          )
          .height;
      final searchInputDecoratorHeight = tester
          .getSize(
            find.descendant(
              of: find.byKey(const ValueKey('zalo_req_search_input')),
              matching: find.byType(InputDecorator),
            ),
          )
          .height;
      final tabBtnHeight = tester
          .getSize(find.byKey(const ValueKey('zalo_req_tab_pending')))
          .height;
      final scanBtnHeight = tester
          .getSize(find.byKey(const ValueKey('zalo_req_scan_btn')))
          .height;
      expect(groupSelectDecoratorHeight, equals(36.0));
      expect(searchInputDecoratorHeight, equals(36.0));
      expect(tabBtnHeight, equals(36.0));
      expect(scanBtnHeight, equals(36.0));
      expect(tester.takeException(), isNull);

      // Mobile 390x844: không tràn layout ngang
      await pumpWithSize(const Size(390, 844));
      final mobileDialogBox = tester.getSize(
        find.byKey(const ValueKey('zalo_oa_order_requests_dialog')),
      );
      expect(mobileDialogBox.width, lessThanOrEqualTo(390.0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ZaloOaOrderRequestsDialog disables and shows loading on Lên đơn ngay while preparing order form',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final completer = Completer<Map<String, dynamic>?>();
      int invokeCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ZaloOaOrderRequestsDialog(
              fetchOrderRequests: ({
                String status = 'pending',
                String? groupId,
                String? search,
                int limit = 10,
                int offset = 0,
              }) async =>
                  {
                    'ok': true,
                    'data': {
                      'items': [
                        {
                          'id': 512,
                          'message_id': 5120,
                          'group_id': 'g512',
                          'group_name': 'VIỆT HOA-AQUACITY-SAO MAI',
                          'customer_code': 'KH_VH',
                          'customer_name': 'Việt Hoa',
                          'group_customers': const [],
                          'sender_name': 'Khách hàng',
                          'clean_text': 'Tổng 04 xe xi măng',
                          'vehicle_count': 4,
                          'status': 'pending',
                          'created_orders': const [],
                          'created_orders_count': 0,
                          'message_sent_at_vn': '17:00 14/12/2026',
                        },
                      ],
                      'total': 1,
                      'pending_count': 1,
                      'ordered_count': 0,
                      'ignored_count': 0,
                      'groups': const [],
                    },
                  },
              onCreateOrderFromRequest: (_) {
                invokeCount++;
                return completer.future;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final createBtnFinder = find.byKey(
        const ValueKey('zalo_req_create_order_btn_512'),
      );
      final doneBtnFinder = find.byKey(
        const ValueKey('zalo_req_mark_done_btn_512'),
      );
      final ignoreBtnFinder = find.byKey(
        const ValueKey('zalo_req_ignore_btn_512'),
      );

      // Trước khi bấm: nút bật, hiển thị "Lên đơn ngay", chưa đủ chuyến nên ẩn "Đã xử lý"
      expect(tester.widget<ElevatedButton>(createBtnFinder).onPressed, isNotNull);
      expect(find.text('Lên đơn ngay'), findsOneWidget);
      expect(doneBtnFinder, findsNothing);

      // Bấm lần 1 -> phải disable ngay + hiện loading + đổi nhãn "Đang xử lý..."
      await tester.tap(createBtnFinder);
      await tester.pump();

      expect(invokeCount, 1);
      expect(tester.widget<ElevatedButton>(createBtnFinder).onPressed, isNull);
      expect(tester.widget<OutlinedButton>(ignoreBtnFinder).onPressed, isNull);
      expect(find.text('Đang xử lý...'), findsOneWidget);
      expect(
        find.descendant(
          of: createBtnFinder,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );

      // Bấm lặp trong lúc đang xử lý -> không gọi thêm callback
      await tester.tap(createBtnFinder, warnIfMissed: false);
      await tester.pump();
      expect(invokeCount, 1);

      // Khi hoàn tất (hoặc đóng form tạo đơn) -> mở lại nút bình thường
      completer.complete(null);
      await tester.pumpAndSettle();

      expect(tester.widget<ElevatedButton>(createBtnFinder).onPressed, isNotNull);
      expect(find.text('Lên đơn ngay'), findsOneWidget);
      expect(
        find.descendant(
          of: createBtnFinder,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsNothing,
      );
    },
  );

  testWidgets(
    'ZaloOaOrderRequestsDialog creates trips one-by-one and shows Đã xử lý only when required trip count is reached',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      int? markedDoneId;
      String? markedDoneStatus;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ZaloOaOrderRequestsDialog(
              fetchOrderRequests: ({
                String status = 'pending',
                String? groupId,
                String? search,
                int limit = 10,
                int offset = 0,
              }) async =>
                  {
                    'ok': true,
                    'data': {
                      'items': [
                        {
                          'id': 505,
                          'message_id': 5050,
                          'group_id': 'g505',
                          'group_name': 'THÀNH HUY-TLMT-SAO MAI',
                          'customer_code': 'KH_TH',
                          'customer_name': 'Thành Huy',
                          'group_customers': const [],
                          'sender_name': 'Khách hàng',
                          'clean_text': 'Xin cấp 5 xe xi măng 40 tấn/xe',
                          'vehicle_count': 5,
                          'tonnage_per_vehicle': 40.0,
                          'total_tonnage': 200.0,
                          'product_hint': 'Xi măng',
                          'status': 'pending',
                          'created_orders': [
                            {'id': 1, 'order_code': 'TH-01', 'vehicle_plate': '50H-449.66'},
                            {'id': 2, 'order_code': 'TH-02', 'vehicle_plate': '50H-446.76'},
                          ],
                          'created_orders_count': 2,
                          'message_sent_at_vn': '16:20 14/12/2026',
                        },
                        {
                          'id': 511,
                          'message_id': 5110,
                          'group_id': 'g511',
                          'group_name': 'SMC-VMC',
                          'customer_code': 'M_VMC(SMC/I.EF',
                          'customer_name': 'VMC',
                          'group_customers': const [],
                          'sender_name': 'Khách hàng',
                          'clean_text':
                              '- Cấp cho xe : 51E-03337 mooc 50RM-09188: 03 mã insee (33t)',
                          'vehicle_count': 3,
                          'code_count': 3,
                          'tonnage_per_vehicle': 33.0,
                          'total_tonnage': 99.0,
                          'product_hint': 'Xi măng Insee',
                          'transport_type_hint': 'CUSTOMER_SELF',
                          'vehicle_plate_hint': '51E-033.37',
                          'status': 'pending',
                          'created_orders': [
                            {'id': 11, 'order_code': 'INSEE-01', 'vehicle_plate': '51E-033.37'},
                            {'id': 12, 'order_code': 'INSEE-02', 'vehicle_plate': '51E-033.37'},
                            {'id': 13, 'order_code': 'INSEE-03', 'vehicle_plate': '51E-033.37'},
                          ],
                          'created_orders_count': 3,
                          'message_sent_at_vn': '16:30 14/12/2026',
                        },
                      ],
                      'total': 2,
                      'pending_count': 2,
                      'ordered_count': 0,
                      'ignored_count': 0,
                      'groups': const [],
                    },
                  },
              onCreateOrderFromRequest: (_) async => null,
              updateOrderRequest: (id, body) async {
                markedDoneId = id;
                markedDoneStatus = body['status']?.toString();
                return {'ok': true, 'data': {}};
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Không còn nút tạo nhanh nhiều chuyến
      expect(find.byKey(const ValueKey('zalo_req_create_batch_btn_505')), findsNothing);
      expect(find.byKey(const ValueKey('zalo_req_create_batch_btn_511')), findsNothing);

      // #505 mới lên 2/5 chuyến: hiện "Lên đơn tiếp (2/5)", ẨN nút "Đã xử lý"
      expect(find.text('Lên đơn tiếp (2/5)'), findsOneWidget);
      expect(find.byKey(const ValueKey('zalo_req_mark_done_btn_505')), findsNothing);

      // #511 đã lên đủ 3/3 chuyến: hiện nhãn "Đã lên đủ 3/3 chuyến", nút "Tạo thêm đơn" và HIỆN nút "Đã xử lý"
      expect(find.text('Đã lên đủ 3/3 chuyến'), findsOneWidget);
      expect(find.text('Tạo thêm đơn'), findsOneWidget);
      final done511Finder = find.byKey(const ValueKey('zalo_req_mark_done_btn_511'));
      expect(done511Finder, findsOneWidget);

      await tester.tap(done511Finder);
      await tester.pumpAndSettle();
      expect(markedDoneId, 511);
      expect(markedDoneStatus, 'ordered');
    },
  );

  testWidgets(
    'ZaloOaOrderRequestsDialog uses infinite-scroll load more without classic pagination bar',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      Map<String, dynamic> makeReq(int id) => {
        'id': id,
        'message_id': 8000 + id,
        'group_id': 'g_loadmore',
        'group_name': 'NHÓM KHÁCH HÀNG LOADMORE',
        'customer_code': 'KH_$id',
        'customer_name': 'Khách $id',
        'group_customers': const [],
        'sender_name': 'Người đặt $id',
        'clean_text': 'Yêu cầu đặt chuyến số #$id - 2 xe xi măng 35 tấn/xe',
        'vehicle_count': 2,
        'tonnage_per_vehicle': 35.0,
        'total_tonnage': 70.0,
        'product_hint': 'Xi măng',
        'status': 'pending',
        'created_orders': const [],
        'created_orders_count': 0,
        'message_sent_at_vn': '18:00 14/12/2026',
      };

      final allItems = List<Map<String, dynamic>>.generate(
        25,
        (i) => makeReq(100 + i),
      );
      final fetchCalls = <Map<String, dynamic>>[];
      Completer<Map<String, dynamic>>? page2Completer;
      bool failPage2Once = true;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ZaloOaOrderRequestsDialog(
              fetchOrderRequests: ({
                String status = 'pending',
                String? groupId,
                String? search,
                int limit = 20,
                int offset = 0,
              }) async {
                fetchCalls.add({
                  'status': status,
                  'limit': limit,
                  'offset': offset,
                });
                if (status != 'pending') {
                  return {
                    'ok': true,
                    'data': {
                      'items': const [],
                      'total': 0,
                      'pending_count': 25,
                      'ordered_count': 0,
                      'ignored_count': 0,
                      'groups': const [],
                    },
                  };
                }
                if (offset == 20) {
                  if (failPage2Once) {
                    failPage2Once = false;
                    return {
                      'ok': false,
                      'message': 'Mạng tạm gián đoạn',
                    };
                  }
                  page2Completer = Completer<Map<String, dynamic>>();
                  return page2Completer!.future;
                }
                final end = (offset + limit).clamp(0, allItems.length);
                return {
                  'ok': true,
                  'data': {
                    'items': allItems.sublist(offset, end),
                    'total': allItems.length,
                    'pending_count': allItems.length,
                    'ordered_count': 0,
                    'ignored_count': 0,
                    'groups': const [],
                  },
                };
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Đợt đầu chỉ tải 20 bản ghi (offset = 0), không có thanh phân trang cổ điển
      expect(fetchCalls.length, 1);
      expect(fetchCalls.first['limit'], 20);
      expect(fetchCalls.first['offset'], 0);
      expect(find.byIcon(Icons.first_page), findsNothing);
      expect(find.text('10 dòng/trang'), findsNothing);
      expect(find.byKey(const ValueKey('zalo_order_req_card_100')), findsOneWidget);

      // Cuộn xuống cuối danh sách -> tự động kích hoạt tải thêm offset = 20 (lần 1 giả lập lỗi mạng)
      final listFinder = find.byKey(const ValueKey('zalo_req_list_view'));
      await tester.drag(listFinder, const Offset(0, -5000));
      await tester.pumpAndSettle();

      expect(fetchCalls.length, 2);
      expect(fetchCalls[1]['offset'], 20);
      expect(fetchCalls[1]['limit'], 20);
      // Lỗi loadmore phải giữ nguyên dữ liệu đã tải và hiện nút thử lại
      expect(find.byKey(const ValueKey('zalo_req_load_more_error')), findsOneWidget);
      expect(find.byKey(const ValueKey('zalo_req_retry_load_more_btn')), findsOneWidget);

      // Bấm "Thử tải thêm" -> hiện indicator loading và nối thêm 5 bản ghi còn lại (loại trùng id 119 nếu server trả chồng)
      await tester.tap(find.byKey(const ValueKey('zalo_req_retry_load_more_btn')));
      await tester.pump();
      expect(find.byKey(const ValueKey('zalo_req_load_more_indicator')), findsOneWidget);
      expect(find.text('Đang tải thêm dữ liệu (20/25)...'), findsOneWidget);

      page2Completer!.complete({
        'ok': true,
        'data': {
          'items': [
            allItems[19], // Trùng id 119 để kiểm tra chống nhân đôi
            ...allItems.sublist(20),
          ],
          'total': allItems.length,
          'pending_count': allItems.length,
          'ordered_count': 0,
          'ignored_count': 0,
          'groups': const [],
        },
      });
      await tester.pumpAndSettle();

      // Cuộn xuống đáy xác nhận bản ghi cuối cùng (#124) đã xuất hiện và hết tải thêm
      await tester.drag(listFinder, const Offset(0, -2500));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('zalo_order_req_card_124')), findsOneWidget);
      expect(find.byKey(const ValueKey('zalo_req_load_more_indicator')), findsNothing);
      expect(find.text('Đã hiển thị đầy đủ 25 bản ghi'), findsOneWidget);

      // Đổi tab -> reset offset về 0
      await tester.tap(find.byKey(const ValueKey('zalo_req_tab_ordered')));
      await tester.pumpAndSettle();
      expect(fetchCalls.last['status'], 'ordered');
      expect(fetchCalls.last['offset'], 0);
      expect(fetchCalls.last['limit'], 20);
    },
  );
}
