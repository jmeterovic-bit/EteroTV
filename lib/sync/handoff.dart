import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

import 'tv_link.dart';

/// «Seguir viendo en…» (2.6.0, Jose): what plays on one device moves to
/// another one on the home network, and stops on the first one as soon as
/// it plays on the other.
///
/// Every EteroTV that is open listens on [handoffPort]. The device that
/// sends looks for them on its home network (/24, like «Conectar una TV»).
/// Only devices with the same IPTV account understand each other: every
/// message goes encrypted (AES-GCM) with a key made from the account
/// (server, user and password), which never leaves the devices. A device
/// with another account, or anyone else on the network, gets nothing it
/// can read and cannot start a video.
///
/// The request to play waits for the answer (up to [HandoffClient.waitFor]):
/// the other device answers once its video moves, and only then the first
/// one closes its own.
const handoffPort = 47124;
const _herePath = '/eterotv/here';
const _playPath = '/eterotv/play';

final _aes = AesGcm.with256bits();

/// The key both devices make from the IPTV account.
Future<SecretKey> handoffKey(String server, String username, String password) =>
    Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(utf8.encode('$server\n$username\n$password')),
      nonce: utf8.encode('eterotv-handoff-v1'),
    );

Future<Map<String, String>> _seal(SecretKey key, Map<String, Object?> m) async {
  final box = await _aes.encrypt(utf8.encode(jsonEncode(m)), secretKey: key);
  return {
    'nonce': base64.encode(box.nonce),
    'data': base64.encode(box.cipherText),
    'mac': base64.encode(box.mac.bytes),
  };
}

/// Null when it was not sealed with [key] (another account) or is broken.
Future<Map<String, dynamic>?> _open(SecretKey key, Object? sealed) async {
  try {
    final m = sealed as Map<String, dynamic>;
    final box = SecretBox(
      base64.decode(m['data'] as String),
      nonce: base64.decode(m['nonce'] as String),
      mac: Mac(base64.decode(m['mac'] as String)),
    );
    return jsonDecode(utf8.decode(await _aes.decrypt(box, secretKey: key))) as Map<String, dynamic>;
  } catch (_) {
    return null;
  }
}

/// What kind of device it is, for its icon in the list.
enum DeviceKind { tv, phone, pc }

/// Another EteroTV found on the network.
class HandoffDevice {
  HandoffDevice({required this.host, required this.port, required this.id, required this.name, required this.kind});
  final String host;
  final int port;
  final String id;
  final String name;
  final DeviceKind kind;
}

/// A video sent by another device.
class HandoffRequest {
  HandoffRequest({required this.from, required this.fromName, required this.item});

  /// The id and name of the device that sent it.
  final String from;
  final String fromName;

  /// What to play: a library entry (`LibraryEntry.toRow`) with the position
  /// to start at, and the profile (see `AppState.handoffItem`).
  final Map<String, dynamic> item;
}

/// Listens for other devices (all the time while the app runs).
class HandoffServer {
  HandoffServer({
    required this.id,
    required this.name,
    required this.kind,
    required this.key,
    required this.onPlay,
    this.listening,
    this.port = handoffPort,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final String id;
  final String name;
  final DeviceKind kind;

  /// The key of the account in use; null = no account, nobody is answered.
  final Future<SecretKey?> Function() key;

  /// Starts the video; completes true once it plays, false if it did not.
  final Future<bool> Function(HandoffRequest request) onPlay;

  /// Whether to answer now (Android: while the app is on screen, or in the
  /// background when it may come to the front).
  final Future<bool> Function()? listening;
  final int port;
  final DateTime Function() _clock;

  /// A request older than this (or from that far in the future: clocks
  /// differ) is refused, and each one is taken only once.
  static const maxAge = Duration(minutes: 10);

  HttpServer? _server;
  final Map<String, DateTime> _used = {};

  /// The port actually listened on (tests use port 0).
  int get boundPort => _server!.port;

  /// False when the port is taken (the feature is then off on this device).
  Future<bool> start() async {
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    } on SocketException {
      return false;
    }
    _server!.listen(_handle, onError: (_) {});
    return true;
  }

  Future<void> close() async => _server?.close(force: true);

  Future<void> _answer(HttpRequest req, int status, Map<String, Object?> body) async {
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await req.response.close();
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      final k = await key();
      if (k == null || (listening != null && !await listening!())) return await _answer(req, 404, {});
      if (req.method == 'GET' && req.uri.path == _herePath) {
        final c = req.uri.queryParameters['c'] ?? '';
        if (c.isEmpty || c.length > 64) return await _answer(req, 400, {});
        return await _answer(req, 200, {
          'app': 'eterotv-handoff',
          'v': 1,
          'box': await _seal(k, {'c': c, 'id': id, 'name': name, 'kind': kind.name}),
        });
      }
      if (req.method != 'POST' || req.uri.path != _playPath) return await _answer(req, 404, {});
      final body = await utf8.decoder.bind(req).join().timeout(const Duration(seconds: 10));
      final m = await _open(k, jsonDecode(body));
      if (m == null) return await _answer(req, 403, {});
      final now = _clock();
      _used.removeWhere((_, t) => now.difference(t) > maxAge * 2);
      final sent = DateTime.fromMillisecondsSinceEpoch((m['ts'] as num?)?.toInt() ?? 0);
      final tid = m['tid'] as String? ?? '';
      if (m['to'] != id || tid.isEmpty || _used.containsKey(tid) || now.difference(sent).abs() > maxAge) {
        return await _answer(req, 409, {});
      }
      _used[tid] = now;
      final ok = await onPlay(
        HandoffRequest(
          from: m['from'] as String? ?? '',
          fromName: m['fromName'] as String? ?? '',
          item: (m['item'] as Map).cast<String, dynamic>(),
        ),
      );
      await _answer(req, 200, {'started': ok});
    } catch (_) {
      try {
        await _answer(req, 400, {});
      } catch (_) {}
    }
  }
}

