import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'auth_service.dart';
import '../config/api_config.dart';

class AdminService {
  static const String baseUrl = ApiConfig.apiV1;

  static Future<Map<String, String>> _headers() async {
    final token = await AuthService.getToken();
    return {
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
    };
  }

  /// Kiểm tra phiên hết hạn: nếu máy chủ trả về 401 thì kích hoạt
  /// đăng xuất bắt buộc (điều hướng về màn hình Đăng nhập) một cách tập trung.
  static Future<void> _checkUnauthorized(http.Response res) async {
    if (res.statusCode == 401) {
      await AuthService.handleUnauthorizedResponse();
    }
  }

  /// Lấy số liệu thống kê tổng hợp dự án
  static Future<Map<String, dynamic>> fetchSummary() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/reports/summary'), headers: await _headers())
          .timeout(const Duration(seconds: 15));

      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      }
    } catch (e) {
      // fallback
    }
    return {
      "total_vehicles": 5,
      "total_orders": 2,
      "today_inspections": 1,
      "flagged_anomalies": 0,
      "active_breakdowns": 0,
      "fuel_mismatches": 0,
      "compliance_rate": "96.4%",
      "avg_pump_time_minutes": 78,
    };
  }

  static List<dynamic>? _decodeJsonListUtf8(Uint8List bytes) {
    if (bytes.isEmpty) return null;
    final decoded = jsonDecode(utf8.decode(bytes));
    return decoded is List<dynamic> ? decoded : null;
  }

  /// Gộp các request `/orders` gọi đồng thời theo đúng bộ tham số truy vấn
  /// để tránh tải trùng payload lớn mà không lẫn giữa truy vấn lọc và toàn bảng.
  static final Map<String, Future<List<dynamic>?>> _inFlightOrdersRequests = {};

  /// Lấy danh sách đơn hàng thực tế; trả về `null` nếu lỗi mạng/timeout/non-200
  /// để màn hình phân biệt rõ lỗi tải với trạng thái thật sự không có đơn hàng.
  static Future<List<dynamic>?> fetchOrdersOrNull({
    bool forceRefresh = false,
    String? plateNumber,
    int? driverId,
    bool matchPlateOrDriver = false,
    bool compact = false,
    int? limit,
  }) {
    final queryParams = <String, String>{};
    if (plateNumber != null && plateNumber.trim().isNotEmpty) {
      queryParams['plate_number'] = plateNumber.trim();
    }
    if (driverId != null) {
      queryParams['driver_id'] = '$driverId';
    }
    if (matchPlateOrDriver) {
      queryParams['match_plate_or_driver'] = 'true';
    }
    if (compact) {
      queryParams['compact'] = 'true';
    }
    if (limit != null && limit > 0) {
      queryParams['limit'] = '$limit';
    }
    final uri = queryParams.isEmpty
        ? Uri.parse('$baseUrl/orders')
        : Uri.parse('$baseUrl/orders').replace(queryParameters: queryParams);
    final cacheKey = uri.toString();

    final existing = _inFlightOrdersRequests[cacheKey];
    if (!forceRefresh && existing != null) return existing;

    final future = () async {
      try {
        final res = await http
            .get(uri, headers: await _headers())
            .timeout(const Duration(seconds: 30));

        await _checkUnauthorized(res);
        if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
          // Giải mã payload lớn (>100KB) trên isolate riêng để không khựng UI trên mobile
          final decoded = res.bodyBytes.length > 100000
              ? await compute(_decodeJsonListUtf8, res.bodyBytes)
              : _decodeJsonListUtf8(res.bodyBytes);
          if (decoded != null) {
            return decoded;
          }
        }
      } catch (_) {}
      return null;
    }();

    _inFlightOrdersRequests[cacheKey] = future;
    future.whenComplete(() {
      if (identical(_inFlightOrdersRequests[cacheKey], future)) {
        _inFlightOrdersRequests.remove(cacheKey);
      }
    });
    return future;
  }

  /// Lấy danh sách đơn hàng thực tế
  static Future<List<dynamic>> fetchOrders() async {
    return (await fetchOrdersOrNull()) ?? [];
  }

  /// Tạo đơn hàng mới
  static Future<Map<String, dynamic>> createOrder(
    Map<String, dynamic> payload,
  ) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/orders'),
            headers: await _headers(),
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 201 || res.statusCode == 200) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi tạo đơn hàng',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Cập nhật đơn hàng
  static Future<Map<String, dynamic>> updateOrder(
    int orderId,
    Map<String, dynamic> payload,
  ) async {
    try {
      final res = await http
          .put(
            Uri.parse('$baseUrl/orders/$orderId'),
            headers: await _headers(),
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return {
          'success': true,
          'data': jsonDecode(utf8.decode(res.bodyBytes)),
        };
      } else {
        final err = jsonDecode(utf8.decode(res.bodyBytes));
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi cập nhật đơn hàng',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Xóa đơn hàng
  static Future<Map<String, dynamic>> deleteOrder(int orderId) async {
    try {
      final res = await http
          .delete(
            Uri.parse('$baseUrl/orders/$orderId'),
            headers: await _headers(),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi xóa đơn hàng',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Lấy danh sách phương tiện thực tế; trả về `null` nếu mất mạng/timeout/non-200
  /// để màn hình tài xế phân biệt lỗi mạng với danh sách rỗng và giữ nguyên dữ liệu cache offline.
  static Future<List<dynamic>?> fetchVehiclesOrNull({
    bool includeInactive = false,
  }) async {
    try {
      final uri = Uri.parse(
        includeInactive
            ? '$baseUrl/vehicles?include_inactive=true'
            : '$baseUrl/vehicles',
      );
      final res = await http
          .get(uri, headers: await _headers())
          .timeout(const Duration(seconds: 20));

      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        final decoded = jsonDecode(utf8.decode(res.bodyBytes));
        if (decoded is List<dynamic>) {
          return decoded;
        }
      }
    } catch (_) {}
    return null;
  }

  /// Lấy danh sách phương tiện thực tế.
  /// [includeInactive] = true: lấy thêm xe Tạm ngừng hoạt động (không còn trên Vietmap / Bình Anh).
  static Future<List<dynamic>> fetchVehicles({bool includeInactive = false}) async {
    return (await fetchVehiclesOrNull(includeInactive: includeInactive)) ?? [];
  }

  /// Nút "Tải lại danh sách" ở Đội xe: gọi ngay Vietmap + Bình Anh để đối chiếu và đồng bộ.
  /// Trả về {'success': bool, 'data': thống kê} hoặc {'success': false, 'message': ...}.
  static Future<Map<String, dynamic>> syncFleetVehicles() async {
    try {
      final res = await http
          .post(Uri.parse('$baseUrl/vehicles/sync'), headers: await _headers())
          .timeout(const Duration(seconds: 45));
      final body = res.body.isNotEmpty ? jsonDecode(res.body) : null;
      await _checkUnauthorized(res);
      if (res.statusCode == 200 && body is Map) {
        return {'success': true, 'data': Map<String, dynamic>.from(body)};
      }
      await _checkUnauthorized(res);
      if (res.statusCode == 404) {
        return {
          'success': false,
          'message': 'Máy chủ chưa có chức năng đồng bộ đội xe (cần cập nhật backend)',
        };
      }
      final detail = body is Map ? body['detail'] : null;
      return {
        'success': false,
        'message': (detail ?? 'Đồng bộ thất bại (HTTP ${res.statusCode})').toString(),
      };
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Cập nhật thông tin phương tiện (Loại xe, Hình thức sở hữu, Tài xế chỉ định, Đơn vị quản lý, Trạng thái)
  static Future<Map<String, dynamic>> updateVehicle(
    String plateNumber,
    Map<String, dynamic> payload,
  ) async {
    try {
      final res = await http
          .put(
            Uri.parse('$baseUrl/vehicles/${Uri.encodeComponent(plateNumber)}'),
            headers: await _headers(),
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return {
          'success': true,
          'data': res.bodyBytes.isEmpty
              ? {}
              : jsonDecode(utf8.decode(res.bodyBytes)),
        };
      } else {
        final body = res.bodyBytes.isEmpty
            ? {}
            : jsonDecode(utf8.decode(res.bodyBytes));
        return {
          'success': false,
          'message': body['detail'] ?? 'Cập nhật thất bại',
        };
      }
    } catch (e) {
      return {'success': false, 'message': e.toString()};
    }
  }

  /// Tài xế gửi Báo hỏng xe (lưu bản ghi báo hỏng + chuyển trạng thái phương tiện sang 'maintenance')
  static Future<Map<String, dynamic>> reportVehicleBreakdown({
    required String plateNumber,
    required String category,
    required String photoUrl,
    required String description,
  }) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/breakdowns'),
            headers: await _headers(),
            body: jsonEncode({
              'plate_number': plateNumber.trim(),
              'category': category.trim(),
              'photo_url': photoUrl.trim(),
              'description': description.trim(),
            }),
          )
          .timeout(const Duration(seconds: 12));

      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 || res.statusCode == 201) {
        return {'success': true, 'data': decoded};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'statusCode': res.statusCode,
        'message': detail?.toString() ?? 'Gửi báo hỏng thất bại (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Lấy danh sách báo hỏng xe từ máy chủ (dùng cho chuông thông báo realtime & bảng điều phối)
  static Future<List<dynamic>> fetchBreakdowns({
    String? plateNumber,
    String? decision,
    int limit = 80,
  }) async {
    try {
      final params = <String, String>{'limit': '$limit'};
      if (plateNumber != null && plateNumber.trim().isNotEmpty) {
        params['plate_number'] = plateNumber.trim();
      }
      if (decision != null && decision.trim().isNotEmpty) {
        params['decision'] = decision.trim();
      }
      final uri = Uri.parse('$baseUrl/breakdowns').replace(queryParameters: params);
      final res = await http
          .get(uri, headers: await _headers())
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        final decoded = jsonDecode(utf8.decode(res.bodyBytes));
        if (decoded is List) return decoded;
      }
    } catch (_) {}
    return [];
  }

  /// Lấy danh sách sản phẩm (Tro bay, Xi măng rời...)
  static Future<List<dynamic>> fetchProducts() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/products'), headers: await _headers())
          .timeout(const Duration(seconds: 15));

      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Tạo mới sản phẩm vật liệu
  static Future<Map<String, dynamic>?> createProduct({
    required String code,
    required String name,
    required String category,
    required String unit,
    required int standardPumpTimeMinutes,
    required bool requiresAirPump,
  }) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/products'),
            headers: await _headers(),
            body: jsonEncode({
              'code': code,
              'name': name,
              'category': category,
              'unit': unit,
              'standard_pump_time_minutes': standardPumpTimeMinutes,
              'requires_air_pump': requiresAirPump,
            }),
          )
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 201 || res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
    } catch (_) {}
    return null;
  }

  /// Cập nhật sản phẩm vật liệu
  static Future<Map<String, dynamic>?> updateProduct(
    int id, {
    required String code,
    required String name,
    required String category,
    required String unit,
    required int standardPumpTimeMinutes,
    required bool requiresAirPump,
  }) async {
    try {
      final res = await http
          .put(
            Uri.parse('$baseUrl/products/$id'),
            headers: await _headers(),
            body: jsonEncode({
              'code': code,
              'name': name,
              'category': category,
              'unit': unit,
              'standard_pump_time_minutes': standardPumpTimeMinutes,
              'requires_air_pump': requiresAirPump,
            }),
          )
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
    } catch (_) {}
    return null;
  }

  /// Xóa sản phẩm vật liệu
  static Future<bool> deleteProduct(int id) async {
    try {
      final res = await http
          .delete(Uri.parse('$baseUrl/products/$id'), headers: await _headers())
          .timeout(const Duration(seconds: 8));
      return res.statusCode == 200 || res.statusCode == 204;
    } catch (_) {}
    return false;
  }

  /// Lấy danh sách khách hàng (Điều phối, Quản lý, Admin)
  static Future<List<dynamic>> fetchCustomers() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/customers'), headers: await _headers())
          .timeout(const Duration(seconds: 6));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Tạo mới hoặc cập nhật khách hàng.
  /// Trả về {'success': bool, 'message': String, 'data': Map?}
  static Future<Map<String, dynamic>> saveCustomer({
    int? id,
    required Map<String, dynamic> data,
  }) async {
    try {
      final uri = id == null
          ? Uri.parse('$baseUrl/customers')
          : Uri.parse('$baseUrl/customers/$id');
      final body = jsonEncode(data);
      final res = await (id == null
              ? http.post(uri, headers: await _headers(), body: body)
              : http.put(uri, headers: await _headers(), body: body))
          .timeout(const Duration(seconds: 8));
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      await _checkUnauthorized(res);
      if (res.statusCode == 200 || res.statusCode == 201) {
        return {'success': true, 'message': 'Đã lưu khách hàng', 'data': decoded};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message': detail?.toString() ?? 'Lỗi máy chủ (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Xóa khách hàng (xóa mềm phía server)
  static Future<bool> deleteCustomer(int id) async {
    try {
      final res = await http
          .delete(Uri.parse('$baseUrl/customers/$id'), headers: await _headers())
          .timeout(const Duration(seconds: 8));
      return res.statusCode == 200 || res.statusCode == 204;
    } catch (_) {}
    return false;
  }

  // ---------------- ĐIỂM NHẬN / GIAO HÀNG ----------------

  /// Gọi API điểm nhận / giao, trả về {'ok': bool, 'status': int, 'data': dynamic, 'message': String}
  static Future<Map<String, dynamic>> _locationCall(
    String method,
    String path, {
    Map<String, dynamic>? body,
    int timeoutSeconds = 10,
  }) async {
    try {
      final uri = Uri.parse('$baseUrl/$path');
      final headers = await _headers();
      final encoded = body == null ? null : jsonEncode(body);
      final Future<http.Response> req;
      switch (method) {
        case 'POST':
          req = http.post(uri, headers: headers, body: encoded ?? '{}');
          break;
        case 'PUT':
          req = http.put(uri, headers: headers, body: encoded ?? '{}');
          break;
        case 'DELETE':
          req = http.delete(uri, headers: headers);
          break;
        default:
          req = http.get(uri, headers: headers);
      }
      final res = await req.timeout(Duration(seconds: timeoutSeconds));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty ? null : jsonDecode(utf8.decode(res.bodyBytes));
      final ok = res.statusCode >= 200 && res.statusCode < 300;
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'ok': ok,
        'status': res.statusCode,
        'data': decoded,
        'message': ok ? '' : (detail?.toString() ?? 'Lỗi máy chủ (${res.statusCode})'),
      };
    } catch (e) {
      return {'ok': false, 'status': 0, 'data': null, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Danh mục điểm nhận / giao hàng. [kind] = PICKUP | DELIVERY (kèm cả BOTH), để trống là lấy hết.
  static Future<List<dynamic>> fetchLocations({String? kind}) async {
    final res = await _locationCall('GET', kind == null ? 'locations' : 'locations?kind=$kind');
    return res['ok'] == true && res['data'] is List ? res['data'] as List<dynamic> : [];
  }

  /// Gợi ý điểm nhận / giao theo khách hàng: điểm liên kết với khách hàng đó
  /// (qua customer_ids) hoặc điểm dùng chung (không liên kết khách hàng nào).
  static Future<List<dynamic>> fetchLocationsByCustomer({
    required String customerCode,
    String? kind,
  }) async {
    final q = 'locations/by-customer?customer_code=${Uri.encodeComponent(customerCode)}'
        '${kind == null ? '' : '&kind=$kind'}';
    final res = await _locationCall('GET', q);
    return res['ok'] == true && res['data'] is List ? res['data'] as List<dynamic> : [];
  }

  /// Tạo mới hoặc cập nhật một điểm trong danh mục.
  static Future<Map<String, dynamic>> saveLocation({int? id, required Map<String, dynamic> data}) {
    return id == null
        ? _locationCall('POST', 'locations', body: data)
        : _locationCall('PUT', 'locations/$id', body: data);
  }

  /// Xóa (mềm) một điểm khỏi danh mục.
  static Future<Map<String, dynamic>> deleteLocation(int id) => _locationCall('DELETE', 'locations/$id');

  /// Xóa nhiều điểm trong danh mục cùng lúc.
  static Future<Map<String, dynamic>> bulkDeleteLocations(List<int> ids) =>
      _locationCall('POST', 'locations/bulk-delete', body: {'ids': ids}, timeoutSeconds: 60);

  /// Gọi API Zalo OA, trả về {'ok': bool, 'status': int, 'data': dynamic, 'message': String}
  static Future<Map<String, dynamic>> _zaloCall(String method, String path,
      {Map<String, dynamic>? body, int timeoutSeconds = 25}) async {
    try {
      final uri = Uri.parse('$baseUrl/zalo-oa/$path');
      final headers = await _headers();
      if (body != null) headers['Content-Type'] = 'application/json';
      final Future<http.Response> req;
      if (method == 'POST') {
        req = http.post(uri, headers: headers, body: body != null ? jsonEncode(body) : null);
      } else if (method == 'PUT') {
        req = http.put(uri, headers: headers, body: body != null ? jsonEncode(body) : null);
      } else {
        req = http.get(uri, headers: headers);
      }
      final res = await req.timeout(Duration(seconds: timeoutSeconds));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      final ok = res.statusCode >= 200 && res.statusCode < 300;
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'ok': ok,
        'status': res.statusCode,
        'data': decoded,
        'message': ok
            ? ''
            : (res.statusCode == 404
                ? 'Máy chủ chưa có chức năng Zalo OA (cần cập nhật backend)'
                : detail?.toString() ?? 'Lỗi máy chủ (${res.statusCode})'),
      };
    } catch (e) {
      return {'ok': false, 'status': 0, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Trạng thái kết nối & tiến độ đồng bộ Zalo OA
  static Future<Map<String, dynamic>> fetchZaloOaStatus() =>
      _zaloCall('GET', 'status');

  /// Bật / tắt tính năng kết nối Zalo OA (chỉ Admin, Quản lý, Điều phối)
  static Future<Map<String, dynamic>> updateZaloOaConfig({
    required bool enabled,
  }) =>
      _zaloCall('PUT', 'config', body: {'enabled': enabled});

  /// Xin đường link cấp quyền Zalo OA (mở bằng trình duyệt)
  static Future<Map<String, dynamic>> requestZaloOaAuthorizeUrl() =>
      _zaloCall('POST', 'authorize-url');

  /// Bắt đầu đồng bộ toàn bộ người dùng Zalo OA vào danh sách Khách hàng
  static Future<Map<String, dynamic>> startZaloOaSync() =>
      _zaloCall('POST', 'sync');

  /// Danh sách nhóm (tag) phân loại người quan tâm của Zalo OA
  static Future<Map<String, dynamic>> fetchZaloOaGroups() =>
      _zaloCall('GET', 'groups');

  /// Danh sách nhóm hội thoại mà OA đang tham gia (kèm thống kê tin nhắn nhóm)
  static Future<Map<String, dynamic>> fetchZaloOaChatGroups() =>
      _zaloCall('GET', 'chat-groups');

  /// Lấy danh sách tin nhắn đã ghi nhận của một nhóm Zalo OA (theo dõi realtime qua webhook)
  static Future<Map<String, dynamic>> fetchZaloOaGroupMessages(
    String groupId, {
    int limit = 50,
    int? beforeId,
    int? afterId,
    String? search,
  }) {
    final qp = <String, String>{'limit': '$limit'};
    if (beforeId != null) qp['before_id'] = '$beforeId';
    if (afterId != null) qp['after_id'] = '$afterId';
    if (search != null && search.trim().isNotEmpty) {
      qp['search'] = search.trim();
    }
    final qs = Uri(queryParameters: qp).query;
    return _zaloCall(
      'GET',
      'chat-groups/${Uri.encodeComponent(groupId)}/messages?$qs',
    );
  }

  /// Đồng bộ lịch sử tin nhắn cũ của một nhóm Zalo OA từ API /v3.0/oa/group/conversation
  static Future<Map<String, dynamic>> syncZaloOaGroupMessages(
    String groupId, {
    int maxMessages = 200,
  }) => _zaloCall(
    'POST',
    'chat-groups/${Uri.encodeComponent(groupId)}/messages/sync',
    body: {'max_messages': maxMessages},
    timeoutSeconds: 60,
  );

  /// Đồng bộ lịch sử tin nhắn cũ từ Zalo OA cho toàn bộ nhóm đã lưu
  static Future<Map<String, dynamic>> syncAllZaloOaGroupMessages({
    int maxMessagesPerGroup = 100,
  }) => _zaloCall(
    'POST',
    'chat-groups/messages/sync-all',
    body: {'max_messages_per_group': maxMessagesPerGroup},
    timeoutSeconds: 120,
  );

  /// Kiểm tra 1 ảnh phiếu cân / phiếu giao trên nhóm Zalo OA bằng AI; hợp lệ & khớp đơn -> Hoàn thành
  static Future<Map<String, dynamic>> verifyZaloOaGroupMessageSlip(
    String groupId,
    int messageId, {
    bool force = true,
  }) => _zaloCall(
    'POST',
    'chat-groups/${Uri.encodeComponent(groupId)}/messages/$messageId/verify-slip',
    body: {'force': force},
    timeoutSeconds: 120,
  );

  /// Quét và kiểm tra các ảnh phiếu cân / phiếu giao gần đây trong 1 nhóm Zalo OA -> tự chốt Hoàn thành đơn
  static Future<Map<String, dynamic>> verifyZaloOaGroupSlips(
    String groupId, {
    int limit = 10,
    bool force = false,
  }) => _zaloCall(
    'POST',
    'chat-groups/${Uri.encodeComponent(groupId)}/verify-slips',
    body: {'limit': limit, 'force': force},
    timeoutSeconds: 180,
  );

  /// Kết nối Zalo OA và đồng bộ trực tiếp danh sách nhóm Zalo OA về phần mềm
  static Future<Map<String, dynamic>> refreshZaloOaChatGroups() =>
      _zaloCall('POST', 'chat-groups/refresh', timeoutSeconds: 45);

  /// Đặt tên hiển thị cho nhóm hội thoại (Zalo không cung cấp tên nhóm qua API)
  static Future<Map<String, dynamic>> renameZaloOaChatGroup(
          String groupId, String name) =>
      _zaloCall('POST', 'chat-groups/$groupId/rename', body: {'name': name});

  /// Thống kê nhanh số yêu cầu đặt chuyến từ nhóm Zalo OA đang chờ Điều phối xử lý
  static Future<Map<String, dynamic>> fetchZaloOaOrderRequestsSummary() =>
      _zaloCall('GET', 'order-requests/summary');

  /// Lấy danh sách yêu cầu đặt chuyến (số xe, số tấn) tự động bóc tách từ tin nhắn nhóm Zalo OA
  static Future<Map<String, dynamic>> fetchZaloOaOrderRequests({
    String status = 'pending',
    String? groupId,
    String? dateFrom,
    String? dateTo,
    String? search,
    int limit = 10,
    int offset = 0,
  }) {
    final qp = <String, String>{
      'status': status,
      'limit': '$limit',
      'offset': '$offset',
    };
    if (groupId != null && groupId.trim().isNotEmpty) {
      qp['group_id'] = groupId.trim();
    }
    if (dateFrom != null && dateFrom.trim().isNotEmpty) {
      qp['date_from'] = dateFrom.trim();
    }
    if (dateTo != null && dateTo.trim().isNotEmpty) {
      qp['date_to'] = dateTo.trim();
    }
    if (search != null && search.trim().isNotEmpty) {
      qp['search'] = search.trim();
    }
    final qs = Uri(queryParameters: qp).query;
    return _zaloCall('GET', 'order-requests?$qs');
  }

  /// Quét tin nhắn nhóm Zalo OA trong ngày hôm nay để bóc tách các yêu cầu đặt chuyến mới
  static Future<Map<String, dynamic>> scanZaloOaOrderRequests({
    int days = 1,
    bool reparseExisting = false,
  }) =>
      _zaloCall(
        'POST',
        'order-requests/scan',
        body: {'days': days, 'reparse_existing': reparseExisting},
        timeoutSeconds: 45,
      );

  /// Cập nhật trạng thái xử lý hoặc thông số của một yêu cầu đặt chuyến Zalo OA
  static Future<Map<String, dynamic>> updateZaloOaOrderRequest(
    int requestId,
    Map<String, dynamic> body,
  ) =>
      _zaloCall('PATCH', 'order-requests/$requestId', body: body);

  /// Gọi API dịch vụ GPS Bình Anh qua backend (backend giữ tài khoản Bình Anh).
  /// path: 'tracking' | 'route' | 'activity' | 'status'
  static Future<Map<String, dynamic>> binhAnhCall(
    String path, {
    Map<String, String>? query,
    Duration timeout = const Duration(seconds: 45),
  }) async {
    try {
      final uri = Uri.parse('$baseUrl/binhanh/$path')
          .replace(queryParameters: query);
      final res =
          await http.get(uri, headers: await _headers()).timeout(timeout);
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      final ok = res.statusCode >= 200 && res.statusCode < 300;
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'ok': ok,
        'status': res.statusCode,
        'data': decoded,
        'message': ok
            ? ''
            : (res.statusCode == 404
                ? 'Máy chủ chưa có dịch vụ Bình Anh (cần cập nhật backend)'
                : detail?.toString() ?? 'Lỗi máy chủ (${res.statusCode})'),
      };
    } on TimeoutException {
      return {'ok': false, 'status': 0, 'message': 'Dịch vụ Bình Anh phản hồi quá lâu, vui lòng thử lại.'};
    } catch (e) {
      return {'ok': false, 'status': 0, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Lấy danh sách cây dầu & trạm cấp nhiên liệu
  static Future<List<dynamic>> fetchGasStations() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/gas-stations'), headers: await _headers())
          .timeout(const Duration(seconds: 15));

      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Tạo mới cây dầu / trạm cấp nhiên liệu
  static Future<Map<String, dynamic>?> createGasStation({
    required String name,
    required String address,
    required double lat,
    required double lng,
    double allowedRadiusMeters = 500,
  }) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/gas-stations'),
            headers: await _headers(),
            body: jsonEncode({
              'name': name,
              'address': address,
              'lat': lat,
              'lng': lng,
              'allowed_radius_meters': allowedRadiusMeters,
            }),
          )
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 201 || res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
    } catch (_) {}
    return null;
  }

  /// Cập nhật thông tin cây dầu
  static Future<Map<String, dynamic>?> updateGasStation(
    int id, {
    required String name,
    required String address,
    required double lat,
    required double lng,
    required double allowedRadiusMeters,
  }) async {
    try {
      final res = await http
          .put(
            Uri.parse('$baseUrl/gas-stations/$id'),
            headers: await _headers(),
            body: jsonEncode({
              'name': name,
              'address': address,
              'lat': lat,
              'lng': lng,
              'allowed_radius_meters': allowedRadiusMeters,
            }),
          )
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
    } catch (_) {}
    return null;
  }

  /// Xóa cây dầu
  static Future<bool> deleteGasStation(int id) async {
    try {
      final res = await http
          .delete(
            Uri.parse('$baseUrl/gas-stations/$id'),
            headers: await _headers(),
          )
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) return true;
    } catch (_) {}
    return false;
  }

  /// Lấy danh sách ảnh Mã QR cố định của Cây dầu gắn theo từng phương tiện
  static Future<List<dynamic>> fetchGasStationQrCodes({
    int? gasStationId,
    String? plateNumber,
    bool activeOnly = false,
  }) async {
    try {
      final params = <String, String>{};
      if (gasStationId != null) params['gas_station_id'] = '$gasStationId';
      if (plateNumber != null && plateNumber.trim().isNotEmpty) {
        params['plate_number'] = plateNumber.trim();
      }
      if (activeOnly) params['active_only'] = 'true';
      final uri = Uri.parse('$baseUrl/gas-station-qr-codes')
          .replace(queryParameters: params.isEmpty ? null : params);
      final res = await http
          .get(uri, headers: await _headers())
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Tra cứu Mã QR Cây dầu đang kích hoạt của 1 biển số xe (dùng khi mở QR sau duyệt đề xuất đổ dầu)
  static Future<Map<String, dynamic>?> fetchGasStationQrByVehicle(
    String plateNumber, {
    int? gasStationId,
  }) async {
    try {
      final encoded = Uri.encodeComponent(plateNumber.trim());
      final uri = Uri.parse(
        gasStationId != null
            ? '$baseUrl/gas-station-qr-codes/by-vehicle/$encoded?gas_station_id=$gasStationId'
            : '$baseUrl/gas-station-qr-codes/by-vehicle/$encoded',
      );
      final res = await http
          .get(uri, headers: await _headers())
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      }
    } catch (_) {}
    return null;
  }

  /// Tạo mới / cập nhật (upsert) hoặc chỉnh sửa ảnh Mã QR Cây dầu theo từng xe
  static Future<Map<String, dynamic>> saveGasStationQrCode({
    int? id,
    required int gasStationId,
    required String plateNumber,
    required String qrImageUrl,
    String? qrCodeLabel,
    String? note,
    bool isActive = true,
  }) async {
    try {
      final uri = id == null
          ? Uri.parse('$baseUrl/gas-station-qr-codes')
          : Uri.parse('$baseUrl/gas-station-qr-codes/$id');
      final body = jsonEncode({
        'gas_station_id': gasStationId,
        'plate_number': plateNumber.trim(),
        'qr_image_url': qrImageUrl.trim(),
        'qr_code_label': qrCodeLabel?.trim(),
        'note': note?.trim(),
        'is_active': isActive,
      });
      final res = await (id == null
              ? http.post(uri, headers: await _headers(), body: body)
              : http.put(uri, headers: await _headers(), body: body))
          .timeout(const Duration(seconds: 10));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 || res.statusCode == 201) {
        return {'success': true, 'data': decoded};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message': detail?.toString() ?? 'Lỗi lưu Mã QR Cây dầu (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Xóa bản ghi Mã QR Cây dầu của phương tiện
  static Future<bool> deleteGasStationQrCode(int id) async {
    try {
      final res = await http
          .delete(
            Uri.parse('$baseUrl/gas-station-qr-codes/$id'),
            headers: await _headers(),
          )
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      return res.statusCode == 200 || res.statusCode == 204;
    } catch (_) {}
    return false;
  }

  /// Import hàng loạt ảnh Mã QR Cây dầu theo xe từ file Excel (.xlsx)
  /// cho một hoặc nhiều cây dầu được chọn ([gasStationIds]).
  static Future<Map<String, dynamic>> importGasStationQrExcel(
    List<int> bytes,
    String filename, {
    required List<int> gasStationIds,
  }) async {
    try {
      final request = http.MultipartRequest(
        'POST',
        Uri.parse('$baseUrl/gas-station-qr-codes/import-excel'),
      );
      final hdrs = await _headers();
      hdrs.remove('Content-Type');
      request.headers.addAll(hdrs);
      request.fields['gas_station_ids'] = gasStationIds.join(',');
      request.files.add(
        http.MultipartFile.fromBytes(
          'file',
          bytes,
          filename: filename,
        ),
      );
      final streamedResponse = await request.send().timeout(
        const Duration(seconds: 120),
      );
      final response = await http.Response.fromStream(streamedResponse);
      await _checkUnauthorized(response);
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      final data = decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : <String, dynamic>{};
      if (response.statusCode == 200) {
        return {
          'success': true,
          'sheetName': (data['sheet_name'] ?? '').toString(),
          'stations': List<Map<String, dynamic>>.from(
            (data['stations'] as List? ?? []).whereType<Map>().map(
              (e) => Map<String, dynamic>.from(e),
            ),
          ),
          'stationCount': data['station_count'] ?? 0,
          'totalExcelRows': data['total_excel_rows'] ?? 0,
          'matchedImages': data['matched_images'] ?? 0,
          'vehiclesImported': data['vehicles_imported'] ?? 0,
          'inserted': data['inserted'] ?? 0,
          'updated': data['updated'] ?? 0,
          'skipped': data['skipped'] ?? 0,
          'skippedDetails': List<String>.from(data['skipped_details'] ?? []),
          'errors': List<String>.from(data['errors'] ?? []),
          'itemsPreview': List<Map<String, dynamic>>.from(
            (data['items_preview'] as List? ?? []).whereType<Map>().map(
              (e) => Map<String, dynamic>.from(e),
            ),
          ),
        };
      }
      return {
        'success': false,
        'message': (data['detail'] ?? 'Import Excel Mã QR thất bại').toString(),
      };
    } catch (e) {
      return {'success': false, 'message': 'Không thể import Excel Mã QR: $e'};
    }
  }

  /// Lấy danh sách Đề xuất đổ dầu (phục vụ Điều phối, Quản lý và lịch sử của Tài xế)
  static Future<List<dynamic>> fetchFuelRequests({
    String? plateNumber,
    String? status,
    int? gasStationId,
    int? driverId,
    String? dateFrom,
    String? dateTo,
    int limit = 100,
  }) async {
    try {
      final params = <String, String>{'limit': '$limit'};
      if (plateNumber != null && plateNumber.trim().isNotEmpty) {
        params['plate_number'] = plateNumber.trim();
      }
      if (status != null && status.trim().isNotEmpty) {
        params['status'] = status.trim();
      }
      if (gasStationId != null) {
        params['gas_station_id'] = '$gasStationId';
      }
      if (driverId != null) {
        params['driver_id'] = '$driverId';
      }
      if (dateFrom != null && dateFrom.trim().isNotEmpty) {
        params['date_from'] = dateFrom.trim();
      }
      if (dateTo != null && dateTo.trim().isNotEmpty) {
        params['date_to'] = dateTo.trim();
      }
      final uri = Uri.parse(
        '$baseUrl/fuel-requests',
      ).replace(queryParameters: params);
      final res = await http
          .get(uri, headers: await _headers())
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Lấy đề xuất đổ dầu đang hoạt động (pending / approved) của phương tiện
  static Future<Map<String, dynamic>?> fetchActiveFuelRequest(
    String plateNumber,
  ) async {
    try {
      final encoded = Uri.encodeComponent(plateNumber.trim());
      final res = await http
          .get(
            Uri.parse('$baseUrl/fuel-requests/active/$encoded'),
            headers: await _headers(),
          )
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      }
    } catch (_) {}
    return null;
  }

  /// Tài xế tạo mới Đề xuất đổ dầu (bắt buộc kèm ảnh Đồng hồ taplo)
  static Future<Map<String, dynamic>> createFuelRequest({
    required String plateNumber,
    required String beforeTaploPhotoUrl,
    double? beforeOdoKm,
    int? gasStationId,
    int? orderId,
    String? orderCode,
    String? requestNote,
    double? gpsLat,
    double? gpsLng,
  }) async {
    try {
      final body = jsonEncode({
        'plate_number': plateNumber.trim(),
        'before_taplo_photo_url': beforeTaploPhotoUrl.trim(),
        if (beforeOdoKm != null) 'before_odo_km': beforeOdoKm,
        if (gasStationId != null) 'gas_station_id': gasStationId,
        if (orderId != null) 'order_id': orderId,
        if (orderCode != null && orderCode.trim().isNotEmpty)
          'order_code': orderCode.trim(),
        if (requestNote != null && requestNote.trim().isNotEmpty)
          'request_note': requestNote.trim(),
        if (gpsLat != null) 'gps_lat': gpsLat,
        if (gpsLng != null) 'gps_lng': gpsLng,
      });
      final res = await http
          .post(
            Uri.parse('$baseUrl/fuel-requests'),
            headers: await _headers(),
            body: body,
          )
          .timeout(const Duration(seconds: 95));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 || res.statusCode == 201) {
        return {'success': true, 'data': decoded};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message':
            detail?.toString() ??
            'Không thể gửi đề xuất đổ dầu (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Lỗi kết nối API: $e'};
    }
  }

  /// Điều phối / Quản lý phê duyệt (mở Mã QR 1 lần) hoặc từ chối đề xuất đổ dầu
  static Future<Map<String, dynamic>> reviewFuelRequest(
    int requestId, {
    required String action,
    int? gasStationId,
    String? note,
  }) async {
    try {
      final body = jsonEncode({
        'action': action,
        if (gasStationId != null) 'gas_station_id': gasStationId,
        if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
      });
      final res = await http
          .post(
            Uri.parse('$baseUrl/fuel-requests/$requestId/review'),
            headers: await _headers(),
            body: body,
          )
          .timeout(const Duration(seconds: 10));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200) {
        return {'success': true, 'data': decoded};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message':
            detail?.toString() ??
            'Không thể phê duyệt đề xuất đổ dầu (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Lỗi kết nối API: $e'};
    }
  }

  /// Chỉnh sửa thông tin đề xuất đổ dầu khi có sai lệch (CHỈ dành riêng cho Quản trị viên admin)
  static Future<Map<String, dynamic>> updateFuelRequest(
    int requestId, {
    required Map<String, dynamic> payload,
  }) async {
    try {
      final res = await http
          .put(
            Uri.parse('$baseUrl/fuel-requests/$requestId'),
            headers: await _headers(),
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 12));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200) {
        return {'success': true, 'data': decoded};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message':
            detail?.toString() ??
            'Không thể cập nhật đề xuất đổ dầu (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Lỗi kết nối API: $e'};
    }
  }

  // ============ YÊU CẦU BÁO NGHỈ TÀI XẾ (CHỜ ĐIỀU PHỐI / QUẢN LÝ DUYỆT) ============

  /// Lấy danh sách yêu cầu Báo nghỉ (Điều phối / Quản lý xem tất cả; Tài xế xem của mình)
  static Future<List<dynamic>> fetchRestRequests({
    String? status,
    String? plateNumber,
    int? driverId,
    int limit = 80,
  }) async {
    try {
      final params = <String, String>{'limit': '$limit'};
      if (status != null && status.trim().isNotEmpty && status != 'ALL') {
        params['status_filter'] = status.trim();
      }
      if (plateNumber != null && plateNumber.trim().isNotEmpty) {
        params['plate_number'] = plateNumber.trim();
      }
      if (driverId != null) {
        params['driver_id'] = '$driverId';
      }
      final uri = Uri.parse(
        '$baseUrl/rest-requests',
      ).replace(queryParameters: params);
      final res = await http
          .get(uri, headers: await _headers())
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Lấy yêu cầu Báo nghỉ đang hiệu lực (pending / approved) và yêu cầu gần nhất của phương tiện
  static Future<Map<String, dynamic>?> fetchActiveRestRequest(
    String plateNumber,
  ) async {
    try {
      final encoded = Uri.encodeComponent(plateNumber.trim());
      final res = await http
          .get(
            Uri.parse('$baseUrl/rest-requests/active/$encoded'),
            headers: await _headers(),
          )
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      }
    } catch (_) {}
    return null;
  }

  /// Tài xế gửi yêu cầu Báo nghỉ (chọn ngày bắt đầu nghỉ và ngày làm việc lại)
  static Future<Map<String, dynamic>> createRestRequest({
    required String plateNumber,
    required String restStartDate,
    required String returnWorkDate,
    String? reason,
  }) async {
    try {
      final body = jsonEncode({
        'plate_number': plateNumber.trim(),
        'rest_start_date': restStartDate.trim(),
        'return_work_date': returnWorkDate.trim(),
        if (reason != null && reason.trim().isNotEmpty) 'reason': reason.trim(),
      });
      final res = await http
          .post(
            Uri.parse('$baseUrl/rest-requests'),
            headers: await _headers(),
            body: body,
          )
          .timeout(const Duration(seconds: 10));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 || res.statusCode == 201) {
        return {'success': true, 'data': decoded};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message':
            detail?.toString() ??
            'Không thể gửi yêu cầu Báo nghỉ (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Lỗi kết nối API: $e'};
    }
  }

  /// Điều phối / Quản lý đồng ý duyệt hoặc từ chối yêu cầu Báo nghỉ
  static Future<Map<String, dynamic>> reviewRestRequest(
    int requestId, {
    required String action,
    String? note,
  }) async {
    try {
      final body = jsonEncode({
        'action': action,
        if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
      });
      final res = await http
          .post(
            Uri.parse('$baseUrl/rest-requests/$requestId/review'),
            headers: await _headers(),
            body: body,
          )
          .timeout(const Duration(seconds: 10));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200) {
        return {'success': true, 'data': decoded};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message':
            detail?.toString() ??
            'Không thể xử lý yêu cầu Báo nghỉ (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Lỗi kết nối API: $e'};
    }
  }

  /// Tài xế (hoặc Điều phối / Quản lý) hủy yêu cầu Báo nghỉ đang chờ duyệt
  static Future<Map<String, dynamic>> cancelRestRequest(int requestId) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/rest-requests/$requestId/cancel'),
            headers: await _headers(),
          )
          .timeout(const Duration(seconds: 10));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200) {
        return {'success': true, 'data': decoded};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message':
            detail?.toString() ??
            'Không thể hủy yêu cầu Báo nghỉ (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Lỗi kết nối API: $e'};
    }
  }

  /// Tài xế gửi đủ 03 ảnh nghiệm thu sau khi đổ dầu:
  /// (1) Ảnh Đồng hồ taplo sau khi đổ, (2) Ảnh Miệng bình dầu đầy, (3) Ảnh Phiếu dầu
  /// để đóng lượt đổ (tổng 4 hình cả 2 bước) và ẩn Mã QR.
  /// Hủy phiên đổ dầu (khi chưa đổ, cây xăng hỏng, đổi ý hoặc điều phối yêu cầu)
  static Future<Map<String, dynamic>> cancelFuelRequest(
    int requestId, {
    String? reason,
  }) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/fuel-requests/$requestId/cancel'),
            headers: await _headers(),
            body: jsonEncode({
              if (reason != null && reason.trim().isNotEmpty) 'reason': reason.trim(),
            }),
          )
          .timeout(const Duration(seconds: 30));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200) {
        return {'success': true, 'data': decoded};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message': detail?.toString() ?? 'Không thể hủy đề xuất đổ dầu (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Lỗi kết nối khi hủy đề xuất: $e'};
    }
  }

  static Future<Map<String, dynamic>> completeFuelRequest(
    int requestId, {
    required String afterTaploPhotoUrl,
    required String fuelTankPhotoUrl,
    required String fuelReceiptPhotoUrl,
    double? afterOdoKm,
    double? litersFilled,
    String? note,
    double? gpsLat,
    double? gpsLng,
  }) async {
    try {
      final body = jsonEncode({
        'after_taplo_photo_url': afterTaploPhotoUrl.trim(),
        'fuel_tank_photo_url': fuelTankPhotoUrl.trim(),
        'fuel_receipt_photo_url': fuelReceiptPhotoUrl.trim(),
        if (afterOdoKm != null) 'after_odo_km': afterOdoKm,
        if (litersFilled != null) 'liters_filled': litersFilled,
        if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
        if (gpsLat != null) 'gps_lat': gpsLat,
        if (gpsLng != null) 'gps_lng': gpsLng,
      });
      final res = await http
          .post(
            Uri.parse('$baseUrl/fuel-requests/$requestId/complete'),
            headers: await _headers(),
            body: body,
          )
          .timeout(const Duration(seconds: 95));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200) {
        return {'success': true, 'data': decoded};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message':
            detail?.toString() ??
            'Không thể hoàn tất nghiệm thu đổ dầu (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Lỗi kết nối API: $e'};
    }
  }

  /// Lấy danh sách tài xế
  static Future<List<dynamic>> fetchDrivers() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/drivers'), headers: await _headers())
          .timeout(const Duration(seconds: 15));

      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Lấy danh sách toàn bộ tài khoản người dùng
  static Future<List<dynamic>> fetchUsers() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/users'), headers: await _headers())
          .timeout(const Duration(seconds: 15));

      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Lấy danh sách vai trò phân quyền (Roles)
  static Future<List<dynamic>> fetchRoles() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/rbac/roles'), headers: await _headers())
          .timeout(const Duration(seconds: 15));

      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Lấy danh sách quyền hạt nhân (Permissions)
  static Future<List<dynamic>> fetchPermissions() async {
    try {
      final res = await http
          .get(
            Uri.parse('$baseUrl/rbac/permissions'),
            headers: await _headers(),
          )
          .timeout(const Duration(seconds: 15));

      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Tạo vai trò phân quyền mới (Role) kèm quyền (Permissions)
  static Future<Map<String, dynamic>> createRole(
    Map<String, dynamic> payload,
  ) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/rbac/roles'),
            headers: await _headers(),
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 201) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi tạo vai trò',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Cập nhật vai trò và danh sách quyền hạt nhân
  static Future<Map<String, dynamic>> updateRole(
    int roleId,
    Map<String, dynamic> payload,
  ) async {
    try {
      final res = await http
          .put(
            Uri.parse('$baseUrl/rbac/roles/$roleId'),
            headers: await _headers(),
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi cập nhật vai trò',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Xóa vai trò phân quyền
  static Future<Map<String, dynamic>> deleteRole(int roleId) async {
    try {
      final res = await http
          .delete(
            Uri.parse('$baseUrl/rbac/roles/$roleId'),
            headers: await _headers(),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi xóa vai trò',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Tạo tài khoản người dùng mới kèm vai trò
  static Future<Map<String, dynamic>> createUser(
    Map<String, dynamic> payload,
  ) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/users'),
            headers: await _headers(),
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 201) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi tạo tài khoản',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Cập nhật thông tin tài khoản người dùng
  static Future<Map<String, dynamic>> updateUser(
    int userId,
    Map<String, dynamic> payload,
  ) async {
    try {
      final res = await http
          .put(
            Uri.parse('$baseUrl/users/$userId'),
            headers: await _headers(),
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi cập nhật tài khoản',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Đổi mật khẩu tài khoản người dùng
  static Future<Map<String, dynamic>> changePassword(
    int userId,
    String newPassword,
  ) async {
    try {
      final res = await http
          .put(
            Uri.parse('$baseUrl/users/$userId/password'),
            headers: await _headers(),
            body: jsonEncode({'new_password': newPassword}),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi đổi mật khẩu',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Xóa tài khoản người dùng
  static Future<Map<String, dynamic>> deleteUser(int userId) async {
    try {
      final res = await http
          .delete(
            Uri.parse('$baseUrl/users/$userId'),
            headers: await _headers(),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi xóa tài khoản',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  // ===== HỒ SƠ CÁ NHÂN (SELF-SERVICE) =====

  /// Lấy thông tin hồ sơ của tài khoản đang đăng nhập (GET /auth/me)
  static Future<Map<String, dynamic>?> fetchMyProfile() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/auth/me'), headers: await _headers())
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
    } catch (_) {}
    return null;
  }

  /// Cập nhật hồ sơ cá nhân của chính mình (PUT /me/profile)
  static Future<Map<String, dynamic>> updateMyProfile(Map<String, dynamic> body) async {
    try {
      final res = await http
          .put(Uri.parse('$baseUrl/me/profile'), headers: await _headers(), body: jsonEncode(body))
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      final data = jsonDecode(res.body);
      if (res.statusCode == 200) {
        return {'success': true, 'data': data};
      }
      return {'success': false, 'message': data['detail'] ?? 'Cập nhật hồ sơ thất bại.'};
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Đổi mật khẩu của chính mình (PUT /me/password)
  static Future<Map<String, dynamic>> changeMyPassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    try {
      final res = await http
          .put(Uri.parse('$baseUrl/me/password'), headers: await _headers(), body: jsonEncode({
            'current_password': currentPassword,
            'new_password': newPassword,
          }))
          .timeout(const Duration(seconds: 8));
      await _checkUnauthorized(res);
      final data = jsonDecode(res.body);
      if (res.statusCode == 200) {
        return {'success': true, 'message': data['message'] ?? 'Đổi mật khẩu thành công.'};
      }
      return {'success': false, 'message': data['detail'] ?? 'Đổi mật khẩu thất bại.'};
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Tải tệp hình ảnh lên server và nhận URL lưu trữ
  static Future<Map<String, dynamic>> uploadImage(String filePath) async {
    try {
      final request = http.MultipartRequest(
        'POST',
        Uri.parse('$baseUrl/upload/image'),
      );
      final token = await AuthService.getToken();
      if (token != null && token.isNotEmpty) {
        request.headers['Authorization'] = 'Bearer $token';
      }
      request.files.add(await http.MultipartFile.fromPath('file', filePath));
      final response = await () async {
        final streamedResponse = await request.send();
        return http.Response.fromStream(streamedResponse);
      }()
          .timeout(const Duration(seconds: 25));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        return {
          'success': true,
          'url': data['url'],
          'filename': data['filename'],
        };
      } else {
        return {'success': false, 'message': 'Lỗi máy chủ khi tải ảnh'};
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể upload ảnh: $e'};
    }
  }

  /// Tải ảnh lên máy chủ từ mảng byte (tương thích đa nền tảng với FilePicker)
  static Future<Map<String, dynamic>> uploadImageBytes(
    List<int> bytes,
    String filename,
  ) async {
    try {
      final request = http.MultipartRequest(
        'POST',
        Uri.parse('$baseUrl/upload/image'),
      );
      final token = await AuthService.getToken();
      if (token != null && token.isNotEmpty) {
        request.headers['Authorization'] = 'Bearer $token';
      }
      request.files.add(
        http.MultipartFile.fromBytes('file', bytes, filename: filename),
      );
      final response = await () async {
        final streamedResponse = await request.send();
        return http.Response.fromStream(streamedResponse);
      }()
          .timeout(const Duration(seconds: 25));
      if (response.statusCode == 200) {
        final data = jsonDecode(utf8.decode(response.bodyBytes));
        return {
          'success': true,
          'url': data['url'],
          'filename': data['filename'],
        };
      }
      return {'success': false, 'message': 'Lỗi máy chủ khi tải ảnh (${response.statusCode})'};
    } catch (e) {
      return {'success': false, 'message': 'Không thể upload ảnh: $e'};
    }
  }

  /// Import danh sách khách hàng từ file Excel (theo mẫu "cấu trúc khách hàng.xlsx").
  /// [bytes] là nội dung file .xlsx, [filename] là tên gốc của file.
  /// Trả về: {success, inserted, updated, groupsLearned, skipped, skippedDetails, errors, total, message}
  static Future<Map<String, dynamic>> importCustomersExcel(
    List<int> bytes,
    String filename,
  ) async {
    try {
      final request = http.MultipartRequest(
        'POST',
        Uri.parse('$baseUrl/customers/import-excel'),
      );
      request.headers.addAll(await _headers().then((h) {
        h.remove('Content-Type'); // để http tự đặt multipart boundary
        return h;
      }));
      request.files.add(http.MultipartFile.fromBytes(
        'file',
        bytes,
        filename: filename,
      ));
      final streamedResponse =
          await request.send().timeout(const Duration(seconds: 60));
      final response = await http.Response.fromStream(streamedResponse);
      await _checkUnauthorized(response);
      final data = jsonDecode(response.body);
      if (response.statusCode == 200) {
        return {
          'success': true,
          'inserted': data['inserted'] ?? 0,
          'updated': data['updated'] ?? 0,
          'groupsLearned': data['groups_learned'] ?? 0,
          'withGroup': data['with_group'] ?? 0,
          'linkedCustomers': data['linked_customers'] ?? 0,
          'linkedLocations': data['linked_locations'] ?? 0,
          'missingGroupColumns': List<String>.from(data['missing_group_columns'] ?? []),
          'skipped': data['skipped'] ?? 0,
          'skippedDetails': List<String>.from(data['skipped_details'] ?? []),
          'errors': List<String>.from(data['errors'] ?? []),
          'total': data['total'] ?? 0,
        };
      }
      return {
        'success': false,
        'message': (data['detail'] ?? 'Import thất bại').toString(),
      };
    } catch (e) {
      return {'success': false, 'message': 'Không thể import Excel: $e'};
    }
  }

  /// Import danh sách Điểm nhận/Giao hàng từ file Excel (theo mẫu "DS DIEM VIETMAP.xlsx").
  /// - Dòng bôi vàng -> Điểm nhận (PICKUP).
  /// - Các dòng còn lại -> Điểm giao (DELIVERY).
  /// - [replaceAll] = true: xóa toàn bộ dữ liệu cũ của Điểm nhận/Giao và cập nhật mới từ file Excel.
  static Future<Map<String, dynamic>> importLocationsExcel(
    List<int> bytes,
    String filename, {
    bool replaceAll = true,
  }) async {
    try {
      final request = http.MultipartRequest(
        'POST',
        Uri.parse('$baseUrl/locations/import-excel?replace_all=$replaceAll'),
      );
      request.headers.addAll(await _headers().then((h) {
        h.remove('Content-Type');
        return h;
      }));
      request.files.add(http.MultipartFile.fromBytes(
        'file',
        bytes,
        filename: filename,
      ));
      final streamedResponse =
          await request.send().timeout(const Duration(seconds: 60));
      final response = await http.Response.fromStream(streamedResponse);
      await _checkUnauthorized(response);
      final data = jsonDecode(utf8.decode(response.bodyBytes));
      if (response.statusCode == 200) {
        return {
          'success': true,
          'inserted': data['inserted'] ?? 0,
          'updated': data['updated'] ?? 0,
          'skipped': data['skipped'] ?? 0,
          'pickupCount': data['pickup_count'] ?? 0,
          'deliveryCount': data['delivery_count'] ?? 0,
          'linkedLocations': data['linked_locations'] ?? 0,
          'linkedCustomers': data['linked_customers'] ?? 0,
          'errors': List<String>.from(data['errors'] ?? []),
          'total': data['total'] ?? 0,
        };
      }
      return {
        'success': false,
        'message': (data['detail'] ?? 'Import thất bại').toString(),
      };
    } catch (e) {
      return {'success': false, 'message': 'Không thể import Excel: $e'};
    }
  }

  /// Lấy danh sách các điều phối viên đang trong ca trực
  static Future<List<dynamic>> fetchActiveShifts() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/shifts/active'), headers: await _headers())
          .timeout(const Duration(seconds: 6));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Điều phối viên bấm nhận ca
  static Future<Map<String, dynamic>> checkinShift({
    String shiftName = 'Ca ngày',
    String? note,
  }) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/shifts/checkin'),
            headers: await _headers(),
            body: jsonEncode({'shift_name': shiftName, 'note': note}),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200 || res.statusCode == 201) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {'success': false, 'message': err['detail'] ?? 'Lỗi nhận ca'};
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Điều phối viên kết thúc / bàn giao ca.
  /// [userId] truyền user_id của điều phối viên khác: CHỈ tài khoản Quản trị
  /// viên (admin) mới được phép, backend sẽ chặn 403 nếu không đủ quyền.
  static Future<Map<String, dynamic>> checkoutShift({String? note, int? userId}) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/shifts/checkout'),
            headers: await _headers(),
            body: jsonEncode({'note': note, if (userId != null) 'user_id': userId}),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi kết thúc ca',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Lấy toàn bộ lịch sử ca trực của các điều phối viên
  static Future<List<dynamic>> fetchShiftHistory({
    int? userId,
    int limit = 50,
  }) async {
    try {
      String url = '$baseUrl/shifts/history?limit=$limit';
      if (userId != null) {
        url += '&user_id=$userId';
      }
      final res = await http
          .get(Uri.parse(url), headers: await _headers())
          .timeout(const Duration(seconds: 20));

      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Lấy lịch sử hoạt động của Tài xế (Báo nghỉ, hủy báo nghỉ, ...) để Điều phối / Quản lý tra cứu
  static Future<List<dynamic>> fetchDriverActivityLogs({
    int? userId,
    String? username,
    String? plate,
    String? action,
    String? dateFrom,
    String? dateTo,
    int limit = 100,
  }) async {
    try {
      String url = '$baseUrl/driver-activity-logs?limit=$limit';
      if (userId != null) {
        url += '&user_id=$userId';
      }
      if (username != null && username.isNotEmpty) {
        url += '&username=${Uri.encodeComponent(username)}';
      }
      if (plate != null && plate.isNotEmpty) {
        url += '&plate=${Uri.encodeComponent(plate)}';
      }
      if (action != null && action.isNotEmpty) {
        url += '&action=${Uri.encodeComponent(action)}';
      }
      if (dateFrom != null && dateFrom.isNotEmpty) {
        url += '&date_from=${Uri.encodeComponent(dateFrom)}';
      }
      if (dateTo != null && dateTo.isNotEmpty) {
        url += '&date_to=${Uri.encodeComponent(dateTo)}';
      }
      final res = await http
          .get(Uri.parse(url), headers: await _headers())
          .timeout(const Duration(seconds: 20));

      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  static final Map<String, Future<List<dynamic>?>>
      _inFlightInspectionsRequests = {};

  /// Lấy danh sách kiểm tra xe của tài xế; trả về `null` nếu lỗi mạng/timeout/non-200
  /// để AppState không xóa nhầm trạng thái duyệt & chuyến hàng đang lưu offline.
  static Future<List<dynamic>?> fetchInspectionsOrNull({
    String? date,
    String? plateNumber,
    int? driverId,
    bool matchPlateOrDriver = false,
    int? limit,
    bool forceRefresh = false,
  }) {
    final queryParams = <String, String>{};
    if (date != null && date.isNotEmpty) {
      queryParams['date'] = date;
    }
    if (plateNumber != null && plateNumber.isNotEmpty) {
      queryParams['plate_number'] = plateNumber;
    }
    if (driverId != null) {
      queryParams['driver_id'] = '$driverId';
    }
    if (matchPlateOrDriver) {
      queryParams['match_plate_or_driver'] = 'true';
    }
    if (limit != null && limit > 0) {
      queryParams['limit'] = '$limit';
    }
    final uri = queryParams.isEmpty
        ? Uri.parse('$baseUrl/inspections')
        : Uri.parse('$baseUrl/inspections')
            .replace(queryParameters: queryParams);
    final cacheKey = uri.toString();

    final existing = _inFlightInspectionsRequests[cacheKey];
    if (!forceRefresh && existing != null) return existing;

    final future = () async {
      try {
        final res = await http
            .get(uri, headers: await _headers())
            .timeout(const Duration(seconds: 20));

        await _checkUnauthorized(res);
        if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
          final decoded = res.bodyBytes.length > 100000
              ? await compute(_decodeJsonListUtf8, res.bodyBytes)
              : _decodeJsonListUtf8(res.bodyBytes);
          if (decoded != null) {
            return decoded;
          }
        }
      } catch (_) {}
      return null;
    }();

    _inFlightInspectionsRequests[cacheKey] = future;
    future.whenComplete(() {
      if (identical(_inFlightInspectionsRequests[cacheKey], future)) {
        _inFlightInspectionsRequests.remove(cacheKey);
      }
    });
    return future;
  }

  /// Lấy danh sách kiểm tra xe 5 ảnh của tài xế
  static Future<List<dynamic>> fetchInspections({
    String? date,
    String? plateNumber,
  }) async {
    return (await fetchInspectionsOrNull(
          date: date,
          plateNumber: plateNumber,
        )) ??
        [];
  }

  /// Lấy trạng thái kiểm tra 5 ảnh tuần và khóa dầu tự động từ máy chủ.
  static Future<Map<String, dynamic>?> fetchInspectionStatusOrNull(
    String plateNumber,
  ) async {
    final cleanPlate = plateNumber.trim();
    if (cleanPlate.isEmpty) return null;
    try {
      final token = await AuthService.getToken();
      if (token == null || token.isEmpty) return null;
      final res = await http
          .get(
            Uri.parse(
              '$baseUrl/inspection/status/${Uri.encodeComponent(cleanPlate)}',
            ),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
            },
          )
          .timeout(const Duration(seconds: 12));
      if (res.statusCode == 200) {
        final decoded = jsonDecode(utf8.decode(res.bodyBytes));
        if (decoded is Map<String, dynamic>) return decoded;
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Gửi dữ liệu kiểm tra xe 5 ảnh của tài xế lên hệ thống
  static Future<Map<String, dynamic>> submitInspection({
    required String checkDate,
    required String plateNumber,
    required String imgFront,
    required String imgRear,
    required String imgLeft,
    required String imgRight,
    required String imgDashboard,
    required double gpsLat,
    required double gpsLng,
    required double gpsAccuracy,
    required String deviceId,
    required double kmOcr,
    required double kmConfirmed,
    List<Map<String, dynamic>>? photoGps,
  }) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/inspection/submit'),
            headers: await _headers(),
            body: jsonEncode({
              'check_date': checkDate,
              'plate_number': plateNumber,
              'img_front_underbody': imgFront,
              'img_rear_underbody': imgRear,
              'img_left_side': imgLeft,
              'img_right_side': imgRight,
              'img_dashboard': imgDashboard,
              'gps_lat': gpsLat,
              'gps_lng': gpsLng,
              'gps_accuracy': gpsAccuracy,
              'device_id': deviceId,
              'km_ocr': kmOcr,
              'km_confirmed': kmConfirmed,
              if (photoGps != null) 'photo_gps': photoGps,
            }),
          )
          .timeout(const Duration(seconds: 35));

      await _checkUnauthorized(res);
      if (res.statusCode == 201 || res.statusCode == 200) {
        return {'success': true, 'data': jsonDecode(utf8.decode(res.bodyBytes))};
      } else {
        final err = res.bodyBytes.isEmpty
            ? {}
            : jsonDecode(utf8.decode(res.bodyBytes));
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi gửi kiểm tra xe',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Điều phối viên duyệt / xử lý cờ kiểm tra xe 5 ảnh
    /// Ghi nhận lý do vì sao xe đang chờ giao hàng
  static Future<Map<String, dynamic>> submitOrderWaitingReason({
    required int orderId,
    required String reason,
    String? voiceUrl,
  }) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/orders/$orderId/waiting-reason'),
            headers: await _headers(),
            body: jsonEncode({
              'reason': reason,
              'voice_url': voiceUrl,
            }),
          )
          .timeout(const Duration(seconds: 10));

      await _checkUnauthorized(res);
      if (res.statusCode == 200 || res.statusCode == 201) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi ghi nhận lý do chờ',
        };
      }
    } catch (e) {
      return {'success': false, 'message': "Không thể kết nối API: $e"};
    }
  }

  static Future<Map<String, dynamic>> reviewInspection(
    int inspectionId, {
    required String flagStatus,
    String? flagReason,
  }) async {
    try {
      final res = await http
          .put(
            Uri.parse('$baseUrl/inspections/$inspectionId/review'),
            headers: await _headers(),
            body: jsonEncode({
              'flag_status': flagStatus,
              'flag_reason': flagReason,
            }),
          )
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
        return {
          'success': false,
          'message': err['detail'] ?? 'Lỗi cập nhật trạng thái duyệt xe',
        };
      }
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Gửi hình chụp chứng từ / sự cố gắn vào đơn hàng vận tải:
  /// photoType:
  ///   - 'pump_slip_before' : B1. Vào nhà máy (Đồng hồ taplo, có thể kèm odoKm)
  ///   - 'weigh_slip'       : B2. Ra nhà máy (Phiếu cân)
  ///   - 'arrival_photo'    : B3. Đến công trình (Đồng hồ taplo, có thể kèm odoKm)
  ///   - 'delivery_slip'    : B4. Giao hàng xong (Biên bản giao hàng)
  ///   - 'breakdown' | 'repair'
  /// Mọi ảnh của tài xế đều kèm tọa độ GPS lúc chụp (gps_lat, gps_lng, gps_accuracy, gps_captured_at).
  static Future<Map<String, dynamic>?> submitOrderAttachment({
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
    String? repairStatus,
  }) async {
    try {
      final body = <String, dynamic>{
        'photo_type': photoType,
        'photo_base64': photoBase64,
        if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
        if (tonnage != null) 'tonnage': tonnage,
        if (slipCode != null && slipCode.trim().isNotEmpty)
          'slip_code': slipCode.trim(),
        if (odoKm != null && odoKm > 0) 'odo_km': odoKm,
        if (location != null && location.trim().isNotEmpty)
          'location': location.trim(),
        if (gpsLat != null) 'gps_lat': gpsLat,
        if (gpsLng != null) 'gps_lng': gpsLng,
        if (gpsAccuracy != null) 'gps_accuracy': gpsAccuracy,
        if (gpsCapturedAt != null) 'gps_captured_at': gpsCapturedAt,
        if (repairStatus != null && repairStatus.trim().isNotEmpty)
          'repair_status': repairStatus.trim(),
      };
      final res = await http
          .post(
            Uri.parse('$baseUrl/orders/$orderId/attachment'),
            headers: await _headers(),
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 15));
      await _checkUnauthorized(res);
      if (res.statusCode == 200 || res.statusCode == 201) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      }
      try {
        final err = jsonDecode(utf8.decode(res.bodyBytes));
        final msg = err is Map ? (err['detail'] ?? err['message']) : null;
        return {
          '_error': msg?.toString() ?? 'Lỗi tải ảnh lên máy chủ (${res.statusCode})',
          '_statusCode': res.statusCode,
        };
      } catch (_) {
        return {
          '_error': 'Lỗi máy chủ (${res.statusCode})',
          '_statusCode': res.statusCode,
        };
      }
    } catch (e) {
      return {
        '_error': 'Không thể kết nối máy chủ: $e',
        '_networkError': true,
      };
    }
  }

  /// Đẩy lại thông báo kèm ảnh của một bước giao hàng về nhóm Zalo OA (Điều phối / Quản lý)
  static Future<Map<String, dynamic>> resendOrderStepToZalo({
    required int orderId,
    required String photoType,
  }) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/orders/$orderId/zalo-resend'),
            headers: await _headers(),
            body: jsonEncode({'photo_type': photoType}),
          )
          .timeout(const Duration(seconds: 25));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 && decoded is Map) {
        return {'success': true, ...Map<String, dynamic>.from(decoded)};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message': detail?.toString() ?? 'Lỗi đẩy lại Zalo OA (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Không thể kết nối API: $e'};
    }
  }

  /// Xuất báo cáo giao hàng hoặc danh sách đơn hàng vận tải ra file Excel (.xlsx).
  /// Nếu truyền [startDate]/[endDate] (kèm [template] = 'delivery_report'),
  /// máy chủ xuất đúng mẫu 2 sheet (Sheet1 & Tổng hợp ngày) theo khoảng ngày đã chọn.
  static Future<Map<String, dynamic>> exportOrdersExcel({
    List<int>? orderIds,
    DateTime? startDate,
    DateTime? endDate,
    String? template,
  }) async {
    try {
      final headers = await _headers();
      headers['Accept'] =
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet, application/json';
      String fmtIso(DateTime d) =>
          '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
      final payload = <String, dynamic>{};
      if (orderIds != null && orderIds.isNotEmpty) {
        payload['order_ids'] = orderIds;
      }
      if (startDate != null) {
        payload['start_date'] = fmtIso(startDate);
      }
      if (endDate != null) {
        payload['end_date'] = fmtIso(endDate);
      }
      if (template != null && template.trim().isNotEmpty) {
        payload['template'] = template.trim();
      }
      final res = await http
          .post(
            Uri.parse('$baseUrl/orders/export-excel'),
            headers: headers,
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 60));
      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        String filename =
            'Don_Hang_Van_Tai_${DateTime.now().millisecondsSinceEpoch}.xlsx';
        final cd = res.headers['content-disposition'] ?? '';
        final match = RegExp(r'filename="?([^";]+)"?').firstMatch(cd);
        if (match != null && (match.group(1) ?? '').trim().isNotEmpty) {
          filename = match.group(1)!.trim();
        }
        return {
          'ok': true,
          'bytes': Uint8List.fromList(res.bodyBytes),
          'filename': filename,
        };
      }
      String message = 'Không xuất được file Excel (${res.statusCode})';
      if (res.bodyBytes.isNotEmpty) {
        try {
          final decoded = jsonDecode(utf8.decode(res.bodyBytes));
          if (decoded is Map && decoded['detail'] != null) {
            message = decoded['detail'].toString();
          }
        } catch (_) {}
      }
      return {'ok': false, 'message': message};
    } catch (e) {
      return {'ok': false, 'message': 'Không thể kết nối API xuất Excel: $e'};
    }
  }

  /// T7: Tra cứu chuỗi lịch sử ODO và bảng đối chiếu định mức vận hành theo bộ lọc.
  static Future<Map<String, dynamic>> fetchOdoHistory({
    String? plateNumber,
    String? sourceType,
    String? dateFrom,
    String? dateTo,
    String? search,
    bool onlyAnomaly = false,
    int limit = 1000,
  }) async {
    try {
      final params = <String, String>{'limit': limit.toString()};
      if (plateNumber != null &&
          plateNumber.trim().isNotEmpty &&
          plateNumber.trim().toUpperCase() != 'ALL') {
        params['plate_number'] = plateNumber.trim();
      }
      if (sourceType != null &&
          sourceType.trim().isNotEmpty &&
          sourceType.trim().toUpperCase() != 'ALL') {
        params['source_type'] = sourceType.trim();
      }
      if (dateFrom != null && dateFrom.trim().isNotEmpty) {
        params['date_from'] = dateFrom.trim();
      }
      if (dateTo != null && dateTo.trim().isNotEmpty) {
        params['date_to'] = dateTo.trim();
      }
      if (search != null && search.trim().isNotEmpty) {
        params['search'] = search.trim();
      }
      if (onlyAnomaly) {
        params['only_anomaly'] = 'true';
      }
      final uri = Uri.parse(
        '$baseUrl/odo-history',
      ).replace(queryParameters: params);
      final res = await http
          .get(uri, headers: await _headers())
          .timeout(const Duration(seconds: 25));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 && decoded is Map) {
        return {'ok': true, 'data': Map<String, dynamic>.from(decoded)};
      }
      // Dự phòng tương thích khi máy chủ Production chưa cập nhật endpoint /api/v1/odo-history (404):
      // tự tổng hợp trực tiếp từ 4 API hiện hữu (/inspections, /fuel-requests, /orders, /vehicles).
      if (res.statusCode == 404) {
        final results = await Future.wait<List<dynamic>>([
          fetchInspections(
            plateNumber:
                (plateNumber != null &&
                    plateNumber.trim().isNotEmpty &&
                    plateNumber.trim().toUpperCase() != 'ALL')
                ? plateNumber.trim()
                : null,
          ),
          fetchFuelRequests(
            plateNumber:
                (plateNumber != null &&
                    plateNumber.trim().isNotEmpty &&
                    plateNumber.trim().toUpperCase() != 'ALL')
                ? plateNumber.trim()
                : null,
            limit: 500,
          ),
          fetchOrders(),
          fetchVehicles(includeInactive: true),
        ]);
        final data = buildOdoHistoryFallbackData(
          inspections: results[0],
          fuelRequests: results[1],
          orders: results[2],
          vehicles: results[3],
          plateNumber: plateNumber,
          sourceType: sourceType,
          dateFrom: dateFrom,
          dateTo: dateTo,
          search: search,
          onlyAnomaly: onlyAnomaly,
          limit: limit,
        );
        return {'ok': true, 'data': data};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'ok': false,
        'message':
            detail?.toString() ??
            'Không tải được dữ liệu lịch sử ODO (${res.statusCode})',
      };
    } catch (e) {
      return {'ok': false, 'message': 'Lỗi kết nối API lịch sử ODO: $e'};
    }
  }

  /// Tổng hợp dữ liệu Lịch sử ODO & Đối chiếu định mức phía client khi server chưa cập nhật
  /// endpoint `/api/v1/odo-history` (404).
  static Map<String, dynamic> buildOdoHistoryFallbackData({
    required List<dynamic> inspections,
    required List<dynamic> fuelRequests,
    required List<dynamic> orders,
    required List<dynamic> vehicles,
    String? plateNumber,
    String? sourceType,
    String? dateFrom,
    String? dateTo,
    String? search,
    bool onlyAnomaly = false,
    int limit = 1000,
  }) {
    double? toNum(dynamic v) {
      if (v == null) return null;
      if (v is num) return v.toDouble();
      return double.tryParse(v.toString().trim());
    }

    DateTime? toDt(dynamic v) {
      final s = (v ?? '').toString().trim();
      if (s.isEmpty) return null;
      try {
        return DateTime.parse(s).toLocal();
      } catch (_) {
        return null;
      }
    }

    String normPlate(dynamic v) => (v ?? '').toString().trim().toUpperCase();

    const sourceLabels = <String, String>{
      'inspection': 'Kiểm tra xe tuần (5 ảnh Thứ Bảy)',
      'order_pump_slip_before': 'Giao hàng - B1. Vào nhà máy',
      'order_arrival_photo': 'Giao hàng - B3. Đến công trình',
      'fuel_before': 'Đổ dầu - Trước khi đổ',
      'fuel_after': 'Đổ dầu - Sau khi đổ',
      'maintenance_before': 'Thay nhớt / Bảo dưỡng - Đề xuất',
      'maintenance_after': 'Thay nhớt / Bảo dưỡng - Nghiệm thu',
      'tire_before': 'Thay lốp - Đề xuất',
      'tire_after': 'Thay lốp - Nghiệm thu',
      'manual_odo': 'Ghi nhận ODO chuẩn hóa',
    };

    final vehicleMap = <String, Map<String, dynamic>>{};
    for (final raw in vehicles) {
      if (raw is! Map) continue;
      final p = normPlate(raw['plate_number']);
      if (p.isEmpty) continue;
      vehicleMap[p] = Map<String, dynamic>.from(raw);
    }

    final rawRecords = <Map<String, dynamic>>[];

    for (final raw in inspections) {
      if (raw is! Map) continue;
      final plate = normPlate(raw['plate_number']);
      if (plate.isEmpty) continue;
      final kmConfirmed = toNum(raw['km_confirmed']);
      final kmOcr = toNum(raw['km_ocr']);
      final odo = (kmConfirmed != null && kmConfirmed > 0)
          ? kmConfirmed
          : ((kmOcr != null && kmOcr > 0) ? kmOcr : null);
      final photo = (raw['img_dashboard'] ?? '').toString().trim();
      if (odo == null && photo.isEmpty) continue;
      rawRecords.add({
        'uid': 'inspection:${raw['id']}',
        'id': raw['id'],
        'plate_number': plate,
        'vehicle_type': (raw['vehicle_type'] ?? '').toString().trim(),
        'driver_name': (raw['driver_name'] ?? raw['driver_username'] ?? '')
            .toString()
            .trim(),
        'source_type': 'inspection',
        'source_id': raw['id'],
        'order_code': null,
        'odo_km': odo,
        'km_ocr': (kmOcr != null && kmOcr > 0) ? kmOcr : null,
        'liters_filled': null,
        'photo_url': photo.isEmpty ? null : photo,
        'extra_photo_url': null,
        'recorded_by': (raw['driver_name'] ?? raw['driver_username'] ?? '')
            .toString()
            .trim(),
        'recorded_at': raw['completed_at'] ?? raw['created_at'] ?? raw['check_date'],
        'note': 'Kiểm tra xe tuần (${raw['check_date'] ?? ''})',
        'anomaly_flag': raw['flag_deviation_km'] == true,
        'anomaly_note': (raw['flag_reason'] ?? '').toString().trim().isEmpty
            ? null
            : raw['flag_reason'].toString().trim(),
      });
    }

    for (final raw in fuelRequests) {
      if (raw is! Map) continue;
      final plate = normPlate(raw['plate_number']);
      if (plate.isEmpty) continue;
      final fid = raw['id'];
      final driver =
          (raw['resolved_driver_name'] ?? raw['driver_name'] ?? '')
              .toString()
              .trim();
      final station =
          (raw['resolved_gas_station_name'] ?? raw['gas_station_name'] ?? '')
              .toString()
              .trim();

      final bOdo = toNum(raw['before_odo_km']) ?? toNum(raw['ai_before_odo_km']);
      final bOcr = toNum(raw['ai_before_odo_km']);
      final bPhoto = (raw['before_taplo_photo_url'] ?? '').toString().trim();
      if ((bOdo != null && bOdo > 0) || bPhoto.isNotEmpty) {
        rawRecords.add({
          'uid': 'fuel_before:$fid',
          'id': null,
          'plate_number': plate,
          'driver_name': driver,
          'source_type': 'fuel_before',
          'source_id': fid,
          'order_code': (raw['order_code'] ?? '').toString().trim().isEmpty
              ? null
              : raw['order_code'].toString().trim(),
          'odo_km': (bOdo != null && bOdo > 0) ? bOdo : null,
          'km_ocr': (bOcr != null && bOcr > 0) ? bOcr : null,
          'liters_filled': null,
          'photo_url': bPhoto.isEmpty ? null : bPhoto,
          'extra_photo_url': null,
          'recorded_by': driver,
          'recorded_at': raw['requested_at'] ?? raw['updated_at'],
          'note': station.isNotEmpty
              ? 'Đề xuất đổ dầu #$fid | Cây dầu: $station'
              : 'Đề xuất đổ dầu #$fid',
          'anomaly_flag': raw['ai_anomaly_flag'] == true,
          'anomaly_note': (raw['ai_anomaly_note'] ?? '').toString().trim().isEmpty
              ? null
              : raw['ai_anomaly_note'].toString().trim(),
        });
      }

      final aOdo = toNum(raw['after_odo_km']) ?? toNum(raw['ai_after_odo_km']);
      final aOcr = toNum(raw['ai_after_odo_km']);
      final aPhoto = (raw['after_taplo_photo_url'] ?? '').toString().trim();
      final receipt = (raw['fuel_receipt_photo_url'] ?? '').toString().trim();
      final liters =
          toNum(raw['liters_filled']) ?? toNum(raw['ai_liters_filled']);
      if ((aOdo != null && aOdo > 0) || aPhoto.isNotEmpty) {
        rawRecords.add({
          'uid': 'fuel_after:$fid',
          'id': null,
          'plate_number': plate,
          'driver_name': driver,
          'source_type': 'fuel_after',
          'source_id': fid,
          'order_code': (raw['order_code'] ?? '').toString().trim().isEmpty
              ? null
              : raw['order_code'].toString().trim(),
          'odo_km': (aOdo != null && aOdo > 0) ? aOdo : null,
          'km_ocr': (aOcr != null && aOcr > 0) ? aOcr : null,
          'liters_filled': (liters != null && liters > 0) ? liters : null,
          'photo_url': aPhoto.isEmpty ? null : aPhoto,
          'extra_photo_url': receipt.isEmpty ? null : receipt,
          'recorded_by': driver,
          'recorded_at': raw['completed_at'] ?? raw['requested_at'],
          'note': station.isNotEmpty
              ? 'Nghiệm thu đổ dầu #$fid | Cây dầu: $station'
              : 'Nghiệm thu đổ dầu #$fid',
          'anomaly_flag': raw['ai_anomaly_flag'] == true,
          'anomaly_note': (raw['ai_anomaly_note'] ?? '').toString().trim().isEmpty
              ? null
              : raw['ai_anomaly_note'].toString().trim(),
        });
      }
    }

    for (final raw in orders) {
      if (raw is! Map) continue;
      final plate = normPlate(raw['assigned_vehicle_plate']);
      if (plate.isEmpty) continue;
      final oid = raw['id'];
      final orderCode = (raw['order_code'] ?? '').toString().trim();
      final driver = (raw['driver_name'] ?? '').toString().trim();

      final b1Odo = toNum(raw['pump_slip_before_odo_km']);
      final b1Photo = (raw['pump_slip_before_photo_url'] ?? '').toString().trim();
      if ((b1Odo != null && b1Odo > 0) || b1Photo.isNotEmpty) {
        rawRecords.add({
          'uid': 'order_b1:$oid',
          'id': null,
          'plate_number': plate,
          'driver_name':
              (raw['pump_slip_before_by'] ?? driver).toString().trim(),
          'source_type': 'order_pump_slip_before',
          'source_id': oid,
          'order_code': orderCode.isEmpty ? null : orderCode,
          'odo_km': (b1Odo != null && b1Odo > 0) ? b1Odo : null,
          'km_ocr': null,
          'liters_filled': null,
          'photo_url': b1Photo.isEmpty ? null : b1Photo,
          'extra_photo_url': null,
          'recorded_by':
              (raw['pump_slip_before_by'] ?? driver).toString().trim(),
          'recorded_at': raw['pump_slip_before_time'] ?? raw['updated_at'],
          'note': (raw['pump_slip_before_note'] ?? 'B1. Vào nhà máy').toString(),
          'anomaly_flag': false,
          'anomaly_note': null,
        });
      }

      final b3Odo = toNum(raw['arrival_photo_odo_km']);
      final b3Photo = (raw['arrival_photo_url'] ?? '').toString().trim();
      if ((b3Odo != null && b3Odo > 0) || b3Photo.isNotEmpty) {
        rawRecords.add({
          'uid': 'order_b3:$oid',
          'id': null,
          'plate_number': plate,
          'driver_name': driver,
          'source_type': 'order_arrival_photo',
          'source_id': oid,
          'order_code': orderCode.isEmpty ? null : orderCode,
          'odo_km': (b3Odo != null && b3Odo > 0) ? b3Odo : null,
          'km_ocr': null,
          'liters_filled': null,
          'photo_url': b3Photo.isEmpty ? null : b3Photo,
          'extra_photo_url': null,
          'recorded_by': driver,
          'recorded_at': raw['arrival_photo_time'] ?? raw['updated_at'],
          'note': (raw['arrival_photo_note'] ?? 'B3. Đến công trình').toString(),
          'anomaly_flag': false,
          'anomaly_note': null,
        });
      }
    }

    // Nhóm theo biển số để tính delta Km và phát hiện bất thường
    final byPlate = <String, List<Map<String, dynamic>>>{};
    for (final rec in rawRecords) {
      final plate = normPlate(rec['plate_number']);
      final vinfo = vehicleMap[plate] ?? {};
      final st = (rec['source_type'] ?? 'manual_odo').toString().toLowerCase();
      final odo = toNum(rec['odo_km']);
      final ocr = toNum(rec['km_ocr']);
      final dt = toDt(rec['recorded_at']);
      final item = <String, dynamic>{
        ...rec,
        'plate_number': plate,
        'vehicle_type':
            (rec['vehicle_type'] ?? vinfo['vehicle_type'] ?? '').toString().trim(),
        'driver_name':
            (rec['driver_name'] ??
                    vinfo['driver_name'] ??
                    vinfo['gps_driver_name'] ??
                    '')
                .toString()
                .trim(),
        'source_type': st,
        'source_label': sourceLabels[st] ?? st,
        'km_diff_ocr': (odo != null && ocr != null)
            ? double.parse((odo - ocr).toStringAsFixed(2))
            : null,
        '_dt': dt,
      };
      byPlate.putIfAbsent(plate, () => []).add(item);
    }

    final enrichedAll = <Map<String, dynamic>>[];
    byPlate.forEach((plate, list) {
      list.sort((a, b) {
        final dtA = (a['_dt'] as DateTime?) ?? DateTime(1970);
        final dtB = (b['_dt'] as DateTime?) ?? DateTime(1970);
        return dtA.compareTo(dtB);
      });
      double? prevOdo;
      for (final item in list) {
        final odo = toNum(item['odo_km']);
        final ocr = toNum(item['km_ocr']);
        final reasons = <String>[];
        if ((item['anomaly_note'] ?? '').toString().trim().isNotEmpty) {
          reasons.add(item['anomaly_note'].toString().trim());
        }
        double? delta;
        if (odo != null && prevOdo != null) {
          delta = double.parse((odo - prevOdo).toStringAsFixed(2));
          if (delta < 0) {
            item['anomaly_flag'] = true;
            reasons.add(
              'Chỉ số ODO lùi ${delta.abs().toStringAsFixed(0)} km so với mốc liền trước (${prevOdo.toStringAsFixed(0)} km)',
            );
          }
        }
        if (odo != null && ocr != null && (odo - ocr).abs() > 20) {
          item['anomaly_flag'] = true;
          reasons.add(
            'Km xác nhận (${odo.toStringAsFixed(0)} km) lệch Km AI OCR (${ocr.toStringAsFixed(0)} km) hơn 20 km',
          );
        }
        item['prev_odo_km'] = odo != null ? prevOdo : null;
        item['delta_km'] = delta;
        item['anomaly_note'] = reasons.isEmpty ? null : reasons.toSet().join(' | ');
        if (odo != null) prevOdo = odo;
        enrichedAll.add(item);
      }
      double? nextOdo;
      for (final item in list.reversed) {
        final odo = toNum(item['odo_km']);
        item['next_odo_km'] = odo != null ? nextOdo : null;
        if (odo != null) nextOdo = odo;
      }
    });

    final plateQ =
        (plateNumber != null &&
            plateNumber.trim().isNotEmpty &&
            plateNumber.trim().toUpperCase() != 'ALL')
        ? normPlate(plateNumber)
        : '';
    final stQ = (sourceType ?? '').trim().toLowerCase();
    final dtFrom = (dateFrom != null && dateFrom.trim().isNotEmpty)
        ? toDt(dateFrom.trim())
        : null;
    final dtTo = (dateTo != null && dateTo.trim().isNotEmpty)
        ? toDt('${dateTo.trim()}T23:59:59')
        : null;
    final searchQ = (search ?? '').trim().toLowerCase();

    bool matchSource(String st) {
      if (stQ.isEmpty || stQ == 'all') return true;
      if (stQ == 'fuel') return st == 'fuel_before' || st == 'fuel_after';
      if (stQ == 'delivery') {
        return st == 'order_pump_slip_before' || st == 'order_arrival_photo';
      }
      if (stQ == 'maintenance') {
        return st == 'maintenance_before' || st == 'maintenance_after';
      }
      if (stQ == 'tire') return st == 'tire_before' || st == 'tire_after';
      return st == stQ;
    }

    final filtered = enrichedAll.where((it) {
      if (plateQ.isNotEmpty && it['plate_number'] != plateQ) return false;
      if (!matchSource((it['source_type'] ?? '').toString())) return false;
      final dt = it['_dt'] as DateTime?;
      if (dtFrom != null && (dt == null || dt.isBefore(dtFrom))) return false;
      if (dtTo != null && (dt == null || dt.isAfter(dtTo))) return false;
      if (onlyAnomaly && it['anomaly_flag'] != true) return false;
      if (searchQ.isNotEmpty) {
        final hay = [
          it['plate_number'],
          it['vehicle_type'],
          it['driver_name'],
          it['source_label'],
          it['order_code'],
          it['note'],
          it['anomaly_note'],
          it['odo_km'],
        ].map((e) => (e ?? '').toString().toLowerCase()).join(' ');
        if (!hay.contains(searchQ)) return false;
      }
      return true;
    }).toList();

    filtered.sort((a, b) {
      final dtA = (a['_dt'] as DateTime?) ?? DateTime(1970);
      final dtB = (b['_dt'] as DateTime?) ?? DateTime(1970);
      return dtB.compareTo(dtA);
    });

    final targetPlates = <String>{...vehicleMap.keys, ...byPlate.keys};
    if (plateQ.isNotEmpty) {
      targetPlates
        ..clear()
        ..add(plateQ);
    }

    final vehicleNorms = <Map<String, dynamic>>[];
    for (final plate in targetPlates.toList()..sort()) {
      final fullChain = byPlate[plate] ?? const <Map<String, dynamic>>[];
      final fullOdo = fullChain.where((e) => toNum(e['odo_km']) != null).toList();
      final periodChain = fullChain.where((it) {
        final dt = it['_dt'] as DateTime?;
        if (dtFrom != null && (dt == null || dt.isBefore(dtFrom))) return false;
        if (dtTo != null && (dt == null || dt.isAfter(dtTo))) return false;
        return true;
      }).toList();
      final periodOdo = periodChain
          .where((e) => toNum(e['odo_km']) != null)
          .toList();
      final vinfo = vehicleMap[plate] ?? {};
      final latestOdo = fullOdo.isNotEmpty ? toNum(fullOdo.last['odo_km']) : null;
      final firstPeriodOdo = periodOdo.isNotEmpty
          ? toNum(periodOdo.first['odo_km'])
          : null;
      final lastPeriodOdo = periodOdo.isNotEmpty
          ? toNum(periodOdo.last['odo_km'])
          : null;
      final totalDist =
          (firstPeriodOdo != null &&
              lastPeriodOdo != null &&
              periodOdo.length >= 2)
          ? double.parse(
              ((lastPeriodOdo - firstPeriodOdo) > 0
                      ? (lastPeriodOdo - firstPeriodOdo)
                      : 0.0)
                  .toStringAsFixed(2),
            )
          : 0.0;
      double totalLiters = 0;
      for (final it in periodChain) {
        final l = toNum(it['liters_filled']);
        if (l != null && l > 0) totalLiters += l;
      }
      const fuelNorm = 32.0;
      double? actualL100;
      String fuelStatus = 'no_data';
      if (totalLiters > 0 && totalDist > 0) {
        actualL100 = double.parse(
          ((totalLiters / totalDist) * 100).toStringAsFixed(2),
        );
        if (actualL100 > fuelNorm * 1.10) {
          fuelStatus = 'over_norm';
        } else if (actualL100 > fuelNorm * 1.05) {
          fuelStatus = 'warning';
        } else {
          fuelStatus = 'ok';
        }
      }
      final anomCnt = periodChain.where((e) => e['anomaly_flag'] == true).length;
      vehicleNorms.add({
        'plate_number': plate,
        'vehicle_type': (vinfo['vehicle_type'] ?? '').toString().trim(),
        'driver_name':
            (vinfo['driver_name'] ?? vinfo['gps_driver_name'] ?? '')
                .toString()
                .trim(),
        'record_count': periodChain.length,
        'total_record_count': fullChain.length,
        'anomaly_count': anomCnt,
        'latest_odo_km': latestOdo,
        'first_odo_km': firstPeriodOdo,
        'total_distance_km': totalDist,
        'total_liters_filled': double.parse(totalLiters.toStringAsFixed(2)),
        'fuel_norm_l_per_100km': fuelNorm,
        'actual_l_per_100km': actualL100,
        'fuel_status': fuelStatus,
        'oil_change_cycle_km': 10000.0,
        'last_oil_change_km': null,
        'next_oil_change_km': null,
        'km_to_next_oil_change': null,
        'oil_progress_pct': null,
        'oil_status': 'unset',
        'tire_change_cycle_km': 60000.0,
        'last_tire_change_km': null,
        'next_tire_change_km': null,
        'km_to_next_tire_change': null,
        'tire_progress_pct': null,
        'tire_status': 'unset',
      });
    }

    vehicleNorms.sort((a, b) {
      final hasA = a['latest_odo_km'] != null || (a['record_count'] as int) > 0;
      final hasB = b['latest_odo_km'] != null || (b['record_count'] as int) > 0;
      if (hasA != hasB) return hasA ? -1 : 1;
      return (a['plate_number'] as String).compareTo(
        b['plate_number'] as String,
      );
    });

    final cleanItems = filtered.take(limit).map((e) {
      final m = Map<String, dynamic>.from(e);
      m.remove('_dt');
      return m;
    }).toList();

    final plates = (<String>{...vehicleMap.keys, ...byPlate.keys}.toList()
      ..sort());

    return {
      'fallback_mode': true,
      'items': cleanItems,
      'summary': {
        'total_records': cleanItems.length,
        'vehicle_count': cleanItems.map((e) => e['plate_number']).toSet().length,
        'total_fleet_vehicles': vehicleNorms.length,
        'anomaly_count': cleanItems.where((e) => e['anomaly_flag'] == true).length,
        'total_distance_km': vehicleNorms.fold<double>(
          0,
          (sum, v) => sum + ((v['total_distance_km'] as num?)?.toDouble() ?? 0),
        ),
        'total_liters_filled': vehicleNorms.fold<double>(
          0,
          (sum, v) =>
              sum + ((v['total_liters_filled'] as num?)?.toDouble() ?? 0),
        ),
        'over_fuel_norm_count': vehicleNorms
            .where(
              (v) =>
                  v['fuel_status'] == 'over_norm' ||
                  v['fuel_status'] == 'warning',
            )
            .length,
        'overdue_oil_count': 0,
        'overdue_tire_count': 0,
      },
      'vehicle_norms': vehicleNorms,
      'plates': plates,
      'source_types': const [
        {'code': 'ALL', 'label': 'Tất cả nghiệp vụ'},
        {'code': 'inspection', 'label': 'Kiểm tra xe tuần (5 ảnh Thứ Bảy)'},
        {'code': 'order_pump_slip_before', 'label': 'Giao hàng - B1. Vào nhà máy'},
        {'code': 'order_arrival_photo', 'label': 'Giao hàng - B3. Đến công trình'},
        {'code': 'fuel_before', 'label': 'Đổ dầu - Trước khi đổ'},
        {'code': 'fuel_after', 'label': 'Đổ dầu - Sau khi đổ'},
        {'code': 'maintenance', 'label': 'Thay nhớt / Bảo dưỡng định kỳ'},
        {'code': 'tire', 'label': 'Thay lốp'},
        {'code': 'manual_odo', 'label': 'Ghi nhận ODO chuẩn hóa'},
      ],
    };
  }

  /// T7: Cập nhật định mức nhiên liệu (L/100km), chu kỳ bảo dưỡng và chu kỳ thay lốp cho xe.
  static Future<Map<String, dynamic>> updateVehicleOdoNorm({
    required String plateNumber,
    required double fuelNormLPer100km,
    required double oilChangeCycleKm,
    required double tireChangeCycleKm,
    double? lastOilChangeKm,
    double? lastTireChangeKm,
    String? note,
  }) async {
    try {
      final encodedPlate = Uri.encodeComponent(plateNumber.trim());
      final body = <String, dynamic>{
        'fuel_norm_l_per_100km': fuelNormLPer100km,
        'oil_change_cycle_km': oilChangeCycleKm,
        'tire_change_cycle_km': tireChangeCycleKm,
        if (lastOilChangeKm != null) 'last_oil_change_km': lastOilChangeKm,
        if (lastTireChangeKm != null) 'last_tire_change_km': lastTireChangeKm,
        if (note != null) 'note': note,
      };
      final res = await http
          .put(
            Uri.parse('$baseUrl/odo-history/norms/$encodedPlate'),
            headers: await _headers(),
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 20));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 && decoded is Map) {
        return {'ok': true, 'data': Map<String, dynamic>.from(decoded)};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'ok': false,
        'message':
            detail?.toString() ??
            'Không lưu được cấu hình định mức (${res.statusCode})',
      };
    } catch (e) {
      return {'ok': false, 'message': 'Lỗi kết nối API định mức ODO: $e'};
    }
  }

  /// T7: Ghi nhận bổ sung mốc ODO (Bảo dưỡng/Thay nhớt, Thay lốp hoặc chuẩn hóa ODO).
  static Future<Map<String, dynamic>> createManualOdoRecord({
    required String plateNumber,
    required String sourceType,
    required double odoKm,
    double? kmOcr,
    double? litersFilled,
    String? orderCode,
    String? photoUrl,
    String? note,
  }) async {
    try {
      final body = <String, dynamic>{
        'plate_number': plateNumber.trim(),
        'source_type': sourceType.trim(),
        'odo_km': odoKm,
        if (kmOcr != null && kmOcr > 0) 'km_ocr': kmOcr,
        if (litersFilled != null && litersFilled > 0)
          'liters_filled': litersFilled,
        if (orderCode != null && orderCode.trim().isNotEmpty)
          'order_code': orderCode.trim(),
        if (photoUrl != null && photoUrl.trim().isNotEmpty)
          'photo_url': photoUrl.trim(),
        if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
      };
      final res = await http
          .post(
            Uri.parse('$baseUrl/odo-history/manual'),
            headers: await _headers(),
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 20));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if ((res.statusCode == 200 || res.statusCode == 201) && decoded is Map) {
        return {'ok': true, 'data': Map<String, dynamic>.from(decoded)};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'ok': false,
        'message':
            detail?.toString() ??
            'Không ghi nhận được mốc ODO (${res.statusCode})',
      };
    } catch (e) {
      return {'ok': false, 'message': 'Lỗi kết nối API ghi mốc ODO: $e'};
    }
  }

  /// T7: Xuất báo cáo Excel (.xlsx) chuỗi lịch sử ODO và bảng đối chiếu định mức.
  static Future<Map<String, dynamic>> exportOdoHistoryExcel({
    String? plateNumber,
    String? sourceType,
    String? dateFrom,
    String? dateTo,
    String? search,
    bool onlyAnomaly = false,
  }) async {
    try {
      final headers = await _headers();
      headers['Accept'] =
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet, application/json';
      final payload = <String, dynamic>{
        if (plateNumber != null &&
            plateNumber.trim().isNotEmpty &&
            plateNumber.trim().toUpperCase() != 'ALL')
          'plate_number': plateNumber.trim(),
        if (sourceType != null &&
            sourceType.trim().isNotEmpty &&
            sourceType.trim().toUpperCase() != 'ALL')
          'source_type': sourceType.trim(),
        if (dateFrom != null && dateFrom.trim().isNotEmpty)
          'date_from': dateFrom.trim(),
        if (dateTo != null && dateTo.trim().isNotEmpty)
          'date_to': dateTo.trim(),
        if (search != null && search.trim().isNotEmpty) 'search': search.trim(),
        'only_anomaly': onlyAnomaly,
      };
      final res = await http
          .post(
            Uri.parse('$baseUrl/odo-history/export-excel'),
            headers: headers,
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 60));
      await _checkUnauthorized(res);
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        String filename =
            'Lich_Su_ODO_Dinh_Muc_${DateTime.now().millisecondsSinceEpoch}.xlsx';
        final cd = res.headers['content-disposition'] ?? '';
        final match = RegExp(r'filename="?([^";]+)"?').firstMatch(cd);
        if (match != null && (match.group(1) ?? '').trim().isNotEmpty) {
          filename = match.group(1)!.trim();
        }
        return {
          'ok': true,
          'bytes': Uint8List.fromList(res.bodyBytes),
          'filename': filename,
        };
      }
      String message = 'Không xuất được file Excel ODO (${res.statusCode})';
      if (res.bodyBytes.isNotEmpty) {
        try {
          final decoded = jsonDecode(utf8.decode(res.bodyBytes));
          if (decoded is Map && decoded['detail'] != null) {
            message = decoded['detail'].toString();
          }
        } catch (_) {}
      }
      return {'ok': false, 'message': message};
    } catch (e) {
      return {
        'ok': false,
        'message': 'Không thể kết nối API xuất Excel ODO: $e',
      };
    }
  }

  /// T7: Yêu cầu AI đọc lại chỉ số ODO từ ảnh đồng hồ Taplo của một bản ghi lịch sử ODO
  /// (hoặc áp dụng nhanh chỉ số Km AI đã đọc làm Km xác nhận) và lưu đồng bộ vào DB.
  static Future<Map<String, dynamic>> reocrOdoHistoryRecord({
    int? historyId,
    required String sourceType,
    int? sourceId,
    required String plateNumber,
    String? photoUrl,
    String? orderCode,
    String? recordedAt,
    String? recordedBy,
    String? note,
    String? extraPhotoUrl,
    double? litersFilled,
    bool overwriteConfirmed = false,
    double? applyOdoKm,
  }) async {
    try {
      final payload = <String, dynamic>{
        'history_id': ?historyId,
        'source_type': sourceType.trim(),
        'source_id': ?sourceId,
        'plate_number': plateNumber.trim(),
        if (photoUrl != null && photoUrl.trim().isNotEmpty)
          'photo_url': photoUrl.trim(),
        if (orderCode != null && orderCode.trim().isNotEmpty)
          'order_code': orderCode.trim(),
        if (recordedAt != null && recordedAt.trim().isNotEmpty)
          'recorded_at': recordedAt.trim(),
        if (recordedBy != null && recordedBy.trim().isNotEmpty)
          'recorded_by': recordedBy.trim(),
        if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
        if (extraPhotoUrl != null && extraPhotoUrl.trim().isNotEmpty)
          'extra_photo_url': extraPhotoUrl.trim(),
        if (litersFilled != null && litersFilled > 0)
          'liters_filled': litersFilled,
        'overwrite_confirmed': overwriteConfirmed,
        if (applyOdoKm != null && applyOdoKm > 0) 'apply_odo_km': applyOdoKm,
      };
      final timeout = (applyOdoKm != null && applyOdoKm > 0)
          ? const Duration(seconds: 25)
          : const Duration(seconds: 110);
      final res = await http
          .post(
            Uri.parse('$baseUrl/odo-history/ai-reocr'),
            headers: await _headers(),
            body: jsonEncode(payload),
          )
          .timeout(timeout);
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 && decoded is Map) {
        return {'ok': true, ...Map<String, dynamic>.from(decoded)};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'ok': false,
        'message':
            detail?.toString() ??
            'Không thể chạy AI đọc lại chỉ số ODO (${res.statusCode})',
      };
    } catch (e) {
      return {
        'ok': false,
        'message': 'Lỗi kết nối API AI đọc lại ODO: $e',
      };
    }
  }

  /// Kiểm tra trạng thái dịch vụ cầu nối AGY CLI (agy_bridge) trên máy chủ Host
  static Future<Map<String, dynamic>> fetchAiBridgeStatus() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/ai-bridge/status'), headers: await _headers())
          .timeout(const Duration(seconds: 10));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 && decoded is Map) {
        return {'success': true, ...Map<String, dynamic>.from(decoded)};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'ok': false,
        'message':
            detail?.toString() ??
            'Không kiểm tra được trạng thái AGY Bridge (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'ok': false, 'message': 'Lỗi kết nối API: $e'};
    }
  }

  /// Kích hoạt AI (AGY CLI) quét đọc ODO & số lít trên ảnh của 1 Đề xuất đổ dầu
  static Future<Map<String, dynamic>> triggerFuelRequestAiOcr(
    int requestId, {
    String stage = 'all',
    bool forceOverwrite = false,
  }) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/fuel-requests/$requestId/ai-ocr'),
            headers: await _headers(),
            body: jsonEncode({
              'stage': stage,
              'force_overwrite': forceOverwrite,
            }),
          )
          .timeout(const Duration(seconds: 110));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 && decoded is Map) {
        return {'success': true, ...Map<String, dynamic>.from(decoded)};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message':
            detail?.toString() ??
            'Không thể chạy AI OCR đọc ảnh (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Lỗi kết nối API AI OCR: $e'};
    }
  }

  /// Gửi ảnh chụp Đồng hồ Taplo (bytes hoặc URL đã upload) để AI đọc chính xác chỉ số km ODO
  static Future<Map<String, dynamic>> ocrTaploPhoto({
    required String plateNumber,
    List<int>? photoBytes,
    String? photoUrl,
    String filename = 'taplo.jpg',
    String? contextLabel,
  }) async {
    try {
      final payload = <String, dynamic>{
        'plate_number': plateNumber.trim(),
        'filename': filename,
        if (photoBytes != null && photoBytes.isNotEmpty)
          'photo_base64': base64Encode(photoBytes),
        if (photoUrl != null && photoUrl.trim().isNotEmpty)
          'photo_url': photoUrl.trim(),
        if (contextLabel != null && contextLabel.trim().isNotEmpty)
          'context_label': contextLabel.trim(),
      };
      final res = await http
          .post(
            Uri.parse('$baseUrl/ai/ocr-taplo'),
            headers: await _headers(),
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 95));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 && decoded is Map) {
        return {'success': true, ...Map<String, dynamic>.from(decoded)};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message':
            detail?.toString() ??
            'Không thể xử lý ảnh Đồng hồ Taplo (${res.statusCode})',
      };
    } catch (e) {
      return {'success': false, 'message': 'Lỗi kết nối khi xử lý ảnh Taplo: $e'};
    }
  }

  static Uri _driverPhotosExportUri(
    String path, {
    String category = 'all',
    String? dateFrom,
    String? dateTo,
    String? plateNumber,
    List<String>? orderSteps,
  }) {
    final cleanedSteps = (orderSteps ?? const <String>[])
        .map((s) => s.trim().toLowerCase())
        .where((s) => s.isNotEmpty)
        .toList();
    final qp = <String, String>{
      'category': category.trim().isEmpty ? 'all' : category.trim(),
      if (dateFrom != null && dateFrom.trim().isNotEmpty)
        'date_from': dateFrom.trim(),
      if (dateTo != null && dateTo.trim().isNotEmpty) 'date_to': dateTo.trim(),
      if (plateNumber != null && plateNumber.trim().isNotEmpty)
        'plate_number': plateNumber.trim(),
      if (cleanedSteps.isNotEmpty) 'order_steps': cleanedSteps.join(','),
    };
    return Uri.parse('$baseUrl$path').replace(queryParameters: qp);
  }

  /// Lấy thống kê số lượng & dung lượng hình ảnh tài xế đã chụp (chỉ admin + manager).
  static Future<Map<String, dynamic>> fetchDriverPhotosExportSummary({
    String category = 'all',
    String? dateFrom,
    String? dateTo,
    String? plateNumber,
    List<String>? orderSteps,
  }) async {
    try {
      final uri = _driverPhotosExportUri(
        '/driver-photos/export/summary',
        category: category,
        dateFrom: dateFrom,
        dateTo: dateTo,
        plateNumber: plateNumber,
        orderSteps: orderSteps,
      );
      final res = await http
          .get(uri, headers: await _headers())
          .timeout(const Duration(seconds: 45));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 && decoded is Map) {
        return {
          'ok': true,
          'status': res.statusCode,
          'data': Map<String, dynamic>.from(decoded),
        };
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'ok': false,
        'status': res.statusCode,
        'message':
            detail?.toString() ??
            'Không tải được thống kê hình ảnh (${res.statusCode})',
      };
    } catch (e) {
      return {
        'ok': false,
        'status': 0,
        'message': 'Lỗi kết nối khi thống kê hình ảnh: $e',
      };
    }
  }

  /// Tải trực tiếp file ZIP hình ảnh tài xế theo kiểu streaming ra ổ đĩa cục bộ
  /// để tránh nạp toàn bộ tệp lớn vào RAM.
  static Future<Map<String, dynamic>> downloadDriverPhotosZipToFile({
    required String savePath,
    String category = 'all',
    String? dateFrom,
    String? dateTo,
    String? plateNumber,
    List<String>? orderSteps,
    void Function(int receivedBytes, int totalBytes)? onProgress,
    void Function(http.Client client)? onClientCreated,
    bool Function()? isCancelled,
  }) async {
    final client = http.Client();
    onClientCreated?.call(client);
    IOSink? sink;
    final outFile = File(savePath);
    try {
      final token = await AuthService.getToken();
      final uri = _driverPhotosExportUri(
        '/driver-photos/export/download',
        category: category,
        dateFrom: dateFrom,
        dateTo: dateTo,
        plateNumber: plateNumber,
        orderSteps: orderSteps,
      );
      final req = http.Request('GET', uri);
      req.headers['Accept'] = 'application/zip, application/json';
      if (token != null && token.isNotEmpty) {
        req.headers['Authorization'] = 'Bearer $token';
      }

      final streamed = await client
          .send(req)
          .timeout(const Duration(seconds: 180));

      if (streamed.statusCode == 401) {
        await AuthService.handleUnauthorizedResponse();
        return {
          'ok': false,
          'status': 401,
          'message': 'Phiên đăng nhập đã hết hạn. Vui lòng đăng nhập lại.',
        };
      }

      if (streamed.statusCode != 200) {
        final errBytes = await streamed.stream.toBytes();
        String msg = 'Không tải được hình ảnh (${streamed.statusCode})';
        if (errBytes.isNotEmpty) {
          try {
            final decoded = jsonDecode(utf8.decode(errBytes));
            if (decoded is Map && decoded['detail'] != null) {
              msg = decoded['detail'].toString();
            }
          } catch (_) {}
        }
        return {'ok': false, 'status': streamed.statusCode, 'message': msg};
      }

      final totalBytes = streamed.contentLength ?? 0;
      final photoCount =
          int.tryParse(streamed.headers['x-photo-count'] ?? '') ?? 0;
      await outFile.parent.create(recursive: true);
      final activeSink = outFile.openWrite();
      sink = activeSink;
      int received = 0;

      await for (final chunk in streamed.stream) {
        if (isCancelled != null && isCancelled()) {
          await activeSink.close();
          sink = null;
          if (await outFile.exists()) {
            await outFile.delete();
          }
          return {'ok': false, 'cancelled': true, 'message': 'Đã hủy tải.'};
        }
        activeSink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, totalBytes);
      }

      await activeSink.flush();
      await activeSink.close();
      sink = null;

      return {
        'ok': true,
        'status': 200,
        'saved_path': savePath,
        'received_bytes': received,
        'total_bytes': totalBytes > 0 ? totalBytes : received,
        'photo_count': photoCount,
      };
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (await outFile.exists()) {
          await outFile.delete();
        }
      } catch (_) {}
      if (isCancelled != null && isCancelled()) {
        return {'ok': false, 'cancelled': true, 'message': 'Đã hủy tải.'};
      }
      return {
        'ok': false,
        'status': 0,
        'message': 'Lỗi kết nối khi tải gói hình ảnh: $e',
      };
    } finally {
      client.close();
    }
  }

  /// Lấy danh sách Đơn vị vận chuyển kèm các nhóm Zalo OA liên kết
  static Future<List<dynamic>> fetchCarriers({
    bool includeInactive = true,
    String? search,
  }) async {
    try {
      final params = <String, String>{
        'include_inactive': includeInactive ? 'true' : 'false',
        if (search != null && search.trim().isNotEmpty) 'search': search.trim(),
      };
      final uri = Uri.parse('$baseUrl/carriers').replace(queryParameters: params);
      final res = await http
          .get(uri, headers: await _headers())
          .timeout(const Duration(seconds: 20));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        final decoded = jsonDecode(utf8.decode(res.bodyBytes));
        if (decoded is List) return decoded;
      }
      return [];
    } catch (_) {
      return [];
    }
  }

  /// Lấy danh sách nhóm Zalo OA hiện có để gắn cho Đơn vị vận chuyển
  static Future<List<dynamic>> fetchCarrierZaloGroups({String? search}) async {
    try {
      final params = <String, String>{
        if (search != null && search.trim().isNotEmpty) 'search': search.trim(),
      };
      final uri = Uri.parse('$baseUrl/carriers/zalo-groups').replace(
        queryParameters: params.isEmpty ? null : params,
      );
      final res = await http
          .get(uri, headers: await _headers())
          .timeout(const Duration(seconds: 20));
      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        final decoded = jsonDecode(utf8.decode(res.bodyBytes));
        if (decoded is List) return decoded;
      }
      return [];
    } catch (_) {
      return [];
    }
  }

  /// Tạo mới hoặc cập nhật Đơn vị vận chuyển kèm danh sách nhóm Zalo OA
  static Future<Map<String, dynamic>> saveCarrier({
    int? id,
    required Map<String, dynamic> data,
  }) async {
    try {
      final uri = id == null
          ? Uri.parse('$baseUrl/carriers')
          : Uri.parse('$baseUrl/carriers/$id');
      final headers = await _headers();
      final body = jsonEncode(data);
      final res = await (id == null
              ? http.post(uri, headers: headers, body: body)
              : http.put(uri, headers: headers, body: body))
          .timeout(const Duration(seconds: 20));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        return {'success': true, 'data': decoded};
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message': detail?.toString() ?? 'Không lưu được đơn vị vận chuyển',
      };
    } catch (e) {
      return {'success': false, 'message': 'Lỗi kết nối: $e'};
    }
  }

  /// Xóa Đơn vị vận chuyển (chỉ Admin và Quản lý)
  static Future<Map<String, dynamic>> deleteCarrier(int id) async {
    try {
      final res = await http
          .delete(
            Uri.parse('$baseUrl/carriers/$id'),
            headers: await _headers(),
          )
          .timeout(const Duration(seconds: 20));
      await _checkUnauthorized(res);
      final decoded = res.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        return {
          'success': true,
          'message': decoded is Map ? decoded['message'] : 'Đã xóa đơn vị vận chuyển',
        };
      }
      final detail = decoded is Map ? decoded['detail'] : null;
      return {
        'success': false,
        'message': detail?.toString() ?? 'Không xóa được đơn vị vận chuyển',
      };
    } catch (e) {
      return {'success': false, 'message': 'Lỗi kết nối: $e'};
    }
  }
}
