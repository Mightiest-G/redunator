"""Redunator Phase 3 — storage abstraction (Worker B).

One interface used by all user endpoints (reports, alerts, feedback,
settings) so the Postgres swap is a config change, not a rewrite.

Backends
--------
* SQLite (default, zero config): stdlib ``sqlite3`` only. Database
  file defaults to ``data/redunator.db`` under the project root;
  override with the ``REDUNATOR_DB_PATH`` env var (tests use this).
  Tables are created on first use.
* PostgreSQL/PostGIS (opt-in): set ``DATABASE_URL`` to a
  ``postgresql://`` / ``postgres://`` URL. Requires ``psycopg`` (v3)
  or ``psycopg2`` installed — neither is a dependency of the default
  install, and the local run works with zero config when the var is
  unset. PostGIS is not needed yet: locations are stored as plain
  lat/lon columns; a PostGIS migration (``GEOGRAPHY(Point, 4326)``
  + GiST index) is a schema change for a later phase, not a code
  change — the interface below stays the same.

Caching / Redis
---------------
No Redis dependency in this phase. The only cache in the backend is
the in-memory TTL cache already inside ``live_signals.py`` (15 min,
per-process). Swap-in point for Redis: replace the ``_CACHE`` dict
in ``live_signals.py`` with a Redis client and keep the same
``(fetched_epoch, LiveSignal)`` values serialised as JSON; nothing
in this module needs to change. See ``backend/README.md``.
"""

from __future__ import annotations

import json
import os
import sqlite3
import threading
from datetime import datetime, timezone
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_DB_PATH = PROJECT_ROOT / "data" / "redunator.db"

# Column definitions shared by both backends (TEXT timestamps, JSON
# stored as TEXT). Only the primary-key / upsert spelling differs.
_TABLES_SQLITE = {
    "user_reports": """
        CREATE TABLE IF NOT EXISTS user_reports (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            user_id TEXT NOT NULL DEFAULT 'anonymous',
            camera_id TEXT,
            latitude REAL,
            longitude REAL,
            reported_at TEXT,
            note TEXT,
            created_at TEXT NOT NULL
        )
    """,
    "user_alerts": """
        CREATE TABLE IF NOT EXISTS user_alerts (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            user_id TEXT NOT NULL DEFAULT 'anonymous',
            latitude REAL NOT NULL,
            longitude REAL NOT NULL,
            radius_m REAL NOT NULL DEFAULT 2000,
            threshold TEXT NOT NULL DEFAULT 'MEDIUM',
            threshold_value REAL,
            name TEXT,
            active INTEGER NOT NULL DEFAULT 1,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        )
    """,
    "user_feedback": """
        CREATE TABLE IF NOT EXISTS user_feedback (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            user_id TEXT NOT NULL DEFAULT 'anonymous',
            text TEXT NOT NULL,
            rating INTEGER,
            category TEXT,
            created_at TEXT NOT NULL
        )
    """,
    "user_settings": """
        CREATE TABLE IF NOT EXISTS user_settings (
            user_id TEXT PRIMARY KEY,
            settings_json TEXT NOT NULL DEFAULT '{}',
            updated_at TEXT NOT NULL
        )
    """,
    # Ticket feedback (2026-12-15): "I got a ticket" reports for
    # model calibration. PRIVACY: camera + date/time + type ONLY —
    # deliberately no user_id/device_id/IP/name/plate columns, so a
    # report can never be tied back to a person or device from this
    # table. occurred_hour (local hour as reported) and
    # occurred_at_utc are derived from occurred_at, same information
    # in calibration-friendly form.
    "ticket_feedback": """
        CREATE TABLE IF NOT EXISTS ticket_feedback (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            camera_id TEXT NOT NULL,
            ticket_type TEXT NOT NULL,
            occurred_at TEXT NOT NULL,
            occurred_at_utc TEXT NOT NULL,
            occurred_hour INTEGER NOT NULL,
            created_at TEXT NOT NULL
        )
    """,
    # User camera reports (2026-12-28): "camera is flashing / out /
    # new / removed". PRIVACY, stricter than ticket_feedback: camera
    # + report type + observed time ONLY, plus the moderation status
    # derived from the aggregate threshold. Deliberately NO
    # user_id/device_id/IP AND no created_at (submission time is not
    # needed for the aggregate and would only help correlate a
    # report with server logs). observed_hour / observed_at_utc are
    # derived from observed_at. Rows are only ever read back as
    # thresholded aggregates (see camera_reports_aggregate).
    "camera_reports": """
        CREATE TABLE IF NOT EXISTS camera_reports (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            camera_id TEXT NOT NULL,
            report_type TEXT NOT NULL,
            observed_at TEXT NOT NULL,
            observed_at_utc TEXT NOT NULL,
            observed_hour INTEGER NOT NULL,
            moderation_status TEXT NOT NULL DEFAULT 'pending'
        )
    """,
}

