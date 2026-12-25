import os
import sys
import unittest
from io import BytesIO

from openpyxl import load_workbook

BACKEND_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
if BACKEND_DIR not in sys.path:
    sys.path.insert(0, BACKEND_DIR)

from odo_history_module import (  # noqa: E402
    build_odo_history_excel_bytes,
    compute_odo_chain_and_norms,
    persist_odo_reocr_result,
)


class OdoHistoryAndNormsTest(unittest.TestCase):
    def _sample_inputs(self):
        vehicles = [
            {
                "plate_number": "50H-449.66",
                "vehicle_type": "Đầu kéo Howo",
                "driver_name": "Kim Vết",
            },
            {
                "plate_number": "50E-477.23",
                "vehicle_type": "Đầu kéo Shacman",
                "driver_name": "Đinh Mậu Quang",
            },
        ]
        raw_records = [
            {
                "uid": "hist:1",
                "id": 1,
                "plate_number": "50H-449.66",
                "source_type": "tire_after",
                "source_id": 10,
                "odo_km": 5112,
                "km_ocr": 5112,
                "photo_url": "/uploads/taplo_5112.jpg",
                "recorded_by": "Kim Vết",
                "note": "Thay lốp định kỳ",
                "recorded_at": "2026-11-01T08:00:00+07:00",
            },
            {
                "uid": "hist:2",
                "id": 2,
                "plate_number": "50H-449.66",
                "source_type": "inspection",
                "source_id": 21,
                "odo_km": 10700,
                "km_ocr": 10650,  # Lệch 50 km > 20 km -> bất thường OCR
                "photo_url": "/uploads/taplo_10700.jpg",
                "recorded_by": "Kim Vết",
                "note": "Kiểm tra 5 ảnh đầu ngày",
                "recorded_at": "2026-11-20T06:30:00+07:00",
            },
            {
                "uid": "hist:3",
                "id": 3,
                "plate_number": "50H-449.66",
                "source_type": "order_pump_slip_before",
                "source_id": 88,
                "order_code": "SM-2026-088",
                "odo_km": 10680,  # Lùi 20 km so với 10700 -> bất thường lùi ODO
                "km_ocr": 10680,
                "photo_url": "/uploads/taplo_10680.jpg",
                "recorded_by": "Kim Vết",
                "note": "B1. Vào nhà máy",
                "recorded_at": "2026-11-20T09:00:00+07:00",
            },
            {
                "uid": "hist:4",
                "id": 4,
                "plate_number": "50H-449.66",
                "source_type": "fuel_after",
                "source_id": 15,
                "odo_km": 11200,
                "km_ocr": 11200,
                "liters_filled": 2500,  # 2500L / (11200 - 5112 = 6088 km) = 41.06 L/100km > 32 * 1.1
                "photo_url": "/uploads/taplo_11200.jpg",
                "extra_photo_url": "/uploads/receipt_15.jpg",
                "recorded_by": "Kim Vết",
                "note": "Đổ dầu trạm Thủ Đức",
                "recorded_at": "2026-11-25T14:00:00+07:00",
            },
            {
                "uid": "hist:5",
                "id": 5,
                "plate_number": "50E-477.23",
                "source_type": "inspection",
                "source_id": 22,
                "odo_km": 19300,
                "km_ocr": 19305,
                "photo_url": "/uploads/taplo_19300.jpg",
                "recorded_by": "Đinh Mậu Quang",
                "recorded_at": "2026-11-25T07:00:00+07:00",
            },
        ]
        norms_by_plate = {
            "50H-449.66": {
                "plate_number": "50H-449.66",
                "fuel_norm_l_per_100km": 32.0,
                "oil_change_cycle_km": 10000.0,
                "tire_change_cycle_km": 6000.0,  # Theo ví dụ PDF: 5.112 + 6.000 = 11.112 km
                "last_oil_change_km": 2000.0,
            },
            "50E-477.23": {
                "plate_number": "50E-477.23",
                "fuel_norm_l_per_100km": 30.0,
                "oil_change_cycle_km": 10000.0,
                "tire_change_cycle_km": 60000.0,
                "last_oil_change_km": 10000.0,  # Còn 700 km -> due_soon
                "last_tire_change_km": 5000.0,
            },
        }
        return raw_records, vehicles, norms_by_plate

    def test_delta_anomalies_and_operational_norms(self):
        raw_records, vehicles, norms_by_plate = self._sample_inputs()
        res = compute_odo_chain_and_norms(
            raw_records=raw_records,
            vehicles=vehicles,
            norms_by_plate=norms_by_plate,
        )

        items_by_uid = {it["uid"]: it for it in res["items"]}
        self.assertEqual(len(res["items"]), 5)

        # Kiểm tra chuỗi Km (ODO) trước và sau theo từng xe
        self.assertIsNone(items_by_uid["hist:1"]["prev_odo_km"])
        self.assertEqual(items_by_uid["hist:1"]["next_odo_km"], 10700.0)
        self.assertEqual(items_by_uid["hist:2"]["prev_odo_km"], 5112.0)
        self.assertEqual(items_by_uid["hist:2"]["next_odo_km"], 10680.0)
        self.assertEqual(items_by_uid["hist:3"]["prev_odo_km"], 10700.0)
        self.assertEqual(items_by_uid["hist:3"]["next_odo_km"], 11200.0)
        self.assertEqual(items_by_uid["hist:4"]["prev_odo_km"], 10680.0)
        self.assertIsNone(items_by_uid["hist:4"]["next_odo_km"])

        # Kiểm tra phát hiện lệch OCR > 20 km
        self.assertTrue(items_by_uid["hist:2"]["anomaly_flag"])
        self.assertEqual(items_by_uid["hist:2"]["km_diff_ocr"], 50.0)
        self.assertIn("lệch Km AI OCR", items_by_uid["hist:2"]["anomaly_note"])

        # Kiểm tra phát hiện ODO lùi so với mốc liền trước
        self.assertTrue(items_by_uid["hist:3"]["anomaly_flag"])
        self.assertEqual(items_by_uid["hist:3"]["delta_km"], -20.0)
        self.assertIn("ODO lùi", items_by_uid["hist:3"]["anomaly_note"])

        # Kiểm tra đối chiếu định mức xe 50H-449.66
        norms_map = {v["plate_number"]: v for v in res["vehicle_norms"]}
        v1 = norms_map["50H-449.66"]
        self.assertEqual(v1["latest_odo_km"], 11200.0)
        self.assertEqual(v1["total_distance_km"], 6088.0)
        self.assertEqual(v1["fuel_status"], "over_norm")
        self.assertGreater(v1["actual_l_per_100km"], 40.0)

        # Kiểm tra đúng ví dụ PDF: thay lốp tại 5.112 km + chu kỳ 6.000 km -> 11.112 km; hiện tại 11.200 -> quá hạn -88 km
        self.assertEqual(v1["last_tire_change_km"], 5112.0)
        self.assertEqual(v1["next_tire_change_km"], 11112.0)
        self.assertEqual(v1["km_to_next_tire_change"], -88.0)
        self.assertEqual(v1["tire_status"], "overdue")

        # Kiểm tra xe 50E-477.23 sắp đến hạn bảo dưỡng (còn 700 km)
        v2 = norms_map["50E-477.23"]
        self.assertEqual(v2["km_to_next_oil_change"], 700.0)
        self.assertEqual(v2["oil_status"], "due_soon")
        self.assertEqual(v2["tire_status"], "ok")

    def test_filters_by_plate_source_date_and_anomaly(self):
        raw_records, vehicles, norms_by_plate = self._sample_inputs()
        res = compute_odo_chain_and_norms(
            raw_records=raw_records,
            vehicles=vehicles,
            norms_by_plate=norms_by_plate,
            plate_filter="50H-449.66",
            only_anomaly=True,
        )
        self.assertEqual(len(res["items"]), 2)
        self.assertTrue(all(it["anomaly_flag"] for it in res["items"]))

        res_fuel = compute_odo_chain_and_norms(
            raw_records=raw_records,
            vehicles=vehicles,
            norms_by_plate=norms_by_plate,
            source_type_filter="fuel",
            date_from="2026-11-24",
            date_to="2026-11-26",
        )
        self.assertEqual(len(res_fuel["items"]), 1)
        self.assertEqual(res_fuel["items"][0]["uid"], "hist:4")

    def test_export_excel_two_sheets(self):
        raw_records, vehicles, norms_by_plate = self._sample_inputs()
        res = compute_odo_chain_and_norms(
            raw_records=raw_records,
            vehicles=vehicles,
            norms_by_plate=norms_by_plate,
        )
        xlsx_bytes = build_odo_history_excel_bytes(
            result=res,
            exported_by="Admin Test",
            public_host="https://saomai-api.type.vn",
        )
        self.assertGreater(len(xlsx_bytes), 2000)

        wb = load_workbook(BytesIO(xlsx_bytes))
        self.assertEqual(wb.sheetnames, ["Lịch sử ODO", "Đối chiếu định mức"])

        ws1 = wb["Lịch sử ODO"]
        self.assertIn("ODO HISTORY", str(ws1["A1"].value))
        self.assertEqual(ws1.max_row, 4 + 5)
        self.assertEqual(ws1["O5"].value, "https://saomai-api.type.vn/uploads/taplo_11200.jpg")

        ws2 = wb["Đối chiếu định mức"]
        self.assertEqual(ws2.max_row, 4 + 2)
        plates_in_ws2 = {ws2["B5"].value, ws2["B6"].value}
        self.assertEqual(plates_in_ws2, {"50H-449.66", "50E-477.23"})

    def test_keeps_taplo_photo_records_even_when_odo_km_missing(self):
        raw_records, vehicles, norms_by_plate = self._sample_inputs()
        raw_records.append(
            {
                "uid": "order_b1:999",
                "id": None,
                "plate_number": "50H-449.66",
                "source_type": "order_pump_slip_before",
                "source_id": 999,
                "order_code": "SM-2026-999",
                "odo_km": None,
                "km_ocr": None,
                "photo_url": "/uploads/taplo_no_km.jpg",
                "recorded_by": "Kim Vết",
                "recorded_at": "2026-11-26T08:00:00+07:00",
            }
        )
        res = compute_odo_chain_and_norms(
            raw_records=raw_records,
            vehicles=vehicles,
            norms_by_plate=norms_by_plate,
            plate_filter="50H-449.66",
        )
        by_uid = {it["uid"]: it for it in res["items"]}
        self.assertIn("order_b1:999", by_uid)
        self.assertIsNone(by_uid["order_b1:999"]["odo_km"])
        self.assertEqual(by_uid["order_b1:999"]["photo_url"], "/uploads/taplo_no_km.jpg")
        # Latest ODO của xe vẫn giữ mốc có số Km gần nhất (11200)
        v1 = res["vehicle_norms"][0]
        self.assertEqual(v1["latest_odo_km"], 11200.0)

    def test_persist_odo_reocr_for_missing_order_arrival_and_overwrite(self):
        class FakeCursor:
            def __init__(self):
                self.executed = []
                self._next_row = None
                self.hist_rows = {}
                self.order_rows = {
                    546: {
                        "order_code": "281199-26",
                        "assigned_vehicle_plate": "50H-449.66",
                        "driver_name": "Huỳnh Hoài Hận",
                        "pump_slip_before_odo_km": None,
                        "pump_slip_before_photo_url": None,
                        "pump_slip_before_time": None,
                        "pump_slip_before_by": None,
                        "pump_slip_before_note": None,
                        "arrival_photo_odo_km": None,
                        "arrival_photo_url": "/uploads/orders/order_546_arrival.jpg",
                        "arrival_photo_time": "2026-11-28T02:26:55+07:00",
                        "arrival_photo_note": "B3. Đến công trình",
                    }
                }
                self._seq = 100

            def execute(self, sql, params=None):
                self.executed.append((sql.strip(), params))
                q = " ".join(sql.split()).lower()
                if q.startswith("select * from vehicle_odo_history where id ="):
                    self._next_row = self.hist_rows.get(params[0])
                elif q.startswith("select * from vehicle_odo_history where source_type ="):
                    found = None
                    for row in self.hist_rows.values():
                        if row["source_type"] == params[0] and row["source_id"] == params[1]:
                            found = row
                            break
                    self._next_row = found
                elif "from orders o" in q:
                    self._next_row = self.order_rows.get(params[0])
                elif q.startswith("update orders set arrival_photo_odo_km ="):
                    self.order_rows[params[1]]["arrival_photo_odo_km"] = params[0]
                    self._next_row = None
                elif q.startswith("insert into vehicle_odo_history"):
                    self._seq += 1
                    self.hist_rows[self._seq] = {
                        "id": self._seq,
                        "plate_number": params[0],
                        "source_type": params[1],
                        "source_id": params[2],
                        "order_code": params[3],
                        "odo_km": params[4],
                        "km_ocr": params[5],
                        "liters_filled": params[6],
                        "photo_url": params[7],
                        "extra_photo_url": params[8],
                        "recorded_by": params[9],
                        "note": params[10],
                        "anomaly_flag": params[11],
                        "anomaly_note": params[12],
                        "recorded_at": params[13],
                    }
                    self._next_row = {"id": self._seq}
                elif q.startswith("update vehicle_odo_history set"):
                    hid = params[4]
                    row = self.hist_rows[hid]
                    if params[0] is not None:
                        row["odo_km"] = params[0]
                    if params[1] is not None:
                        row["km_ocr"] = params[1]
                    row["anomaly_flag"] = params[2]
                    row["anomaly_note"] = params[3]
                    self._next_row = None
                else:
                    self._next_row = None

            def fetchone(self):
                return self._next_row

        cur = FakeCursor()
        # Case 1: Đơn B3 chưa có số Km -> AI đọc ra 282511 km tự động cập nhật cả orders & vehicle_odo_history
        res1 = persist_odo_reocr_result(
            cur,
            plate_number="50H-449.66",
            source_type="order_arrival_photo",
            source_id=546,
            photo_url="/uploads/orders/order_546_arrival.jpg",
            ai_odo_km=282511.0,
            overwrite_confirmed=False,
        )
        self.assertTrue(res1["updated"])
        self.assertTrue(res1["updated_confirmed"])
        self.assertEqual(res1["odo_km"], 282511.0)
        self.assertEqual(res1["km_ocr"], 282511.0)
        self.assertFalse(res1["anomaly_flag"])
        self.assertEqual(cur.order_rows[546]["arrival_photo_odo_km"], 282511.0)
        hid = res1["history_id"]
        self.assertIsNotNone(hid)

        # Case 2: Đã có Km xác nhận khác lệch > 20km, đọc lại mặc định chỉ cập nhật km_ocr và cảnh báo
        res2 = persist_odo_reocr_result(
            cur,
            plate_number="50H-449.66",
            source_type="order_arrival_photo",
            source_id=546,
            history_id=hid,
            photo_url="/uploads/orders/order_546_arrival.jpg",
            ai_odo_km=282600.0,
            overwrite_confirmed=False,
        )
        self.assertFalse(res2["updated_confirmed"])
        self.assertEqual(res2["odo_km"], 282511.0)
        self.assertEqual(res2["km_ocr"], 282600.0)
        self.assertTrue(res2["anomaly_flag"])

        # Case 3: Áp dụng trực tiếp Km AI làm Km xác nhận -> đồng bộ cả orders & vehicle_odo_history, hết lệch
        res3 = persist_odo_reocr_result(
            cur,
            plate_number="50H-449.66",
            source_type="order_arrival_photo",
            source_id=546,
            history_id=hid,
            photo_url="/uploads/orders/order_546_arrival.jpg",
            ai_odo_km=282600.0,
            apply_odo_km=282600.0,
            overwrite_confirmed=True,
        )
        self.assertTrue(res3["updated_confirmed"])
        self.assertEqual(res3["odo_km"], 282600.0)
        self.assertEqual(cur.order_rows[546]["arrival_photo_odo_km"], 282600.0)
        self.assertFalse(res3["anomaly_flag"])


if __name__ == "__main__":
    unittest.main()
