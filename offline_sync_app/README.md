# App 05 — Reportes de Incidencias con Sincronización Offline-First

## 1. Levantar el Backend Local (FastAPI + SQLite)

```powershell
cd "C:\Users\Rafa\Documents\Desarrollo Movil\Offline Sync\backend"
.\.venv\Scripts\python.exe -m uvicorn app:app --host 0.0.0.0 --port 8005
```

- Healthcheck: `http://127.0.0.1:8005/health`
- Documentación interactiva OpenAPI: `http://127.0.0.1:8005/docs`

## 2. Ejecutar la Aplicación Flutter

- En emulador Android (`10.0.2.2` apunta automáticamente a `localhost` de Windows):
```powershell
cd "C:\Users\Rafa\Documents\Desarrollo Movil\Offline Sync\offline_sync_app"
flutter run --dart-define=API_BASE_URL=http://10.0.2.2:8005
```
- En teléfono físico (conectado a la misma red Wi-Fi), puedes pulsar el icono de servidor en la barra superior de la app y escribir `http://<IP_LOCAL_DE_TU_PC>:8005`.

## 3. Ejecutar Pruebas

- Backend:
```powershell
cd "C:\Users\Rafa\Documents\Desarrollo Movil\Offline Sync\backend"
.\.venv\Scripts\python.exe -m pytest -v
```
- Flutter + SQLite + Cola Offline:
```powershell
cd "C:\Users\Rafa\Documents\Desarrollo Movil\Offline Sync\offline_sync_app"
flutter test
```
