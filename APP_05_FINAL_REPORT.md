# Informe Final — Aplicación 05: Reportes de incidencias Offline-First (`Offline Sync`)

## Estado general: `IMPLEMENTADA Y PROBADA`

Tanto la aplicación móvil Flutter (`offline_sync_app`) como su backend local ejecutable en FastAPI + SQLite (`Offline Sync/backend`) fueron completados, integrados y verificados de extremo a extremo, incluyendo pruebas unitarias, pruebas HTTP/SQLite en `pytest` y una prueba E2E real del motor de sincronización Dart contra un proceso `uvicorn` activo en vivo.

## Matriz de estado por módulo

| Módulo | Clasificación | Detalle |
|---|---|---|
| Persistencia local SQLite (`incidents`, `sync_queue`, `sync_meta`) y fotos locales | `IMPLEMENTADA Y PROBADA` | Copia persistente en `incident_photos/`, recuperación de operaciones interrumpidas al iniciar y migración limpia. |
| Cola FIFO, backoff exponencial, clasificación 5xx/red vs 4xx e idempotencia | `IMPLEMENTADA Y PROBADA` | Validado en `SyncEngine` con `Idempotency-Key` en `POST`, `PUT` y `DELETE`. |
| Backend local FastAPI (`GET /health`, `POST`, `GET`, `PUT`, `DELETE`) | `IMPLEMENTADA Y PROBADA` | Persistencia SQLite en servidor, generación de `id_servidor`, deduplicación por `Idempotency-Key` e `id_local`, y guardado de fotografías base64. |
| Sincronización E2E Flutter (`Dio` + `OfflineStore`) ↔ FastAPI en vivo | `IMPLEMENTADA Y PROBADA` | Probado automáticamente contra `uvicorn` real en `127.0.0.1:8005` (`create` → `update` → `delete` + `last_synced_at`). |
| Captura física con cámara/GPS y cambio físico Wi-Fi/datos en teléfono | `IMPLEMENTADA, PENDIENTE DE HARDWARE` | Requiere instalación del APK en teléfono físico (`adb devices` vacío). |

## Funcionalidades implementadas

- **Operación 100% sin conexión:** creación, consulta, filtrado, detalle, edición y eliminación de reportes directamente sobre SQLite sin bloquear la interfaz.
- **Sincronización automática y manual:** detección de conectividad (`connectivity_plus`), envío secuencial FIFO, indicador visual de progreso (`procesados / total`), fecha de última sincronización exitosa y configuración dinámica de `API_BASE_URL` desde la app.
- **Resiliencia e idempotencia:** recuperación al arranque (`recoverInterruptedOperations()`), conservación de reintentos con backoff exponencial ante fallos `5xx` o pérdida de red, marcado de error permanente ante `4xx` no recuperables sin detener el resto de la cola, y reconciliación de `id_servidor`.

## Archivos clave

- `Offline Sync/backend/app.py` — API REST FastAPI + SQLite + almacenamiento `media/` e idempotencia completa.
- `Offline Sync/backend/test_app.py` — Suite `pytest` de creación idempotente, fotos base64, edición y borrado.
- `Offline Sync/offline_sync_app/lib/offline_domain.dart` — Entidades de dominio, estados de sincronización y cálculo de backoff.
- `Offline Sync/offline_sync_app/lib/offline_store.dart` — Almacén SQLite, cola FIFO, metadatos y copia persistente de fotografías.
- `Offline Sync/offline_sync_app/lib/sync_engine.dart` — Motor de sincronización HTTP con `Dio` e `Idempotency-Key`.
- `Offline Sync/offline_sync_app/lib/main.dart` — BLoC (`IncidentSyncBloc`), rutas `go_router` e interfaz completa.
- `Offline Sync/offline_sync_app/test/offline_domain_test.dart` — Pruebas de dominio, cola SQLite y sincronización E2E en vivo.

## Cómo ejecutar el backend y la aplicación

### 1. Backend FastAPI local

```powershell
cd "C:\Users\Rafa\Documents\Desarrollo Movil\Offline Sync\backend"
.\.venv\Scripts\uvicorn app:app --host 0.0.0.0 --port 8005
```

### 2. Aplicación Flutter

```powershell
cd "C:\Users\Rafa\Documents\Desarrollo Movil\Offline Sync\offline_sync_app"
flutter pub get
flutter run --dart-define=API_BASE_URL=http://10.0.2.2:8005
```

*(En teléfono físico conectado a la misma red Wi-Fi, ajustar la URL en el icono de servidor de la barra superior a `http://<IP_LOCAL_PC>:8005`).*

## Pruebas ejecutadas y resultados reales

- Backend `pytest -v`: **Exitoso** — `2/2 passed` (`EXIT_PYTEST: 0`).
- `flutter pub get`: **Exitoso** (`exit code 0`; se ajustó `geolocator: ^14.0.1` para compatibilidad exacta con `connectivity_plus: ^7.3.2`).
- `dart format lib test`: **Exitoso** (`exit code 0`).
- `flutter analyze`: **Exitoso** — `No issues found! (ran in 19.3s)` (`exit code 0`).
- `flutter test` (incluyendo prueba E2E con `LIVE_BACKEND_URL=http://127.0.0.1:8005`): **Exitoso** — `3/3` pruebas aprobadas (`exit code 0`).
- `flutter build apk --debug`: **Exitoso** (`exit code 0`).

## Artefacto APK Debug

