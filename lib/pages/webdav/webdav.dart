import 'dart:convert';

import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/common/widgets/pair.dart';
import 'package:PiliPlus/services/download/watch_progress_backup.dart';
import 'package:PiliPlus/utils/device_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:webdav_client/webdav_client.dart' as webdav;

typedef _WebDavConfig = ({
  String uri,
  String username,
  String password,
  String directory,
});

class WebDav {
  _WebDavConfig? _clientConfig;
  webdav.Client? _client;

  WebDav._internal();
  static final WebDav _instance = WebDav._internal();
  factory WebDav() => _instance;

  _WebDavConfig _getConfig() {
    String directory = Pref.webdavDirectory;
    if (!directory.endsWith('/')) {
      directory += '/';
    }
    return (
      uri: Pref.webdavUri,
      username: Pref.webdavUsername,
      password: Pref.webdavPassword,
      directory: '$directory${Constants.appName}',
    );
  }

  Future<webdav.Client> _connect(
    _WebDavConfig config, {
    bool force = false,
  }) async {
    final cachedClient = _client;
    if (!force && cachedClient != null && _clientConfig == config) {
      return cachedClient;
    }

    final client =
        webdav.newClient(
            config.uri,
            user: config.username,
            password: config.password,
          )
          ..setHeaders({'accept-charset': 'utf-8'})
          ..setConnectTimeout(12000)
          ..setReceiveTimeout(12000)
          ..setSendTimeout(12000);

    await client.mkdirAll(config.directory);
    _clientConfig = config;
    _client = client;
    return client;
  }

  Future<Pair<bool, String?>> init() async {
    try {
      await _connect(_getConfig(), force: true);

      return Pair(first: true, second: null);
    } catch (e) {
      return Pair(first: false, second: e.toString());
    }
  }

  String _getFileName() {
    return 'piliplus_settings_${DeviceUtils.platformName}.json';
  }

  Future<void> backup() async {
    // Keep the payload bound to the same settings snapshot as the connection.
    final config = _getConfig();
    final data = GStorage.exportAllSettings();
    final webdav.Client client;
    try {
      client = await _connect(config);
    } catch (e) {
      SmartDialog.showToast('备份失败，请检查配置: $e');
      return;
    }
    try {
      final path = '${config.directory}/${_getFileName()}';
      try {
        await client.remove(path);
      } catch (_) {}
      await client.write(path, utf8.encode(data));
      SmartDialog.showToast('备份成功');
    } catch (e) {
      SmartDialog.showToast('备份失败: $e');
    }
  }

  Future<void> restore() async {
    final config = _getConfig();
    final webdav.Client client;
    try {
      client = await _connect(config);
    } catch (e) {
      SmartDialog.showToast('恢复失败，请检查配置: $e');
      return;
    }
    try {
      final path = '${config.directory}/${_getFileName()}';
      final data = await client.read(path);
      await GStorage.importAllSettings(utf8.decode(data));
      SmartDialog.showToast('恢复成功');
    } catch (e) {
      SmartDialog.showToast('恢复失败: $e');
    }
  }

  /// Backs up offline watch progress to an independent remote snapshot file.
  ///
  /// Reads and merges any existing remote snapshot first so multiple devices do
  /// not overwrite each other's progress, then stages and verifies a temporary
  /// snapshot before overwriting the final remote file without pre-deleting it.
  Future<void> backupWatchProgress() async {
    final config = _getConfig();
    final webdav.Client client;
    try {
      client = await _connect(config);
    } catch (e) {
      SmartDialog.showToast('备份观看进度失败，请检查 WebDAV 配置: $e');
      return;
    }

    final finalPath = '${config.directory}/${WatchProgressBackup.remoteFileName}';
    final tempPath =
        '${config.directory}/${WatchProgressBackup.remoteTempFileName}';

    try {
      final local = WatchProgressBackup.snapshotBox(GStorage.watchProgress);
      Map<String, int> remote = const {};
      var mergedRemote = false;

      try {
        final existingBytes = await client.read(finalPath);
        remote = WatchProgressBackup.decode(utf8.decode(existingBytes));
        mergedRemote = true;
      } on FormatException catch (e) {
        SmartDialog.showToast('远端观看进度快照校验失败，已取消覆盖: ${e.message}');
        return;
      } catch (_) {
        // Remote file does not exist yet or cannot be read as an existing file.
      }

      final combined = mergedRemote
          ? WatchProgressBackup.combineSnapshots(remote, local)
          : local;
      final payload = WatchProgressBackup.encode(combined);
      final encodedBytes = utf8.encode(payload);

      // Stage to a temporary file and read back to verify integrity before
      // updating the live snapshot. Never pre-delete the live snapshot.
      await client.write(tempPath, encodedBytes);
      final stagedBytes = await client.read(tempPath);
      final verified = WatchProgressBackup.decode(utf8.decode(stagedBytes));
      if (verified.length != combined.length) {
        throw const FormatException('临时快照校验条数不一致');
      }

      await client.write(finalPath, encodedBytes);
      try {
        await client.remove(tempPath);
      } catch (_) {}

      SmartDialog.showToast(
        mergedRemote
            ? '观看进度备份成功（合并远端后共 ${combined.length} 条）'
            : '观看进度备份成功（共 ${combined.length} 条）',
      );
    } catch (e) {
      SmartDialog.showToast('备份观看进度失败: $e');
    }
  }

  /// Downloads, validates, and non-destructively merges the remote watch
  /// progress snapshot into local storage.
  Future<void> restoreWatchProgress() async {
    final config = _getConfig();
    final webdav.Client client;
    try {
      client = await _connect(config);
    } catch (e) {
      SmartDialog.showToast('恢复观看进度失败，请检查 WebDAV 配置: $e');
      return;
    }

    try {
      final path = '${config.directory}/${WatchProgressBackup.remoteFileName}';
      final bytes = await client.read(path);
      final incoming = WatchProgressBackup.decode(utf8.decode(bytes));
      final result = await WatchProgressBackup.mergeIntoBox(
        GStorage.watchProgress,
        incoming,
      );
      SmartDialog.showToast(
        '观看进度恢复成功：${WatchProgressBackup.formatMergeSummary(result)}',
      );
    } catch (e) {
      SmartDialog.showToast('恢复观看进度失败: $e');
    }
  }
}
