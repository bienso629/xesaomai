"""Module quản lý danh mục Đơn vị vận chuyển (xe thuê ngoài) gắn với 1 hoặc nhiều nhóm Zalo OA."""

from __future__ import annotations

from typing import Any, Callable, Dict, List, Optional

from fastapi import Depends, FastAPI, HTTPException, Query
from pydantic import BaseModel

DEFAULT_SEED_CARRIERS: List[str] = [
    "Đại Sơn",
    "Đại Thành",
    "Hoàng Minh",
    "Huy Hoàng",
    "Khanh An",
    "Long An",
    "Nhật Khang",
    "Phương Mai",
]

CARRIERS_DDL = [
    """CREATE TABLE IF NOT EXISTS carriers (
        id SERIAL PRIMARY KEY,
        code VARCHAR(50),
        name VARCHAR(255) NOT NULL,
        contact_person VARCHAR(255),
        phone VARCHAR(50),
        email VARCHAR(255),
        tax_code VARCHAR(50),
        address TEXT,
        note TEXT,
        is_active BOOLEAN NOT NULL DEFAULT TRUE,
        created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )""",
    """CREATE UNIQUE INDEX IF NOT EXISTS uq_carriers_name_lower
       ON carriers (LOWER(TRIM(name)))""",
    """CREATE TABLE IF NOT EXISTS carrier_zalo_groups (
        id SERIAL PRIMARY KEY,
        carrier_id INT NOT NULL REFERENCES carriers(id) ON DELETE CASCADE,
        group_id VARCHAR(64) NOT NULL,
        group_name VARCHAR(255),
        created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        UNIQUE (carrier_id, group_id)
    )""",
    """CREATE INDEX IF NOT EXISTS idx_carrier_zalo_groups_carrier
       ON carrier_zalo_groups (carrier_id)""",
    """CREATE INDEX IF NOT EXISTS idx_carrier_zalo_groups_group
       ON carrier_zalo_groups (group_id)""",
]


class CarrierZaloGroupIn(BaseModel):
    group_id: str
    group_name: Optional[str] = None


class CarrierPayload(BaseModel):
    code: Optional[str] = None
    name: str
    contact_person: Optional[str] = None
    phone: Optional[str] = None
    email: Optional[str] = None
    tax_code: Optional[str] = None
    address: Optional[str] = None
    note: Optional[str] = None
    is_active: Optional[bool] = True
    zalo_group_ids: Optional[List[str]] = None
    zalo_groups: Optional[List[CarrierZaloGroupIn]] = None


def _clean_opt(val: Optional[str]) -> Optional[str]:
    if val is None:
        return None
    s = val.strip()
    return s if s else None


def _normalize_zalo_groups(payload: CarrierPayload) -> List[Dict[str, Optional[str]]]:
    """Chuẩn hóa & loại trùng danh sách nhóm Zalo OA từ cả 2 dạng input."""
    by_id: Dict[str, Optional[str]] = {}
    if payload.zalo_groups is not None:
        for g in payload.zalo_groups:
            gid = (g.group_id or "").strip()[:64]
            if not gid:
                continue
            gname = _clean_opt(g.group_name)
            if gid not in by_id or (gname and not by_id[gid]):
                by_id[gid] = gname
    elif payload.zalo_group_ids is not None:
        for raw_gid in payload.zalo_group_ids:
            gid = (raw_gid or "").strip()[:64]
            if gid and gid not in by_id:
                by_id[gid] = None
    return [{"group_id": gid, "group_name": gname} for gid, gname in by_id.items()]


def _validate_zalo_groups_exist(
    cur,
    groups: List[Dict[str, Optional[str]]],
) -> Dict[str, str]:
    """Kiểm tra toàn bộ group_id đều đã tồn tại trong zalo_oa_chat_groups (đã đồng bộ)."""
    if not groups:
        return {}
    gids = [g["group_id"] for g in groups if g["group_id"]]
    live_names: Dict[str, str] = {}
    if gids:
        cur.execute(
            "SELECT group_id, name FROM zalo_oa_chat_groups WHERE group_id = ANY(%s)",
            (gids,),
        )
        for row in cur.fetchall():
            gid_row = row["group_id"]
            live_names[gid_row] = (row.get("name") or "").strip() or gid_row
    missing_gids = [gid for gid in gids if gid not in live_names]
    if missing_gids:
        raise HTTPException(
            status_code=400,
            detail=(
                "Không thể tự thêm nhóm Zalo OA chưa được đồng bộ về hệ thống: "
                + ", ".join(missing_gids)
                + ". Vui lòng bấm đồng bộ danh sách nhóm Zalo OA trước."
            ),
        )
    return live_names