/// Why sending did not work.
class HandoffException implements Exception {
  HandoffException(this.reason);

  /// 'refused' (another account or too old), 'not_started' (the video did
  /// not play there), 'no_answer' (the device did not answer in time).
  final String reason;
  @override
  String toString() => reason;
}

/// The device that sends.
class HandoffClient {
  /// How long to wait for the other device to play.
  static const waitFor = Duration(seconds: 75);

  static Future<HandoffDevice?> probe(
    String host,
    SecretKey key, {
    int port = handoffPort,
    Duration timeout = const Duration(milliseconds: 900),
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final c = base64Url.encode(List.generate(12, (_) => Random.secure().nextInt(256)));
      final uri = Uri(scheme: 'http', host: host, port: port, path: _herePath, queryParameters: {'c': c});
      final req = await client.getUrl(uri).timeout(timeout);
      final res = await req.close().timeout(timeout);
      if (res.statusCode != 200) return null;
      final m = jsonDecode(await utf8.decoder.bind(res).join().timeout(timeout)) as Map<String, dynamic>;
      if (m['app'] != 'eterotv-handoff') return null;
      final d = await _open(key, m['box']);
      if (d == null || d['c'] != c) return null;
      return HandoffDevice(
        host: host,
        port: port,
        id: d['id'] as String? ?? '',
        name: d['name'] as String? ?? host,
        kind: DeviceKind.values.firstWhere((k) => k.name == d['kind'], orElse: () => DeviceKind.pc),
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// The other devices with EteroTV open and the same account (a few seconds).
  static Future<List<HandoffDevice>> find(
    SecretKey key, {
    required String selfId,
    List<String>? hosts,
    int port = handoffPort,
  }) async {
    final all = hosts ?? await TvLinkClient.candidates();
    final found = await Future.wait(all.map((h) => probe(h, key, port: port)));
    final out = <String, HandoffDevice>{};
    for (final d in found.whereType<HandoffDevice>()) {
      // A device with two networks (cable and Wi-Fi) answers twice.
      if (d.id != selfId && d.id.isNotEmpty) out.putIfAbsent(d.id, () => d);
    }
    return out.values.toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  /// Asks [to] to play [item]; returns when it plays there. Throws
  /// [HandoffException] otherwise.
  static Future<void> send(
    HandoffDevice to,
    SecretKey key, {
    required String selfId,
    required String selfName,
    required Map<String, Object?> item,
    Duration wait = waitFor,
    DateTime Function()? clock,
  }) async {
    final body = await _seal(key, {
      'tid': base64Url.encode(List.generate(12, (_) => Random.secure().nextInt(256))),
      'ts': (clock ?? DateTime.now)().millisecondsSinceEpoch,
      'from': selfId,
      'fromName': selfName,
      'to': to.id,
      'item': item,
    });
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client.postUrl(Uri(scheme: 'http', host: to.host, port: to.port, path: _playPath));
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
      final res = await req.close().timeout(wait);
      final text = await utf8.decoder.bind(res).join().timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) throw HandoffException('refused');
      final m = jsonDecode(text) as Map<String, dynamic>;
      if (m['started'] != true) throw HandoffException('not_started');
    } on HandoffException {
      rethrow;
    } catch (_) {
      throw HandoffException('no_answer');
    } finally {
      client.close(force: true);
    }
  }
}
