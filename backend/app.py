"""SQLite-backed FastAPI server for App 05 — Offline Sync."""

from __future__ import annotations

import base64
import hashlib
import json
import os
import sqlite3
import uuid
from contextlib import asynccontextmanager, contextmanager
from datetime import datetime, timezone
from pathlib import Path
from typing import AsyncIterator, Iterator

from fastapi import FastAPI, Header, HTTPException, Response
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field


DATABASE_PATH = Path(os.environ.get("OFFLINE_SYNC_DB", "./offline_sync.sqlite3"))


class Incident(BaseModel):
    id_local: str = Field(min_length=1, max_length=80)
    titulo: str = Field(min_length=1, max_length=200)
    descripcion: str = Field(min_length=1, max_length=4000)
    categoria: str = Field(min_length=1, max_length=100)
    fecha_registro: datetime
    latitud: float | None = Field(default=None, ge=-90, le=90)
    longitud: float | None = Field(default=None, ge=-180, le=180)
    foto_base64: str | None = None
    eliminar_foto: bool = False


@contextmanager
def connection() -> Iterator[sqlite3.Connection]:
    DATABASE_PATH.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(DATABASE_PATH, timeout=10)
    db.row_factory = sqlite3.Row
    try:
        db.execute("PRAGMA foreign_keys = ON")
        yield db
        db.commit()
    except Exception:
        db.rollback()
        raise
    finally:
        db.close()


def initialize() -> None:
    with connection() as db:
        db.execute(
            """CREATE TABLE IF NOT EXISTS incidents (
                id_local TEXT PRIMARY KEY,
                id_servidor TEXT NOT NULL UNIQUE,
                titulo TEXT NOT NULL,
                descripcion TEXT NOT NULL,
                categoria TEXT NOT NULL,
                fecha_registro TEXT NOT NULL,
                latitud REAL,
                longitud REAL,
                foto_path TEXT,
                updated_at TEXT NOT NULL
            )"""
        )
        columns = {
            row["name"]
            for row in db.execute("PRAGMA table_info(incidents)").fetchall()
        }
        if "id_servidor" not in columns:
            db.execute(
                "ALTER TABLE incidents ADD COLUMN id_servidor TEXT NOT NULL DEFAULT ''"
            )
            db.execute(
                "UPDATE incidents SET id_servidor = id_local WHERE id_servidor = ''"
            )
        db.execute(
            """CREATE TABLE IF NOT EXISTS idempotency (
                key TEXT PRIMARY KEY,
                method TEXT NOT NULL DEFAULT 'POST',
                status_code INTEGER NOT NULL DEFAULT 200,
                response_json TEXT NOT NULL,
                created_at TEXT NOT NULL
            )"""
        )
        idem_cols = {
            row["name"]
            for row in db.execute("PRAGMA table_info(idempotency)").fetchall()
        }
        if "method" not in idem_cols:
            db.execute(
                "ALTER TABLE idempotency ADD COLUMN method TEXT NOT NULL DEFAULT 'POST'"
            )
        if "status_code" not in idem_cols:
            db.execute(
                "ALTER TABLE idempotency ADD COLUMN status_code INTEGER NOT NULL DEFAULT 200"
            )


@asynccontextmanager
async def lifespan(_: FastAPI) -> AsyncIterator[None]:
    initialize()
    yield


app = FastAPI(title="Offline Sync API", version="1.2.0", lifespan=lifespan)
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)


@app.get("/media/{filename}")
def get_media(filename: str) -> FileResponse:
    """Sirve fotografías confirmadas; rechaza nombres con rutas (path traversal)."""
    if filename != Path(filename).name or not filename.endswith(".jpg"):
        raise HTTPException(status_code=404, detail="Archivo no encontrado.")
    target = DATABASE_PATH.parent / "media" / filename
    if not target.is_file():
        raise HTTPException(status_code=404, detail="Archivo no encontrado.")
    return FileResponse(target, media_type="image/jpeg")


