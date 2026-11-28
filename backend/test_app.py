import base64
from fastapi.testclient import TestClient

import app as api


def test_create_get_idempotency_update_delete_and_persistence(tmp_path, monkeypatch):
    monkeypatch.setattr(api, "DATABASE_PATH", tmp_path / "incidents.sqlite3")
    client = TestClient(api.app)
    payload = {
        "id_local": "report-1",
        "titulo": "Bache",
        "descripcion": "En la avenida principal",
        "categoria": "Infraestructura",
        "fecha_registro": "2026-11-27T12:00:00Z",
        "latitud": 19.4,
        "longitud": -99.1,
        "foto_base64": "YWJj",
    }

    first = client.post(
        "/api/v1/incidents", json=payload, headers={"Idempotency-Key": "op-1"}
    )
    retry = client.post(
        "/api/v1/incidents", json=payload, headers={"Idempotency-Key": "op-1"}
    )
    assert first.status_code == 201
    assert retry.status_code == 200
    created_data = first.json()
    assert created_data["id_servidor"]
    assert created_data["foto_recibida"] is True
    assert created_data["fotografia_remota"] is not None
    assert list((tmp_path / "media").glob("*.jpg"))
    assert client.get(created_data["fotografia_remota"]).status_code == 200
    assert client.get("/media/../app.py").status_code == 404

    # Actualizacion idempotente
    payload["titulo"] = "Bache reparado"
    updated = client.put(
        "/api/v1/incidents/report-1",
        json=payload,
        headers={"Idempotency-Key": "op-update-1"},
    )
    updated_retry = client.put(
        "/api/v1/incidents/report-1",
        json=payload,
        headers={"Idempotency-Key": "op-update-1"},
    )
    assert updated.status_code == 200
    assert updated_retry.status_code == 200
    assert updated.json()["titulo"] == "Bache reparado"

    # Eliminacion explicita de fotografia previa en PUT
    payload_no_photo = {**payload, "foto_base64": None, "eliminar_foto": True}
    removed_photo = client.put(
        "/api/v1/incidents/report-1",
        json=payload_no_photo,
        headers={"Idempotency-Key": "op-update-del-photo"},
    )
    assert removed_photo.status_code == 200
    assert removed_photo.json()["foto_recibida"] is False
    assert removed_photo.json()["fotografia_remota"] is None
    assert client.get(created_data["fotografia_remota"]).status_code == 404
    assert client.get("/health").json()["status"] == "ok"

    # Eliminacion idempotente
    assert (
        client.delete(
            "/api/v1/incidents/report-1", headers={"Idempotency-Key": "op-del-1"}
        ).status_code
        == 204
    )
    assert (
        client.delete(
            "/api/v1/incidents/report-1", headers={"Idempotency-Key": "op-del-1"}
        ).status_code
        == 204
    )
    assert client.get("/api/v1/incidents").json() == []
    assert client.get("/api/v1/incidents/report-1").status_code == 404


def test_validation_and_error_handling(tmp_path, monkeypatch):
    monkeypatch.setattr(api, "DATABASE_PATH", tmp_path / "incidents.sqlite3")
    client = TestClient(api.app)
    invalid = client.post("/api/v1/incidents", json={"id_local": "x"})
    bad_base64 = client.post(
        "/api/v1/incidents",
        json={
            "id_local": "bad-img",
            "titulo": "Foto corrupta",
            "descripcion": "Desc",
            "categoria": "Otro",
            "fecha_registro": "2026-11-27T12:00:00Z",
            "foto_base64": "%%%invalido%%%",
        },
    )
    missing = client.put(
        "/api/v1/incidents/missing",
        json={
            "id_local": "missing",
            "titulo": "x",
            "descripcion": "x",
            "categoria": "x",
            "fecha_registro": "2026-11-27T12:00:00Z",
        },
    )
    assert invalid.status_code == 422
    assert bad_base64.status_code == 422
    assert missing.status_code == 404
    _ = base64.b64encode(b"test").decode("ascii")
