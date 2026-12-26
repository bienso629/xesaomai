"""Micro-cache trong RAM (TTL ngắn + single-flight + pre-gzip + invalidate theo ghi) cho các API GET polling nóng."""

from __future__ import annotations

import gzip
import json
import os
import threading
import time
import uuid
from collections import OrderedDict
from dataclasses import dataclass
from datetime import date, datetime
from decimal import Decimal
from typing import Any, Callable, Dict, Optional, Tuple

from fastapi import Request, Response

ALL_NAMESPACES: Tuple[str, ...] = (
    "orders",
    "inspections",
    "fuel_requests",
    "rest_requests",
    "breakdowns",
    "reports_summary",
    "shifts_active",
)

_SKIP_MUTATION_PATHS = {
    "/api/v1/orders/export-excel",
    "/api/v1/auth/login",
    "/api/v1/auth/token",
    "/api/v1/devices/register",
    "/api/v1/upload/image",
    "/api/v1/zalo-oa/authorize-url",
    "/api/v1/zalo-oa/webhook-verify",
    "/api/v1/zalo-oa/internal/token",
}

_MASTER_DATA_PREFIXES: Tuple[str, ...] = (
    "/api/v1/customers",
    "/api/v1/locations",
    "/api/v1/location-suggestions",
    "/api/v1/products",
    "/api/v1/carriers",
    "/api/v1/gas-stations",
    "/api/v1/gas-station-qr-codes",
    "/api/v1/users",
    "/api/v1/me/profile",
    "/api/v1/rbac",
)

_DEFAULT_TTL_SECONDS = float(os.getenv("API_MICROCACHE_TTL_SECONDS", "5.0"))
_MAX_ENTRIES = max(16, int(os.getenv("API_MICROCACHE_MAX_ENTRIES", "256")))
_MAX_BYTES = max(16 * 1024 * 1024, int(os.getenv("API_MICROCACHE_MAX_BYTES", str(128 * 1024 * 1024))))
_GZIP_MIN_SIZE = max(256, int(os.getenv("API_MICROCACHE_GZIP_MIN_SIZE", "1000")))
_GZIP_LEVEL = max(1, min(9, int(os.getenv("API_MICROCACHE_GZIP_LEVEL", "5"))))


@dataclass(frozen=True)
class _CacheEntry:
    raw_bytes: bytes
    gz_bytes: Optional[bytes]
    size_bytes: int
    expires_at: float


_state_lock = threading.Lock()
_cache: "OrderedDict[Tuple[str, Any], _CacheEntry]" = OrderedDict()
_total_bytes: int = 0
_namespace_gen: Dict[str, int] = {ns: 0 for ns in ALL_NAMESPACES}
_inflight: Dict[Tuple[str, Any], threading.Event] = {}


def _json_default(obj: Any) -> Any:
    if isinstance(obj, (datetime, date)):
        return obj.isoformat()
    if isinstance(obj, Decimal):
        return float(obj)
    if isinstance(obj, uuid.UUID):
        return str(obj)
    if isinstance(obj, (bytes, bytearray)):
        return obj.decode("utf-8", errors="replace")
    if isinstance(obj, (set, frozenset, tuple)):
        return list(obj)
    if hasattr(obj, "model_dump") and callable(obj.model_dump):
        return obj.model_dump()
    raise TypeError(f"Object of type {type(obj).__name__} is not JSON serializable")


def _fast_json_bytes(payload: Any) -> bytes:
    return json.dumps(
        payload,
        ensure_ascii=False,
        separators=(",", ":"),
        default=_json_default,
        allow_nan=False,
    ).encode("utf-8")


def _accepts_gzip(request: Request) -> bool:
    header = (request.headers.get("accept-encoding") or "").lower()
    if not header or "gzip" not in header:
        return False
    for part in header.split(","):
        segs = [s.strip() for s in part.split(";") if s.strip()]
        if not segs:
            continue
        if segs[0] == "gzip":
            for param in segs[1:]:
                if param.startswith("q="):
                    try:
                        return float(param[2:]) > 0.0
                    except ValueError:
                        return True
            return True
    return False