@app.get("/health")
def health() -> dict[str, str]:
    initialize()
    with connection() as db:
        db.execute("SELECT 1").fetchone()
    return {
        "status": "ok",
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
    }


def as_dict(row: sqlite3.Row) -> dict[str, object]:
    result = dict(row)
    foto_path = result.pop("foto_path", None)
    result["foto_recibida"] = foto_path is not None
    result["fotografia_remota"] = (
        f"/media/{Path(str(foto_path)).name}" if foto_path else None
    )
    return result


def save_photo(incident_id: str, encoded: str | None) -> str | None:
    if encoded is None:
        return None
    try:
        raw = base64.b64decode(encoded, validate=True)
    except (ValueError, TypeError) as exc:
        raise HTTPException(
            status_code=422, detail="La fotografía no es base64 válido."
        ) from exc
    if len(raw) > 8 * 1024 * 1024:
        raise HTTPException(
            status_code=413, detail="La fotografía supera el límite de 8 MiB."
        )
    photo_dir = DATABASE_PATH.parent / "media"
    photo_dir.mkdir(parents=True, exist_ok=True)
    filename = hashlib.sha256(incident_id.encode("utf-8")).hexdigest() + ".jpg"
    path = photo_dir / filename
    path.write_bytes(raw)
    return str(path)


def delete_photo_file(photo_path: str | None) -> None:
    if not photo_path:
        return
    try:
        target = Path(photo_path)
        if target.exists():
            target.unlink()
    except OSError:
        pass


@app.post("/api/v1/incidents", status_code=201)
def create_incident(
    item: Incident,
    response: Response,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
) -> dict[str, object]:
    initialize()
    with connection() as db:
        if idempotency_key:
            prior = db.execute(
                "SELECT response_json FROM idempotency WHERE key = ? AND method = 'POST'",
                (idempotency_key,),
            ).fetchone()
            if prior:
                response.status_code = 200
                return json.loads(prior["response_json"])

        existing = db.execute(
            "SELECT * FROM incidents WHERE id_local = ?",
            (item.id_local,),
        ).fetchone()
        if existing:
            # Idempotente por id_local ante perdida de respuesta previa
            result = as_dict(existing)
            if idempotency_key:
                db.execute(
                    "INSERT OR IGNORE INTO idempotency(key,method,status_code,response_json,created_at) VALUES (?,?,?,?,?)",
                    (
                        idempotency_key,
                        "POST",
                        200,
                        json.dumps(result),
                        datetime.now(timezone.utc).isoformat(),
                    ),
                )
            response.status_code = 200
            return result

        payload = item.model_dump(mode="json")
        encoded_photo = payload.pop("foto_base64", None)
        photo_path = save_photo(item.id_local, encoded_photo)
        now_iso = datetime.now(timezone.utc).isoformat()
        payload["id_servidor"] = str(uuid.uuid4())
        payload["fecha_registro"] = (
            item.fecha_registro.astimezone(timezone.utc).isoformat()
        )
        payload["updated_at"] = now_iso
        payload["foto_path"] = photo_path

        db.execute(
            """INSERT INTO incidents
               (id_local,id_servidor,titulo,descripcion,categoria,fecha_registro,latitud,longitud,foto_path,updated_at)
               VALUES (:id_local,:id_servidor,:titulo,:descripcion,:categoria,:fecha_registro,:latitud,:longitud,:foto_path,:updated_at)""",
            payload,
        )
        result = as_dict(
            db.execute(
                "SELECT * FROM incidents WHERE id_local = ?", (item.id_local,)
            ).fetchone()
        )
        if idempotency_key:
            db.execute(
                "INSERT INTO idempotency(key,method,status_code,response_json,created_at) VALUES (?,?,?,?,?)",
                (idempotency_key, "POST", 201, json.dumps(result), now_iso),
            )
        return result


