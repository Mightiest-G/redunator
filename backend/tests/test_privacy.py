"""Privacy policy hosting (added 2026-12-15): GET /privacy serves
docs/privacy.html, stays reachable with auth enforcement on, and
the HTML/Markdown copies carry the same key facts."""

from __future__ import annotations

from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parents[2]


def test_privacy_page_serves_html(client):
    r = client.get("/privacy")
    assert r.status_code == 200
    assert "text/html" in r.headers["content-type"]
    assert "Redunator Privacy Policy" in r.text


def test_privacy_page_open_under_enforcement(client, monkeypatch):
    monkeypatch.setenv("REDUNATOR_AUTH_ENFORCEMENT", "1")
    assert client.get("/privacy").status_code == 200


def test_privacy_copies_agree_on_key_facts():
    md = (PROJECT_ROOT / "docs" / "privacy-policy.md").read_text()
    html = (PROJECT_ROOT / "docs" / "privacy.html").read_text()
    # Effective date + camera-status reports: 2026-12-28. (The old
    # "December 15, 2026" / "CONTACT EMAIL" phrases went stale when
    # the policy moved to in-app feedback + GitHub issues contact
    # with no published email, 2026-12-18.)
    for phrase in ("no user accounts", "no analytics",
                   "I got a ticket", "never sold",
                   "December 28, 2026", "Camera-status reports",
                   "at least three reports"):
        assert phrase.lower() in md.lower(), phrase
        assert phrase.lower() in html.lower(), phrase
