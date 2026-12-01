import asyncio
import hashlib
import os
import shutil
import sys
import tempfile
import unittest
from io import BytesIO
from pathlib import Path
from unittest.mock import MagicMock

import openpyxl
from openpyxl.drawing.image import Image as XLImage
from openpyxl.drawing.spreadsheet_drawing import AnchorMarker, TwoCellAnchor
from PIL import Image as PILImage

BACKEND_DIR = Path(__file__).resolve().parents[1]
PROJECT_DIR = BACKEND_DIR.parent
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import gas_station_qr_import_module as qr_mod  # noqa: E402


def _make_png_bytes(color_rgb: tuple) -> bytes:
    im = PILImage.new("RGB", (64, 64), color_rgb)
    buf = BytesIO()
    im.save(buf, format="PNG")
    return buf.getvalue()


def _build_sample_workbook_bytes() -> bytes:
    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = "DS QR Do Dau"
    ws.append(["II", "Thông tin tài xế"])
    ws.append(["Stt", "Số Đầu kéo", "Số Mooc", "Họ và tên", "Số điện thoại", "Mã QR"])
    ws.append([1, "50H 44966", "50RM02927", "Huỳnh Hoài Hận", "0354136065", None])
    ws.append([2, "50H 45721", "50RM06757", "Phạm Gia Khánh", 388169019, None])
    ws.append([3, "50E 47723", "50RM13757", "Đinh Mậu Quang", "0908207809", None])
    ws.append([4, "50H 99999", "50RM99999", "Tài Xế Thiếu QR", "0900000000", None])

    for r in range(3, 7):
        ws.row_dimensions[r].height = 100.0

    # Ảnh dòng 3 (row index 2) neo bình thường trong dòng 3
    img1 = XLImage(BytesIO(_make_png_bytes((20, 40, 200))))
    img1.anchor = TwoCellAnchor(
        _from=AnchorMarker(col=5, colOff=10000, row=2, rowOff=5000),
        to=AnchorMarker(col=5, colOff=800000, row=2, rowOff=1100000),
    )
    ws.add_image(img1)

    # Ảnh dòng 4 (row index 3) neo bình thường trong dòng 4
    img2 = XLImage(BytesIO(_make_png_bytes((20, 180, 60))))
    img2.anchor = TwoCellAnchor(
        _from=AnchorMarker(col=5, colOff=10000, row=3, rowOff=5000),
        to=AnchorMarker(col=5, colOff=800000, row=3, rowOff=1100000),
    )
    ws.add_image(img2)

    # Ảnh dòng 5 (row index 4) cố tình neo mép trên ở cuối dòng 4 (giống file Excel thực tế!)
    img3 = XLImage(BytesIO(_make_png_bytes((220, 50, 30))))
    img3.anchor = TwoCellAnchor(
        _from=AnchorMarker(col=5, colOff=10000, row=3, rowOff=1265000),
        to=AnchorMarker(col=5, colOff=800000, row=4, rowOff=1150000),
    )
    ws.add_image(img3)

    out = BytesIO()
    wb.save(out)
    return out.getvalue()


class _DummyUploadFile:
    def __init__(self, filename: str, content: bytes):
        self.filename = filename
        self._content = content

    async def read(self) -> bytes:
        return self._content


