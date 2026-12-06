import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:extension_google_sign_in_as_googleapis_auth/extension_google_sign_in_as_googleapis_auth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:googleapis/drive/v3.dart' as drive;

/// The only Google scope the app asks for: its own hidden folder in the
/// user's Drive (appDataFolder). It is a non-sensitive scope: no Google app
/// verification is needed, and the app cannot see the user's other files.
const driveBackupScopes = [drive.DriveApi.driveAppdataScope];

/// A file in the app's Drive folder.
class DriveFileInfo {
  const DriveFileInfo({required this.id, required this.name, required this.size});

  final String id;
  final String name;

  /// Bytes; 0 when Drive does not report it.
  final int size;
}

/// The calls the backup makes on the app's hidden Drive folder. [GoogleBackupDrive]
/// is the real one; tests use an in-memory fake, so no test calls Google.
abstract class BackupDrive {
  /// Every file in the folder.
  Future<List<DriveFileInfo>> list();

  /// Uploads [file] as [name] and returns it.
  Future<DriveFileInfo> upload(String name, File file);

  /// Writes the content of the file [id] to [to].
  Future<void> download(String id, File to);

  Future<void> delete(String id);
}

/// A Drive connection for one Google account. [close] it when done.
class DriveConnection {
  DriveConnection(this.email, this.drive, {void Function()? onClose}) : _onClose = onClose;

  /// The Google account's email, shown in Settings.
  final String email;
  final BackupDrive drive;
  final void Function()? _onClose;

  void close() => _onClose?.call();
}

/// Why Drive access could not be had.
class DriveAuthException implements Exception {
  const DriveAuthException(this.message, {this.cancelled = false});

  final String message;

  /// The user closed Google's account or consent screen.
  final bool cancelled;

  @override
  String toString() => message;
}

/// Gets Drive access. This is authorization only (the drive.appdata scope),
/// not a BusyBuddy login: the app never authenticates the user with Google.
/// [GoogleDriveAuthorizer] is the real one; tests use a fake.
abstract class DriveAuthorizer {
  /// Drive backup can be used on this platform (Android only).
  bool get available;

  /// Asks the user to choose a Google account and allow the app's Drive
  /// folder, or reuses [email]'s access when already given. Shows Google's
  /// screens, so call it from a button press. Throws [DriveAuthException].
  Future<DriveConnection> connect({String? email});

  /// [email]'s Drive access without any screen, e.g. in the background. Null
  /// when the user must allow it again (open the app to reconnect).
  Future<DriveConnection?> silent(String email);

  /// Forgets the access given to the app.
  Future<void> disconnect(String email);
}

/// Whether the user closed Google's screen. Android's authorization client
/// reports that as an SDK exception with status 16 (CANCELED), which the
/// plugin passes on as an unknown error.
bool isCancelledByUser(GoogleSignInException e) =>
    e.code == GoogleSignInExceptionCode.canceled ||
    (e.code == GoogleSignInExceptionCode.unknownError &&
        RegExp(r'exception: 16\b|cancell?ed by user', caseSensitive: false).hasMatch(e.description ?? ''));

class GoogleDriveAuthorizer implements DriveAuthorizer {
  const GoogleDriveAuthorizer();

  static Future<void>? _initialized;

  // GoogleSignIn must be initialized once per isolate (the app, and the
  // background backup) before any other call. On Android the app is
  // identified by its package name and signing key's SHA-1, so no client id
  // is passed (see docs/drive-backup-setup.md).
  static Future<void> _init() => _initialized ??= GoogleSignIn.instance.initialize();

  @override
  bool get available => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  Future<DriveConnection> connect({String? email}) async {
    await _init();
    final String? token;
    try {
      token = await _token(email, prompt: true);
    } on GoogleSignInException catch (e) {
      final cancelled = isCancelledByUser(e);
      throw DriveAuthException(
          cancelled
              ? 'Google Drive access was not allowed.'
              : 'Could not connect to Google Drive: ${e.description ?? e.code.name}',
          cancelled: cancelled);
    }
    if (token == null) throw const DriveAuthException('Google Drive access was not allowed.', cancelled: true);
    return _connection(token, email);
  }

