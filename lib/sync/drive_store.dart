import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'google_auth.dart';
import '../ui/i18n.dart';

class RemoteFile {
  const RemoteFile(this.id, this.name);
  final String id;
  final String name;
}

/// What the sync needs from storage. Drive implements it; tests use memory.
abstract class RemoteStore {
  Future<List<RemoteFile>> list();
  Future<String> read(RemoteFile f);
  Future<void> write(String name, String content, {RemoteFile? existing});
}

class DriveException implements Exception {
  DriveException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Google could not be reached (Wi-Fi cut, PC waking up, VPN, Google busy).
/// The sync tries again by itself later.
class SyncNetworkException implements Exception {
  SyncNetworkException(this.cause);
  final Object cause;
  @override
  String toString() => tr('Sin conexión con Google Drive.');
}

/// True for failures that usually go away by themselves: no network, a
/// timeout (Windows: «semaphore timeout», errno 121), a broken TLS handshake.
bool isNetworkError(Object e) =>
    e is SyncNetworkException ||
    e is SocketException ||
    e is TimeoutException ||
    e is HandshakeException ||
    e is HttpException ||
    e is http.ClientException;

/// Files in the hidden app folder of the user's Drive (appDataFolder): the
/// user cannot see them and other apps cannot read them. Plain REST calls.
class DriveStore implements RemoteStore {
  DriveStore(this.auth, {http.Client? client, List<Duration>? retryDelays})
    : _http = client ?? http.Client(),
      _retryDelays = retryDelays ?? defaultRetryDelays;
  final GoogleAuth auth;
  final http.Client _http;
  final List<Duration> _retryDelays;

  static const prefix = 'eterotv-';

  /// Waits between attempts of one request: 3 tries in all.
  static const defaultRetryDelays = [Duration(seconds: 2), Duration(seconds: 6)];

  /// Longest wait for one answer from Google.
  static const timeout = Duration(seconds: 30);

  /// Sends one request (token included), trying again when the network fails
  /// or Google answers 429/5xx. After the last try a network failure becomes
  /// [SyncNetworkException].
  Future<http.Response> _send(Future<http.Response> Function(Map<String, String> headers) call) async {
    for (var attempt = 0; ; attempt++) {
      final last = attempt >= _retryDelays.length;
      try {
        final r = await call(await _headers()).timeout(timeout);
        final busy = r.statusCode == 429 || r.statusCode >= 500;
        if (!busy || last) return r;
      } catch (e) {
        if (!isNetworkError(e)) rethrow;
        if (last) throw SyncNetworkException(e);
      }
      await Future<void>.delayed(_retryDelays[attempt]);
    }
  }

  Future<Map<String, String>> _headers() async => {'Authorization': 'Bearer ${await auth.accessToken()}'};

  void _check(http.Response r) {
    if (r.statusCode >= 200 && r.statusCode < 300) return;
    throw DriveException(tr('Google Drive respondió {0}.', [r.statusCode]));
  }

  @override
  Future<List<RemoteFile>> list() async {
    final out = <RemoteFile>[];
    String? page;
    do {
      final uri = Uri.https('www.googleapis.com', '/drive/v3/files', {
        'spaces': 'appDataFolder',
        'q': "name contains '$prefix' and trashed = false",
        'fields': 'nextPageToken,files(id,name)',
        'pageSize': '100',
        'pageToken': ?page,
      });
      final r = await _send((h) => _http.get(uri, headers: h));
      _check(r);
      final m = jsonDecode(r.body) as Map<String, dynamic>;
      for (final f in (m['files'] as List? ?? const [])) {
        final name = f['name'] as String;
        if (name.startsWith(prefix)) out.add(RemoteFile(f['id'] as String, name));
      }
      page = m['nextPageToken'] as String?;
    } while (page != null);
    return out;
  }

  @override
  Future<String> read(RemoteFile f) async {
    final uri = Uri.https('www.googleapis.com', '/drive/v3/files/${f.id}', {'alt': 'media'});
    final r = await _send((h) => _http.get(uri, headers: h));
    _check(r);
    return utf8.decode(r.bodyBytes);
  }

  @override
  Future<void> write(String name, String content, {RemoteFile? existing}) async {
    if (existing != null) {
      final uri = Uri.https('www.googleapis.com', '/upload/drive/v3/files/${existing.id}', {'uploadType': 'media'});
      final r = await _send(
        (h) => _http.patch(
          uri,
          headers: {...h, 'Content-Type': 'application/json; charset=UTF-8'},
          body: utf8.encode(content),
        ),
      );
      _check(r);
      return;
    }
    const boundary = 'eterotv-boundary-7c1f';
    final meta = jsonEncode({
      'name': name,
      'parents': ['appDataFolder'],
    });
    final body =
        '--$boundary\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n$meta\r\n'
        '--$boundary\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n$content\r\n--$boundary--';
    final uri = Uri.https('www.googleapis.com', '/upload/drive/v3/files', {'uploadType': 'multipart'});
    final r = await _send(
      (h) => _http.post(
        uri,
        headers: {...h, 'Content-Type': 'multipart/related; boundary=$boundary'},
        body: utf8.encode(body),
      ),
    );
    _check(r);
  }
}
