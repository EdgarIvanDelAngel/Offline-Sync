import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:geolocator/geolocator.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:uuid/uuid.dart';

import 'offline_domain.dart';
import 'offline_store.dart';
import 'sync_engine.dart';

const _configuredApiBaseUrl = String.fromEnvironment('API_BASE_URL');
String resolveDefaultApiBaseUrl() {
  if (_configuredApiBaseUrl.isNotEmpty) return _configuredApiBaseUrl;
  return Platform.isAndroid ? 'http://10.0.2.2:8005' : 'http://127.0.0.1:8005';
}

final defaultApiBaseUrl = resolveDefaultApiBaseUrl();
final store = OfflineStore();

sealed class IncidentEvent {
  const IncidentEvent();
}

class ReloadIncidents extends IncidentEvent {
  const ReloadIncidents({this.triggerStartupSync = false});
  final bool triggerStartupSync;
}

class SaveIncident extends IncidentEvent {
  const SaveIncident(
    this.title,
    this.description,
    this.category, {
    this.id,
    this.photoPath,
    this.latitude,
    this.longitude,
    this.clearPhoto = false,
    this.clearLocation = false,
  });

  final String? id;
  final String title;
  final String description;
  final String category;
  final String? photoPath;
  final double? latitude;
  final double? longitude;
  final bool clearPhoto;
  final bool clearLocation;
}

class RemoveIncident extends IncidentEvent {
  const RemoveIncident(this.id);
  final String id;
}

class SynchronizeIncidents extends IncidentEvent {
  const SynchronizeIncidents({this.manual = false});
  final bool manual;
}

class UpdateServerUrl extends IncidentEvent {
  const UpdateServerUrl(this.url);
  final String url;
}

class _NetworkChanged extends IncidentEvent {
  const _NetworkChanged(this.label, this.connected);
  final String label;
  final bool connected;
}

class _SyncProgressUpdated extends IncidentEvent {
  const _SyncProgressUpdated(this.processed, this.total);
  final int processed;
  final int total;
}

class IncidentState {
  IncidentState({
    this.items = const [],
    this.queueItems = const [],
    this.loading = false,
    this.syncing = false,
    this.syncProcessed = 0,
    this.syncTotal = 0,
    this.networkLabel = 'Comprobando red...',
    String? serverUrl,
    this.lastSyncedAt,
    this.message,
  }) : serverUrl = serverUrl ?? defaultApiBaseUrl;

  final List<Incident> items;
  final List<SyncQueueItem> queueItems;
  final bool loading;
  final bool syncing;
  final int syncProcessed;
  final int syncTotal;
  final String networkLabel;
  final String serverUrl;
  final DateTime? lastSyncedAt;
  final String? message;

  IncidentState copyWith({
    List<Incident>? items,
    List<SyncQueueItem>? queueItems,
    bool? loading,
    bool? syncing,
    int? syncProcessed,
    int? syncTotal,
    String? networkLabel,
    String? serverUrl,
    DateTime? lastSyncedAt,
    String? message,
    bool clearMessage = false,
  }) => IncidentState(
    items: items ?? this.items,
    queueItems: queueItems ?? this.queueItems,
    loading: loading ?? this.loading,
    syncing: syncing ?? this.syncing,
    syncProcessed: syncProcessed ?? this.syncProcessed,
    syncTotal: syncTotal ?? this.syncTotal,
    networkLabel: networkLabel ?? this.networkLabel,
    serverUrl: serverUrl ?? this.serverUrl,
    lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
    message: clearMessage ? null : (message ?? this.message),
  );
}

class IncidentBloc extends Bloc<IncidentEvent, IncidentState> {
  IncidentBloc({OfflineStore? customStore})
    : _store = customStore ?? store,
      super(IncidentState()) {
    on<ReloadIncidents>(_onReload);
    on<SaveIncident>(_onSave);
    on<RemoveIncident>(_onRemove);
    on<SynchronizeIncidents>(_onSync);
    on<UpdateServerUrl>(_onUpdateServerUrl);
    on<_NetworkChanged>((e, emit) {
      emit(state.copyWith(networkLabel: e.label, clearMessage: true));
      if (e.connected) {
        add(const SynchronizeIncidents());
      }
    });
    on<_SyncProgressUpdated>((e, emit) {
      emit(
        state.copyWith(
          syncProcessed: e.processed,
          syncTotal: e.total,
          clearMessage: true,
        ),
      );
    });

    _initConnectivityWatcher();
  }

