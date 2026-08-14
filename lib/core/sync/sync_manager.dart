import 'dart:async';
import 'package:dio/dio.dart';
import 'package:hive/hive.dart';
import 'package:uuid/uuid.dart';
import '../network/api_client.dart';
import '../network/network_info.dart';
import '../storage/hive_service.dart';

enum SyncStatus {
  idle,
  syncing,
  error,
}

// Status codes where retrying the exact same request can never succeed —
// e.g. the job was deleted by someone else, or the request is malformed.
// Retrying these just burns the 5-attempt budget on something that will
// never sync, so they're set aside as conflicts instead.
const _unrecoverableStatusCodes = {400, 403, 404, 409, 422};

class SyncState {
  final SyncStatus status;
  final int pendingCount;
  final int failedCount;
  final int conflictCount;
  final DateTime? lastSyncAt;
  final String? errorMessage;

  const SyncState({
    this.status = SyncStatus.idle,
    this.pendingCount = 0,
    this.failedCount = 0,
    this.conflictCount = 0,
    this.lastSyncAt,
    this.errorMessage,
  });

  SyncState copyWith({
    SyncStatus? status,
    int? pendingCount,
    int? failedCount,
    int? conflictCount,
    DateTime? lastSyncAt,
    String? errorMessage,
  }) {
    return SyncState(
      status: status ?? this.status,
      pendingCount: pendingCount ?? this.pendingCount,
      failedCount: failedCount ?? this.failedCount,
      conflictCount: conflictCount ?? this.conflictCount,
      lastSyncAt: lastSyncAt ?? this.lastSyncAt,
      errorMessage: errorMessage ?? this.errorMessage,
    );
  }
}

class SyncQueueItem {
  final String id;
  final String type;
  final String status;
  final String? errorMessage;
  final DateTime? createdAt;

  const SyncQueueItem({
    required this.id,
    required this.type,
    required this.status,
    this.errorMessage,
    this.createdAt,
  });
}

/// Sync queue uses raw Maps stored in Hive – no type adapters required.
class SyncManager {
  final ApiClient _api;
  final NetworkInfo _networkInfo;
  final Box _syncBox;
  final _uuid = const Uuid();

  final _stateController = StreamController<SyncState>.broadcast();
  Stream<SyncState> get stateStream => _stateController.stream;

  SyncState _currentState = const SyncState();
  SyncState get currentState => _currentState;

  bool _isFlushing = false;

  SyncManager({
    required ApiClient api,
    required NetworkInfo networkInfo,
  })  : _api = api,
        _networkInfo = networkInfo,
        _syncBox = HiveService.getBox(HiveService.syncQueueBox);

  // ── Enqueue ───────────────────────────────────────────
  Future<void> enqueue({
    required String type,
    required Map<String, dynamic> payload,
  }) async {
    final id = _uuid.v4();
    await _syncBox.put(id, {
      'id': id,
      'type': type,
      'payload': Map<String, dynamic>.from(payload),
      'retryCount': 0,
      'createdAt': DateTime.now().toIso8601String(),
      'status': 'pending',
    });
    _updateState();

    // Attempt immediate flush if online
    if (await _networkInfo.isConnected) {
      flush();
    }
  }

  // ── Flush Queue ───────────────────────────────────────
  Future<void> flush() async {
    if (_isFlushing) return;
    if (!await _networkInfo.isConnected) return;

    _isFlushing = true;
    _emitState(status: SyncStatus.syncing);

    final keys = _syncBox.keys.toList();
    for (final key in keys) {
      final raw = _syncBox.get(key);
      // Clean up any legacy SyncOperation objects that can't be cast
      if (raw is! Map) {
        await _syncBox.delete(key);
        continue;
      }
      final op = Map<String, dynamic>.from(raw);
      final status = op['status'] as String? ?? 'pending';
      if (status != 'pending' && status != 'failed') continue;
      final retryCount = (op['retryCount'] as num? ?? 0).toInt();
      if (retryCount >= 5) continue;

      try {
        op['status'] = 'in_progress';
        await _syncBox.put(key, op);

        final payload = op['payload'];
        await _executeOperation(
          op['type'] as String,
          payload is Map
              ? Map<String, dynamic>.from(payload)
              : <String, dynamic>{},
        );

        await _syncBox.delete(key);
      } catch (e) {
        final statusCode = e is DioException ? e.response?.statusCode : null;
        if (e is DioException &&
            statusCode != null &&
            _unrecoverableStatusCodes.contains(statusCode)) {
          // Won't succeed no matter how many times we retry the same
          // request — set it aside instead of burning retries on it.
          op['status'] = 'conflict';
          op['errorMessage'] = _describeConflict(statusCode, e);
        } else {
          op['status'] = 'failed';
          op['retryCount'] = retryCount + 1;
          op['errorMessage'] = e.toString();
        }
        await _syncBox.put(key, op);
      }
    }

    _isFlushing = false;
    _emitState(
      status: SyncStatus.idle,
      lastSyncAt: DateTime.now(),
    );
    _updateState();
    _cleanupCompleted();
  }

