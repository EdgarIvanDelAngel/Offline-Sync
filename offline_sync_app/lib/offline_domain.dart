enum SyncStatus { pending, syncing, synced, error }

class Incident {
  const Incident({
    required this.id,
    required this.title,
    required this.description,
    required this.category,
    required this.createdAt,
    required this.status,
    this.serverId,
    this.latitude,
    this.longitude,
    this.lastError,
    this.photoPath,
    this.remotePhotoRef,
    this.updatedAt,
  });

  final String id;
  final String? serverId;
  final String title;
  final String description;
  final String category;
  final DateTime createdAt;
  final DateTime? updatedAt;
  final SyncStatus status;
  final double? latitude;
  final double? longitude;
  final String? lastError;
  final String? photoPath;
  final String? remotePhotoRef;

  bool get existsOnServer =>
      (serverId != null && serverId!.isNotEmpty) || status == SyncStatus.synced;

  Incident copyWith({
    String? serverId,
    SyncStatus? status,
    String? lastError,
    String? title,
    String? description,
    String? category,
    bool clearError = false,
    String? photoPath,
    bool clearPhoto = false,
    String? remotePhotoRef,
    double? latitude,
    double? longitude,
    bool clearLocation = false,
    DateTime? updatedAt,
  }) => Incident(
    id: id,
    serverId: serverId ?? this.serverId,
    title: title ?? this.title,
    description: description ?? this.description,
    category: category ?? this.category,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    status: status ?? this.status,
    latitude: clearLocation ? null : (latitude ?? this.latitude),
    longitude: clearLocation ? null : (longitude ?? this.longitude),
    lastError: clearError ? null : (lastError ?? this.lastError),
    photoPath: clearPhoto ? null : (photoPath ?? this.photoPath),
    remotePhotoRef: clearPhoto ? null : (remotePhotoRef ?? this.remotePhotoRef),
  );

  Map<String, Object?> toMap() => {
    'id_local': id,
    'id_servidor': serverId,
    'titulo': title,
    'descripcion': description,
    'categoria': category,
    'fecha_registro': createdAt.toUtc().toIso8601String(),
    'fecha_actualizacion': (updatedAt ?? createdAt).toUtc().toIso8601String(),
    'estado_sincronizacion': status.name,
    'latitud': latitude,
    'longitud': longitude,
    'ultimo_error': lastError,
    'foto_path': photoPath,
    'fotografia_remota': remotePhotoRef,
  };

  factory Incident.fromMap(Map<String, Object?> map) => Incident(
    id: map['id_local']! as String,
    serverId: map['id_servidor'] as String?,
    title: map['titulo']! as String,
    description: map['descripcion']! as String,
    category: map['categoria']! as String,
    createdAt: DateTime.parse(map['fecha_registro']! as String).toLocal(),
    updatedAt: map['fecha_actualizacion'] == null
        ? null
        : DateTime.tryParse(map['fecha_actualizacion']! as String)?.toLocal(),
    status: SyncStatus.values.firstWhere(
      (s) => s.name == map['estado_sincronizacion'],
      orElse: () => SyncStatus.pending,
    ),
    latitude: (map['latitud'] as num?)?.toDouble(),
    longitude: (map['longitud'] as num?)?.toDouble(),
    lastError: map['ultimo_error'] as String?,
    photoPath: map['foto_path'] as String?,
    remotePhotoRef: map['fotografia_remota'] as String?,
  );
}

class SyncQueueItem {
  const SyncQueueItem({
    required this.operationId,
    required this.incidentId,
    required this.operationType,
    required this.payloadJson,
    required this.attempts,
    required this.status,
    required this.createdAtUtc,
    this.lastError,
    this.nextAttemptAtUtc,
  });

  final String operationId;
  final String incidentId;
  final String operationType;
  final String payloadJson;
  final int attempts;
  final String status;
  final DateTime createdAtUtc;
  final String? lastError;
  final DateTime? nextAttemptAtUtc;

  factory SyncQueueItem.fromMap(Map<String, Object?> map) => SyncQueueItem(
    operationId: map['id_operacion']! as String,
    incidentId: map['id_reporte']! as String,
    operationType: map['tipo_operacion']! as String,
    payloadJson: map['payload']! as String,
    attempts: (map['numero_intentos'] as int?) ?? 0,
    status: (map['estado'] as String?) ?? 'pending',
    createdAtUtc: DateTime.parse(map['created_at']! as String).toUtc(),
    lastError: map['ultimo_error'] as String?,
    nextAttemptAtUtc: map['siguiente_intento'] == null
        ? null
        : DateTime.tryParse(map['siguiente_intento']! as String)?.toUtc(),
  );
}

Duration retryDelay(int attempts, {Duration cap = const Duration(hours: 1)}) {
  final seconds = 1 << (attempts.clamp(0, 10));
  final delay = Duration(seconds: seconds);
  return delay > cap ? cap : delay;
}

bool isRecoverableHttpStatus(int? status) =>
    status == null ||
    status == 408 ||
    status == 425 ||
    status == 429 ||
    status >= 500;
