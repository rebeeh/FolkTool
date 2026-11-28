import 'dart:async';
import 'package:flutter/foundation.dart';
import '../../../core/config/app_config.dart';
import '../../../core/l10n/l10n_helper.dart';
import '../../../core/providers/safe_change_notifier.dart';
import '../models/device_info.dart';
import '../services/device_service.dart';

enum DeviceConnectionState {
  disconnected,
  adbConnected,
  adbUnauthorized,
  adbOffline,
  multipleDevices,
  fastbootConnected,
  fastbootdConnected,
  unsupportedMode,
  error,
  checking,
}

enum ClientType { apatch, folkpatch }

class ClientInstallStatus {
  final ClientType type;
  final bool installed;
  final bool installing;

  const ClientInstallStatus({
    required this.type,
    required this.installed,
    this.installing = false,
  });

  ClientInstallStatus copyWith({
    ClientType? type,
    bool? installed,
    bool? installing,
  }) {
    return ClientInstallStatus(
      type: type ?? this.type,
      installed: installed ?? this.installed,
      installing: installing ?? this.installing,
    );
  }
}

class _CachedDeviceProps {
  final String? model;
  final String? androidVersion;
  final String? kernelVersion;

  const _CachedDeviceProps({
    this.model,
    this.androidVersion,
    this.kernelVersion,
  });
}

class DeviceProvider extends ChangeNotifier with SafeChangeNotifierMixin {
  final DeviceService _deviceService;

  DeviceProvider({DeviceService? deviceService})
    : _deviceService = deviceService ?? DeviceService();

  DeviceConnectionState _connectionState = DeviceConnectionState.disconnected;
  List<DeviceInfo> _adbDevices = [];
  List<DeviceInfo> _fastbootDevices = [];
  String? _selectedSerial;
  bool _isChecking = false;
  bool _isManualChecking = false;
  bool _isOperationLocked = false;
  Timer? _monitorTimer;
  String? _errorMessage;
  bool _driverInstalled = false;
  ToolchainDiagnostics? _toolchainDiagnostics;

  // Per-serial caches avoid repeating static property/fastboot queries every poll tick.
  final Map<String, _CachedDeviceProps> _adbMetadataCache = {};
  final Map<String, ({int? level, DateTime queriedAt})> _batteryCache = {};
  final Map<String, bool> _fastbootUnlockCache = {};
  final Map<String, bool> _fastbootdCache = {};
  String? _lastClientCheckSerial;

  ClientInstallStatus _apatchStatus = const ClientInstallStatus(
    type: ClientType.apatch,
    installed: false,
  );
  ClientInstallStatus _folkpatchStatus = const ClientInstallStatus(
    type: ClientType.folkpatch,
    installed: false,
  );
  bool _isCheckingClients = false;
  bool _isManualCheckingClients = false;

  DeviceConnectionState get connectionState => _connectionState;
  List<DeviceInfo> get adbDevices => _adbDevices;
  List<DeviceInfo> get fastbootDevices => _fastbootDevices;
  List<DeviceInfo> get authorizedAdbDevices =>
      _adbDevices.where((d) => d.isAuthorizedAdb).toList();
  List<DeviceInfo> get unauthorizedAdbDevices =>
      _adbDevices.where((d) => d.state == DeviceState.unauthorized).toList();
  List<DeviceInfo> get offlineAdbDevices =>
      _adbDevices.where((d) => d.state == DeviceState.offline).toList();
  List<DeviceInfo> get unsupportedDevices => _adbDevices
      .where(
        (d) =>
            d.state == DeviceState.recovery ||
            d.state == DeviceState.sideload ||
            d.state == DeviceState.unsupported,
      )
      .toList();
  String? get selectedSerial => _selectedSerial;
  bool get isChecking => _isChecking;
  bool get isManualChecking => _isManualChecking;
  bool get isOperationLocked => _isOperationLocked;
  String? get errorMessage => _errorMessage;
  String? get lastRawError => _deviceService.lastRawError;
  bool get driverInstalled => _driverInstalled;
  ToolchainDiagnostics? get toolchainDiagnostics => _toolchainDiagnostics;
  bool get hasAdbDevice => authorizedAdbDevices.isNotEmpty;
  bool get hasFastbootDevice =>
      _fastbootDevices.any((d) => d.state == DeviceState.fastboot);
  bool get hasFastbootdDevice =>
      _fastbootDevices.any((d) => d.state == DeviceState.fastbootd);