- **Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\Offline Sync\offline_sync_app\build\app\outputs\flutter-apk\app-debug.apk`
- **Tamaño:** `234,406,610` bytes (~223.5 MB).

## Configuraciones externas requeridas y pruebas físicas pendientes

- No requiere servicios comerciales ni credenciales externas; el backend FastAPI incluido es autosuficiente.
- Pendiente únicamente validar en teléfono físico la captura de fotografía con cámara nativa, lectura de coordenadas GPS reales y conmutación modo avión → Wi-Fi frente al servidor local en LAN.

---

## Reparación prioritaria y estabilización de sincronización (2026-11-28)

### Causa raíz
1. **Error de compilación por cambio interrumpido (`sync_engine.dart:223`):** quedó una referencia indefinida a `includeRemovePhoto` al intentar indicar al servidor la eliminación de fotografías en actualizaciones (`PUT`). Adicionalmente, `Incident.copyWith(clearPhoto: true)` limpiaba `remotePhotoRef` antes de serializar el payload, por lo que `hadRemotePhoto` resultaba `false` cuando el usuario quitaba una foto existente.
2. **Condiciones de carrera en cola de sincronización (`offline_store.dart` / `main.dart`):**
   - `OfflineStore.save()` reutilizaba filas de `sync_queue` que ya estaban en estado `syncing`, arriesgando que `markSynced()` borrara cambios recién editados mientras una petición HTTP previa estaba en vuelo.
   - `OfflineStore.delete()` podía omitir el encolado de `delete` si una operación `create` seguía en vuelo (`syncing`).
   - `IncidentBloc._onSync` descartaba eventos `SynchronizeIncidents` llegados durante una sincronización activa sin reencolar una nueva pasada.
3. **Brechas en backend y plataforma:** faltaba el endpoint `GET /media/{filename}` y `CORSMiddleware` en `backend/app.py`, y faltaban `usesCleartextTraffic="true"` en Android, ajustes de memoria Gradle (`-Xmx3G`), permisos iOS y manejo de errores de `ImagePicker` / timeout de `Geolocator`.

### Solución aplicada
- **`Offline Sync/offline_sync_app/lib/sync_engine.dart`:** Se corrigió `_payload(..., isUpdate: true)` enviando `eliminar_foto: true` cuando una operación `update` no incluye `foto_path` (o tenía foto remota), y se añadió respaldo idempotente a `POST /api/v1/incidents` si un `PUT` devuelve `404`.
- **`Offline Sync/offline_sync_app/lib/offline_store.dart`:** Se aisló `estado='pending'` respecto a `estado='syncing'` en `save()` y `delete()` para no sobrescribir operaciones en vuelo; se evitó re-duplicar fotos ya persistidas en `incident_photos/`; y `markSynced()` actualiza `fotografia_remota` a `null` cuando el servidor confirma la eliminación.
- **`Offline Sync/offline_sync_app/lib/main.dart`:** Se añadió `_resyncQueued` en `IncidentBloc`, resolución multiplataforma para `defaultApiBaseUrl`, captura de excepciones en `ImagePicker`, validación `isLocationServiceEnabled()` + `timeLimit` de 10 s en `Geolocator`, `SafeArea(top: false)` y padding inferior `88` en la lista.
- **`Offline Sync/backend/app.py`:** Se expuso `GET /media/{filename}` con protección contra *path traversal*, se agregó `CORSMiddleware`, soporte de `eliminar_foto` en `PUT` y filtro por `method` en la consulta de idempotencia.
- **`Offline Sync/offline_sync_app/android/` e `ios/`:** Se configuraron `usesCleartextTraffic="true"`, `CAMERA`, `-Xmx3G`/`org.gradle.workers.max=2` y claves de privacidad/ATS en `Info.plist`.

### Archivos modificados
- `Offline Sync/offline_sync_app/lib/sync_engine.dart`
- `Offline Sync/offline_sync_app/lib/offline_store.dart`
- `Offline Sync/offline_sync_app/lib/main.dart`
- `Offline Sync/offline_sync_app/test/offline_domain_test.dart`
- `Offline Sync/offline_sync_app/android/app/src/main/AndroidManifest.xml`
- `Offline Sync/offline_sync_app/android/gradle.properties`
- `Offline Sync/offline_sync_app/ios/Runner/Info.plist`
- `Offline Sync/backend/app.py`
- `Offline Sync/backend/test_app.py`

### Pruebas ejecutadas y resultados reales
- **Backend FastAPI (`Offline Sync/backend/.venv/Scripts/python.exe -m pytest -v`):** **`2/2 passed`** (`test_create_get_idempotency_update_delete_and_persistence` con validación `GET /media/...` `200`/`404` y `eliminar_foto=True`, y `test_validation_and_error_handling`).
- **`dart format lib test`:** **`0` errores** (5 archivos revisados).
- **`flutter analyze`:** **`No issues found!`** (`75.1s`, código de salida `0`).
- **`flutter test`:** **`4/4` pruebas aprobadas** (incluyendo la nueva prueba de edición/eliminación de foto concurrente durante estado `syncing`).

### Pendientes
- Recompilar `app-debug.apk` (`arm64-v8a`) cuando se autorice la etapa de compilación de APKs (el APK del `2026-11-27` permanece desactualizado respecto a estos cambios).
- Validación física opcional en dispositivo Android real (cámara nativa, GPS exterior y conmutación de red frente al backend FastAPI en LAN).
