import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:FolkTool/app/app_shell_screen.dart';
import 'package:FolkTool/core/config/app_theme.dart';
import 'package:FolkTool/core/logging/log_entry.dart';
import 'package:FolkTool/core/process/process_runner.dart';
import 'package:FolkTool/core/widgets/log_console.dart';
import 'package:FolkTool/features/device/models/device_info.dart';
import 'package:FolkTool/features/device/providers/device_provider.dart';
import 'package:FolkTool/features/device/services/device_service.dart';
import 'package:FolkTool/features/drivers/screens/driver_install_screen.dart';
import 'package:FolkTool/features/files/services/file_service.dart';
import 'package:FolkTool/features/patching/models/kp_version.dart';
import 'package:FolkTool/features/patching/models/patch_target.dart';
import 'package:FolkTool/features/patching/providers/patch_provider.dart';
import 'package:FolkTool/features/patching/providers/version_provider.dart';
import 'package:FolkTool/features/patching/services/kptools_service.dart';
import 'package:FolkTool/features/patching/services/safety_service.dart';
import 'package:FolkTool/features/patching/services/version_service.dart';
import 'package:FolkTool/features/settings/providers/locale_provider.dart';
import 'package:FolkTool/features/settings/providers/settings_provider.dart';
import 'package:FolkTool/features/settings/providers/theme_provider.dart';
import 'package:FolkTool/generated/l10n.dart';

const List<int> _androidMagicBytes = <int>[
  0x41,
  0x4E,
  0x44,
  0x52,
  0x4F,
  0x49,
  0x44,
  0x21,
  0x00,
  0x00,
  0x00,
  0x00,
];

class _StubProcessRunner implements ProcessRunner {
  final Future<ProcessResult> Function(
    String executable,
    List<String> arguments,
    String? workingDirectory,
  )
  _handler;

  _StubProcessRunner(this._handler);

  @override
  Future<ProcessResult> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Duration? timeout,
  }) {
    return _handler(executable, arguments, workingDirectory);
  }
}

class _TempFileService extends FileService {
  final Directory root;

  _TempFileService(this.root);

  @override
  Future<String> getOutputDirectory() async {
    final dir = Directory(p.join(root.path, 'out'));
    await dir.create(recursive: true);
    return dir.path;
  }

  @override
  Future<String> getBackupDirectory() async {
    final dir = Directory(p.join(root.path, 'backup'));
    await dir.create(recursive: true);
    return dir.path;
  }

  @override
  Future<String> getLogsDirectory() async {
    final dir = Directory(p.join(root.path, 'logs'));
    await dir.create(recursive: true);
    return dir.path;
  }

  @override
  Future<String> backupBootImage(String sourcePath) async {
    final dir = await getBackupDirectory();
    final dst = p.join(dir, 'backup_boot.img');
    await File(sourcePath).copy(dst);
    return dst;
  }

  @override
  Future<String> saveLogFile(String logContent) async {
    final dir = await getLogsDirectory();
    final dst = p.join(dir, 'session.log');
    await File(dst).writeAsString(logContent);
    return dst;
  }
}

class _ControlledVersionService extends VersionService {
  final Map<PatchTarget, Completer<List<KpVersion>>> completers = {
    PatchTarget.apatch: Completer<List<KpVersion>>(),
    PatchTarget.folkpatch: Completer<List<KpVersion>>(),
  };

  @override
  Future<List<KpVersion>> getAvailableVersions({required PatchTarget source}) {
    return completers[source]!.future;
  }

  @override
  Future<TargetToolchainSummary> getTargetSummary(PatchTarget target) async {
    return TargetToolchainSummary(
      target: target,
      packageName: target.packageName,
      repoUrl: 'https://github.com/example/repo',
      latestManagerVersion: '1.0',
      latestKpVersion: '0.13.9',
      kptoolsVersion: '0.13.9',
      kptoolsPath: '',
      kptoolsAvailable: true,
      defaultApkAvailable: true,
    );
  }
}