  bool get hasMultipleDevices {
    if (_selectedSerial != null) {
      final matchesSelected =
          _fastbootDevices.any((d) => d.serial == _selectedSerial) ||
          authorizedAdbDevices.any((d) => d.serial == _selectedSerial);
      if (matchesSelected) return false;
    }
    return _fastbootDevices.length > 1 ||
        authorizedAdbDevices.length > 1 ||
        (_adbDevices.length > 1 && _selectedSerial == null);
  }

  DeviceInfo? get selectedTargetDevice {
    if (_selectedSerial != null) {
      for (final d in _fastbootDevices) {
        if (d.serial == _selectedSerial) return d;
      }
      for (final d in authorizedAdbDevices) {
        if (d.serial == _selectedSerial) return d;
      }
    }
    if (_fastbootDevices.length == 1) return _fastbootDevices.first;
    if (authorizedAdbDevices.length == 1) return authorizedAdbDevices.first;
    return null;
  }

  DeviceInfo? get currentDevice =>
      selectedTargetDevice ??
      (_fastbootDevices.isNotEmpty
          ? _fastbootDevices.first
          : (_adbDevices.isNotEmpty ? _adbDevices.first : null));

  void selectDevice(String? serial) {
    _selectedSerial = serial;
    _updateConnectionState();
    notifyListeners();
  }

  void setOperationLocked(bool locked) {
    _isOperationLocked = locked;
    notifyListeners();
  }

  ClientInstallStatus get apatchStatus => _apatchStatus;
  ClientInstallStatus get folkpatchStatus => _folkpatchStatus;
  bool get isCheckingClients => _isCheckingClients;
  bool get isManualCheckingClients => _isManualCheckingClients;
  bool get hasAnyClientInstalled =>
      _apatchStatus.installed || _folkpatchStatus.installed;

  Future<void> checkDriver() async {
    debugPrint('[DriverCheck] ADB Path: ${AppConfig.adbPath}');
    debugPrint('[DriverCheck] Fastboot Path: ${AppConfig.fastbootPath}');
    await refreshToolchainDiagnostics();
    debugPrint(
      '[DriverCheck] Ready=$_driverInstalled '
      '(adb=${_toolchainDiagnostics?.adbVersion ?? 'missing'}, '
      'fastboot=${_toolchainDiagnostics?.fastbootVersion ?? 'missing'})',
    );
  }

  Future<void> refreshToolchainDiagnostics() async {
    _toolchainDiagnostics = await _deviceService.getToolchainDiagnostics();
    final diag = _toolchainDiagnostics;
    _driverInstalled =
        diag != null &&
        diag.adbExists &&
        diag.adbVersion != null &&
        diag.fastbootExists &&
        diag.fastbootVersion != null;
    notifyListeners();
  }

  void _updateConnectionState() {
    if (hasMultipleDevices) {
      _connectionState = DeviceConnectionState.multipleDevices;
    } else if (_fastbootDevices.isNotEmpty) {
      final target = selectedTargetDevice ?? _fastbootDevices.first;
      _connectionState = target.isFastbootd
          ? DeviceConnectionState.fastbootdConnected
          : DeviceConnectionState.fastbootConnected;
    } else if (authorizedAdbDevices.isNotEmpty) {
      _connectionState = DeviceConnectionState.adbConnected;
    } else if (unauthorizedAdbDevices.isNotEmpty) {
      _connectionState = DeviceConnectionState.adbUnauthorized;
    } else if (offlineAdbDevices.isNotEmpty) {
      _connectionState = DeviceConnectionState.adbOffline;
    } else if (unsupportedDevices.isNotEmpty) {
      _connectionState = DeviceConnectionState.unsupportedMode;
    } else {
      _connectionState = DeviceConnectionState.disconnected;
    }
  }

  String _snapshotSignature() {
    final adbSig = _adbDevices
        .map(
          (d) =>
              '${d.serial}:${d.state.name}:${d.model}:${d.batteryLevel}:${d.androidVersion}:${d.kernelVersion}',
        )
        .join(',');
    final fbSig = _fastbootDevices
        .map((d) => '${d.serial}:${d.state.name}:${d.bootloaderUnlocked}')
        .join(',');
    return '$_connectionState|$_selectedSerial|$_errorMessage|$adbSig|$fbSig';
  }