def _build_http_response(
    request: Request,
    raw_bytes: bytes,
    gz_bytes: Optional[bytes],
    cache_status: str,
) -> Response:
    headers = {
        "Cache-Control": "no-store",
        "Vary": "Accept-Encoding",
        "X-MicroCache": cache_status,
    }
    if gz_bytes is not None and _accepts_gzip(request):
        headers["Content-Encoding"] = "gzip"
        return Response(
            content=gz_bytes,
            media_type="application/json",
            headers=headers,
        )
    return Response(
        content=raw_bytes,
        media_type="application/json",
        headers=headers,
    )


def _evict_if_needed_locked() -> None:
    global _total_bytes
    now = time.monotonic()
    expired_keys = [k for k, entry in _cache.items() if entry.expires_at <= now]
    for k in expired_keys:
        removed = _cache.pop(k, None)
        if removed is not None:
            _total_bytes -= removed.size_bytes
    while _cache and (len(_cache) > _MAX_ENTRIES or _total_bytes > _MAX_BYTES):
        _, removed = _cache.popitem(last=False)
        _total_bytes -= removed.size_bytes
    if _total_bytes < 0:
        _total_bytes = 0


def invalidate_microcache(*namespaces: str) -> None:
    """Xóa cache của các namespace chỉ định (hoặc toàn bộ nếu không truyền tham số)."""
    global _total_bytes
    with _state_lock:
        if not namespaces:
            for ns in list(_namespace_gen.keys()):
                _namespace_gen[ns] = _namespace_gen.get(ns, 0) + 1
            for k in list(_cache.keys()):
                ns = k[0]
                _namespace_gen[ns] = _namespace_gen.get(ns, 0) + 1
            _cache.clear()
            _total_bytes = 0
            return

        target_set = set(namespaces)
        for ns in target_set:
            _namespace_gen[ns] = _namespace_gen.get(ns, 0) + 1
        remove_keys = [k for k in _cache.keys() if k[0] in target_set]
        for k in remove_keys:
            removed = _cache.pop(k, None)
            if removed is not None:
                _total_bytes -= removed.size_bytes
        if _total_bytes < 0:
            _total_bytes = 0


def resolve_invalidation_namespaces(path: str) -> Tuple[str, ...]:
    """Ánh xạ đường dẫn ghi (POST/PUT/PATCH/DELETE) sang các namespace cần invalidate."""
    norm = (path or "").rstrip("/")
    if not norm or norm in _SKIP_MUTATION_PATHS:
        return ()
    if norm == "/api/v1/orders" or norm.startswith("/api/v1/orders/"):
        return ("orders", "reports_summary")
    if norm.startswith("/api/v1/trip/"):
        return ("orders", "reports_summary")
    if (
        norm == "/api/v1/inspection/submit"
        or norm == "/api/v1/inspections"
        or norm.startswith("/api/v1/inspections/")
    ):
        return ("inspections", "reports_summary")
    if (
        norm == "/api/v1/fuel-requests"
        or norm.startswith("/api/v1/fuel-requests/")
        or norm.startswith("/api/v1/fuel/")
    ):
        return ("fuel_requests", "reports_summary")
    if norm == "/api/v1/rest-requests" or norm.startswith("/api/v1/rest-requests/"):
        return ("rest_requests", "reports_summary")
    if norm == "/api/v1/breakdowns" or norm.startswith("/api/v1/breakdowns/"):
        return ("breakdowns", "reports_summary")
    if norm == "/api/v1/shifts" or norm.startswith("/api/v1/shifts/"):
        return ("shifts_active", "reports_summary")
    if norm == "/api/v1/vehicles" or norm.startswith("/api/v1/vehicles/"):
        return (
            "orders",
            "inspections",
            "fuel_requests",
            "rest_requests",
            "breakdowns",
            "reports_summary",
        )
    if norm.startswith("/api/v1/zalo-oa/"):
        return ("orders", "reports_summary")
    for prefix in _MASTER_DATA_PREFIXES:
        if norm == prefix or norm.startswith(prefix + "/"):
            return ALL_NAMESPACES
    return ()