class GasStationQrExcelImportTests(unittest.TestCase):
    def test_parse_gas_station_ids_formats(self):
        self.assertEqual(qr_mod.parse_gas_station_ids("1, 3, 1"), [1, 3])
        self.assertEqual(qr_mod.parse_gas_station_ids("[3, 1, 3]"), [3, 1])
        self.assertEqual(qr_mod.parse_gas_station_ids("5"), [5])
        self.assertEqual(qr_mod.parse_gas_station_ids(""), [])
        with self.assertRaises(ValueError):
            qr_mod.parse_gas_station_ids("abc")

    def test_parse_synthetic_excel_handles_shifted_anchors_and_phone_zero(self):
        raw = _build_sample_workbook_bytes()
        parsed = qr_mod.parse_gas_station_qr_excel(raw)
        self.assertEqual(parsed["header_row"], 2)
        self.assertEqual(parsed["total_images_in_sheet"], 3)
        self.assertEqual(parsed["matched_images_count"], 3)
        self.assertEqual(len(parsed["rows"]), 4)

        r1, r2, r3, r4 = parsed["rows"]
        self.assertEqual(r1["raw_plate"], "50H 44966")
        self.assertEqual(r1["trailer_number"], "50RM02927")
        self.assertEqual(r1["driver_name"], "Huỳnh Hoài Hận")
        self.assertEqual(r1["driver_phone"], "0354136065")
        self.assertIsNotNone(r1["image_bytes"])

        # SĐT dạng số nguyên bị mất số 0 đầu phải được khôi phục lại 0388169019
        self.assertEqual(r2["raw_plate"], "50H 45721")
        self.assertEqual(r2["driver_phone"], "0388169019")
        self.assertIsNotNone(r2["image_bytes"])

        # Dòng 5 có ảnh neo mép trên chạm đáy dòng 4 -> vẫn phải khớp đúng về dòng 5, không đè dòng 4
        self.assertEqual(r3["raw_plate"], "50E 47723")
        self.assertIsNotNone(r3["image_bytes"])
        self.assertNotEqual(r2["image_bytes"], r3["image_bytes"])

        # Dòng 6 không có ảnh -> image_bytes is None
        self.assertEqual(r4["raw_plate"], "50H 99999")
        self.assertIsNone(r4["image_bytes"])

    def test_parse_real_template_file_matches_all_25_vehicles_uniquely(self):
        real_xlsx = PROJECT_DIR / "docs" / "DANH SÁCH MÃ QR ĐỔ DẦU.xlsx"
        if not real_xlsx.exists():
            self.skipTest("Không có file mẫu docs/DANH SÁCH MÃ QR ĐỔ DẦU.xlsx trên môi trường này")

        parsed = qr_mod.parse_gas_station_qr_excel(real_xlsx.read_bytes())
        self.assertEqual(parsed["sheet_name"], "DS dieu phoi + tai xe")
        self.assertEqual(parsed["header_row"], 3)
        self.assertEqual(len(parsed["rows"]), 25)
        self.assertEqual(parsed["total_images_in_sheet"], 25)
        self.assertEqual(parsed["matched_images_count"], 25)

        digests = set()
        by_row = {}
        for item in parsed["rows"]:
            self.assertTrue(item["raw_plate"])
            self.assertIsNotNone(item["image_bytes"], f"Thiếu ảnh ở dòng {item['row']}")
            self.assertEqual(item["image_ext"], ".png")
            digests.add(hashlib.sha256(item["image_bytes"]).hexdigest())
            by_row[item["row"]] = item

        # Toàn bộ 25 dòng phải có 25 ảnh QR khác nhau (không ghi đè/lệch hàng)
        self.assertEqual(len(digests), 25)
        self.assertEqual(by_row[4]["raw_plate"], "50H 44966")
        self.assertEqual(by_row[4]["trailer_number"], "50RM02927")
        self.assertEqual(by_row[4]["driver_name"], "Huỳnh Hoài Hận")
        self.assertEqual(by_row[6]["raw_plate"], "50H 45721")
        self.assertEqual(by_row[6]["driver_name"], "Phạm Gia Khánh")
        self.assertEqual(by_row[22]["raw_plate"], "50E 47723")
        self.assertEqual(by_row[28]["raw_plate"], "50H 90704")
        self.assertEqual(by_row[28]["driver_name"], "Kim Vết")

    def test_import_endpoint_multi_station_upsert_and_dedup_images(self):
        from fastapi import FastAPI, HTTPException

        app = FastAPI()
        existing_pairs = {(1, "50H-449.66")}
        upserted_calls = []

        class FakeCursor:
            def __init__(self):
                self._last = None

            def execute(self, sql, params=None):
                s = " ".join(sql.split())
                if s.startswith("SELECT id, name, address FROM gas_stations"):
                    self._last = [
                        {"id": 1, "name": "CH_Xăng Dầu 17", "address": "Đồng Nai"},
                        {"id": 3, "name": "CH_Xăng Dầu 16", "address": "TP. HCM"},
                    ]
                elif s.startswith("SELECT id FROM gas_station_vehicle_qr_codes"):
                    pair = (params[0], params[1])
                    self._last = {"id": 99} if pair in existing_pairs else None
                elif s.startswith("INSERT INTO gas_station_vehicle_qr_codes"):
                    upserted_calls.append(params)
                    self._last = None

            def fetchall(self):
                return self._last if isinstance(self._last, list) else []

            def fetchone(self):
                return self._last

            def close(self):
                pass

        class FakeConn:
            def __init__(self):
                self.committed = False
                self.rolled_back = False

            def cursor(self):
                return FakeCursor()

            def commit(self):
                self.committed = True

            def rollback(self):
                self.rolled_back = True

            def close(self):
                pass

        fake_conn = FakeConn()
        plate_map = {
            "50H 44966": {"plate_number": "50H-449.66"},
            "50H 45721": {"plate_number": "50H-457.21"},
            "50E 47723": {"plate_number": "50E-477.23"},
        }

        def fake_require_manager(user):
            if "admin" not in user.get("roles", []):
                raise HTTPException(status_code=403, detail="Forbidden")

        tmp_dir = tempfile.mkdtemp(prefix="_qr_import_test_", dir=str(BACKEND_DIR / "tests"))
        try:
            qr_mod.register_gas_station_qr_import_routes(
                app,
                get_db=lambda: fake_conn,
                get_current_user=lambda: {"username": "admin", "full_name": "Admin", "roles": ["admin"]},
                require_qr_manager=fake_require_manager,
                find_vehicle_fn=lambda cur, raw: plate_map.get(raw),
                upload_dir=tmp_dir,
            )

            endpoint = None
            for route in app.routes:
                if getattr(route, "path", "") == "/api/v1/gas-station-qr-codes/import-excel":
                    endpoint = route.endpoint
                    break
            self.assertIsNotNone(endpoint)

            upload = _DummyUploadFile("DANH SÁCH MÃ QR ĐỔ DẦU.xlsx", _build_sample_workbook_bytes())
            res = asyncio.run(
                endpoint(
                    file=upload,
                    gas_station_ids="1,3",
                    current_user={"username": "admin", "full_name": "Admin", "roles": ["admin"]},
                )
            )
            self.assertTrue(fake_conn.committed)
            self.assertTrue(res["success"])
            self.assertEqual(res["station_count"], 2)
            self.assertEqual(res["total_excel_rows"], 4)
            self.assertEqual(res["vehicles_imported"], 3)
            # 3 xe x 2 cây dầu = 6 bản ghi (1 cái đã tồn tại ở trạm 1 -> updated=1, inserted=5)
            self.assertEqual(res["updated"], 1)
            self.assertEqual(res["inserted"], 5)
            self.assertEqual(res["skipped"], 1)
            self.assertEqual(len(upserted_calls), 6)

            # Kiểm tra file ảnh trên đĩa được chống trùng lặp: chỉ tạo đúng 3 ảnh (dù áp dụng 2 cây dầu)
            saved_files = os.listdir(os.path.join(tmp_dir, "gas_station_qr"))
            self.assertEqual(len(saved_files), 3)

            # Kiểm tra dữ liệu đầy đủ (Số Mooc, Tài xế, SĐT) được ghi xuống tham số INSERT
            first_insert = upserted_calls[0]
            self.assertEqual(first_insert[1], "50H-449.66")
            self.assertEqual(first_insert[5], "50RM02927")
            self.assertEqual(first_insert[6], "Huỳnh Hoài Hận")
            self.assertEqual(first_insert[7], "0354136065")
            self.assertIn("Mooc: 50RM02927", first_insert[4])
            self.assertIn("Huỳnh Hoài Hận", first_insert[4])
            self.assertIn("0354136065", first_insert[4])

            # Tài xế không có quyền phải bị chặn 403
            with self.assertRaises(HTTPException) as ctx:
                asyncio.run(
                    endpoint(
                        file=_DummyUploadFile("a.xlsx", _build_sample_workbook_bytes()),
                        gas_station_ids="1",
                        current_user={"username": "taixe_1", "roles": ["driver"]},
                    )
                )
            self.assertEqual(ctx.exception.status_code, 403)
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