  final OfflineStore _store;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  Timer? _retryTimer;
  bool _resyncQueued = false;

  void _initConnectivityWatcher() {
    try {
      final connectivity = Connectivity();
      connectivity
          .checkConnectivity()
          .then(_handleConnectivityResults)
          .catchError((_) {});
      _connectivitySubscription = connectivity.onConnectivityChanged.listen(
        _handleConnectivityResults,
        onError: (_) {},
      );
    } catch (_) {}
  }

  void _handleConnectivityResults(List<ConnectivityResult> results) {
    if (isClosed) return;
    final hasWifi = results.contains(ConnectivityResult.wifi);
    final hasMobile = results.contains(ConnectivityResult.mobile);
    final hasEthernet = results.contains(ConnectivityResult.ethernet);
    final connected = hasWifi || hasMobile || hasEthernet;
    final label = hasWifi
        ? 'Wi-Fi'
        : hasMobile
        ? 'Datos móviles'
        : hasEthernet
        ? 'Ethernet'
        : 'Sin conexión';
    add(_NetworkChanged(label, connected));
  }

  Future<void> _refreshSnapshot(
    Emitter<IncidentState> emit, {
    String? message,
    bool? loading,
    bool? syncing,
  }) async {
    final items = await _store.list();
    final queue = await _store.allQueueItems();
    final lastSync = await _store.getLastSyncedAt();
    final savedUrl = await _store.getServerUrlOverride();
    emit(
      state.copyWith(
        items: items,
        queueItems: queue,
        lastSyncedAt: lastSync,
        serverUrl: savedUrl ?? state.serverUrl,
        loading: loading ?? false,
        syncing: syncing ?? state.syncing,
        message: message,
        clearMessage: message == null,
      ),
    );
    await _scheduleNextRetryIfNeeded();
  }

  Future<void> _scheduleNextRetryIfNeeded() async {
    _retryTimer?.cancel();
    final nextRetry = await _store.nextScheduledRetryUtc();
    if (nextRetry == null || isClosed) return;
    final wait = nextRetry.difference(DateTime.now().toUtc());
    final delay = wait.isNegative ? const Duration(seconds: 1) : wait;
    _retryTimer = Timer(delay, () {
      if (!isClosed) {
        add(const SynchronizeIncidents());
      }
    });
  }

  Future<void> _onReload(ReloadIncidents e, Emitter<IncidentState> emit) async {
    emit(state.copyWith(loading: true, clearMessage: true));
    try {
      if (e.triggerStartupSync) {
        await _store.recoverInterruptedOperations();
      }
      await _refreshSnapshot(emit);
      if (e.triggerStartupSync && state.queueItems.isNotEmpty) {
        add(const SynchronizeIncidents());
      }
    } catch (_) {
      emit(
        state.copyWith(
          loading: false,
          message: 'No se pudo leer la base de datos local.',
        ),
      );
    }
  }

  Future<void> _onSave(SaveIncident e, Emitter<IncidentState> emit) async {
    if (e.title.trim().isEmpty || e.description.trim().isEmpty) {
      emit(state.copyWith(message: 'Completa título y descripción.'));
      return;
    }
    try {
      String? persistedPhoto = e.photoPath;
      if (!e.clearPhoto &&
          persistedPhoto != null &&
          persistedPhoto.isNotEmpty) {
        persistedPhoto = await _store.persistPhotoFile(persistedPhoto);
      }

      final existing = e.id == null
          ? null
          : state.items.where((item) => item.id == e.id).firstOrNull;
      final item = existing == null
          ? Incident(
              id: const Uuid().v4(),
              title: e.title.trim(),
              description: e.description.trim(),
              category: e.category,
              createdAt: DateTime.now(),
              updatedAt: DateTime.now(),
              status: SyncStatus.pending,
              photoPath: e.clearPhoto ? null : persistedPhoto,
              latitude: e.clearLocation ? null : e.latitude,
              longitude: e.clearLocation ? null : e.longitude,
            )
          : existing.copyWith(
              title: e.title.trim(),
              description: e.description.trim(),
              category: e.category,
              status: SyncStatus.pending,
              updatedAt: DateTime.now(),
              clearError: true,
              photoPath: persistedPhoto,
              clearPhoto: e.clearPhoto,
              latitude: e.latitude,
              longitude: e.longitude,
              clearLocation: e.clearLocation,
            );

      await _store.save(
        item,
        operation: existing == null ? 'create' : 'update',
      );
      await _refreshSnapshot(
        emit,
        message: 'Reporte guardado localmente en SQLite.',
      );
      add(const SynchronizeIncidents());
    } catch (_) {
      emit(
        state.copyWith(message: 'No se pudo guardar el reporte localmente.'),
      );
    }
  }

