import 'package:flutter/widgets.dart';
import 'package:workmanager/workmanager.dart';
import '../network/api_client.dart';
import '../network/network_info.dart';
import '../storage/hive_service.dart';
import '../storage/token_storage.dart';
import 'sync_manager.dart';
import '../network/api_config.dart';
import 'package:connectivity_plus/connectivity_plus.dart';

const String backgroundSyncTaskName = 'red_edge_background_sync';

/// Runs in a separate background isolate — Android WorkManager wakes the
/// app (or starts a headless one if it isn't running) roughly every 15
/// minutes and calls this. It has none of the app's in-memory state, so it
/// builds just enough of the DI graph to flush the offline queue, then
/// tears back down. This is what lets checklist steps and photos captured
/// while offline actually reach the server even if the installer never
/// reopens the app after signal comes back.
@pragma('vm:entry-point')
void backgroundSyncCallbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    WidgetsFlutterBinding.ensureInitialized();
    try {
      await HiveService.init();
      await HiveService.openBoxes();

      final tokenStorage = TokenStorage();
      if (!await tokenStorage.hasToken) return true; // not logged in

      final networkInfo = NetworkInfoImpl(Connectivity());
      final api = ApiClient(
        baseUrl: ApiConfig.baseUrl,
        tokenStorage: tokenStorage,
      );
      final syncManager = SyncManager(api: api, networkInfo: networkInfo);
      await syncManager.flush();
      return true;
    } catch (_) {
      // Let WorkManager retry on its own schedule rather than crash-looping.
      return false;
    }
  });
}

Future<void> registerBackgroundSync() async {
  await Workmanager().initialize(backgroundSyncCallbackDispatcher);
  await Workmanager().registerPeriodicTask(
    backgroundSyncTaskName,
    backgroundSyncTaskName,
    frequency: const Duration(minutes: 15), // Android's minimum interval
    constraints: Constraints(networkType: NetworkType.connected),
    existingWorkPolicy: ExistingWorkPolicy.keep,
  );
}