  void _pruneDisconnectedCaches() {
    final activeAdbSerials = _adbDevices.map((d) => d.serial).toSet();
    final activeFbSerials = _fastbootDevices.map((d) => d.serial).toSet();
    _adbMetadataCache.removeWhere(
      (serial, _) => !activeAdbSerials.contains(serial),
    );
    _batteryCache.removeWhere(
      (serial, _) => !activeAdbSerials.contains(serial),
    );
    _fastbootUnlockCache.removeWhere(
      (serial, _) => !activeFbSerials.contains(serial),
    );
    _fastbootdCache.removeWhere(
      (serial, _) => !activeFbSerials.contains(serial),
    );
    if (_lastClientCheckSerial != null &&
        !activeAdbSerials.contains(_lastClientCheckSerial)) {
      _lastClientCheckSerial = null;
    }
  }

  Future<void> _pollDevices({bool forceBatteryRefresh = false}) async {
    final results = await Future.wait([
      _deviceService.getAdbDevices(onLog: (line) => debugPrint('[ADB] $line')),
      _deviceService.getFastbootDevices(
        onLog: (line) => debugPrint('[Fastboot] $line'),
      ),
    ]);

    _adbDevices = results[0];
    _fastbootDevices = results[1];
    _pruneDisconnectedCaches();

    if (_selectedSerial != null) {
      final stillPresent =
          _adbDevices.any((d) => d.serial == _selectedSerial) ||
          _fastbootDevices.any((d) => d.serial == _selectedSerial);
      if (!stillPresent) {
        _selectedSerial = null;
      }
    }

    final target = selectedTargetDevice;
    if (target != null && target.isAuthorizedAdb) {
      final cachedProps = _adbMetadataCache[target.serial];
      final cachedBattery = _batteryCache[target.serial];
      final now = DateTime.now();
      final shouldQueryBattery =
          forceBatteryRefresh ||
          cachedBattery == null ||
          now.difference(cachedBattery.queriedAt) >=
              const Duration(seconds: 15);

      final DeviceInfo enriched;
      if (cachedProps != null && !shouldQueryBattery) {
        enriched = target.copyWith(
          model: cachedProps.model ?? target.model,
          androidVersion: cachedProps.androidVersion ?? target.androidVersion,
          kernelVersion: cachedProps.kernelVersion ?? target.kernelVersion,
          batteryLevel: cachedBattery.level ?? target.batteryLevel,
        );
      } else {
        enriched = await _deviceService.queryAdbDeviceDetails(
          target.copyWith(
            model: cachedProps?.model ?? target.model,
            androidVersion:
                cachedProps?.androidVersion ?? target.androidVersion,
            kernelVersion: cachedProps?.kernelVersion ?? target.kernelVersion,
            batteryLevel: cachedBattery?.level ?? target.batteryLevel,
          ),
          includeStaticProperties: cachedProps == null,
        );
        if (cachedProps == null &&
            (enriched.model != null ||
                enriched.androidVersion != null ||
                enriched.kernelVersion != null)) {
          _adbMetadataCache[target.serial] = _CachedDeviceProps(
            model: enriched.model,
            androidVersion: enriched.androidVersion,
            kernelVersion: enriched.kernelVersion,
          );
        }
        _batteryCache[target.serial] = (
          level: enriched.batteryLevel,
          queriedAt: now,
        );
      }
      final idx = _adbDevices.indexWhere((d) => d.serial == target.serial);
      if (idx != -1) {
        _adbDevices[idx] = enriched;
      }
    } else if (target != null && target.isAnyFastboot) {
      var isUserspace = _fastbootdCache[target.serial];
      if (isUserspace == null && !target.isFastbootd) {
        isUserspace = await _deviceService.isUserspaceFastbootd(
          serial: target.serial,
        );
        _fastbootdCache[target.serial] = isUserspace;
      }
      var unlocked = _fastbootUnlockCache[target.serial];
      if (unlocked == null) {
        unlocked = await _deviceService.queryBootloaderUnlocked(
          serial: target.serial,
        );
        if (unlocked != null) {
          _fastbootUnlockCache[target.serial] = unlocked;
        }
      }
      final idx = _fastbootDevices.indexWhere((d) => d.serial == target.serial);
      if (idx != -1) {
        _fastbootDevices[idx] = _fastbootDevices[idx].copyWith(
          state: (isUserspace == true || _fastbootDevices[idx].isFastbootd)
              ? DeviceState.fastbootd
              : DeviceState.fastboot,
          bootloaderUnlocked:
              unlocked ?? _fastbootDevices[idx].bootloaderUnlocked,
        );
      }
    }

    _updateConnectionState();

    if (hasAdbDevice) {
      final activeSerial = selectedTargetDevice?.serial;
      if (activeSerial != null && activeSerial != _lastClientCheckSerial) {
        await checkInstalledClients();
      }
    }
  }