  Future<void> _onRemove(RemoveIncident e, Emitter<IncidentState> emit) async {
    final selected = state.items.where((item) => item.id == e.id).firstOrNull;
    if (selected == null) return;
    try {
      await _store.delete(selected);
      await _refreshSnapshot(
        emit,
        message: selected.existsOnServer
            ? 'Reporte eliminado localmente y encolado para eliminación remota.'
            : 'Reporte local eliminado.',
      );
      if (selected.existsOnServer) {
        add(const SynchronizeIncidents());
      }
    } catch (_) {
      emit(state.copyWith(message: 'No se pudo eliminar el reporte.'));
    }
  }

  Future<void> _onSync(
    SynchronizeIncidents e,
    Emitter<IncidentState> emit,
  ) async {
    if (state.syncing) {
      _resyncQueued = true;
      return;
    }
    emit(
      state.copyWith(
        syncing: true,
        syncProcessed: 0,
        syncTotal: state.queueItems.length,
        clearMessage: true,
      ),
    );
    final engine = SyncEngine(_store, baseUrl: state.serverUrl);
    final result = await engine.sync(
      manual: e.manual,
      onProgress: (processed, total) {
        if (!isClosed) {
          add(_SyncProgressUpdated(processed, total));
        }
      },
    );
    try {
      await _refreshSnapshot(
        emit,
        syncing: false,
        message: e.manual || result.completed > 0 || result.failed > 0
            ? result.message
            : null,
      );
    } catch (_) {
      emit(state.copyWith(syncing: false, message: result.message));
    }
    if (_resyncQueued && !isClosed) {
      _resyncQueued = false;
      add(const SynchronizeIncidents());
    }
  }

  Future<void> _onUpdateServerUrl(
    UpdateServerUrl e,
    Emitter<IncidentState> emit,
  ) async {
    await _store.setServerUrlOverride(e.url);
    await _refreshSnapshot(
      emit,
      message: 'URL del servidor actualizada a ${e.url.trim()}.',
    );
    add(const SynchronizeIncidents(manual: true));
  }

  @override
  Future<void> close() async {
    _retryTimer?.cancel();
    await _connectivitySubscription?.cancel();
    await super.close();
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    BlocProvider(
      create: (_) =>
          IncidentBloc()..add(const ReloadIncidents(triggerStartupSync: true)),
      child: const OfflineSyncApp(),
    ),
  );
}

class OfflineSyncApp extends StatelessWidget {
  const OfflineSyncApp({super.key});

  static final GoRouter _router = GoRouter(
    routes: [GoRoute(path: '/', builder: (_, _) => const IncidentHome())],
  );

  @override
  Widget build(BuildContext context) => MaterialApp.router(
    title: 'Reportes Offline-First',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: Colors.deepOrange),
      useMaterial3: true,
    ),
    routerConfig: _router,
  );
}

class IncidentHome extends StatelessWidget {
  const IncidentHome({super.key});