  @override
  Future<DriveConnection?> silent(String email) async {
    await _init();
    try {
      final token = await _token(email, prompt: false);
      return token == null ? null : await _connection(token, email);
    } on GoogleSignInException {
      return null;
    } on DriveAuthException {
      return null;
    }
  }

  @override
  Future<void> disconnect(String email) async {
    await _init();
    try {
      // The plugin revokes only accounts it has seen in this run of the app.
      await _token(email, prompt: false);
      await GoogleSignIn.instance.disconnect();
    } catch (e) {
      debugPrint('Drive disconnect: $e');
    }
  }

  // An access token for the Drive scope. With [email], for that account (the
  // public per-account client needs an authenticated user, which this app
  // never has, so the platform call is made directly). Without, Google asks
  // which account to use.
  Future<String?> _token(String? email, {required bool prompt}) async {
    if (email == null) {
      if (!prompt) return null;
      return (await GoogleSignIn.instance.authorizationClient.authorizeScopes(driveBackupScopes)).accessToken;
    }
    final tokens = await GoogleSignInPlatform.instance.clientAuthorizationTokensForScopes(
      ClientAuthorizationTokensForScopesParameters(
        request: AuthorizationRequestDetails(
            scopes: driveBackupScopes, userId: null, email: email, promptIfUnauthorized: prompt),
      ),
    );
    return tokens?.accessToken;
  }

  // Checks the token with one call that also gives the account's email. A
  // token revoked outside the app is cleared from the cache, as the plugin asks.
  Future<DriveConnection> _connection(String token, String? email) async {
    final client = GoogleSignInClientAuthorization(accessToken: token).authClient(scopes: driveBackupScopes);
    final api = drive.DriveApi(client);
    try {
      final about = await api.about.get($fields: 'user(emailAddress)');
      final address = about.user?.emailAddress ?? email;
      if (address == null) throw const DriveAuthException('Google did not say which account this is.');
      return DriveConnection(address, GoogleBackupDrive(api), onClose: client.close);
    } catch (e) {
      client.close();
      if (e is drive.DetailedApiRequestError && (e.status == 401 || e.status == 403)) {
        await GoogleSignIn.instance.authorizationClient.clearAuthorizationToken(accessToken: token);
        throw DriveAuthException('Google Drive access was refused (${e.status}). Connect again.');
      }
      if (e is DriveAuthException) rethrow;
      throw DriveAuthException('Could not reach Google Drive: $e');
    }
  }
}

/// [BackupDrive] on the Drive API's appDataFolder.
class GoogleBackupDrive implements BackupDrive {
  GoogleBackupDrive(this.api);

  final drive.DriveApi api;

  static const _folder = 'appDataFolder';

  @override
  Future<List<DriveFileInfo>> list() async {
    final files = <DriveFileInfo>[];
    String? page;
    do {
      final result = await api.files.list(
          spaces: _folder, pageSize: 1000, pageToken: page, $fields: 'nextPageToken, files(id, name, size)');
      for (final f in result.files ?? const <drive.File>[]) {
        files.add(DriveFileInfo(id: f.id!, name: f.name ?? '', size: int.tryParse(f.size ?? '') ?? 0));
      }
      page = result.nextPageToken;
    } while (page != null);
    return files;
  }

  @override
  Future<DriveFileInfo> upload(String name, File file) async {
    final length = await file.length();
    final created = await api.files.create(
      drive.File(name: name, parents: [_folder]),
      uploadMedia: drive.Media(file.openRead(), length),
      // Resumable: a large snapshot survives a short network drop.
      uploadOptions: length > 5 * 1024 * 1024 ? drive.ResumableUploadOptions() : drive.UploadOptions.defaultOptions,
      $fields: 'id, name, size',
    );
    return DriveFileInfo(id: created.id!, name: created.name ?? name, size: int.tryParse(created.size ?? '') ?? length);
  }

  @override
  Future<void> download(String id, File to) async {
    final media = await api.files.get(id, downloadOptions: drive.DownloadOptions.fullMedia) as drive.Media;
    await to.parent.create(recursive: true);
    final sink = to.openWrite();
    try {
      await sink.addStream(media.stream);
    } finally {
      await sink.close();
    }
  }

  @override
  Future<void> delete(String id) => api.files.delete(id);
}
