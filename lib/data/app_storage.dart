import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../domain/models.dart';

class AppPaths {
  AppPaths({required this.base, required this.runtime, required this.logFile});

  final Directory base;
  final Directory runtime;
  final File logFile;

  File get stateFile => File(_join(base.path, 'state.json'));
  File get stateKeyFile => File(_join(base.path, 'state.key'));
  File get proxySnapshotFile => File(_join(runtime.path, 'system_proxy.json'));

  /// Windows 以管理员权限启动，全部用户数据（包括状态密钥）都放在安装目录的
  /// `userdata` 里。Android 仍使用应用私有目录。
  static Future<AppPaths> resolve() async {
    // Windows 使用安装目录，Android 和 Linux 使用用户级应用目录。
    if (Platform.isAndroid || Platform.isLinux) {
      return _build(await _appSupportBase());
    }
    final installDir = File(Platform.resolvedExecutable).parent;
    final userdata = Directory(_join(installDir.path, 'userdata'));
    try {
      return await _build(userdata.path);
    } on FileSystemException catch (error) {
      throw FileSystemException(
        '无法在安装目录创建 userdata，请确认 NekoProxy 以管理员权限运行且安装目录可写。',
        userdata.path,
        error.osError,
      );
    }
  }

  static AppPaths forDirectory(String path) => _sync(path);

  static AppPaths _sync(String basePath) {
    final base = Directory(basePath);
    final runtime = Directory(_join(base.path, 'runtime'));
    return AppPaths(
      base: base,
      runtime: runtime,
      logFile: File(_join(runtime.path, 'core.log')),
    );
  }

  static Future<AppPaths> _build(String basePath) async {
    final paths = _sync(basePath);
    await paths.base.create(recursive: true);
    await paths.runtime.create(recursive: true);
    if (Platform.isLinux) {
      final result = await Process.run('/usr/bin/chmod', [
        '700',
        paths.base.path,
        paths.runtime.path,
      ]);
      if (result.exitCode != 0) {
        throw FileSystemException('无法设置 NekoProxy 数据目录权限', paths.base.path);
      }
    }
    return paths;
  }

  static Future<String> _appSupportBase() async {
    final support = await getApplicationSupportDirectory();
    return _join(support.path, 'NekoProxy');
  }
}

String _join(String parent, String child) =>
    '$parent${Platform.pathSeparator}$child';

class LoadResult {
  const LoadResult(this.snapshot, {this.warning, this.migratedFrom});
  final AppSnapshot snapshot;
  final String? warning;
  final int? migratedFrom;
  bool get migrated => migratedFrom != null;
}

Future<LoadResult> _loadSnapshot(List<int> clear) async {
  // Decoding large states includes constructing every subscription and node.
  if (clear.length < 128 * 1024) return _decodeSnapshot(clear);
  return Isolate.run(() => _decodeSnapshot(clear), debugName: 'app state');
}

LoadResult _decodeSnapshot(List<int> clear) {
  final snapshotJson = jsonDecode(utf8.decode(clear));
  if (snapshotJson is! Map) {
    throw const FormatException('state payload is not an object');
  }
  final snapshot = AppSnapshot.fromJson(
    Map<String, dynamic>.from(snapshotJson),
  );
  final duplicates = snapshot.pruneDuplicateNodeIds();
  final version = snapshotJson['version'];
  final migrated = version == 2 || version == 3 || version == 4;
  final storedSettings = snapshotJson['settings'] as Map?;
  final clearedWireGuardAutoSelection =
      version == 4 &&
      snapshotJson['useCustomConfig'] != true &&
      snapshotJson['outboundMode'] == OutboundMode.wireGuard.name &&
      storedSettings?['selectionMode'] == SelectionMode.auto.name;
  final warning = switch ((version, snapshotJson['wireGuardSplit'])) {
    _ when clearedWireGuardAutoSelection => '已清除仅 WireGuard 路径中的代理自动选择状态。',
    (3, true) when snapshot.wireGuardNetworks != null =>
      '已升级 WG 网段。未命中的 DNS 查询现在使用代理路径 DNS（${snapshot.settings.dnsOrDefault.proxyServer}），请在路由页核对后重新连接。',
    (3, true) => '已升级 WG 全局路径，继续要求流量经过 WireGuard。请在路由页核对后重新连接。',
    _ => '路由已升级。已保留分组和节点，请核对规则和 DNS 路径后重新连接。',
  };
  return LoadResult(
    snapshot,
    migratedFrom: migrated ? version as int : null,
    warning: migrated
        ? version == 4 && !clearedWireGuardAutoSelection
              ? null
              : warning
        : duplicates > 0
        ? '检测到 $duplicates 个重复节点，已自动清理。'
        : null,
  );
}

class AppStorage {
  AppStorage(this.paths, {FlutterSecureStorage? secureStorage})
    : _secureStorage = secureStorage ?? const FlutterSecureStorage();

  static const _keyName = 'nekoproxy_state_key_v1';
  static const _formatVersion = 2;
  final AppPaths paths;
  final FlutterSecureStorage _secureStorage;
  final _algorithm = AesGcm.with256bits();
  bool _stateAuthenticationFailed = false;
  bool _canBackupState = false;
  Future<void> _writeQueue = Future<void>.value();

