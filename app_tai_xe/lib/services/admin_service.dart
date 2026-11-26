import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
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
          .timeout(const Duration(seconds: 6));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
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

  /// Lấy danh sách đơn hàng thực tế
  static Future<List<dynamic>> fetchOrders() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/orders'), headers: await _headers())
          .timeout(const Duration(seconds: 6));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as List<dynamic>;
      }
    } catch (_) {}
    return [];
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
        return {'success': true, 'data': jsonDecode(res.body)};
      } else {
        final err = jsonDecode(res.body);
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

  /// Lấy danh sách phương tiện thực tế.
  /// [includeInactive] = true: lấy thêm xe Tạm ngừng hoạt động (không còn trên Vietmap / Bình Anh).
  static Future<List<dynamic>> fetchVehicles({bool includeInactive = false}) async {
    try {
      final uri = Uri.parse(
        includeInactive
            ? '$baseUrl/vehicles?include_inactive=true'
            : '$baseUrl/vehicles',
      );
      final res = await http
          .get(uri, headers: await _headers())
          .timeout(const Duration(seconds: 12));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as List<dynamic>;
      }
    } catch (_) {}
    return [];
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
          .timeout(const Duration(seconds: 6));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as List<dynamic>;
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

  /// Danh sách nhóm hội thoại mà OA đang tham gia (group_id học qua webhook)
  static Future<Map<String, dynamic>> fetchZaloOaChatGroups() =>
      _zaloCall('GET', 'chat-groups');

  /// Kết nối Zalo OA và đồng bộ trực tiếp danh sách nhóm Zalo OA về phần mềm
  static Future<Map<String, dynamic>> refreshZaloOaChatGroups() =>
      _zaloCall('POST', 'chat-groups/refresh', timeoutSeconds: 45);

  /// Đặt tên hiển thị cho nhóm hội thoại (Zalo không cung cấp tên nhóm qua API)
  static Future<Map<String, dynamic>> renameZaloOaChatGroup(
          String groupId, String name) =>
      _zaloCall('POST', 'chat-groups/$groupId/rename', body: {'name': name});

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
          .timeout(const Duration(seconds: 6));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as List<dynamic>;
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

  /// Tài xế gửi 02 ảnh nghiệm thu (Ảnh Đồng hồ taplo sau khi đổ + Ảnh Phiếu nhận dầu) để đóng lượt đổ và ẩn Mã QR
  static Future<Map<String, dynamic>> completeFuelRequest(
    int requestId, {
    required String afterTaploPhotoUrl,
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
          .timeout(const Duration(seconds: 6));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Lấy danh sách toàn bộ tài khoản người dùng
  static Future<List<dynamic>> fetchUsers() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/users'), headers: await _headers())
          .timeout(const Duration(seconds: 6));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Lấy danh sách vai trò phân quyền (Roles)
  static Future<List<dynamic>> fetchRoles() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/rbac/roles'), headers: await _headers())
          .timeout(const Duration(seconds: 6));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as List<dynamic>;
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
          .timeout(const Duration(seconds: 6));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as List<dynamic>;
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
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as List<dynamic>;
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
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as List<dynamic>;
      }
    } catch (_) {}
    return [];
  }

  /// Lấy danh sách kiểm tra xe 5 ảnh của tài xế
  static Future<List<dynamic>> fetchInspections({
    String? date,
    String? plateNumber,
  }) async {
    try {
      String url = '$baseUrl/inspections?';
      if (date != null && date.isNotEmpty) {
        url += 'date=$date&';
      }
      if (plateNumber != null && plateNumber.isNotEmpty) {
        url += 'plate_number=${Uri.encodeComponent(plateNumber)}&';
      }
      final res = await http
          .get(Uri.parse(url), headers: await _headers())
          .timeout(const Duration(seconds: 8));

      await _checkUnauthorized(res);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as List<dynamic>;
      }
    } catch (_) {}
    return [];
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
          .timeout(const Duration(seconds: 20));
      await _checkUnauthorized(res);
      if (res.statusCode == 200 || res.statusCode == 201) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      }
      try {
        final err = jsonDecode(utf8.decode(res.bodyBytes));
        final msg = err is Map ? (err['detail'] ?? err['message']) : null;
        return {'_error': msg?.toString() ?? 'Lỗi tải ảnh lên máy chủ (${res.statusCode})'};
      } catch (_) {
        return {'_error': 'Lỗi máy chủ (${res.statusCode})'};
      }
    } catch (e) {
      return {'_error': 'Không thể kết nối máy chủ: $e'};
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

  /// Xuất danh sách đơn hàng vận tải (kèm đầy đủ thông tin khách hàng) ra file Excel (.xlsx).
  /// Nếu truyền [orderIds], máy chủ chỉ xuất đúng các đơn hàng đang hiển thị theo bộ lọc.
  static Future<Map<String, dynamic>> exportOrdersExcel({
    List<int>? orderIds,
  }) async {
    try {
      final headers = await _headers();
      headers['Accept'] =
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet, application/json';
      final payload = (orderIds != null && orderIds.isNotEmpty)
          ? {'order_ids': orderIds}
          : <String, dynamic>{};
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
}
