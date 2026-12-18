import 'dart:io';

import 'package:app_tai_xe/screens/driver_schedule_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';
import 'package:app_tai_xe/services/offline_delivery_queue_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<File> createDummyPhoto(Directory dir, String name, String content) async {
    final file = File('${dir.path}${Platform.pathSeparator}$name');
    await file.writeAsBytes(content.codeUnits, flush: true);
    return file;
  }

  Map<String, dynamic> buildBaseOrder({int id = 501, String code = 'DH-OFF-01'}) => {
    'id': id,
    'order_code': code,
    'status': 'assigned',
    'assigned_vehicle_plate': '50H-449.66',
    'delivery_address': 'Công trình Cao tốc Bắc Nam',
    'pickup_location_name': 'Nhà máy Xi Măng Sao Mai',
    'product_name': 'Xi măng rời PCB40',
    'delivery_lat': 10.75,
    'delivery_lng': 106.75,
  };

  group('OfflineDeliveryQueueService & AppState offline 4 bước giao hàng', () {
    test(
      'Lưu bền vững đủ 4 bước B1-B4 khi mất mạng, xóa file camera gốc vẫn còn nguyên sau khi khởi động lại app',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempRoot = await Directory.systemTemp.createTemp(
          'taxi_offline_delivery_test_',
        );
        addTearDown(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });

        final cameraDir = Directory(
          '${tempRoot.path}${Platform.pathSeparator}camera_cache',
        );
        await cameraDir.create(recursive: true);

        final queue = OfflineDeliveryQueueService(
          storageDirResolver: () async => tempRoot,
          submitter: ({
            required int orderId,
            required String photoType,
            required String photoBase64,
            String? note,
            double? tonnage,
            String? slipCode,
            double? odoKm,
            String? location,
            double? gpsLat,
            double? gpsLng,
            double? gpsAccuracy,
            String? gpsCapturedAt,
          }) async {
            return {
              '_error': 'Không thể kết nối máy chủ: SocketException',
              '_networkError': true,
            };
          },
        );

        final appState = AppState(offlineDeliveryQueue: queue);
        addTearDown(appState.dispose);
        appState.currentUsername = 'taixe_offline';
        appState.selectedPlate = '50H-449.66';
        appState.isInspectionCompleted = true;
        appState.isApprovedByDispatcher = true;
        appState.syncAssignedTripFromOrder(buildBaseOrder());

        final steps = [
          ('pump_slip_before', 'b1.jpg', 120100.0, null),
          ('weigh_slip', 'b2.jpg', null, 31.5),
          ('arrival_photo', 'b3.jpg', 120260.0, null),
          ('delivery_slip', 'b4.jpg', null, null),
        ];

        for (final (ptype, fname, odo, ton) in steps) {
          final srcFile = await createDummyPhoto(cameraDir, fname, 'img_$ptype');
          final res = await appState.submitDeliveryStepPhoto(
            orderId: 501,
            orderCode: 'DH-OFF-01',
            vehiclePlate: '50H-449.66',
            photoType: ptype,
            sourcePhotoPath: srcFile.path,
            odoKm: odo,
            tonnage: ton,
            gpsLat: 10.751,
            gpsLng: 106.752,
            gpsAccuracy: 8.0,
            gpsCapturedAt: '2026-12-17T10:00:00.000Z',
          );
          expect(res.queuedOffline, isTrue);
          expect(res.syncedImmediately, isFalse);
          expect(res.permanentError, isNull);
          // Giả lập hệ điều hành dọn thư mục cache tạm của camera
          await srcFile.delete();
        }

        expect(appState.pendingDeliverySyncCount, 4);
        expect(appState.currentTrip?.pumpBeforePhotoUrl, isNotNull);
        expect(appState.currentTrip?.weighSlipPhotoUrl, isNotNull);
        expect(appState.currentTrip?.arrivalPhotoUrl, isNotNull);
        expect(appState.currentTrip?.deliverySlipPhotoUrl, isNotNull);
        await appState.persistDriverOfflineSnapshot();

        // Giả lập tắt app hẳn và mở lại khi điện thoại VẪN đang mất mạng
        final restartedQueue = OfflineDeliveryQueueService(
          storageDirResolver: () async => tempRoot,
          submitter: ({
            required int orderId,
            required String photoType,
            required String photoBase64,
            String? note,
            double? tonnage,
            String? slipCode,
            double? odoKm,
            String? location,
            double? gpsLat,
            double? gpsLng,
            double? gpsAccuracy,
            String? gpsCapturedAt,
          }) async {
            return {
              '_error': 'Không thể kết nối máy chủ',
              '_networkError': true,
            };
          },
        );
        final restartedState = AppState(offlineDeliveryQueue: restartedQueue);
        addTearDown(restartedState.dispose);
        restartedState.currentUsername = 'taixe_offline';
        await restartedState.hydrateOfflineDeliveryState(forceReload: true);

        expect(restartedState.selectedPlate, '50H-449.66');
        expect(restartedState.isApprovedByDispatcher, isTrue);
        expect(restartedState.pendingDeliverySyncCount, 4);
        expect(restartedState.currentTrip?.orderCode, 'DH-OFF-01');
        expect(restartedState.currentTrip?.pumpBeforeOdoKm, 120100.0);
        expect(restartedState.currentTrip?.weighTonnage, 31.5);
        expect(restartedState.currentTrip?.arrivalOdoKm, 120260.0);
        expect(restartedState.currentTrip?.deliverySlipPhotoUrl, isNotNull);

        for (final item in restartedState.pendingDeliveryQueueItems) {
          expect(await File(item.localPhotoPath).exists(), isTrue);
        }
      },
    );

    test(
      'Tự động gửi ngầm đúng trình tự B1 -> B2 -> B3 -> B4 khi mạng chập chờn rồi ổn định lại',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempRoot = await Directory.systemTemp.createTemp(
          'taxi_offline_sync_order_',
        );
        addTearDown(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });

        DateTime fakeNow = DateTime(2026, 12, 17, 10, 0, 0);
        String networkMode = 'offline'; // offline | flaky_b2 | online
        final List<String> attemptedTypes = [];
        final List<String> succeededTypes = [];
        final Map<String, dynamic> serverOrder = buildBaseOrder();

        final queue = OfflineDeliveryQueueService(
          storageDirResolver: () async => tempRoot,
          nowProvider: () => fakeNow,
          submitter: ({
            required int orderId,
            required String photoType,
            required String photoBase64,
            String? note,
            double? tonnage,
            String? slipCode,
            double? odoKm,
            String? location,
            double? gpsLat,
            double? gpsLng,
            double? gpsAccuracy,
            String? gpsCapturedAt,
          }) async {
            attemptedTypes.add(photoType);
            if (networkMode == 'offline') {
              return {'_error': 'Mất mạng', '_networkError': true};
            }
            if (networkMode == 'flaky_b2' && photoType == 'weigh_slip') {
              return {'_error': '503 Service Unavailable', '_statusCode': 503};
            }
            succeededTypes.add(photoType);
            final key = photoType == 'arrival_photo'
                ? 'arrival_photo_url'
                : '${photoType}_photo_url';
            serverOrder[key] = '/uploads/orders/${orderId}_$photoType.jpg';
            if (photoType == 'delivery_slip') {
              serverOrder['status'] = 'completed';
            }
            return Map<String, dynamic>.from(serverOrder);
          },
        );

        final appState = AppState(offlineDeliveryQueue: queue);
        addTearDown(appState.dispose);
        appState.currentUsername = 'taixe_sync';
        appState.selectedPlate = '50H-449.66';
        appState.isInspectionCompleted = true;
        appState.isApprovedByDispatcher = true;
        appState.syncAssignedTripFromOrder(buildBaseOrder());

        // Chụp đủ 4 bước lúc mất mạng hoàn toàn
        final persistedPaths = <String>[];
        for (final ptype in kDeliveryPhotoStepOrder) {
          final f = await createDummyPhoto(tempRoot, 'src_$ptype.jpg', ptype);
          final r = await appState.submitDeliveryStepPhoto(
            orderId: 501,
            orderCode: 'DH-OFF-01',
            vehiclePlate: '50H-449.66',
            photoType: ptype,
            sourcePhotoPath: f.path,
            gpsLat: 10.75,
            gpsLng: 106.75,
            gpsAccuracy: 10.0,
            gpsCapturedAt: fakeNow.toIso8601String(),
          );
          expect(r.queuedOffline, isTrue);
          persistedPaths.add(r.queuedItem!.localPhotoPath);
        }
        expect(appState.pendingDeliverySyncCount, 4);

        // Mạng chập chờn: B1 qua được, B2 dính 503 -> phải DỪNG lại ở B2, tuyệt đối KHÔNG nhảy cóc gửi B3/B4
        attemptedTypes.clear();
        networkMode = 'flaky_b2';
        fakeNow = fakeNow.add(const Duration(seconds: 10));
        final partial = await appState.syncOfflineDeliveryQueue();
        expect(partial.uploadedCount, 1);
        expect(partial.remainingCount, 3);
        expect(attemptedTypes, ['pump_slip_before', 'weigh_slip']);
        expect(succeededTypes, ['pump_slip_before']);
        // File B1 đã gửi xong phải được dọn, file B2..B4 vẫn còn nguyên trên máy
        expect(await File(persistedPaths[0]).exists(), isFalse);
        expect(await File(persistedPaths[1]).exists(), isTrue);

        // Trước thời hạn backoff (chỉ mới qua 1 giây) -> gọi sync thường chưa gửi lại B2
        attemptedTypes.clear();
        fakeNow = fakeNow.add(const Duration(seconds: 1));
        final skippedBackoff = await appState.syncOfflineDeliveryQueue();
        expect(skippedBackoff.uploadedCount, 0);
        expect(attemptedTypes, isEmpty);

        // Mạng ổn định hẳn + hết backoff -> gửi nốt B2 -> B3 -> B4 theo đúng thứ tự
        networkMode = 'online';
        fakeNow = fakeNow.add(const Duration(seconds: 20));
        final done = await appState.syncOfflineDeliveryQueue();
        expect(done.uploadedCount, 3);
        expect(done.remainingCount, 0);
        expect(appState.pendingDeliverySyncCount, 0);
        expect(succeededTypes, kDeliveryPhotoStepOrder);
        expect(appState.offlineDeliverySyncVersion, greaterThanOrEqualTo(2));
        for (final p in persistedPaths) {
          expect(await File(p).exists(), isFalse);
        }
      },
    );

    test(
      'Chụp lại cùng bước thay thế ảnh cũ, lỗi 401 giữ nguyên hàng đợi, lỗi nghiệp vụ 400 không kẹt hàng đợi',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempRoot = await Directory.systemTemp.createTemp(
          'taxi_offline_edge_',
        );
        addTearDown(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });

        Map<String, dynamic> nextResponse = {
          '_error': 'Mất kết nối mạng',
          '_networkError': true,
        };
        final queue = OfflineDeliveryQueueService(
          storageDirResolver: () async => tempRoot,
          submitter: ({
            required int orderId,
            required String photoType,
            required String photoBase64,
            String? note,
            double? tonnage,
            String? slipCode,
            double? odoKm,
            String? location,
            double? gpsLat,
            double? gpsLng,
            double? gpsAccuracy,
            String? gpsCapturedAt,
          }) async => nextResponse,
        );

        final f1 = await createDummyPhoto(tempRoot, 'b1_v1.jpg', 'v1');
        final f2 = await createDummyPhoto(tempRoot, 'b1_v2.jpg', 'v2');

        final r1 = await queue.enqueueAndTrySync(
          userKey: 'tx1',
          orderId: 700,
          orderCode: 'DH-700',
          vehiclePlate: '50H-111.11',
          photoType: 'pump_slip_before',
          sourcePhotoPath: f1.path,
          gpsLat: 10.7,
          gpsLng: 106.7,
          gpsAccuracy: 5,
          gpsCapturedAt: '2026-12-17T10:00:00Z',
        );
        final firstLocalPath = r1.queuedItem!.localPhotoPath;
        expect(queue.allItems.length, 1);

        // Chụp lại B1 lúc vẫn offline -> thay thế bản cũ và xóa file cũ
        final r2 = await queue.enqueueAndTrySync(
          userKey: 'tx1',
          orderId: 700,
          orderCode: 'DH-700',
          vehiclePlate: '50H-111.11',
          photoType: 'pump_slip_before',
          sourcePhotoPath: f2.path,
          gpsLat: 10.7,
          gpsLng: 106.7,
          gpsAccuracy: 5,
          gpsCapturedAt: '2026-12-17T10:05:00Z',
        );
        expect(queue.allItems.length, 1);
        expect(r2.queuedItem!.localPhotoPath, isNot(firstLocalPath));
        expect(await File(firstLocalPath).exists(), isFalse);

        // Hết hạn token 401 -> phải giữ nguyên ảnh trong hàng đợi để gửi sau khi đăng nhập lại
        nextResponse = {'_error': 'Phiên đăng nhập hết hạn', '_statusCode': 401};
        final authBatch = await queue.syncPendingQueue(force: true);
        expect(authBatch.authExpired, isTrue);
        expect(queue.allItems.length, 1);

        // Lỗi nghiệp vụ vĩnh viễn 400 khi gửi trực tiếp một đơn khác -> báo lỗi ngay, không thêm vào hàng đợi
        final f3 = await createDummyPhoto(tempRoot, 'b1_bad.jpg', 'bad');
        nextResponse = {
          '_error': 'Đơn hàng đang ở trạng thái Hoàn thành, không thể gửi ảnh chứng từ.',
          '_statusCode': 400,
        };
        final rBad = await queue.enqueueAndTrySync(
          userKey: 'tx1',
          orderId: 701,
          orderCode: 'DH-701',
          vehiclePlate: '50H-111.11',
          photoType: 'pump_slip_before',
          sourcePhotoPath: f3.path,
          gpsLat: 10.7,
          gpsLng: 106.7,
          gpsAccuracy: 5,
          gpsCapturedAt: '2026-12-17T10:10:00Z',
        );
        expect(rBad.permanentError, contains('Hoàn thành'));
        expect(rBad.queuedOffline, isFalse);
        expect(queue.itemsForOrder(701), isEmpty);
      },
    );

    testWidgets(
      'DriverScheduleScreen hiển thị trạng thái chờ gửi offline, mở bước kế tiếp ngay và xóa banner sau khi gửi xong',
      (WidgetTester tester) async {
        SharedPreferences.setMockInitialValues({});
        final tempRoot = Directory.systemTemp.createTempSync(
          'taxi_offline_widget_',
        );
        addTearDown(() {
          if (tempRoot.existsSync()) {
            tempRoot.deleteSync(recursive: true);
          }
        });

        tester.view.physicalSize = const Size(412, 1000);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        bool isOnline = false;
        final queue = OfflineDeliveryQueueService(
          storageDirResolver: () async => tempRoot,
          submitter: ({
            required int orderId,
            required String photoType,
            required String photoBase64,
            String? note,
            double? tonnage,
            String? slipCode,
            double? odoKm,
            String? location,
            double? gpsLat,
            double? gpsLng,
            double? gpsAccuracy,
            String? gpsCapturedAt,
          }) async {
            if (!isOnline) {
              return {'_error': 'Mất mạng', '_networkError': true};
            }
            return {
              ...buildBaseOrder(id: orderId, code: 'DH-OFF-UI'),
              'pump_slip_before_photo_url': '/uploads/orders/${orderId}_b1.jpg',
              'pump_slip_before_odo_km': odoKm ?? 125480,
            };
          },
        );

        final appState = AppState(offlineDeliveryQueue: queue);
        addTearDown(appState.dispose);
        appState.currentUsername = 'taixe_ui';
        appState.selectedPlate = '50H-449.66';
        appState.isInspectionCompleted = true;
        appState.isApprovedByDispatcher = true;
        appState.syncAssignedTripFromOrder(
          buildBaseOrder(id: 502, code: 'DH-OFF-UI'),
        );

        await tester.pumpWidget(
          ChangeNotifierProvider<AppState>.value(
            value: appState,
            child: const MaterialApp(home: DriverScheduleScreen()),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // Đảm bảo ban đầu chưa có ảnh chờ gửi -> hiển thị "Đã gửi hết" và nút B1
        expect(find.text('Đã gửi hết'), findsOneWidget);
        expect(find.text('BƯỚC 0/4'), findsOneWidget);
        expect(find.byKey(const ValueKey('driver_delivery_step_1')), findsOneWidget);

        // Chụp B1 lúc mất mạng -> UI tiến thẳng sang BƯỚC 1/4, mở nút B2, hiện "Chờ gửi 1 ảnh" & banner offline
        final photoFile = File(
          '${tempRoot.path}${Platform.pathSeparator}ui_b1.jpg',
        )..writeAsBytesSync('b1'.codeUnits);
        await tester.runAsync(() async {
          final res = await appState.submitDeliveryStepPhoto(
            orderId: 502,
            orderCode: 'DH-OFF-UI',
            vehiclePlate: '50H-449.66',
            photoType: 'pump_slip_before',
            sourcePhotoPath: photoFile.path,
            odoKm: 125480,
            gpsLat: 10.75,
            gpsLng: 106.75,
            gpsAccuracy: 5.0,
            gpsCapturedAt: '2026-12-17T10:30:00Z',
          );
          expect(res.queuedOffline, isTrue);
        });
        await tester.pump();

        expect(find.text('Chờ gửi 1 ảnh'), findsOneWidget);
        expect(find.text('BƯỚC 1/4'), findsOneWidget);
        expect(find.byKey(const ValueKey('driver_delivery_step_2')), findsOneWidget);
        expect(find.byKey(const ValueKey('driver_offline_sync_banner')), findsOneWidget);
        expect(find.byKey(const ValueKey('driver_offline_sync_now_btn')), findsOneWidget);

        // Có mạng lại + đồng bộ -> banner biến mất, quay về "Đã gửi hết"
        isOnline = true;
        await tester.runAsync(() async {
          final batch = await appState.syncOfflineDeliveryQueue(force: true);
          expect(batch.uploadedCount, 1);
          expect(batch.remainingCount, 0);
        });
        await tester.pump();

        expect(find.text('Đã gửi hết'), findsOneWidget);
        expect(find.byKey(const ValueKey('driver_offline_sync_banner')), findsNothing);
        expect(find.text('BƯỚC 1/4'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