def _sync_carrier_zalo_groups(
    cur,
    carrier_id: int,
    groups: List[Dict[str, Optional[str]]],
    live_names: Optional[Dict[str, str]] = None,
) -> None:
    resolved = (
        live_names
        if live_names is not None
        else _validate_zalo_groups_exist(cur, groups)
    )
    cur.execute("DELETE FROM carrier_zalo_groups WHERE carrier_id = %s", (carrier_id,))
    for g in groups:
        gid = g["group_id"]
        if not gid:
            continue
        gname = resolved.get(gid) or gid
        cur.execute(
            """INSERT INTO carrier_zalo_groups (carrier_id, group_id, group_name)
               VALUES (%s, %s, %s)
               ON CONFLICT (carrier_id, group_id) DO UPDATE SET
                   group_name = COALESCE(NULLIF(TRIM(EXCLUDED.group_name), ''), carrier_zalo_groups.group_name)""",
            (carrier_id, gid, gname),
        )


def _fetch_carrier_with_groups(cur, carrier_id: int) -> Optional[Dict[str, Any]]:
    cur.execute("SELECT * FROM carriers WHERE id = %s", (carrier_id,))
    row = cur.fetchone()
    if not row:
        return None
    item = dict(row)
    cur.execute(
        """SELECT cz.group_id,
                  COALESCE(NULLIF(TRIM(g.name), ''), NULLIF(TRIM(cz.group_name), ''), cz.group_id) AS group_name,
                  g.member_count
           FROM carrier_zalo_groups cz
           LEFT JOIN zalo_oa_chat_groups g ON g.group_id = cz.group_id
           WHERE cz.carrier_id = %s
           ORDER BY group_name ASC, cz.group_id ASC""",
        (carrier_id,),
    )
    groups = [
        {
            "group_id": g["group_id"],
            "group_name": (g.get("group_name") or g["group_id"]).strip(),
            "member_count": g.get("member_count"),
        }
        for g in cur.fetchall()
    ]
    item["zalo_groups"] = groups
    item["zalo_group_ids"] = [g["group_id"] for g in groups]

    cur.execute(
        "SELECT COUNT(*) AS cnt FROM orders WHERE LOWER(TRIM(COALESCE(carrier_name, ''))) = LOWER(TRIM(%s))",
        (item["name"],),
    )
    item["order_count"] = int((cur.fetchone() or {}).get("cnt") or 0)
    return item


def ensure_carriers_tables(get_db: Callable[[], Any]) -> None:
    conn = get_db()
    cur = conn.cursor()
    try:
        for ddl in CARRIERS_DDL:
            cur.execute(ddl)

        # Chỉ seed dữ liệu mẫu & dữ liệu đã dùng khi bảng hoàn toàn trống
        cur.execute("SELECT COUNT(*) AS cnt FROM carriers")
        existing_cnt = int((cur.fetchone() or {}).get("cnt") or 0)
        if existing_cnt == 0:
            names: List[str] = list(DEFAULT_SEED_CARRIERS)
            try:
                cur.execute(
                    """SELECT DISTINCT TRIM(carrier_name) AS name
                       FROM orders
                       WHERE COALESCE(TRIM(carrier_name), '') <> ''
                       ORDER BY 1"""
                )
                for r in cur.fetchall():
                    n = (r.get("name") or "").strip()
                    if n:
                        names.append(n)
            except Exception:
                pass
            seen = set()
            for n in names:
                key = n.lower()
                if key in seen:
                    continue
                seen.add(key)
                cur.execute(
                    """INSERT INTO carriers (name, is_active)
                       VALUES (%s, TRUE)
                       ON CONFLICT DO NOTHING""",
                    (n,),
                )
        conn.commit()
    except Exception as e:
        try:
            conn.rollback()
        except Exception:
            pass
        print(f"[carriers] Khởi tạo bảng carriers bỏ qua: {e}")
    finally:
        cur.close()
        conn.close()