  /// Active operation polling method used by [PatchProvider] during flashing flows.
  Future<void> pollDuringOperation() async {
    if (_isChecking) return;
    _isChecking = true;
    try {
      await _pollDevices();
    } finally {
      _isChecking = false;
      notifyListeners();
    }
  }

  /// Background poll; notifies listeners only when observable device state changes.
  Future<void> refreshDevices() async {
    if (_isChecking || _isOperationLocked) return;

    final beforeSig = _snapshotSignature();
    _isChecking = true;

    try {
      _errorMessage = null;
      await _pollDevices();
    } catch (e) {
      _errorMessage = e.toString();
      _connectionState = DeviceConnectionState.error;
    } finally {
      _isChecking = false;
    }

    if (_snapshotSignature() != beforeSig) {
      notifyListeners();
    }
  }

  /// Explicit user-triggered refresh showing a loading indicator.
  Future<void> manualRefreshDevices() async {
    if (_isChecking || _isManualChecking || _isOperationLocked) return;

    _isChecking = true;
    _isManualChecking = true;
    _errorMessage = null;
    notifyListeners();

    try {
      await _pollDevices(forceBatteryRefresh: true);
    } catch (e) {
      _errorMessage = e.toString();
      _connectionState = DeviceConnectionState.error;
    } finally {
      _isChecking = false;
      _isManualChecking = false;
      notifyListeners();
    }
  }

  void startMonitoring({Duration interval = const Duration(seconds: 3)}) {
    stopMonitoring();
    refreshDevices();
    _monitorTimer = Timer.periodic(interval, (_) => refreshDevices());
  }

  void stopMonitoring() {
    _monitorTimer?.cancel();
    _monitorTimer = null;
  }

  Future<bool> rebootToFastboot() async {
    if (!hasAdbDevice) return false;
    final serial = selectedTargetDevice?.serial;

    final success = await _deviceService.rebootToFastboot(
      serial: serial,
      onLog: (line) => debugPrint('[Reboot] $line'),
    );

    if (!success) return false;

    await Future.delayed(const Duration(seconds: 2));
    await waitForFastboot(expectedSerial: serial);
    return hasFastbootDevice;
  }

  Future<bool> rebootFastbootdToBootloader() async {
    if (!hasFastbootdDevice) return false;
    final serial = selectedTargetDevice?.serial;
    final ok = await _deviceService.rebootFastbootdToBootloader(
      serial: serial,
      onLog: (line) => debugPrint('[RebootBootloader] $line'),
    );
    if (ok) {
      _fastbootdCache.remove(serial);
      await Future.delayed(const Duration(seconds: 2));
      await waitForFastboot(expectedSerial: serial);
    }
    return ok;
  }

  Future<bool> waitForFastboot({
    Duration timeout = const Duration(seconds: 60),
    String? expectedSerial,
  }) async {
    final device = await _deviceService.waitForFastbootDevice(
      timeout: timeout,
      expectedSerial: expectedSerial ?? _selectedSerial,
      onLog: (line) => debugPrint('[WaitFastboot] $line'),
    );

    if (device != null) {
      final isUserspace = await _deviceService.isUserspaceFastbootd(
        serial: device.serial,
      );
      final normalized = isUserspace
          ? device.copyWith(state: DeviceState.fastbootd)
          : device;
      _fastbootDevices = [normalized];
      _selectedSerial = normalized.serial;
      _connectionState = normalized.isFastbootd
          ? DeviceConnectionState.fastbootdConnected
          : DeviceConnectionState.fastbootConnected;
      notifyListeners();
      return normalized.state == DeviceState.fastboot;
    }
    return false;
  }