class _NoBinarySafetyService extends SafetyService {
  @override
  Future<PreflightResult> runPreflightChecks({
    required String bootImagePath,
    String? kpimgPath,
    String? kptoolsPathOverride,
    String minKernel = '3.18',
    String maxKernel = '6.15',
    List<String> kpmModules = const [],
    DeviceInfo? deviceInfo,
    int? batteryLevel,
    bool checkBinaries = true,
    bool checkImageMagic = false,
    bool requireConnectedDevice = false,
    int connectedDeviceCount = 1,
  }) {
    return super.runPreflightChecks(
      bootImagePath: bootImagePath,
      kpimgPath: kpimgPath,
      kptoolsPathOverride: kptoolsPathOverride,
      minKernel: minKernel,
      maxKernel: maxKernel,
      kpmModules: kpmModules,
      deviceInfo: deviceInfo,
      batteryLevel: batteryLevel,
      checkBinaries: false,
      checkImageMagic: checkImageMagic,
      requireConnectedDevice: requireConnectedDevice,
      connectedDeviceCount: connectedDeviceCount,
    );
  }
}

Widget _wrapWithApp({
  required Widget home,
  Locale locale = const Locale('en'),
  double textScale = 1.0,
  DeviceProvider? deviceProvider,
  PatchProvider? patchProvider,
  VersionProvider? versionProvider,
}) {
  final idleService = DeviceService(
    processRunner: _StubProcessRunner((_, args, _) async {
      if (args.contains('version') || args.contains('--version')) {
        return ProcessResult(1, 0, 'version 37.0.3-123456\n', '');
      }
      return ProcessResult(1, 0, 'List of devices attached\n', '');
    }),
    skipBinaryExistsCheck: true,
  );

  return MultiProvider(
    providers: [
      ChangeNotifierProvider(
        create: (_) =>
            deviceProvider ?? DeviceProvider(deviceService: idleService),
      ),
      ChangeNotifierProvider(create: (_) => patchProvider ?? PatchProvider()),
      ChangeNotifierProvider(
        create: (_) => LocaleProvider()..setLocale(locale.languageCode),
      ),
      ChangeNotifierProvider(create: (_) => SettingsProvider()),
      ChangeNotifierProvider(
        create: (_) => ThemeProvider()..setThemeMode(ThemeMode.light),
      ),
      ChangeNotifierProvider(
        create: (_) => versionProvider ?? VersionProvider(),
      ),
    ],
    child: Consumer2<LocaleProvider, ThemeProvider>(
      builder: (context, localeProv, themeProv, _) {
        return MaterialApp(
          locale: localeProv.locale,
          themeMode: themeProv.themeMode,
          theme: AppTheme.light(),
          darkTheme: AppTheme.dark(),
          localizationsDelegates: const [
            S.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('zh'), Locale('en')],
          builder: (context, child) {
            final data = MediaQuery.of(context);
            return MediaQuery(
              data: data.copyWith(textScaler: TextScaler.linear(textScale)),
              child: child!,
            );
          },
          home: home,
        );
      },
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'settings_auto_monitor': false,
      'settings_check_updates': false,
    });
    await S.load(const Locale('en'));
  });

  group('KpToolsService repack & KPM edge guards', () {
    Future<(Directory, File, KpVersion)> createFixture() async {
      final dir = await Directory.systemTemp.createTemp('kptools_audit_');
      final input = File(p.join(dir.path, 'boot.img'))
        ..writeAsBytesSync(_androidMagicBytes);
      final kpimg = File(p.join(dir.path, 'kpimg'))
        ..writeAsBytesSync([0x4B, 0x50, 0x00]);
      final kptools = File(p.join(dir.path, 'kptools.exe'))
        ..writeAsBytesSync([0x4D, 0x5A]);
      final ver = KpVersion(
        version: '0.13.9',
        kpimgPath: kpimg.path,
        kptoolsPath: kptools.path,
        source: PatchTarget.folkpatch,
      );
      return (dir, input, ver);
    }

    test('fails when kptools repack exits non-zero', () async {
      final (dir, input, ver) = await createFixture();
      try {
        final service = KpToolsService(
          processRunner: _StubProcessRunner((_, args, workDir) async {
            if (args.first == 'unpack') {
              File(p.join(workDir!, 'kernel')).writeAsBytesSync([1, 2, 3]);
              return ProcessResult(1, 0, '', '');
            }
            if (args.first == '-p') {
              File(
                p.join(workDir!, 'kernel_patched'),
              ).writeAsBytesSync([4, 5, 6]);
              return ProcessResult(1, 0, '', '');
            }
            if (args.first == 'repack') {
              return ProcessResult(1, 1, '', 'repack boom');
            }
            return ProcessResult(1, 0, '', '');
          }),
        );

        final res = await service.patchBootImage(
          inputPath: input.path,
          outputPath: p.join(dir.path, 'nested', 'out.img'),
          kpVersion: ver,
        );
        expect(res.success, isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('fails when repack outputs 0-byte new-boot.img', () async {
      final (dir, input, ver) = await createFixture();
      try {
        final service = KpToolsService(
          processRunner: _StubProcessRunner((_, args, workDir) async {
            if (args.first == 'unpack') {
              File(p.join(workDir!, 'kernel')).writeAsBytesSync([1, 2, 3]);
            } else if (args.first == '-p') {
              File(
                p.join(workDir!, 'kernel_patched'),
              ).writeAsBytesSync([4, 5, 6]);
            } else if (args.first == 'repack') {
              File(p.join(workDir!, 'new-boot.img')).writeAsBytesSync([]);
            }
            return ProcessResult(1, 0, '', '');
          }),
        );

        final res = await service.patchBootImage(
          inputPath: input.path,
          outputPath: p.join(dir.path, 'out.img'),
          kpVersion: ver,
        );
        expect(res.success, isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('fails when repack corrupts ANDROID! boot header magic', () async {
      final (dir, input, ver) = await createFixture();
      try {
        final service = KpToolsService(
          processRunner: _StubProcessRunner((_, args, workDir) async {
            if (args.first == 'unpack') {
              File(p.join(workDir!, 'kernel')).writeAsBytesSync([1, 2, 3]);
            } else if (args.first == '-p') {
              File(
                p.join(workDir!, 'kernel_patched'),
              ).writeAsBytesSync([4, 5, 6]);
            } else if (args.first == 'repack') {
              File(p.join(workDir!, 'new-boot.img')).writeAsBytesSync([
                0x00,
                0x11,
                0x22,
                0x33,
                0x44,
                0x55,
                0x66,
                0x77,
              ]);
            }
            return ProcessResult(1, 0, '', '');
          }),
        );

        final res = await service.patchBootImage(
          inputPath: input.path,
          outputPath: p.join(dir.path, 'out.img'),
          kpVersion: ver,
        );
        expect(res.success, isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test(
      'indexes duplicate KPM basenames and creates nested output directory',
      () async {
        final (dir, input, ver) = await createFixture();
        try {
          final modDirA = Directory(p.join(dir.path, 'a'))..createSync();
          final modDirB = Directory(p.join(dir.path, 'b'))..createSync();
          final modA = File(p.join(modDirA.path, 'mod.kpm'))
            ..writeAsBytesSync([1]);
          final modB = File(p.join(modDirB.path, 'mod.kpm'))
            ..writeAsBytesSync([2, 3]);
          late List<String> capturedPatchArgs;

          final service = KpToolsService(
            processRunner: _StubProcessRunner((_, args, workDir) async {
              if (args.first == 'unpack') {
                File(p.join(workDir!, 'kernel')).writeAsBytesSync([1, 2, 3]);
              } else if (args.first == '-p') {
                capturedPatchArgs = List<String>.from(args);
                expect(File(p.join(workDir!, '0_mod.kpm')).readAsBytesSync(), [
                  1,
                ]);
                expect(File(p.join(workDir, '1_mod.kpm')).readAsBytesSync(), [
                  2,
                  3,
                ]);
                File(
                  p.join(workDir, 'kernel_patched'),
                ).writeAsBytesSync([4, 5, 6]);
              } else if (args.first == 'repack') {
                File(
                  p.join(workDir!, 'new-boot.img'),
                ).writeAsBytesSync(_androidMagicBytes);
              }
              return ProcessResult(1, 0, '', '');
            }),
          );

          final nestedOut = p.join(dir.path, 'sub', 'dir', 'patched.img');
          final res = await service.patchBootImage(
            inputPath: input.path,
            outputPath: nestedOut,
            kpmModules: [modA.path, modB.path],
            kpVersion: ver,
          );
          expect(res.success, isTrue);
          expect(File(nestedOut).existsSync(), isTrue);
          expect(capturedPatchArgs, containsAllInOrder(['-M', '0_mod.kpm']));
          expect(capturedPatchArgs, containsAllInOrder(['-M', '1_mod.kpm']));
        } finally {
          await dir.delete(recursive: true);
        }
      },
    );
  });

  group('Provider race guards & PatchProvider safety', () {
    test(
      'VersionProvider ignores stale target responses on rapid switch',
      () async {
        final service = _ControlledVersionService();
        final provider = VersionProvider(versionService: service);

        provider.setTarget(PatchTarget.apatch);
        provider.setTarget(PatchTarget.folkpatch);

        final folkVer = KpVersion(
          id: 'folk-1',
          version: '0.13.9',
          kpimgPath: 'kpimg_folk',
          source: PatchTarget.folkpatch,
        );
        final apatchVer = KpVersion(
          id: 'apatch-1',
          version: '0.13.9',
          kpimgPath: 'kpimg_apatch',
          source: PatchTarget.apatch,
        );

        service.completers[PatchTarget.folkpatch]!.complete([folkVer]);
        await pumpEventQueue();
        expect(provider.currentTarget, PatchTarget.folkpatch);
        expect(provider.availableVersions.map((v) => v.id), ['folk-1']);

        // Late completion for stale target must be ignored.
        service.completers[PatchTarget.apatch]!.complete([apatchVer]);
        await pumpEventQueue();
        expect(provider.currentTarget, PatchTarget.folkpatch);
        expect(provider.availableVersions.map((v) => v.id), ['folk-1']);
      },
    );

    test(
      'LocaleProvider & ThemeProvider retain explicit choices over async load',
      () async {
        SharedPreferences.setMockInitialValues({
          'locale': 'en',
          'theme_mode': 'dark',
        });

        final localeProvider = LocaleProvider();
        final themeProvider = ThemeProvider();
        await localeProvider.setLocale('zh');
        await themeProvider.setThemeMode(ThemeMode.light);
        await pumpEventQueue();

        expect(localeProvider.locale, const Locale('zh'));
        expect(themeProvider.themeMode, ThemeMode.light);
      },
    );

    test(
      'PatchProvider clears backupFilePath, guards isRunning, and blocks fastbootd step flash',
      () async {
        final dir = await Directory.systemTemp.createTemp('patch_prov_audit_');
        try {
          final fileService = _TempFileService(dir);
          final inputBoot = File(p.join(dir.path, 'boot.img'))
            ..writeAsBytesSync(_androidMagicBytes);
          final kpimg = File(p.join(dir.path, 'kpimg'))
            ..writeAsBytesSync([0x4B, 0x50]);
          final kptools = File(p.join(dir.path, 'kptools.exe'))
            ..writeAsBytesSync([0x4D, 0x5A]);

          final flashCommands = <String>[];
          final deviceService = DeviceService(
            processRunner: _StubProcessRunner((exe, args, _) async {
              if (exe.endsWith('adb.exe')) {
                if (args.length == 1 && args[0] == 'devices') {
                  return ProcessResult(1, 0, 'List of devices attached\n', '');
                }
              }
              if (exe.endsWith('fastboot.exe')) {
                if (args.first == 'devices') {
                  return ProcessResult(1, 0, 'SER123\tfastboot\n', '');
                }
                if (args.contains('is-userspace')) {
                  return ProcessResult(
                    1,
                    0,
                    '',
                    'is-userspace: yes\nFinished.',
                  );
                }
                if (args.contains('unlocked')) {
                  return ProcessResult(1, 0, '', 'unlocked: yes\nFinished.');
                }
                if (args.contains('flash')) {
                  flashCommands.add(args.join(' '));
                }
              }
              return ProcessResult(1, 0, '', '');
            }),
            skipBinaryExistsCheck: true,
          );
          final deviceProvider = DeviceProvider(deviceService: deviceService);
          await deviceProvider.refreshDevices();
          expect(deviceProvider.hasFastbootdDevice, isTrue);

          final gate = Completer<void>();
          final kpToolsService = KpToolsService(
            processRunner: _StubProcessRunner((_, args, workDir) async {
              if (args.first == 'unpack') {
                File(p.join(workDir!, 'kernel')).writeAsBytesSync([1, 2, 3]);
              } else if (args.first == '-p') {
                await gate.future;
                File(
                  p.join(workDir!, 'kernel_patched'),
                ).writeAsBytesSync([4, 5, 6]);
              } else if (args.first == 'repack') {
                File(
                  p.join(workDir!, 'new-boot.img'),
                ).writeAsBytesSync(_androidMagicBytes);
              }
              return ProcessResult(1, 0, '', '');
            }),
          );

          final versionService = _ControlledVersionService();
          versionService.completers[PatchTarget.folkpatch]!.complete([
            KpVersion(
              id: 'test-ver',
              version: '0.13.9',
              kpimgPath: kpimg.path,
              kptoolsPath: kptools.path,
              source: PatchTarget.folkpatch,
            ),
          ]);
          final versionProvider = VersionProvider(
            versionService: versionService,
          );
          await versionProvider.loadVersions();

          final patchProvider = PatchProvider(
            kptoolsService: kpToolsService,
            fileService: fileService,
            safetyService: _NoBinarySafetyService(),
          );

          patchProvider.setSelectedFile(inputBoot.path);
          final patchFuture = patchProvider.patchOnly(versionProvider);
          await pumpEventQueue();
          expect(patchProvider.isRunning, isTrue);

          // Mutators must be ignored while running.
          patchProvider.setSelectedFile(p.join(dir.path, 'other.img'));
          patchProvider.clearLogs();
          patchProvider.reset();
          expect(patchProvider.selectedFilePath, inputBoot.path);
          expect(patchProvider.isRunning, isTrue);

          gate.complete();
          expect(await patchFuture, isTrue);
          expect(patchProvider.patchedFilePath, isNotNull);

          // Step-by-Step flash must block userspace fastbootd via preflight.
          final flashed = await patchProvider.flashPatchedBootOnDevice(
            deviceProvider,
          );
          expect(flashed, isFalse);
          expect(flashCommands, isEmpty);
          expect(
            patchProvider.lastError?.title,
            S.current.errTitleFastbootdBlocked,
          );

          // Running startQuickPatch while in fastbootd aborts in preflight without touching backup/flash.
          patchProvider.reset();
          patchProvider.setSelectedFile(inputBoot.path);
          await patchProvider.startQuickPatch(deviceProvider, versionProvider);
          expect(flashCommands, isEmpty);
          expect(patchProvider.backupFilePath, isNull);
          expect(
            patchProvider.lastError?.title,
            S.current.errTitleFastbootdBlocked,
          );

          // A real fastboot bootloader run backs up boot before failing/cancelling,
          // and setSelectedFile / reset clear that stale backupFilePath.
          final bootloaderService = DeviceService(
            processRunner: _StubProcessRunner((exe, args, _) async {
              if (exe.endsWith('fastboot.exe')) {
                if (args.first == 'devices') {
                  return ProcessResult(1, 0, 'SER123\tfastboot\n', '');
                }
                if (args.contains('is-userspace')) {
                  return ProcessResult(1, 0, '', 'is-userspace: no\nFinished.');
                }
                if (args.contains('unlocked')) {
                  return ProcessResult(1, 0, '', 'unlocked: yes\nFinished.');
                }
                if (args.contains('fetch')) {
                  return ProcessResult(1, 1, '', 'fetch not supported');
                }
              }
              return ProcessResult(1, 1, '', 'mock failure');
            }),
            skipBinaryExistsCheck: true,
          );
          final bootloaderProvider = DeviceProvider(
            deviceService: bootloaderService,
          );
          await bootloaderProvider.refreshDevices();
          patchProvider.reset();
          patchProvider.setSelectedFile(inputBoot.path);
          await patchProvider.startQuickPatch(
            bootloaderProvider,
            versionProvider,
          );
          expect(patchProvider.backupFilePath, isNotNull);

          // Selecting another file or resetting must clear stale backupFilePath.
          patchProvider.setSelectedFile(inputBoot.path);
          expect(patchProvider.backupFilePath, isNull);
          patchProvider.reset();
          expect(patchProvider.backupFilePath, isNull);
        } finally {
          await dir.delete(recursive: true);
        }
      },
    );
  });

  group('UI regression guards', () {
    testWidgets(
      'DriverInstallScreen uses localized driver title in confirm dialog and blocks unsigned drivers',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          _wrapWithApp(home: const DriverInstallScreen()),
        );
        await tester.pumpAndSettle();

        // Unsigned blocked drivers display explicit security block notice.
        expect(
          find.text(S.current.driverBlockedUnsignedNotice),
          findsNWidgets(2),
        );

        // Tapping first signed/legacy driver opens dialog with localized title (not raw key).
        final installBtn = find.text(S.current.installDriver).first;
        await tester.ensureVisible(installBtn);
        await tester.tap(installBtn);
        await tester.pumpAndSettle();

        expect(
          find.text(
            S.current.driverInstallConfirmTitle(S.current.qualcommDriver64),
          ),
          findsOneWidget,
        );
        expect(find.textContaining('qualcommDriver64'), findsNothing);
      },
    );

    testWidgets(
      'AppShellScreen Ctrl+2 shortcut navigates and LogConsole search TextField accepts typing',
      (tester) async {
        tester.view.physicalSize = const Size(1390, 938);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final versionService = _ControlledVersionService();
        versionService.completers[PatchTarget.folkpatch]!.complete([]);
        versionService.completers[PatchTarget.apatch]!.complete([]);
        final versionProvider = VersionProvider(versionService: versionService);
        await versionProvider.loadVersions();
        final patchProvider = PatchProvider()
          ..addLogEntryForTest(LogLevel.info, 'boot ready');

        await tester.pumpWidget(
          _wrapWithApp(
            home: const AppShellScreen(),
            patchProvider: patchProvider,
            versionProvider: versionProvider,
          ),
        );
        await tester.pumpAndSettle();

        // Switch to One-Click Flash via Ctrl+2 shortcut.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.digit2);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.digit2);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(find.byType(LogConsole), findsOneWidget);

        // Focus the LogConsole search field and enter text cleanly.
        final searchField = find.byType(TextField).first;
        await tester.ensureVisible(searchField);
        await tester.tap(searchField);
        await tester.enterText(searchField, 'boot');
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('boot'), findsOneWidget);
      },
    );
  });
}