def register_carriers_routes(
    app: FastAPI,
    *,
    get_db: Callable[[], Any],
    require_dispatch_staff: Callable[..., Dict[str, Any]],
    require_admin_or_manager: Callable[..., Dict[str, Any]],
) -> None:
    @app.get("/api/v1/carriers/zalo-groups")
    def list_available_carrier_zalo_groups(
        search: Optional[str] = Query(None),
        current_user: dict = Depends(require_dispatch_staff),
    ):
        conn = get_db()
        cur = conn.cursor()
        try:
            if search and search.strip():
                kw = f"%{search.strip()}%"
                cur.execute(
                    """SELECT group_id, COALESCE(NULLIF(TRIM(name), ''), group_id) AS name, member_count, status
                       FROM zalo_oa_chat_groups
                       WHERE COALESCE(name, '') ILIKE %s OR group_id ILIKE %s
                       ORDER BY name ASC, group_id ASC""",
                    (kw, kw),
                )
            else:
                cur.execute(
                    """SELECT group_id, COALESCE(NULLIF(TRIM(name), ''), group_id) AS name, member_count, status
                       FROM zalo_oa_chat_groups
                       ORDER BY name ASC, group_id ASC"""
                )
            return [dict(r) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

    @app.get("/api/v1/carriers")
    def list_carriers(
        search: Optional[str] = Query(None),
        include_inactive: bool = Query(True),
        current_user: dict = Depends(require_dispatch_staff),
    ):
        conn = get_db()
        cur = conn.cursor()
        try:
            where_parts: List[str] = ["1=1"]
            params: List[Any] = []
            if not include_inactive:
                where_parts.append("c.is_active = TRUE")
            if search and search.strip():
                kw = f"%{search.strip()}%"
                where_parts.append(
                    """(COALESCE(c.code, '') ILIKE %s
                        OR COALESCE(c.name, '') ILIKE %s
                        OR COALESCE(c.contact_person, '') ILIKE %s
                        OR COALESCE(c.phone, '') ILIKE %s
                        OR EXISTS (
                            SELECT 1 FROM carrier_zalo_groups cz
                            LEFT JOIN zalo_oa_chat_groups g ON g.group_id = cz.group_id
                            WHERE cz.carrier_id = c.id
                              AND (cz.group_id ILIKE %s
                                   OR COALESCE(cz.group_name, '') ILIKE %s
                                   OR COALESCE(g.name, '') ILIKE %s)
                        ))"""
                )
                params.extend([kw] * 7)

            cur.execute(
                f"""SELECT c.*
                    FROM carriers c
                    WHERE {' AND '.join(where_parts)}
                    ORDER BY LOWER(TRIM(c.name)) ASC, c.id ASC""",
                tuple(params),
            )
            carriers = [dict(r) for r in cur.fetchall()]
            if not carriers:
                return []

            cids = [c["id"] for c in carriers]
            cur.execute(
                """SELECT cz.carrier_id,
                          cz.group_id,
                          COALESCE(NULLIF(TRIM(g.name), ''), NULLIF(TRIM(cz.group_name), ''), cz.group_id) AS group_name,
                          g.member_count
                   FROM carrier_zalo_groups cz
                   LEFT JOIN zalo_oa_chat_groups g ON g.group_id = cz.group_id
                   WHERE cz.carrier_id = ANY(%s)
                   ORDER BY group_name ASC, cz.group_id ASC""",
                (cids,),
            )
            groups_map: Dict[int, List[Dict[str, Any]]] = {}
            for g in cur.fetchall():
                groups_map.setdefault(int(g["carrier_id"]), []).append(
                    {
                        "group_id": g["group_id"],
                        "group_name": (g.get("group_name") or g["group_id"]).strip(),
                        "member_count": g.get("member_count"),
                    }
                )

            cur.execute(
                """SELECT LOWER(TRIM(carrier_name)) AS cname, COUNT(*) AS cnt
                   FROM orders
                   WHERE COALESCE(TRIM(carrier_name), '') <> ''
                   GROUP BY 1"""
            )
            order_cnt_map = {
                (r.get("cname") or ""): int(r.get("cnt") or 0)
                for r in cur.fetchall()
            }

            for c in carriers:
                cid = int(c["id"])
                gs = groups_map.get(cid, [])
                c["zalo_groups"] = gs
                c["zalo_group_ids"] = [g["group_id"] for g in gs]
                c["order_count"] = order_cnt_map.get((c.get("name") or "").strip().lower(), 0)
            return carriers
        finally:
            cur.close()
            conn.close()

    @app.post("/api/v1/carriers")
    def create_carrier(
        payload: CarrierPayload,
        current_user: dict = Depends(require_dispatch_staff),
    ):
        name = (payload.name or "").strip()
        if not name:
            raise HTTPException(status_code=400, detail="Tên đơn vị vận chuyển không được để trống")

        groups = _normalize_zalo_groups(payload)
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                "SELECT id FROM carriers WHERE LOWER(TRIM(name)) = LOWER(TRIM(%s)) LIMIT 1",
                (name,),
            )
            if cur.fetchone():
                raise HTTPException(status_code=409, detail=f"Đơn vị vận chuyển '{name}' đã tồn tại")

            live_names = _validate_zalo_groups_exist(cur, groups)

            cur.execute(
                """INSERT INTO carriers (
                       code, name, contact_person, phone, email, tax_code, address, note, is_active
                   )
                   VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)
                   RETURNING id""",
                (
                    _clean_opt(payload.code),
                    name,
                    _clean_opt(payload.contact_person),
                    _clean_opt(payload.phone),
                    _clean_opt(payload.email),
                    _clean_opt(payload.tax_code),
                    _clean_opt(payload.address),
                    _clean_opt(payload.note),
                    True if payload.is_active is None else bool(payload.is_active),
                ),
            )
            carrier_id = int(cur.fetchone()["id"])
            _sync_carrier_zalo_groups(cur, carrier_id, groups, live_names=live_names)
            created = _fetch_carrier_with_groups(cur, carrier_id)
            conn.commit()
            return created
        except HTTPException:
            conn.rollback()
            raise
        except Exception as e:
            conn.rollback()
            raise HTTPException(status_code=400, detail=f"Không thể tạo đơn vị vận chuyển: {e}")
        finally:
            cur.close()
            conn.close()

    @app.put("/api/v1/carriers/{carrier_id}")
    def update_carrier(
        carrier_id: int,
        payload: CarrierPayload,
        current_user: dict = Depends(require_dispatch_staff),
    ):
        name = (payload.name or "").strip()
        if not name:
            raise HTTPException(status_code=400, detail="Tên đơn vị vận chuyển không được để trống")

        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute("SELECT id FROM carriers WHERE id = %s", (carrier_id,))
            if not cur.fetchone():
                raise HTTPException(status_code=404, detail="Không tìm thấy đơn vị vận chuyển")

            cur.execute(
                "SELECT id FROM carriers WHERE LOWER(TRIM(name)) = LOWER(TRIM(%s)) AND id <> %s LIMIT 1",
                (name, carrier_id),
            )
            if cur.fetchone():
                raise HTTPException(status_code=409, detail=f"Đơn vị vận chuyển '{name}' đã tồn tại")

            norm_groups: Optional[List[Dict[str, Optional[str]]]] = None
            live_names: Optional[Dict[str, str]] = None
            if payload.zalo_groups is not None or payload.zalo_group_ids is not None:
                norm_groups = _normalize_zalo_groups(payload)
                live_names = _validate_zalo_groups_exist(cur, norm_groups)

            cur.execute(
                """UPDATE carriers
                   SET code = %s,
                       name = %s,
                       contact_person = %s,
                       phone = %s,
                       email = %s,
                       tax_code = %s,
                       address = %s,
                       note = %s,
                       is_active = %s,
                       updated_at = CURRENT_TIMESTAMP
                   WHERE id = %s""",
                (
                    _clean_opt(payload.code),
                    name,
                    _clean_opt(payload.contact_person),
                    _clean_opt(payload.phone),
                    _clean_opt(payload.email),
                    _clean_opt(payload.tax_code),
                    _clean_opt(payload.address),
                    _clean_opt(payload.note),
                    True if payload.is_active is None else bool(payload.is_active),
                    carrier_id,
                ),
            )
            if norm_groups is not None:
                _sync_carrier_zalo_groups(cur, carrier_id, norm_groups, live_names=live_names)

            updated = _fetch_carrier_with_groups(cur, carrier_id)
            conn.commit()
            return updated
        except HTTPException:
            conn.rollback()
            raise
        except Exception as e:
            conn.rollback()
            raise HTTPException(status_code=400, detail=f"Không thể cập nhật đơn vị vận chuyển: {e}")
        finally:
            cur.close()
            conn.close()

    @app.delete("/api/v1/carriers/{carrier_id}")
    def delete_carrier(
        carrier_id: int,
        current_user: dict = Depends(require_admin_or_manager),
    ):
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute("SELECT id, name FROM carriers WHERE id = %s", (carrier_id,))
            existing = cur.fetchone()
            if not existing:
                raise HTTPException(status_code=404, detail="Không tìm thấy đơn vị vận chuyển")
            cur.execute("DELETE FROM carriers WHERE id = %s", (carrier_id,))
            conn.commit()
            return {
                "status": "success",
                "message": f"Đã xóa đơn vị vận chuyển '{existing['name']}'",
            }
        except HTTPException:
            conn.rollback()
            raise
        except Exception as e:
            conn.rollback()
            raise HTTPException(status_code=400, detail=f"Không thể xóa đơn vị vận chuyển: {e}")
        finally:
            cur.close()
            conn.close()