@app.get("/api/v1/incidents")
def list_incidents() -> list[dict[str, object]]:
    initialize()
    with connection() as db:
        return [
            as_dict(row)
            for row in db.execute(
                "SELECT * FROM incidents ORDER BY fecha_registro DESC"
            )
        ]


@app.get("/api/v1/incidents/{incident_id}")
def get_incident(incident_id: str) -> dict[str, object]:
    initialize()
    with connection() as db:
        row = db.execute(
            "SELECT * FROM incidents WHERE id_local = ? OR id_servidor = ?",
            (incident_id, incident_id),
        ).fetchone()
        if row is None:
            raise HTTPException(status_code=404, detail="Reporte no encontrado.")
        return as_dict(row)


@app.put("/api/v1/incidents/{incident_id}")
def update_incident(
    incident_id: str,
    item: Incident,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
) -> dict[str, object]:
    initialize()
    if item.id_local != incident_id:
        raise HTTPException(
            status_code=422,
            detail="El ID de URL y el del reporte deben coincidir.",
        )
    with connection() as db:
        if idempotency_key:
            prior = db.execute(
                "SELECT response_json FROM idempotency WHERE key = ? AND method = 'PUT'",
                (idempotency_key,),
            ).fetchone()
            if prior:
                return json.loads(prior["response_json"])

        existing = db.execute(
            "SELECT * FROM incidents WHERE id_local = ?",
            (incident_id,),
        ).fetchone()
        if existing is None:
            raise HTTPException(status_code=404, detail="Reporte no encontrado.")

        photo_path = save_photo(incident_id, item.foto_base64)
        now_iso = datetime.now(timezone.utc).isoformat()
        if item.eliminar_foto and photo_path is None:
            delete_photo_file(existing["foto_path"])
            keep_clause = "foto_path=NULL"
        else:
            keep_clause = "foto_path=COALESCE(?, foto_path)"
        params = [
            item.titulo,
            item.descripcion,
            item.categoria,
            item.fecha_registro.astimezone(timezone.utc).isoformat(),
            item.latitud,
            item.longitud,
        ]
        if not (item.eliminar_foto and photo_path is None):
            params.append(photo_path)
        params.extend([now_iso, incident_id])
        db.execute(
            f"""UPDATE incidents
               SET titulo=?, descripcion=?, categoria=?, fecha_registro=?,
                   latitud=?, longitud=?, {keep_clause}, updated_at=?
               WHERE id_local=?""",
            params,
        )
        updated_dict = as_dict(
            db.execute(
                "SELECT * FROM incidents WHERE id_local = ?", (incident_id,)
            ).fetchone()
        )
        if idempotency_key:
            db.execute(
                "INSERT INTO idempotency(key,method,status_code,response_json,created_at) VALUES (?,?,?,?,?)",
                (idempotency_key, "PUT", 200, json.dumps(updated_dict), now_iso),
            )
        return updated_dict


@app.delete("/api/v1/incidents/{incident_id}", status_code=204)
def delete_incident(
    incident_id: str,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
) -> Response:
    initialize()
    with connection() as db:
        if idempotency_key:
            prior = db.execute(
                "SELECT 1 FROM idempotency WHERE key = ?", (idempotency_key,)
            ).fetchone()
            if prior:
                return Response(status_code=204)
        existing = db.execute(
            "SELECT foto_path FROM incidents WHERE id_local = ?",
            (incident_id,),
        ).fetchone()
        if existing:
            delete_photo_file(existing["foto_path"])
        db.execute("DELETE FROM incidents WHERE id_local = ?", (incident_id,))
        if idempotency_key:
            db.execute(
                "INSERT INTO idempotency(key,method,status_code,response_json,created_at) VALUES (?,?,?,?,?)",
                (
                    idempotency_key,
                    "DELETE",
                    204,
                    "{}",
                    datetime.now(timezone.utc).isoformat(),
                ),
            )
        return Response(status_code=204)
