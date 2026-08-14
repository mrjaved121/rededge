import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:red_edge_app/app.dart';
import 'package:red_edge_app/di/injection.dart';
import 'core/storage/hive_service.dart';
import 'core/sync/background_sync.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);

  // ✅ Light status bar for login screen (dark icons on light background)
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark, // ← dark icons
      statusBarBrightness: Brightness.light, // ← iOS
    ),
  );

  await HiveService.init();
  await HiveService.openBoxes();

  setupGetIt();

  // Android-only: WorkManager periodically wakes the app to flush the
  // offline sync queue even if the installer never reopens it after
  // signal returns. iOS background fetch isn't wired up yet — see
  // core/sync/background_sync.dart for why.
  if (Platform.isAndroid) {
    registerBackgroundSync();
  }

  runApp(
    const ProviderScope(
      child: RedEdgeApp(),
    ),
  );
}