  String _describeConflict(int statusCode, DioException e) {
    final serverMessage = e.response?.data is Map
        ? (e.response?.data['error'] as String?)
        : null;
    if (statusCode == 404) {
      return serverMessage ?? 'This was deleted elsewhere and can\'t be synced.';
    }
    if (statusCode == 403) {
      return serverMessage ?? 'No longer authorized to make this change.';
    }
    return serverMessage ?? 'Rejected by the server (won\'t succeed on retry).';
  }

  // ── Manual retry / discard for the Sync Status screen ────
  /// Gives pending, failed, and conflicted operations a fresh shot —
  /// unlike the automatic flush, this ignores the 5-attempt cap and the
  /// unrecoverable-status set, since the user is explicitly asking us to
  /// try again (e.g. after fixing the underlying issue).
  Future<void> retryAll() async {
    for (final key in _syncBox.keys.toList()) {
      final raw = _syncBox.get(key);
      if (raw is! Map) continue;
      final op = Map<String, dynamic>.from(raw);
      if (op['status'] == 'failed' || op['status'] == 'conflict') {
        op['status'] = 'pending';
        op['retryCount'] = 0;
        op['errorMessage'] = null;
        await _syncBox.put(key, op);
      }
    }
    _updateState();
    await flush();
  }

  /// Permanently drops a conflicted operation the user has acknowledged
  /// can't be synced (e.g. the underlying job was deleted).
  Future<void> discard(String id) async {
    await _syncBox.delete(id);
    _updateState();
  }

  List<SyncQueueItem> get queueItems {
    final items = <SyncQueueItem>[];
    for (final key in _syncBox.keys) {
      final raw = _syncBox.get(key);
      if (raw is! Map) continue;
      final op = Map<String, dynamic>.from(raw);
      final status = op['status'] as String? ?? 'pending';
      if (status != 'failed' && status != 'conflict') continue;
      items.add(SyncQueueItem(
        id: op['id'] as String? ?? key.toString(),
        type: op['type'] as String? ?? 'unknown',
        status: status,
        errorMessage: op['errorMessage'] as String?,
        createdAt: DateTime.tryParse(op['createdAt'] as String? ?? ''),
      ));
    }
    return items;
  }

  Future<void> _executeOperation(
      String type, Map<String, dynamic> payload) async {
    switch (type) {
      case 'upload_photo':
        final filePath = payload['localPath'] as String;
        final metadata = Map<String, dynamic>.from(payload)
          ..remove('localPath');
        await _api.uploadPhoto(filePath, metadata);
        break;

      case 'complete_step':
        await _api.completeStep(
          payload['jobId'] as String,
          payload['stepId'] as String,
          {
            'completed': payload['completed'],
            'notes': payload['notes'],
          },
        );
        break;

      case 'create_job':
        await _api.createJob(payload);
        break;

      case 'add_note':
        await _api.completeStep(
          payload['jobId'] as String,
          payload['stepId'] as String,
          {'notes': payload['notes']},
        );
        break;

      default:
        throw UnsupportedError('Unknown sync operation type: $type');
    }
  }

  void _cleanupCompleted() {
    final cutoff = DateTime.now().subtract(const Duration(hours: 24));
    final toRemove = <dynamic>[];
    for (final key in _syncBox.keys) {
      final raw = _syncBox.get(key);
      if (raw is! Map) {
        toRemove.add(key);
        continue;
      }
      final op = Map<String, dynamic>.from(raw);
      if (op['status'] == 'done') {
        final created = DateTime.tryParse(op['createdAt'] as String? ?? '');
        if (created != null && created.isBefore(cutoff)) toRemove.add(key);
      }
    }
    for (final key in toRemove) {
      _syncBox.delete(key);
    }
  }

  void _updateState() {
    int pending = 0;
    int failed = 0;
    int conflicts = 0;
    for (final key in _syncBox.keys) {
      final raw = _syncBox.get(key);
      if (raw is! Map) continue;
      final status = raw['status'] as String? ?? '';
      final retryCount = ((raw)['retryCount'] as num? ?? 0).toInt();
      if (status == 'pending') pending++;
      if (status == 'failed' && retryCount >= 5) failed++;
      if (status == 'conflict') conflicts++;
    }
    _emitState(pendingCount: pending, failedCount: failed, conflictCount: conflicts);
  }

  void _emitState({
    SyncStatus? status,
    int? pendingCount,
    int? failedCount,
    int? conflictCount,
    DateTime? lastSyncAt,
    String? errorMessage,
  }) {
    _currentState = _currentState.copyWith(
      status: status,
      pendingCount: pendingCount,
      failedCount: failedCount,
      conflictCount: conflictCount,
      lastSyncAt: lastSyncAt,
      errorMessage: errorMessage,
    );
    _stateController.add(_currentState);
  }

  void dispose() {
    _stateController.close();
  }
}