  Future<bool> flashBoot(
    String imagePath, {
    void Function(String)? onLog,
  }) async {
    if (!hasFastbootDevice) return false;

    return _deviceService.flashBoot(
      imagePath,
      serial: selectedTargetDevice?.serial,
      onLog: onLog ?? (line) => debugPrint('[Flash] $line'),
    );
  }

  Future<String?> getActiveSlot({void Function(String)? onLog}) async {
    if (!hasFastbootDevice) return null;
    return _deviceService.getActiveSlot(
      serial: selectedTargetDevice?.serial,
      onLog: onLog,
    );
  }

  Future<bool> backupBoot(
    String outputPath, {
    void Function(String)? onLog,
  }) async {
    if (!hasFastbootDevice) return false;

    return _deviceService.backupBoot(
      outputPath,
      serial: selectedTargetDevice?.serial,
      onLog: onLog ?? (line) => debugPrint('[Backup] $line'),
    );
  }

  Future<bool> rebootDevice({void Function(String)? onLog}) async {
    if (!hasFastbootDevice) return false;

    return _deviceService.rebootDevice(
      serial: selectedTargetDevice?.serial,
      onLog: onLog ?? (line) => debugPrint('[Reboot] $line'),
    );
  }

  Future<void> _performClientCheck() async {
    final serial = selectedTargetDevice?.serial;
    final installed = await _deviceService.checkInstalledPackages(
      const {AppConfig.apatchPackageName, AppConfig.folkpatchPackageName},
      serial: serial,
      onLog: (line) => debugPrint('[ClientCheck] $line'),
    );

    final apatchInstalled = installed.contains(AppConfig.apatchPackageName);
    final folkpatchInstalled = installed.contains(
      AppConfig.folkpatchPackageName,
    );

    _apatchStatus = ClientInstallStatus(
      type: ClientType.apatch,
      installed: apatchInstalled,
    );
    _folkpatchStatus = ClientInstallStatus(
      type: ClientType.folkpatch,
      installed: folkpatchInstalled,
    );
    _lastClientCheckSerial = serial;

    debugPrint(
      '[ClientCheck] APatch: $apatchInstalled, FolkPatch: $folkpatchInstalled',
    );
  }

  /// Checks installed APatch / FolkPatch clients in one single ADB query.
  Future<void> checkInstalledClients() async {
    if (!hasAdbDevice || _isCheckingClients) return;

    _isCheckingClients = true;
    notifyListeners();

    try {
      await _performClientCheck();
    } catch (e) {
      debugPrint('[ClientCheck] Error: $e');
    } finally {
      _isCheckingClients = false;
      notifyListeners();
    }
  }

  Future<void> manualRefreshClients() async {
    if (!hasAdbDevice || _isCheckingClients || _isManualCheckingClients) return;

    _isCheckingClients = true;
    _isManualCheckingClients = true;
    notifyListeners();

    try {
      await _performClientCheck();
    } catch (e) {
      debugPrint('[ClientCheck] Error: $e');
    } finally {
      _isCheckingClients = false;
      _isManualCheckingClients = false;
      notifyListeners();
    }
  }

  Future<bool> installClient(
    ClientType type, {
    void Function(String)? onLog,
  }) async {
    if (!hasAdbDevice) {
      onLog?.call(appL10n.logNoAdbDevice);
      return false;
    }

    if (type == ClientType.apatch) {
      _apatchStatus = _apatchStatus.copyWith(installing: true);
    } else {
      _folkpatchStatus = _folkpatchStatus.copyWith(installing: true);
    }
    notifyListeners();

    final serial = selectedTargetDevice?.serial;
    bool success;
    if (type == ClientType.apatch) {
      success = await _deviceService.installAPatch(
        serial: serial,
        onLog: onLog,
      );
      _apatchStatus = ClientInstallStatus(
        type: ClientType.apatch,
        installed: success,
        installing: false,
      );
    } else {
      success = await _deviceService.installFolkPatch(
        serial: serial,
        onLog: onLog,
      );
      _folkpatchStatus = ClientInstallStatus(
        type: ClientType.folkpatch,
        installed: success,
        installing: false,
      );
    }

    notifyListeners();
    return success;
  }

  @override
  void dispose() {
    stopMonitoring();
    super.dispose();
  }
}