  Future<LoadResult> load() async {
    final file = paths.stateFile;
    _canBackupState = false;
    if (!await file.exists()) {
      _stateAuthenticationFailed = false;
      return LoadResult(AppSnapshot.empty());
    }
    var failure = '读取本地数据失败';
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map ||
          decoded['version'] != _formatVersion ||
          decoded['encrypted'] != true) {
        failure = '状态文件格式不受支持';
        throw FormatException(failure);
      }
      final SecretKey? key;
      try {
        key = await _readKey();
      } on Exception {
        if (Platform.isLinux) {
          failure = '无法读取本机密钥，请解锁当前会话的 Secret Service 后重启 NekoProxy';
        }
        rethrow;
      }
      if (key == null) {
        if (Platform.isLinux) {
          failure = '加密状态缺少本机密钥，请恢复原密钥后重启 NekoProxy';
        }
        throw const FormatException('加密状态缺少本机密钥');
      }
      final nonce = base64Decode(decoded['nonce'] as String);
      final cipher = base64Decode(decoded['cipher'] as String);
      final mac = base64Decode(decoded['mac'] as String);
      final List<int> clear;
      try {
        clear = await _algorithm.decrypt(
          SecretBox(cipher, nonce: nonce, mac: Mac(mac)),
          secretKey: key,
        );
      } on SecretBoxAuthenticationError {
        _stateAuthenticationFailed = true;
        rethrow;
      }
      final loaded = await _loadSnapshot(clear);
      _stateAuthenticationFailed = false;
      _canBackupState = true;
      if (loaded.migrated) {
        try {
          final original = File('${file.path}.routing-v${loaded.migratedFrom}');
          if (!await original.exists()) await file.copy(original.path);
          await save(loaded.snapshot);
        } on Exception {
          _stateAuthenticationFailed = true;
          return LoadResult(
            loaded.snapshot,
            warning: '路由升级无法写入。已保留原加密状态，请检查数据目录权限后重新启动。',
          );
        }
      }
      return loaded;
    } catch (_) {
      final backup = File(
        '${file.path}.unreadable-${DateTime.now().millisecondsSinceEpoch}',
      );
      String recovery;
      try {
        await file.copy(backup.path);
        recovery = '已保留副本';
      } on FileSystemException {
        recovery = '无法创建副本，原文件仍在原位置';
      }
      return LoadResult(
        AppSnapshot.empty(),
        warning: '$failure，$recovery。应用已启动为初始状态。',
      );
    }
  }

  Future<void> save(AppSnapshot snapshot) {
    final payload = snapshot.encode();
    final task = _writeQueue.then((_) => _saveEncoded(payload));
    _writeQueue = task.catchError((_) {});
    return task;
  }

  Future<File> writeBackup(String content) async {
    final directory = Directory(_join(paths.base.path, 'backups'));
    await directory.create(recursive: true);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final file = File(_join(directory.path, 'nekoproxy-$stamp.json'));
    await file.create(exclusive: true);
    try {
      return await file.writeAsString(content, flush: true);
    } catch (_) {
      await file.delete();
      rethrow;
    }
  }

  Future<void> _saveEncoded(String payload) async {
    if (_stateAuthenticationFailed) {
      throw StateError('本地状态无法验证，请恢复原状态文件或密钥后重新读取');
    }
    await paths.base.create(recursive: true);
    final file = paths.stateFile;
    final key = await _ensureKey();
    if (_canBackupState && await file.exists()) {
      try {
        await file.copy('${file.path}.bak');
      } catch (_) {}
    }
    final box = await _algorithm.encrypt(utf8.encode(payload), secretKey: key);
    final content = jsonEncode({
      'encrypted': true,
      'version': _formatVersion,
      'nonce': base64Encode(box.nonce),
      'cipher': base64Encode(box.cipherText),
      'mac': base64Encode(box.mac.bytes),
    });
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(content, flush: true);
    await temp.rename(file.path);
    _canBackupState = true;
  }

  Future<SecretKey> _ensureKey() async {
    final existing = await _readKey();
    if (existing != null) return existing;
    // Never replace a missing key while state in the current format exists.
    for (final file in [paths.stateFile, File('${paths.stateFile.path}.bak')]) {
      if (!await file.exists()) continue;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map || decoded['version'] == _formatVersion) {
        throw StateError('本地状态缺少密钥，请先恢复原密钥再保存');
      }
    }
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    if (Platform.isWindows) {
      await _writeLocalKey(bytes);
    } else {
      // Android 使用 Keystore，Linux 使用当前用户的 Secret Service。
      await _secureStorage.write(key: _keyName, value: base64Encode(bytes));
    }
    return SecretKey(bytes);
  }

  Future<SecretKey?> _readKey() async {
    final String? value;
    if (Platform.isWindows) {
      final file = paths.stateKeyFile;
      if (!await file.exists()) return null;
      value = (await file.readAsString()).trim();
    } else {
      value = await _secureStorage.read(key: _keyName);
    }
    if (value == null) return null;
    final List<int> bytes;
    try {
      bytes = base64Decode(value);
    } on FormatException {
      throw const FormatException('本机状态密钥格式无效');
    }
    if (bytes.length != 32) throw const FormatException('本机状态密钥长度无效');
    return SecretKey(bytes);
  }

  Future<void> _writeLocalKey(List<int> bytes) async {
    final file = paths.stateKeyFile;
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(base64Encode(bytes), flush: true);
    await temp.rename(file.path);
  }
}
