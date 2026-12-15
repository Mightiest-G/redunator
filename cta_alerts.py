"""CTA service alerts as audit-only context.

Keyless endpoint (verified live 2026-12-15):
https://www.transitchicago.com/api/1.0/alerts.aspx?outputType=JSON
No new key required (CTA bus key exists for BusTime; alerts are
public). Cached 15 min; failure returns [] — context only, never
changes serving math.
"""
from __future__ import annotations

import json
import time
import urllib.request

URL = ("https://www.transitchicago.com/api/1.0/alerts.aspx"
       "?outputType=JSON")
USER_AGENT = "redunator-cta-alerts/1.0 (+github.com/Mightiest-G/redunator)"
_cache: dict = {"at": 0.0, "alerts": []}
TTL_S = 900


def parse_alerts(payload: dict) -> list[dict]:
    alerts = ((payload or {}).get("CTAAlerts") or {}).get("Alert") or []
    if isinstance(alerts, dict):
        alerts = [alerts]
    out = []
    for a in alerts:
        routes = []
        svc = a.get("ImpactedService") or {}
        services = svc.get("Service") or []
        if isinstance(services, dict):
            services = [services]
        for s in services:
            rid = s.get("ServiceId")
            if rid:
                routes.append(str(rid))
        out.append({
            "id": str(a.get("AlertId") or ""),
            "headline": a.get("Headline") or "",
            "routes": routes,
            "severity": a.get("SeverityScore"),
            "start": a.get("EventStart"),
            "end": a.get("EventEnd"),
        })
    return out


def fetch_alerts(now: float | None = None) -> list[dict]:
    now = time.time() if now is None else now
    if now - _cache["at"] < TTL_S and _cache["alerts"]:
        return _cache["alerts"]
    try:
        req = urllib.request.Request(URL, headers={
            "User-Agent": USER_AGENT, "Accept": "application/json"})
        with urllib.request.urlopen(req, timeout=15) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
        _cache["alerts"] = parse_alerts(payload)
        _cache["at"] = now
    except Exception:
        return _cache["alerts"]  # stale-or-empty, never raise
    return _cache["alerts"]


def alerts_summary(limit: int = 5) -> dict:
    alerts = fetch_alerts()
    return {"active_count": len(alerts),
            "sample": alerts[:limit],
            "note": "audit-only context; not applied to risk"}
