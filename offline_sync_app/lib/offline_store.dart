import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'offline_domain.dart';

class OfflineStore {
  OfflineStore({this.databasePathOverride, this.photosDirectoryOverride});

  final String? databasePathOverride;
  final String? photosDirectoryOverride;
  Database? _database;

  Future<Database> get db async {
    if (_database != null) return _database!;
    final dbPath =
        databasePathOverride ??
        p.join(
          (await getApplicationDocumentsDirectory()).path,
          'incidents.sqlite',
        );
    _database = await openDatabase(
      dbPath,
      version: 3,
      onCreate: (database, _) async {
        await database.execute(
          'CREATE TABLE incidents('
          'id_local TEXT PRIMARY KEY,'
          'id_servidor TEXT,'
          'titulo TEXT NOT NULL,'
          'descripcion TEXT NOT NULL,'
          'categoria TEXT NOT NULL,'
          'fecha_registro TEXT NOT NULL,'
          'fecha_actualizacion TEXT,'
          'estado_sincronizacion TEXT NOT NULL,'
          'latitud REAL,'
          'longitud REAL,'
          'ultimo_error TEXT,'
          'foto_path TEXT,'
          'fotografia_remota TEXT)',
        );
        await database.execute(
          'CREATE TABLE sync_queue('
          'id_operacion TEXT PRIMARY KEY,'
          'id_reporte TEXT NOT NULL,'
          'tipo_operacion TEXT NOT NULL,'
          'payload TEXT NOT NULL,'
          'numero_intentos INTEGER NOT NULL DEFAULT 0,'
          'estado TEXT NOT NULL DEFAULT \'pending\','
          'ultimo_error TEXT,'
          'siguiente_intento TEXT,'
          'created_at TEXT NOT NULL)',
        );
        await database.execute(
          'CREATE INDEX queue_fifo ON sync_queue(estado,created_at)',
        );
        await database.execute(
          'CREATE TABLE sync_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
      },
      onUpgrade: (database, oldVersion, _) async {
        if (oldVersion < 2) {
          await database.execute(
            'ALTER TABLE incidents ADD COLUMN foto_path TEXT',
          );
        }
        if (oldVersion < 3) {
          final cols = await database.rawQuery('PRAGMA table_info(incidents)');
          final names = cols.map((r) => r['name'] as String).toSet();
          if (!names.contains('id_servidor')) {
            await database.execute(
              'ALTER TABLE incidents ADD COLUMN id_servidor TEXT',
            );
          }
          if (!names.contains('fotografia_remota')) {
            await database.execute(
              'ALTER TABLE incidents ADD COLUMN fotografia_remota TEXT',
            );
          }
          if (!names.contains('fecha_actualizacion')) {
            await database.execute(
              'ALTER TABLE incidents ADD COLUMN fecha_actualizacion TEXT',
            );
          }
          await database.execute(
            'CREATE TABLE IF NOT EXISTS sync_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)',
          );
        }
      },
    );
    return _database!;
  }

  /// Copia una fotografia capturada o elegida de galeria al directorio persistente
  /// de la aplicacion para conservarla hasta recibir confirmacion del servidor.
  Future<String> persistPhotoFile(String sourcePath) async {
    final baseDir =
        photosDirectoryOverride ??
        p.join(
          (await getApplicationDocumentsDirectory()).path,
          'incident_photos',
        );
    final dir = Directory(baseDir);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    if (p.isWithin(dir.path, sourcePath) && await File(sourcePath).exists()) {
      return sourcePath;
    }
    final ext = p.extension(sourcePath).isEmpty
        ? '.jpg'
        : p.extension(sourcePath);
    final destination = p.join(dir.path, '${const Uuid().v4()}$ext');
    await File(sourcePath).copy(destination);
    return destination;
  }

  /// Recupera operaciones que hayan quedado en estado `syncing` tras un cierre
  /// abrupto o reinicio del dispositivo, devolviendolas a `pending` conservando su `id_operacion`.
  Future<void> recoverInterruptedOperations() async {
    final database = await db;
    await database.transaction((txn) async {
      await txn.update('sync_queue', {
        'estado': 'pending',
      }, where: "estado='syncing'");
      await txn.update(
        'incidents',
        {'estado_sincronizacion': SyncStatus.pending.name},
        where: "estado_sincronizacion=?",
        whereArgs: [SyncStatus.syncing.name],
      );
    });
  }

  Future<List<Incident>> list() async => (await db)
      .query('incidents', orderBy: 'fecha_registro DESC')
      .then((rows) => rows.map(Incident.fromMap).toList());

  Future<List<SyncQueueItem>> allQueueItems() async => (await db)
      .query('sync_queue', orderBy: 'created_at ASC')
      .then((rows) => rows.map(SyncQueueItem.fromMap).toList());

  Future<void> save(Incident value, {String operation = 'upsert'}) async {
    final database = await db;
    final updatedValue = value.copyWith(updatedAt: DateTime.now());
    await database.transaction((txn) async {
      await txn.insert(
        'incidents',
        updatedValue.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      final pending = await txn.query(
        'sync_queue',
        columns: ['id_operacion', 'tipo_operacion'],
        where: "id_reporte=? AND estado='pending'",
        whereArgs: [updatedValue.id],
        orderBy: 'created_at ASC',
        limit: 1,
      );
      final inFlight = await txn.query(
        'sync_queue',
        columns: ['id_operacion'],
        where: "id_reporte=? AND estado='syncing'",
        whereArgs: [updatedValue.id],
        limit: 1,
      );
      final payload = jsonEncode(updatedValue.toMap());
      if (pending.isNotEmpty) {
        final operationId = pending.first['id_operacion']! as String;
        final prevOp = pending.first['tipo_operacion']! as String;
        final nextType = prevOp == 'create'
            ? 'create'
            : (updatedValue.existsOnServer || inFlight.isNotEmpty
                  ? 'update'
                  : operation);
        await txn.update(
          'sync_queue',
          {
            'payload': payload,
            'tipo_operacion': nextType,
            'estado': 'pending',
            'siguiente_intento': null,
            'ultimo_error': null,
          },
          where: 'id_operacion=?',
          whereArgs: [operationId],
        );
        await txn.delete(
          'sync_queue',
          where: "id_reporte=? AND estado='pending' AND id_operacion<>?",
          whereArgs: [updatedValue.id, operationId],
        );
      } else {
        final failed = await txn.query(
          'sync_queue',
          columns: ['tipo_operacion'],
          where: "id_reporte=? AND estado='error'",
          whereArgs: [updatedValue.id],
          orderBy: 'created_at ASC',
          limit: 1,
        );
        final nextType = inFlight.isNotEmpty || updatedValue.existsOnServer
            ? 'update'
            : ((failed.isNotEmpty && failed.first['tipo_operacion'] == 'create')
                  ? 'create'
                  : operation);
        await txn.delete(
          'sync_queue',
          where: "id_reporte=? AND estado='error'",
          whereArgs: [updatedValue.id],
        );
        await txn.insert('sync_queue', {
          'id_operacion': const Uuid().v4(),
          'id_reporte': updatedValue.id,
          'tipo_operacion': nextType,
          'payload': payload,
          'created_at': DateTime.now().toUtc().toIso8601String(),
        });
      }
    });
  }

  Future<void> delete(Incident value) async {
    final database = await db;
    await database.transaction((txn) async {
      final existingOps = await txn.query(
        'sync_queue',
        columns: ['tipo_operacion', 'estado'],
        where: 'id_reporte=?',
        whereArgs: [value.id],
      );
      final hasInFlight = existingOps.any((op) => op['estado'] == 'syncing');
      final onlyLocalCreate =
          !value.existsOnServer &&
          !hasInFlight &&
          existingOps.any((op) => op['tipo_operacion'] == 'create');

      await txn.delete(
        'sync_queue',
        where: "id_reporte=? AND estado<>'syncing'",
        whereArgs: [value.id],
      );

      if (!onlyLocalCreate &&
          (value.existsOnServer ||
              hasInFlight ||
              existingOps.any((op) => op['tipo_operacion'] == 'update'))) {
        await txn.insert('sync_queue', {
          'id_operacion': const Uuid().v4(),
          'id_reporte': value.id,
          'tipo_operacion': 'delete',
          'payload': jsonEncode({'id_local': value.id}),
          'created_at': DateTime.now().toUtc().toIso8601String(),
        });
      }

      await txn.delete('incidents', where: 'id_local=?', whereArgs: [value.id]);
    });
  }

  Future<List<Map<String, Object?>>> queue({
    bool ignoreSchedule = false,
  }) async {
    if (ignoreSchedule) {
      return (await db).query(
        'sync_queue',
        where: "estado IN ('pending','syncing')",
        orderBy: 'created_at ASC',
      );
    }
    return (await db).query(
      'sync_queue',
      where: "estado IN ('pending','syncing') AND (siguiente_intento IS NULL OR siguiente_intento<=?)",
      whereArgs: [DateTime.now().toUtc().toIso8601String()],
      orderBy: 'created_at ASC',
    );
  }

  Future<DateTime?> nextScheduledRetryUtc() async {
    final rows = await (await db).query(
      'sync_queue',
      columns: ['siguiente_intento'],
      where: "estado='pending' AND siguiente_intento IS NOT NULL",
      orderBy: 'siguiente_intento ASC',
      limit: 1,
    );
    if (rows.isEmpty || rows.first['siguiente_intento'] == null) return null;
    return DateTime.tryParse(rows.first['siguiente_intento']! as String)
        ?.toUtc();
  }

  Future<void> markSyncing(String operationId) async {
    final database = await db;
    await database.transaction((txn) async {
      final rows = await txn.query(
        'sync_queue',
        columns: ['id_reporte'],
        where: 'id_operacion=?',
        whereArgs: [operationId],
      );
      await txn.update(
        'sync_queue',
        {'estado': 'syncing'},
        where: 'id_operacion=?',
        whereArgs: [operationId],
      );
      if (rows.isNotEmpty) {
        await txn.update(
          'incidents',
          {'estado_sincronizacion': SyncStatus.syncing.name},
          where: 'id_local=?',
          whereArgs: [rows.first['id_reporte']],
        );
      }
    });
  }

  Future<void> markSynced(
    String operationId,
    String incidentId, {
    String? serverId,
    String? remotePhotoRef,
  }) async {
    final database = await db;
    await database.transaction((txn) async {
      await txn.delete(
        'sync_queue',
        where: 'id_operacion=?',
        whereArgs: [operationId],
      );
      final pending = await txn.query(
        'sync_queue',
        columns: ['id_operacion'],
        where: 'id_reporte=?',
        whereArgs: [incidentId],
        limit: 1,
      );
      if (pending.isEmpty) {
        final updates = <String, Object?>{
          'estado_sincronizacion': SyncStatus.synced.name,
          'ultimo_error': null,
          'fotografia_remota': remotePhotoRef,
        };
        if (serverId != null && serverId.isNotEmpty) {
          updates['id_servidor'] = serverId;
        }
        await txn.update(
          'incidents',
          updates,
          where: 'id_local=?',
          whereArgs: [incidentId],
        );
      }
    });
  }

  Future<void> markError(
    String operationId,
    String incidentId,
    String error, {
    required bool permanent,
  }) async {
    final database = await db;
    await database.transaction((txn) async {
      final rows = await txn.query(
        'sync_queue',
        columns: ['numero_intentos'],
        where: 'id_operacion=?',
        whereArgs: [operationId],
        limit: 1,
      );
      final attempts =
          (rows.isEmpty ? 0 : rows.first['numero_intentos']! as int) + 1;
      await txn.update(
        'sync_queue',
        {
          'numero_intentos': attempts,
          'estado': permanent ? 'error' : 'pending',
          'ultimo_error': error,
          'siguiente_intento': permanent
              ? null
              : DateTime.now()
                    .add(retryDelay(attempts))
                    .toUtc()
                    .toIso8601String(),
        },
        where: 'id_operacion=?',
        whereArgs: [operationId],
      );
      await txn.update(
        'incidents',
        {'estado_sincronizacion': SyncStatus.error.name, 'ultimo_error': error},
        where: 'id_local=?',
        whereArgs: [incidentId],
      );
    });
  }

  Future<void> setLastSyncedAt(DateTime timestampUtc) async {
    await (await db).insert('sync_meta', {
      'key': 'last_synced_at',
      'value': timestampUtc.toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<DateTime?> getLastSyncedAt() async {
    final rows = await (await db).query(
      'sync_meta',
      where: "key='last_synced_at'",
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return DateTime.tryParse(rows.first['value']! as String)?.toLocal();
  }

  Future<void> setServerUrlOverride(String url) async {
    await (await db).insert('sync_meta', {
      'key': 'api_base_url',
      'value': url.trim(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<String?> getServerUrlOverride() async {
    final rows = await (await db).query(
      'sync_meta',
      where: "key='api_base_url'",
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final val = (rows.first['value']! as String).trim();
    return val.isEmpty ? null : val;
  }

  Future<void> close() async {
    await _database?.close();
    _database = null;
  }
}
