import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../generated/l10n.dart';
import '../../device/providers/device_provider.dart';
import '../../settings/providers/settings_provider.dart';
import '../providers/patch_provider.dart';

/// Exports the current [PatchProvider] log history and displays a confirmation snackbar.
Future<void> exportPatchLogs(BuildContext context) async {
  final l10n = S.of(context);
  final path = await context.read<PatchProvider>().exportLogs();
  if (context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(l10n.logsSaved(path))));
  }
}

/// Exports a redaction-aware diagnostic bundle and displays a confirmation snackbar.
Future<void> exportPatchDiagnostics(BuildContext context) async {
  final l10n = S.of(context);
  final patchProvider = context.read<PatchProvider>();
  final device = context.read<DeviceProvider>().currentDevice;
  final redact = context.read<SettingsProvider>().redactDiagnostics;
  final path = await patchProvider.exportDiagnostics(
    deviceInfo: device,
    redact: redact,
  );
  if (context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(l10n.diagnosticsSaved(path))));
  }
}