_TABLES_PG = {
    name: sql.replace("INTEGER PRIMARY KEY AUTOINCREMENT",
                      "SERIAL PRIMARY KEY")
    for name, sql in _TABLES_SQLITE.items()
}


def _utcnow_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


class StorageError(RuntimeError):
    """Raised when the configured storage backend cannot be used."""


class Store:
    """Single storage interface for the user endpoints.

    ``Store()`` picks SQLite by default, or PostgreSQL when
    ``DATABASE_URL`` is a postgres URL. ``Store(db_path=...)`` forces
    SQLite at that path (used by tests). One short-lived connection
    per operation: safe under FastAPI's threaded sync endpoints and
    under uvicorn workers without a pool.
    """

    def __init__(self, db_path: str | Path | None = None,
                 database_url: str | None = None):
        self.database_url = database_url if database_url is not None \
            else os.environ.get("DATABASE_URL", "")
        self.pg = self.database_url.startswith(
            ("postgresql://", "postgres://"))
        if self.pg:
            self.db_path: Path | None = None
            self._pg_module = None
            for mod_name in ("psycopg", "psycopg2"):
                try:
                    import importlib
                    self._pg_module = importlib.import_module(mod_name)
                    break
                except ImportError:
                    continue
            if self._pg_module is None:
                raise StorageError(
                    "DATABASE_URL requests PostgreSQL but neither "
                    "'psycopg' nor 'psycopg2' is installed. Install one "
                    "(pip install psycopg[binary]) or unset DATABASE_URL "
                    "to use the default SQLite store.")
        else:
            env_path = os.environ.get("REDUNATOR_DB_PATH", "")
            self.db_path = Path(db_path) if db_path is not None else (
                Path(env_path) if env_path else DEFAULT_DB_PATH)
        self._lock = threading.Lock()
        self._ph = "%s" if self.pg else "?"
        self._init_tables()

    # -- connection -------------------------------------------------
    def _connect(self):
        if self.pg:
            return self._pg_module.connect(self.database_url)
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        conn = sqlite3.connect(str(self.db_path))
        conn.row_factory = sqlite3.Row
        return conn

    def _init_tables(self):
        tables = _TABLES_PG if self.pg else _TABLES_SQLITE
        with self._lock:
            conn = self._connect()
            try:
                cur = conn.cursor()
                for sql in tables.values():
                    cur.execute(sql)
                conn.commit()
            finally:
                conn.close()

    def _fetchall_dicts(self, conn, sql, params=()):
        cur = conn.cursor()
        cur.execute(sql, params)
        cols = [d[0] for d in cur.description]
        return [dict(zip(cols, row)) for row in cur.fetchall()]

    def _fetchone_dict(self, conn, sql, params=()):
        rows = self._fetchall_dicts(conn, sql, params)
        return rows[0] if rows else None

    def _insert(self, conn, sql, params):
        """Execute an INSERT and return the new row id."""
        cur = conn.cursor()
        if self.pg:
            cur.execute(sql + " RETURNING id", params)
            return cur.fetchone()[0]
        cur.execute(sql, params)
        return cur.lastrowid

    # -- reports ----------------------------------------------------
    def create_report(self, *, user_id: str, camera_id=None,
                      latitude=None, longitude=None, reported_at=None,
                      note=None) -> dict:
        now = _utcnow_iso()
        ph = self._ph
        sql = (f"INSERT INTO user_reports (user_id, camera_id, latitude, "
               f"longitude, reported_at, note, created_at) VALUES "
               f"({ph}, {ph}, {ph}, {ph}, {ph}, {ph}, {ph})")
        with self._lock:
            conn = self._connect()
            try:
                rid = self._insert(conn, sql, (
                    user_id, camera_id, latitude, longitude,
                    reported_at, note, now))
                conn.commit()
                return self._fetchone_dict(
                    conn, "SELECT * FROM user_reports WHERE id = " + ph,
                    (rid,))
            finally:
                conn.close()

    def get_report(self, report_id: int) -> dict | None:
        with self._lock:
            conn = self._connect()
            try:
                return self._fetchone_dict(
                    conn, "SELECT * FROM user_reports WHERE id = " + self._ph,
                    (report_id,))
            finally:
                conn.close()

    def list_reports(self, user_id: str | None = None,
                     limit: int = 50) -> list[dict]:
        sql = "SELECT * FROM user_reports"
        params: tuple = ()
        if user_id is not None:
            sql += " WHERE user_id = " + self._ph
            params = (user_id,)
        sql += " ORDER BY id DESC LIMIT " + self._ph
        params = params + (limit,)
        with self._lock:
            conn = self._connect()
            try:
                return self._fetchall_dicts(conn, sql, params)
            finally:
                conn.close()

    # -- alerts -----------------------------------------------------
    def create_alert(self, *, user_id: str, latitude: float,
                     longitude: float, radius_m: float = 2000,
                     threshold: str = "MEDIUM", threshold_value=None,
                     name=None) -> dict:
        now = _utcnow_iso()
        ph = self._ph
        sql = (f"INSERT INTO user_alerts (user_id, latitude, longitude, "
               f"radius_m, threshold, threshold_value, name, active, "
               f"created_at, updated_at) VALUES ({ph}, {ph}, {ph}, {ph}, "
               f"{ph}, {ph}, {ph}, 1, {ph}, {ph})")
        with self._lock:
            conn = self._connect()
            try:
                aid = self._insert(conn, sql, (
                    user_id, latitude, longitude, radius_m, threshold,
                    threshold_value, name, now, now))
                conn.commit()
                return self._fetchone_dict(
                    conn, "SELECT * FROM user_alerts WHERE id = " + ph,
                    (aid,))
            finally:
                conn.close()

    def list_alerts(self, user_id: str, active_only: bool = True) -> list[dict]:
        sql = "SELECT * FROM user_alerts WHERE user_id = " + self._ph
        params: tuple = (user_id,)
        if active_only:
            sql += " AND active = 1"
        sql += " ORDER BY id DESC"
        with self._lock:
            conn = self._connect()
            try:
                rows = self._fetchall_dicts(conn, sql, params)
            finally:
                conn.close()
        for r in rows:
            r["active"] = bool(r["active"])
        return rows

    def deactivate_alert(self, alert_id: int, user_id: str) -> dict | None:
        now = _utcnow_iso()
        ph = self._ph
        with self._lock:
            conn = self._connect()
            try:
                cur = conn.cursor()
                cur.execute(
                    f"UPDATE user_alerts SET active = 0, updated_at = {ph} "
                    f"WHERE id = {ph} AND user_id = {ph}",
                    (now, alert_id, user_id))
                conn.commit()
                return self._fetchone_dict(
                    conn, "SELECT * FROM user_alerts WHERE id = " + ph,
                    (alert_id,))
            finally:
                conn.close()

    # -- feedback ---------------------------------------------------
    def create_feedback(self, *, user_id: str, text: str, rating=None,
                        category=None) -> dict:
        now = _utcnow_iso()
        ph = self._ph
        sql = (f"INSERT INTO user_feedback (user_id, text, rating, "
               f"category, created_at) VALUES ({ph}, {ph}, {ph}, {ph}, {ph})")
        with self._lock:
            conn = self._connect()
            try:
                fid = self._insert(conn, sql, (
                    user_id, text, rating, category, now))
                conn.commit()
                return self._fetchone_dict(
                    conn, "SELECT * FROM user_feedback WHERE id = " + ph,
                    (fid,))
            finally:
                conn.close()

    # -- ticket feedback ---------------------------------------------
    def create_ticket_feedback(self, *, camera_id: str,
                               ticket_type: str, occurred_at: str,
                               occurred_at_utc: str,
                               occurred_hour: int) -> tuple[dict, bool]:
        """Insert one ticket report, deduped on
        (camera_id, ticket_type, occurred minute in UTC).

        Returns (record, created). A repeat of the same ticket —
        double-tap, retry, two people reporting the same camera in
        the same minute — returns the existing record with
        created=False instead of double-counting calibration data.
        No identity of any kind is accepted or stored (see the
        table comment)."""
        ph = self._ph
        minute = occurred_at_utc[:16]  # YYYY-MM-DDTHH:MM
        with self._lock:
            conn = self._connect()
            try:
                existing = self._fetchone_dict(
                    conn,
                    "SELECT * FROM ticket_feedback WHERE camera_id = "
                    + ph + " AND ticket_type = " + ph
                    + " AND substr(occurred_at_utc, 1, 16) = " + ph
                    + " ORDER BY id LIMIT 1",
                    (camera_id, ticket_type, minute))
                if existing is not None:
                    return existing, False
                now = _utcnow_iso()
                fid = self._insert(
                    conn,
                    f"INSERT INTO ticket_feedback (camera_id, "
                    f"ticket_type, occurred_at, occurred_at_utc, "
                    f"occurred_hour, created_at) VALUES "
                    f"({ph}, {ph}, {ph}, {ph}, {ph}, {ph})",
                    (camera_id, ticket_type, occurred_at,
                     occurred_at_utc, occurred_hour, now))
                conn.commit()
                return self._fetchone_dict(
                    conn,
                    "SELECT * FROM ticket_feedback WHERE id = " + ph,
                    (fid,)), True
            finally:
                conn.close()

    def ticket_feedback_aggregate(self, *, camera_id=None,
                                  ticket_type=None, since_utc=None,
                                  until_utc=None) -> dict:
        """Calibration counts: total + by camera / local hour / type.

        Counts only — the table holds no personal data, so there is
        nothing more granular to leak. Filters are optional and
        combine (AND). since/until compare against occurred_at_utc
        (ISO-8601 UTC strings sort chronologically)."""
        ph = self._ph
        clauses, params = [], []
        if camera_id is not None:
            clauses.append("camera_id = " + ph)
            params.append(camera_id)
        if ticket_type is not None:
            clauses.append("ticket_type = " + ph)
            params.append(ticket_type)
        if since_utc is not None:
            clauses.append("occurred_at_utc >= " + ph)
            params.append(since_utc)
        if until_utc is not None:
            clauses.append("occurred_at_utc < " + ph)
            params.append(until_utc)
        where = (" WHERE " + " AND ".join(clauses)) if clauses else ""
        with self._lock:
            conn = self._connect()
            try:
                total = self._fetchone_dict(
                    conn,
                    "SELECT COUNT(*) AS n FROM ticket_feedback" + where,
                    tuple(params))["n"]
                by_camera = self._fetchall_dicts(
                    conn,
                    "SELECT camera_id, COUNT(*) AS count "
                    "FROM ticket_feedback" + where
                    + " GROUP BY camera_id ORDER BY count DESC, camera_id",
                    tuple(params))
                by_hour = self._fetchall_dicts(
                    conn,
                    "SELECT occurred_hour AS hour, COUNT(*) AS count "
                    "FROM ticket_feedback" + where
                    + " GROUP BY occurred_hour ORDER BY occurred_hour",
                    tuple(params))
                by_type = self._fetchall_dicts(
                    conn,
                    "SELECT ticket_type, COUNT(*) AS count "
                    "FROM ticket_feedback" + where
                    + " GROUP BY ticket_type ORDER BY count DESC, ticket_type",
                    tuple(params))
            finally:
                conn.close()
        return {"total": int(total), "by_camera": by_camera,
                "by_hour": by_hour, "by_type": by_type}

    # -- user camera reports (moderated aggregate only) ---------------
    def create_camera_report(self, *, camera_id: str, report_type: str,
                             observed_at: str, observed_at_utc: str,
                             observed_hour: int,
                             threshold: int = 3,
                             cell_since_utc: str | None = None
                             ) -> tuple[dict, bool]:
        """Insert one camera report, deduped on (camera, type,
        observed minute UTC); promote the cell to approved at
        ``threshold`` deduped reports.

        Returns (record, created). The record's moderation_status is
        'pending' below threshold and 'approved' once the
        camera+type cell reaches ``threshold`` deduped reports —
        moderation by corroboration threshold, since no identity is
        stored and there is no per-report human queue. "Distinct"
        here means distinct observed minutes after dedupe, NOT
        proven distinct people: with no identity/IP stored, three
        reports from one person in three minutes are
        indistinguishable from three people, and the API says so.
        The per-IP in-memory throttle in the router is the abuse
        speed bump. All rows in a promoted cell are updated so the
        stored status matches the published aggregate.
        """
        ph = self._ph
        minute = observed_at_utc[:16]  # YYYY-MM-DDTHH:MM
        with self._lock:
            conn = self._connect()
            try:
                existing = self._fetchone_dict(
                    conn,
                    "SELECT * FROM camera_reports WHERE camera_id = "
                    + ph + " AND report_type = " + ph
                    + " AND substr(observed_at_utc, 1, 16) = " + ph
                    + " ORDER BY id LIMIT 1",
                    (camera_id, report_type, minute))
                created = existing is None
                if created:
                    rid = self._insert(
                        conn,
                        f"INSERT INTO camera_reports (camera_id, "
                        f"report_type, observed_at, observed_at_utc, "
                        f"observed_hour, moderation_status) VALUES "
                        f"({ph}, {ph}, {ph}, {ph}, {ph}, 'pending')",
                        (camera_id, report_type, observed_at,
                         observed_at_utc, observed_hour))
                    conn.commit()
                else:
                    rid = existing["id"]
                cell_sql = ("SELECT COUNT(*) AS n FROM camera_reports "
                            "WHERE camera_id = " + ph
                            + " AND report_type = " + ph)
                cell_params = (camera_id, report_type)
                if cell_since_utc is not None:
                    cell_sql += " AND observed_at_utc >= " + ph
                    cell_params = cell_params + (cell_since_utc,)
                cell_count = self._fetchone_dict(
                    conn, cell_sql, cell_params)["n"]
                if int(cell_count) >= threshold:
                    cur = conn.cursor()
                    update_sql = ("UPDATE camera_reports SET "
                                  "moderation_status = 'approved' "
                                  "WHERE camera_id = " + ph
                                  + " AND report_type = " + ph)
                    if cell_since_utc is not None:
                        update_sql += " AND observed_at_utc >= " + ph
                    cur.execute(update_sql, cell_params)
                    conn.commit()
                record = self._fetchone_dict(
                    conn,
                    "SELECT * FROM camera_reports WHERE id = " + ph,
                    (rid,))
                record["cell_report_count"] = int(cell_count)
                return record, created
            finally:
                conn.close()

    def camera_reports_aggregate(self, *, camera_id=None,
                                 report_type=None, since_utc=None,
                                 until_utc=None, threshold: int = 3,
                                 limit: int = 100) -> dict:
        """Approved aggregate cells only (camera+type, count >=
        threshold within the window). Pending cells are suppressed
        entirely — not even their camera/type/count is returned —
        only how many cells were suppressed. No individual report
        is ever returned by this method."""
        ph = self._ph
        clauses, params = [], []
        if camera_id is not None:
            clauses.append("camera_id = " + ph)
            params.append(camera_id)
        if report_type is not None:
            clauses.append("report_type = " + ph)
            params.append(report_type)
        if since_utc is not None:
            clauses.append("observed_at_utc >= " + ph)
            params.append(since_utc)
        if until_utc is not None:
            clauses.append("observed_at_utc < " + ph)
            params.append(until_utc)
        where = (" WHERE " + " AND ".join(clauses)) if clauses else ""
        with self._lock:
            conn = self._connect()
            try:
                cells = self._fetchall_dicts(
                    conn,
                    "SELECT camera_id, report_type, COUNT(*) AS count, "
                    "MIN(observed_at_utc) AS first_observed_at_utc, "
                    "MAX(observed_at_utc) AS last_observed_at_utc "
                    "FROM camera_reports" + where
                    + " GROUP BY camera_id, report_type "
                    "ORDER BY count DESC, camera_id, report_type",
                    tuple(params))
            finally:
                conn.close()
        approved = [{**c, "count": int(c["count"]),
                     "moderation_status": "approved"}
                    for c in cells if int(c["count"]) >= threshold]
        return {
            "threshold": threshold,
            "approved": approved[:limit],
            "approved_cell_count": len(approved),
            "suppressed_pending_cells": len(cells) - len(approved),
        }

    # -- settings ---------------------------------------------------
    def get_settings(self, user_id: str) -> dict:
        with self._lock:
            conn = self._connect()
            try:
                row = self._fetchone_dict(
                    conn,
                    "SELECT settings_json FROM user_settings "
                    "WHERE user_id = " + self._ph, (user_id,))
            finally:
                conn.close()
        if not row:
            return {}
        try:
            return json.loads(row["settings_json"])
        except (ValueError, TypeError):
            return {}

    def set_settings(self, user_id: str, settings: dict) -> dict:
        """Upsert (merge over existing) and return the stored settings."""
        merged = self.get_settings(user_id)
        merged.update(settings or {})
        now = _utcnow_iso()
        ph = self._ph
        blob = json.dumps(merged)
        with self._lock:
            conn = self._connect()
            try:
                cur = conn.cursor()
                cur.execute(
                    f"INSERT INTO user_settings (user_id, settings_json, "
                    f"updated_at) VALUES ({ph}, {ph}, {ph}) "
                    f"ON CONFLICT(user_id) DO UPDATE SET "
                    f"settings_json = {ph}, updated_at = {ph}",
                    (user_id, blob, now, blob, now))
                conn.commit()
            finally:
                conn.close()
        return merged


_store: Store | None = None


def get_store() -> Store:
    """Process-wide default store (SQLite unless DATABASE_URL is set)."""
    global _store
    if _store is None:
        _store = Store()
    return _store