def invalidate_for_mutation_path(path: str) -> Tuple[str, ...]:
    namespaces = resolve_invalidation_namespaces(path)
    if namespaces:
        invalidate_microcache(*namespaces)
    return namespaces


def microcache_stats() -> Dict[str, Any]:
    with _state_lock:
        return {
            "entries": len(_cache),
            "total_bytes": _total_bytes,
            "inflight": len(_inflight),
            "ttl_seconds": _DEFAULT_TTL_SECONDS,
            "max_entries": _MAX_ENTRIES,
            "max_bytes": _MAX_BYTES,
        }


def cached_json_response(
    request: Optional[Request],
    namespace: str,
    cache_key: Any,
    builder_fn: Callable[[], Any],
    *,
    ttl: Optional[float] = None,
) -> Any:
    """Trả JSON Response có micro-cache TTL ngắn + single-flight + pre-gzip.

    Nếu `request is None` (ví dụ gọi trực tiếp trong unit test Python),
    gọi thẳng `builder_fn()` và trả object gốc để giữ tương thích 100%.
    """
    if request is None:
        return builder_fn()

    effective_ttl = _DEFAULT_TTL_SECONDS if ttl is None else float(ttl)
    if effective_ttl <= 0:
        payload = builder_fn()
        raw_bytes = _fast_json_bytes(payload)
        gz_bytes = (
            gzip.compress(raw_bytes, compresslevel=_GZIP_LEVEL)
            if len(raw_bytes) >= _GZIP_MIN_SIZE
            else None
        )
        return _build_http_response(request, raw_bytes, gz_bytes, "BYPASS")

    full_key = (namespace, cache_key)
    waited_once = False
    while True:
        wait_event: Optional[threading.Event] = None
        own_event: Optional[threading.Event] = None
        build_gen = 0
        with _state_lock:
            now = time.monotonic()
            entry = _cache.get(full_key)
            if entry is not None:
                if entry.expires_at > now:
                    _cache.move_to_end(full_key)
                    return _build_http_response(request, entry.raw_bytes, entry.gz_bytes, "HIT")
                _cache.pop(full_key, None)
                global _total_bytes
                _total_bytes = max(0, _total_bytes - entry.size_bytes)

            existing_ev = _inflight.get(full_key)
            if existing_ev is not None and not waited_once:
                wait_event = existing_ev
            else:
                build_gen = _namespace_gen.get(namespace, 0)
                own_event = threading.Event()
                _inflight[full_key] = own_event

        if wait_event is not None:
            waited_once = True
            wait_event.wait(timeout=30.0)
            continue

        new_entry: Optional[_CacheEntry] = None
        try:
            payload = builder_fn()
            raw_bytes = _fast_json_bytes(payload)
            gz_bytes = (
                gzip.compress(raw_bytes, compresslevel=_GZIP_LEVEL)
                if len(raw_bytes) >= _GZIP_MIN_SIZE
                else None
            )
            size_bytes = len(raw_bytes) + (len(gz_bytes) if gz_bytes is not None else 0)
            new_entry = _CacheEntry(
                raw_bytes=raw_bytes,
                gz_bytes=gz_bytes,
                size_bytes=size_bytes,
                expires_at=time.monotonic() + effective_ttl,
            )
        finally:
            with _state_lock:
                if own_event is not None and _inflight.get(full_key) is own_event:
                    _inflight.pop(full_key, None)
                if (
                    new_entry is not None
                    and _namespace_gen.get(namespace, 0) == build_gen
                    and new_entry.size_bytes <= _MAX_BYTES
                ):
                    prev = _cache.pop(full_key, None)
                    if prev is not None:
                        _total_bytes = max(0, _total_bytes - prev.size_bytes)
                    _cache[full_key] = new_entry
                    _total_bytes += new_entry.size_bytes
                    _evict_if_needed_locked()
                if own_event is not None:
                    own_event.set()

        assert new_entry is not None
        return _build_http_response(request, new_entry.raw_bytes, new_entry.gz_bytes, "MISS")
