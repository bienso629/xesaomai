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
      expect(
        find.text('Hiển thị 1 - 1 trên tổng số 1 bản ghi'),
        findsOneWidget,
      );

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
}
