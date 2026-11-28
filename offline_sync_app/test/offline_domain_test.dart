import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_sync_app/offline_domain.dart';
import 'package:offline_sync_app/offline_store.dart';
import 'package:offline_sync_app/sync_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('report serialization preserves offline fields, serverId and state', () {
    final report = Incident(
      id: 'local-1',
      serverId: 'srv-99',
      title: 'Bache',
      description: 'Avenida',
      category: 'Infraestructura',
      createdAt: DateTime.utc(2026),
      status: SyncStatus.synced,
      latitude: 19.4,
      longitude: -99.1,
      remotePhotoRef: '/media/abc.jpg',
    );
    final restored = Incident.fromMap(report.toMap());
    expect(restored.id, report.id);
    expect(restored.serverId, 'srv-99');
    expect(restored.status, SyncStatus.synced);
    expect(restored.latitude, 19.4);
    expect(restored.remotePhotoRef, '/media/abc.jpg');
    expect(restored.createdAt.toUtc(), DateTime.utc(2026));
  });

  test('retry backoff grows and HTTP classification distinguishes permanent errors', () {
    expect(retryDelay(0), const Duration(seconds: 1));
    expect(retryDelay(4), const Duration(seconds: 16));
    expect(retryDelay(20), const Duration(seconds: 1024));
    expect(isRecoverableHttpStatus(503), isTrue);
    expect(isRecoverableHttpStatus(429), isTrue);
    expect(isRecoverableHttpStatus(422), isFalse);
    expect(isRecoverableHttpStatus(401), isFalse);
    expect(isRecoverableHttpStatus(null), isTrue);
  });

  test('SQLite OfflineStore + SyncEngine: cola FIFO, foto local, caida de servidor, error HTTP, reconexion, update y delete', () async {
    final tempDir = await Directory.systemTemp.createTemp('offline_sync_test_');
    addTearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final dbPath = '${tempDir.path}/incidents_test.sqlite';
    final photosDir = '${tempDir.path}/photos';
    final samplePhoto = File('${tempDir.path}/raw_capture.jpg')
      ..writeAsBytesSync([1, 2, 3, 4, 5]);

    final store = OfflineStore(
      databasePathOverride: dbPath,
      photosDirectoryOverride: photosDir,
    );

    final persistedPhoto = await store.persistPhotoFile(samplePhoto.path);
    expect(File(persistedPhoto).existsSync(), isTrue);

    // 1. Crear reporte estando sin servidor disponible
    final incident = Incident(
      id: 'inc-100',
      title: 'Fuga de agua',
      description: 'Tubería rota en esquina norte',
      category: 'Infraestructura',
      createdAt: DateTime.utc(2026, 11, 27, 12),
      status: SyncStatus.pending,
      latitude: 19.4326,
      longitude: -99.1332,
      photoPath: persistedPhoto,
    );
    await store.save(incident, operation: 'create');

    // Verificar que con servidor apagado la cola conserva la operacion pendiente
    final offlineEngine = SyncEngine(
      store,
      baseUrl: 'http://127.0.0.1:1',
      dio: Dio(BaseOptions(connectTimeout: const Duration(milliseconds: 250))),
      networkChecker: () async => true,
    );
    final offlineRes = await offlineEngine.sync(manual: true);
    expect(offlineRes.completed, 0);
    expect((await store.allQueueItems()).length, 1);
    expect((await store.list()).single.status, SyncStatus.pending);

    // Simular interrupcion dejando operacion en syncing y recuperandola al reiniciar
    final opId = (await store.allQueueItems()).single.operationId;
    await store.markSyncing(opId);
    await store.close();

    final reopenedStore = OfflineStore(
      databasePathOverride: dbPath,
      photosDirectoryOverride: photosDir,
    );
    await reopenedStore.recoverInterruptedOperations();
    expect((await reopenedStore.allQueueItems()).single.status, 'pending');

    // Levantar servidor HTTP local o usar LIVE_BACKEND_URL si se proporciono
    final liveUrl = Platform.environment['LIVE_BACKEND_URL'] ?? '';
    HttpServer? mockServer;
    var failNextPostWith503 = liveUrl.isEmpty;
    final remoteDb = <String, Map<String, Object?>>{};
    final seenIdempotencyKeys = <String>{};

    String targetBaseUrl = liveUrl;
    if (liveUrl.isEmpty) {
      mockServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      targetBaseUrl = 'http://127.0.0.1:${mockServer.port}';
      mockServer.listen((HttpRequest req) async {
        final path = req.uri.path;
        if (req.method == 'GET' && path == '/health') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'status': 'ok'}));
          await req.response.close();
          return;
        }
        final bodyText = await utf8.decoder.bind(req).join();
        final idemKey = req.headers.value('Idempotency-Key') ?? '';

        if (req.method == 'POST' && path == '/api/v1/incidents') {
          if (failNextPostWith503) {
            failNextPostWith503 = false;
            req.response
              ..statusCode = 503
              ..write('Service Unavailable');
            await req.response.close();
            return;
          }
          final body = jsonDecode(bodyText) as Map<String, Object?>;
          final idLocal = body['id_local']! as String;
          final alreadyProcessed = seenIdempotencyKeys.contains(idemKey);
          seenIdempotencyKeys.add(idemKey);
          final record = remoteDb.putIfAbsent(
            idLocal,
            () => {
              ...body,
              'id_servidor': 'srv-$idLocal',
              'foto_recibida': body['foto_base64'] != null,
              'fotografia_remota': '/media/$idLocal.jpg',
            },
          );
          req.response
            ..statusCode = alreadyProcessed ? 200 : 201
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(record));
          await req.response.close();
          return;
        }

        if (req.method == 'PUT' && path.startsWith('/api/v1/incidents/')) {
          final idLocal = path.split('/').last;
          final body = jsonDecode(bodyText) as Map<String, Object?>;
          remoteDb[idLocal] = {
            ...?remoteDb[idLocal],
            ...body,
            'id_servidor': 'srv-$idLocal',
          };
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(remoteDb[idLocal]));
          await req.response.close();
          return;
        }

        if (req.method == 'DELETE' && path.startsWith('/api/v1/incidents/')) {
          final idLocal = path.split('/').last;
          remoteDb.remove(idLocal);
          req.response.statusCode = 204;
          await req.response.close();
          return;
        }

        if (req.method == 'GET' && path == '/api/v1/incidents') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(remoteDb.values.toList()));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });
    }

    addTearDown(() async {
      await mockServer?.close(force: true);
      await reopenedStore.close();
    });

    final onlineEngine = SyncEngine(
      reopenedStore,
      baseUrl: targetBaseUrl,
      networkChecker: () async => true,
    );

    if (liveUrl.isEmpty) {
      // Simular fallo HTTP 503 recuperable: incrementa intentos pero mantiene en cola
      final failedAttempt = await onlineEngine.sync(manual: true);
      expect(failedAttempt.failed, 1);
      final queuedAfter503 = (await reopenedStore.allQueueItems()).single;
      expect(queuedAfter503.attempts, 1);
      expect(queuedAfter503.status, 'pending');
      expect((await reopenedStore.list()).single.status, SyncStatus.error);
    }

    // Sincronizacion exitosa al recuperarse el servidor
    final syncCreate = await onlineEngine.sync(manual: true);
    expect(syncCreate.completed, 1);
    expect(syncCreate.failed, 0);
    expect(await reopenedStore.allQueueItems(), isEmpty);

    final syncedIncident = (await reopenedStore.list()).single;
    expect(syncedIncident.status, SyncStatus.synced);
    expect(syncedIncident.serverId, isNotNull);
    expect(await reopenedStore.getLastSyncedAt(), isNotNull);

    // Editar reporte ya sincronizado -> encola 'update' y sincroniza
    final edited = syncedIncident.copyWith(
      title: 'Fuga de agua atendida',
      status: SyncStatus.pending,
    );
    await reopenedStore.save(edited, operation: 'update');
    expect(
      (await reopenedStore.allQueueItems()).single.operationType,
      'update',
    );

    final syncUpdate = await onlineEngine.sync(manual: true);
    expect(syncUpdate.completed, 1);
    expect((await reopenedStore.list()).single.title, 'Fuga de agua atendida');
    expect((await reopenedStore.list()).single.status, SyncStatus.synced);

    // Eliminar reporte previamente sincronizado -> encola 'delete' y propaga al servidor
    final toDelete = (await reopenedStore.list()).single;
    await reopenedStore.delete(toDelete);
    expect(await reopenedStore.list(), isEmpty);
    expect(
      (await reopenedStore.allQueueItems()).single.operationType,
      'delete',
    );

    final syncDelete = await onlineEngine.sync(manual: true);
    expect(syncDelete.completed, 1);
    expect(await reopenedStore.allQueueItems(), isEmpty);

    // Verificar en el servidor que la lista quedo vacia para este reporte
    final checkResp = await Dio().get<List<dynamic>>(
      '$targetBaseUrl/api/v1/incidents',
    );
    final remaining = (checkResp.data ?? []).cast<Map<String, dynamic>>().where(
      (item) => item['id_local'] == 'inc-100',
    );
    expect(remaining, isEmpty);
  });

  test('save during in-flight syncing queues a new update without overwriting active operation and sends eliminar_foto when cleared', () async {
    final tempDir = await Directory.systemTemp.createTemp('offline_race_test_');
    addTearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final store = OfflineStore(
      databasePathOverride: '${tempDir.path}/race.sqlite',
      photosDirectoryOverride: '${tempDir.path}/photos',
    );
    addTearDown(store.close);

    final photo = File('${tempDir.path}/pic.jpg')..writeAsBytesSync([7, 8, 9]);
    final persisted = await store.persistPhotoFile(photo.path);
    // Re-persistir ruta ya dentro de photos/ no debe duplicar el archivo.
    expect(await store.persistPhotoFile(persisted), equals(persisted));

    final initial = Incident(
      id: 'inc-race',
      title: 'Luminaria',
      description: 'Inicial',
      category: 'Infraestructura',
      createdAt: DateTime.utc(2026, 11, 28),
      status: SyncStatus.pending,
      photoPath: persisted,
    );
    await store.save(initial, operation: 'create');
    final firstOpId = (await store.allQueueItems()).single.operationId;
    await store.markSyncing(firstOpId);

    // Mientras la operacion inicial esta en vuelo (syncing), el usuario edita y quita la foto
    final editedWhileSyncing = initial.copyWith(
      description: 'Editado en vuelo',
      clearPhoto: true,
    );
    await store.save(editedWhileSyncing, operation: 'update');

    final queue = await store.allQueueItems();
    expect(queue, hasLength(2));
    expect(queue.first.operationId, equals(firstOpId));
    expect(queue.first.status, equals('syncing'));
    expect(queue.last.operationType, equals('update'));
    expect(queue.last.status, equals('pending'));

    // Cuando termina la primera operacion en vuelo, el reporte sigue pending por la 2da
    await store.markSynced(
      firstOpId,
      'inc-race',
      serverId: 'srv-race',
      remotePhotoRef: '/media/pic.jpg',
    );
    expect((await store.list()).single.status, SyncStatus.pending);

    // Al sincronizar la 2da operacion (update sin foto), envia eliminar_foto: true
    String? sentDeletePhotoFlag;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      if (req.uri.path == '/health') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write('{"status":"ok"}');
        await req.response.close();
        return;
      }
      final body = jsonDecode(
        await utf8.decoder.bind(req).join(),
      ) as Map<String, dynamic>;
      sentDeletePhotoFlag = body['eliminar_foto']?.toString();
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({'id_servidor': 'srv-race', 'fotografia_remota': null}),
        );
      await req.response.close();
    });

    final engine = SyncEngine(
      store,
      baseUrl: 'http://127.0.0.1:${server.port}',
      networkChecker: () async => true,
    );
    final res = await engine.sync(manual: true);
    expect(res.completed, 1);
    expect(sentDeletePhotoFlag, 'true');
    final finalIncident = (await store.list()).single;
    expect(finalIncident.status, SyncStatus.synced);
    expect(finalIncident.remotePhotoRef, isNull);
  });
}
