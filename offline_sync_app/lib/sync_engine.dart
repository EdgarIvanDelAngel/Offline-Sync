import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';

import 'offline_domain.dart';
import 'offline_store.dart';

class SyncSummary {
  const SyncSummary(
    this.completed,
    this.failed,
    this.message, {
    this.serverReachable = false,
  });

  final int completed;
  final int failed;
  final String message;
  final bool serverReachable;
}

class SyncEngine {
  SyncEngine(
    this.store, {
    required this.baseUrl,
    Dio? dio,
    this.connectivity,
    this.networkChecker,
  }) : _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 4),
               receiveTimeout: const Duration(seconds: 12),
             ),
           );

  final OfflineStore store;
  final String baseUrl;
  final Dio _dio;
  final Connectivity? connectivity;
  final Future<bool> Function()? networkChecker;
  bool _running = false;

  Future<bool> _hasNetwork() async {
    if (networkChecker != null) {
      return networkChecker!();
    }
    final conn = connectivity ?? Connectivity();
    final network = await conn.checkConnectivity();
    return network.any((item) => item != ConnectivityResult.none);
  }

  Future<SyncSummary> sync({
    bool manual = false,
    void Function(int processed, int total)? onProgress,
  }) async {
    if (_running) {
      return const SyncSummary(0, 0, 'Ya hay una sincronización en curso.');
    }
    _running = true;
    try {
      if (baseUrl.trim().isEmpty) {
        return const SyncSummary(
          0,
          0,
          'Configura la URL del servidor antes de sincronizar.',
        );
      }
      if (!await _hasNetwork()) {
        return const SyncSummary(
          0,
          0,
          'Sin conexión de red; los reportes siguen guardados localmente.',
        );
      }

      // Comprobacion real de disponibilidad del servidor (/health)
      final health = await _dio.get<Map<String, dynamic>>('$_base/health');
      if (health.statusCode != 200 || health.data?['status'] != 'ok') {
        return const SyncSummary(
          0,
          0,
          'El servidor no confirmó disponibilidad en /health.',
        );
      }

      // En sincronizacion manual se procesan tambien reintentos pendientes en espera
      final queue = await store.queue(ignoreSchedule: manual);
      if (queue.isEmpty) {
        return const SyncSummary(
          0,
          0,
          'Servidor disponible. No hay operaciones pendientes.',
          serverReachable: true,
        );
      }

      int completed = 0, failed = 0;
      final total = queue.length;
      onProgress?.call(0, total);

      for (final entry in queue) {
        final operationId = entry['id_operacion']! as String;
        final incidentId = entry['id_reporte']! as String;
        try {
          await store.markSyncing(operationId);
          final operation = entry['tipo_operacion']! as String;
          final headers = {'Idempotency-Key': operationId};
          final response = switch (operation) {
            'create' => await _dio.post<dynamic>(
              '$_base/api/v1/incidents',
              data: await _payload(entry['payload']! as String),
              options: Options(headers: headers),
            ),
            'update' => await _sendUpdateWithRecreateFallback(
              incidentId: incidentId,
              rawPayload: entry['payload']! as String,
              headers: headers,
            ),
            'delete' => await _dio.delete<dynamic>(
              '$_base/api/v1/incidents/$incidentId',
              options: Options(headers: headers),
            ),
            _ => throw StateError('Operación de sincronización desconocida.'),
          };

          if (response.statusCode == 200 ||
              response.statusCode == 201 ||
              response.statusCode == 204) {
            final data = response.data is Map
                ? Map<String, Object?>.from(response.data as Map)
                : const <String, Object?>{};
            await store.markSynced(
              operationId,
              incidentId,
              serverId: data['id_servidor'] as String?,
              remotePhotoRef: data['fotografia_remota'] as String?,
            );
            completed++;
          } else {
            await store.markError(
              operationId,
              incidentId,
              'El servidor devolvió HTTP ${response.statusCode}.',
              permanent: !isRecoverableHttpStatus(response.statusCode),
            );
            failed++;
          }
        } on DioException catch (error) {
          final code = error.response?.statusCode;
          final permanent = !isRecoverableHttpStatus(code);
          final kindLabel = permanent ? 'Error permanente' : 'Error temporal';
          await store.markError(
            operationId,
            incidentId,
            '$kindLabel (HTTP ${code ?? 'sin respuesta'}).',
            permanent: permanent,
          );
          failed++;
        } catch (error) {
          await store.markError(
            operationId,
            incidentId,
            'Error permanente al preparar el reporte local: $error',
            permanent: true,
          );
          failed++;
        }
        onProgress?.call(completed + failed, total);
      }

      if (completed > 0 && failed == 0) {
        await store.setLastSyncedAt(DateTime.now().toUtc());
      } else if (completed > 0) {
        await store.setLastSyncedAt(DateTime.now().toUtc());
      }

      return SyncSummary(
        completed,
        failed,
        'Sincronización finalizada: $completed confirmados, $failed con error.',
        serverReachable: true,
      );
    } on DioException {
      return const SyncSummary(
        0,
        0,
        'El servidor no respondió al healthcheck; se conservan los datos locales.',
      );
    } catch (_) {
      return const SyncSummary(
        0,
        0,
        'No se pudo completar la sincronización. Los datos locales se conservaron.',
      );
    } finally {
      _running = false;
    }
  }

  String get _base => baseUrl.trim().endsWith('/')
      ? baseUrl.trim().substring(0, baseUrl.trim().length - 1)
      : baseUrl.trim();

  Future<Response<dynamic>> _sendUpdateWithRecreateFallback({
    required String incidentId,
    required String rawPayload,
    required Map<String, String> headers,
  }) async {
    final data = await _payload(rawPayload, isUpdate: true);
    try {
      return await _dio.put<dynamic>(
        '$_base/api/v1/incidents/$incidentId',
        data: data,
        options: Options(headers: headers),
      );
    } on DioException catch (err) {
      if (err.response?.statusCode == 404) {
        return _dio.post<dynamic>(
          '$_base/api/v1/incidents',
          data: data,
          options: Options(headers: headers),
        );
      }
      rethrow;
    }
  }

  Future<Map<String, Object?>> _payload(
    String raw, {
    bool isUpdate = false,
  }) async {
    final payload = Map<String, Object?>.from(jsonDecode(raw) as Map);
    final photoPath = payload.remove('foto_path') as String?;
    payload.remove('id_servidor');
    final hadRemotePhoto =
        (payload.remove('fotografia_remota') as String?)?.isNotEmpty ?? false;
    payload.remove('fecha_actualizacion');
    payload.remove('estado_sincronizacion');
    payload.remove('ultimo_error');
    if (photoPath != null && photoPath.isNotEmpty) {
      final photo = File(photoPath);
      if (!await photo.exists()) {
        throw FileSystemException('La fotografía local no existe.', photoPath);
      }
      payload['foto_base64'] = base64Encode(await photo.readAsBytes());
    } else if (isUpdate || hadRemotePhoto) {
      // Sin foto local durante actualización: solicita eliminar foto previa en servidor.
      payload['eliminar_foto'] = true;
    }
    return payload;
  }
}
