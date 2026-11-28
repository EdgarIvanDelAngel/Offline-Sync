# Aplicación 05 — Sincronización Offline-First

- **Propósito:** gestión de reportes de incidencias con operación local y sincronización. Documento: [`05_OFFLINE_SYNC.md`](../05_OFFLINE_SYNC.md); decisiones: [`TECHNOLOGY_DECISIONS.md`](../TECHNOLOGY_DECISIONS.md).
- **Tecnologías aprobadas:** Flutter, BLoC (`flutter_bloc`), `go_router`, SQLite y almacenamiento local; backend Supabase según arquitectura aprobada.
- **Estructura:** capas `domain`, `data`, `presentation`; separa persistencia local, cola de sincronización y transporte.
- **Paquetes compartidos:** evalúa `core_storage`, `core_connectivity`, `core_network` y otros de `../shared/flutter/packages/` cuando sean pertinentes; coordina cambios.
- **Seguridad:** protege datos locales y credenciales; respeta RLS. No ejecutes cambios remotos ni migraciones automáticas.
- **Validación:** `flutter pub get` si cambian dependencias; `dart format`, `flutter analyze` y `flutter test` en el proyecto Flutter existente.
- **Límites:** modifica esta aplicación únicamente. No cambies contratos ni esquema remoto sin autorización expresa.