  @override
  Widget build(
    BuildContext context,
  ) => BlocConsumer<IncidentBloc, IncidentState>(
    listener: (context, state) {
      if (state.message != null) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(state.message!)));
      }
    },
    builder: (context, state) {
      final pending = state.items
          .where((item) => item.status == SyncStatus.pending)
          .length;
      final synced = state.items
          .where((item) => item.status == SyncStatus.synced)
          .length;
      final errors = state.items
          .where((item) => item.status == SyncStatus.error)
          .length;
      final queueCount = state.queueItems.length;

      return Scaffold(
        appBar: AppBar(
          title: const Text('Reportes Offline-First'),
          actions: [
            IconButton(
              tooltip: 'Configurar servidor REST',
              onPressed: () => _configureServer(context, state.serverUrl),
              icon: const Icon(Icons.dns_outlined),
            ),
            IconButton(
              tooltip: 'Sincronizar ahora',
              onPressed: state.syncing
                  ? null
                  : () => context.read<IncidentBloc>().add(
                      const SynchronizeIncidents(manual: true),
                    ),
              icon: state.syncing
                  ? const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.sync),
            ),
          ],
        ),
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              Card(
                margin: const EdgeInsets.fromLTRB(12, 12, 12, 6),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 16,
                        runSpacing: 6,
                        children: [
                          Text('Red: ${state.networkLabel}'),
                          Text('Pendientes: $pending'),
                          Text('Sincronizados: $synced'),
                          Text('Errores: $errors'),
                          Text('Cola FIFO: $queueCount'),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        state.lastSyncedAt == null
                            ? 'Última sincronización exitosa: Sin registro aún'
                            : 'Última sincronización exitosa: ${_formatDate(state.lastSyncedAt!)}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      Text(
                        'Servidor: ${state.serverUrl}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      if (state.syncing) ...[
                        const SizedBox(height: 8),
                        LinearProgressIndicator(
                          value: state.syncTotal > 0
                              ? state.syncProcessed / state.syncTotal
                              : null,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          state.syncTotal > 0
                              ? 'Sincronizando ${state.syncProcessed} de ${state.syncTotal} operaciones...'
                              : 'Verificando disponibilidad del servidor...',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              if (state.loading) const LinearProgressIndicator(),
              Expanded(
                child: state.items.isEmpty
                    ? const Center(
                        child: Padding(
                          padding: EdgeInsets.all(24),
                          child: Text(
                            'No hay reportes almacenados. Registra incidencias aun sin conexión a Internet.',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      )
                    : RefreshIndicator(
                        onRefresh: () async => context.read<IncidentBloc>().add(
                          const ReloadIncidents(),
                        ),
                        child: ListView.builder(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 88),
                          itemCount: state.items.length,
                          itemBuilder: (context, index) {
                            final item = state.items[index];
                            return Card(
                              child: ListTile(
                                onTap: () => _showDetails(context, item, state),
                                leading: CircleAvatar(
                                  child: Icon(_statusIcon(item.status)),
                                ),
                                title: Text(item.title),
                                subtitle: Text(
                                  '${item.category} · ${_statusLabel(item.status)} · ${_formatDate(item.createdAt)}\n'
                                  '${item.description}'
                                  '${item.lastError == null ? '' : '\n⚠️ ${item.lastError}'}',
                                ),
                                isThreeLine: true,
                                trailing: PopupMenuButton<String>(
                                  onSelected: (action) {
                                    if (action == 'edit') {
                                      _createOrEdit(context, item);
                                    }
                                    if (action == 'delete') {
                                      context.read<IncidentBloc>().add(
                                        RemoveIncident(item.id),
                                      );
                                    }
                                  },
                                  itemBuilder: (context) => const [
                                    PopupMenuItem(
                                      value: 'edit',
                                      child: Text('Editar'),
                                    ),
                                    PopupMenuItem(
                                      value: 'delete',
                                      child: Text('Eliminar'),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ),
              ),
            ],
          ),
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: () => _createOrEdit(context),
          icon: const Icon(Icons.add),
          label: const Text('Nuevo reporte'),
        ),
      );
    },
  );

  String _formatDate(DateTime dt) {
    final l = dt.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${l.year}-${two(l.month)}-${two(l.day)} ${two(l.hour)}:${two(l.minute)}:${two(l.second)}';
  }

  String _statusLabel(SyncStatus status) => switch (status) {
    SyncStatus.pending => 'Pendiente',
    SyncStatus.syncing => 'Sincronizando',
    SyncStatus.synced => 'Sincronizado',
    SyncStatus.error => 'Error',
  };

  IconData _statusIcon(SyncStatus status) => switch (status) {
    SyncStatus.pending => Icons.schedule,
    SyncStatus.syncing => Icons.sync,
    SyncStatus.synced => Icons.cloud_done,
    SyncStatus.error => Icons.error_outline,
  };

  Future<void> _configureServer(BuildContext context, String currentUrl) async {
    final controller = TextEditingController(text: currentUrl);
    final updated = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Servidor API REST'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: controller,
              decoration: const InputDecoration(
                labelText: 'URL base (ej. http://10.0.2.2:8005)',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'Usa http://10.0.2.2:8005 en emulador Android o http://<IP-LAN>:8005 en teléfono físico.',
              style: TextStyle(fontSize: 12),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('Guardar'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (updated != null && updated.isNotEmpty && context.mounted) {
      context.read<IncidentBloc>().add(UpdateServerUrl(updated));
    }
  }

  void _showDetails(BuildContext context, Incident item, IncidentState state) {
    final queueEntry = state.queueItems
        .where((q) => q.incidentId == item.id)
        .firstOrNull;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(item.title),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Categoría: ${item.category}'),
              Text('Estado: ${_statusLabel(item.status)}'),
              Text('ID local: ${item.id}'),
              if (item.serverId != null) Text('ID servidor: ${item.serverId}'),
              Text('Fecha registro: ${_formatDate(item.createdAt)}'),
              if (item.latitude != null && item.longitude != null)
                Text(
                  'GPS: ${item.latitude!.toStringAsFixed(5)}, ${item.longitude!.toStringAsFixed(5)}',
                ),
              if (item.remotePhotoRef != null)
                Text('Foto confirmada en servidor: ${item.remotePhotoRef}'),
              const SizedBox(height: 8),
              Text(item.description),
              if (item.photoPath != null &&
                  File(item.photoPath!).existsSync()) ...[
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.file(
                    File(item.photoPath!),
                    height: 160,
                    fit: BoxFit.cover,
                  ),
                ),
              ],
              if (queueEntry != null) ...[
                const SizedBox(height: 12),
                Text(
                  'Operación en cola: ${queueEntry.operationType} · Intentos: ${queueEntry.attempts}',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ],
              if (item.lastError != null) ...[
                const SizedBox(height: 8),
                Text(
                  'Último error: ${item.lastError}',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cerrar'),
          ),
        ],
      ),
    );
  }

  Future<void> _createOrEdit(BuildContext context, [Incident? existing]) async {
    final formKey = GlobalKey<FormState>();
    final title = TextEditingController(text: existing?.title ?? '');
    final description = TextEditingController(
      text: existing?.description ?? '',
    );
    var category = existing?.category ?? 'Infraestructura';
    var photoPath = existing?.photoPath;
    var latitude = existing?.latitude;
    var longitude = existing?.longitude;
    var clearPhoto = false;
    var clearLocation = false;
    String? attachmentError;

    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: Text(existing == null ? 'Nuevo reporte' : 'Editar reporte'),
          content: Form(
            key: formKey,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextFormField(
                    controller: title,
                    decoration: const InputDecoration(labelText: 'Título'),
                    validator: (v) =>
                        v == null || v.trim().isEmpty ? 'Obligatorio' : null,
                  ),
                  TextFormField(
                    controller: description,
                    decoration: const InputDecoration(labelText: 'Descripción'),
                    maxLines: 3,
                    validator: (v) =>
                        v == null || v.trim().isEmpty ? 'Obligatorio' : null,
                  ),
                  DropdownButtonFormField<String>(
                    initialValue: category,
                    decoration: const InputDecoration(labelText: 'Categoría'),
                    items:
                        const [
                              'Infraestructura',
                              'Seguridad',
                              'Limpieza',
                              'Otro',
                            ]
                            .map(
                              (v) => DropdownMenuItem(value: v, child: Text(v)),
                            )
                            .toList(),
                    onChanged: (v) => setState(() => category = v ?? category),
                  ),
                  const SizedBox(height: 12),
                  if (photoPath != null &&
                      !clearPhoto &&
                      File(photoPath!).existsSync())
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Image.file(
                        File(photoPath!),
                        height: 100,
                        fit: BoxFit.cover,
                      ),
                    ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: () async {
                          try {
                            final image = await ImagePicker().pickImage(
                              source: ImageSource.camera,
                              imageQuality: 80,
                            );
                            if (image != null) {
                              setState(() {
                                photoPath = image.path;
                                clearPhoto = false;
                                attachmentError = null;
                              });
                            }
                          } catch (_) {
                            setState(
                              () => attachmentError = 'No se pudo acceder a la cámara del dispositivo.',
                            );
                          }
                        },
                        icon: const Icon(Icons.camera_alt_outlined),
                        label: const Text('Cámara'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () async {
                          try {
                            final image = await ImagePicker().pickImage(
                              source: ImageSource.gallery,
                              imageQuality: 80,
                            );
                            if (image != null) {
                              setState(() {
                                photoPath = image.path;
                                clearPhoto = false;
                                attachmentError = null;
                              });
                            }
                          } catch (_) {
                            setState(
                              () => attachmentError = 'No se pudo acceder a la galería de imágenes.',
                            );
                          }
                        },
                        icon: const Icon(Icons.photo_outlined),
                        label: const Text('Galería'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () async {
                          try {
                            final enabled =
                                await Geolocator.isLocationServiceEnabled();
                            if (!enabled) {
                              setState(
                                () => attachmentError = 'Activa el servicio de GPS para adjuntar coordenadas.',
                              );
                              return;
                            }
                            var permission = await Geolocator.checkPermission();
                            if (permission == LocationPermission.denied) {
                              permission = await Geolocator.requestPermission();
                            }
                            if (permission == LocationPermission.denied ||
                                permission ==
                                    LocationPermission.deniedForever) {
                              setState(
                                () => attachmentError = 'Permiso de ubicación denegado; puedes guardar el reporte sin GPS.',
                              );
                              return;
                            }
                            final position =
                                await Geolocator.getCurrentPosition(
                                  locationSettings: const LocationSettings(
                                    timeLimit: Duration(seconds: 10),
                                  ),
                                );
                            setState(() {
                              latitude = position.latitude;
                              longitude = position.longitude;
                              clearLocation = false;
                              attachmentError = null;
                            });
                          } catch (_) {
                            setState(
                              () => attachmentError = 'Señal GPS no disponible; puedes continuar sin coordenadas.',
                            );
                          }
                        },
                        icon: const Icon(Icons.my_location),
                        label: Text(
                          latitude == null ? 'Ubicación GPS' : 'GPS listo',
                        ),
                      ),
                      if (photoPath != null && !clearPhoto)
                        IconButton(
                          tooltip: 'Quitar foto',
                          onPressed: () => setState(() {
                            photoPath = null;
                            clearPhoto = true;
                          }),
                          icon: const Icon(Icons.delete_outline),
                        ),
                      if (latitude != null && !clearLocation)
                        IconButton(
                          tooltip: 'Quitar GPS',
                          onPressed: () => setState(() {
                            latitude = null;
                            longitude = null;
                            clearLocation = true;
                          }),
                          icon: const Icon(Icons.location_off_outlined),
                        ),
                    ],
                  ),
                  if (latitude != null && !clearLocation)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        'Coordenadas: ${latitude!.toStringAsFixed(5)}, ${longitude!.toStringAsFixed(5)}',
                      ),
                    ),
                  if (attachmentError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        attachmentError!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                          fontSize: 12,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              onPressed: () {
                if (formKey.currentState!.validate()) {
                  Navigator.pop(dialogContext, true);
                }
              },
              child: const Text('Guardar'),
            ),
          ],
        ),
      ),
    );

    if (result == true && context.mounted) {
      context.read<IncidentBloc>().add(
        SaveIncident(
          title.text,
          description.text,
          category,
          id: existing?.id,
          photoPath: photoPath,
          latitude: latitude,
          longitude: longitude,
          clearPhoto: clearPhoto,
          clearLocation: clearLocation,
        ),
      );
    }
    title.dispose();
    description.dispose();
  }
}
