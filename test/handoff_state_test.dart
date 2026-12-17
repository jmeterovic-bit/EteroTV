// «Seguir viendo en…» (2.6.0) on AppState: what plays is sent with its
// position, and the other device plays it from there.
import 'package:eterotv/data/database.dart';
import 'package:eterotv/iptv/xtream.dart';
import 'package:eterotv/player/vlc.dart';
import 'package:eterotv/state/app_state.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakePlayer extends VlcLauncher {
  int? startedAt;
  Future<void> Function(void Function(int, int)? onProgress)? whilePlaying;
  @override
  Future<bool> available() async => true;
  @override
  Future<PlayResult?> play(
    String url, {
    required String title,
    int startSecs = 0,
    void Function(int, int)? onProgress,
  }) async {
    startedAt = startSecs;
    await whilePlaying?.call(onProgress);
    return PlayResult(positionSecs: 1500, durationSecs: 3000);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group('AppState', () {
    late AppState s;
    late _FakePlayer player;
    final movie = CatalogItem(kind: Kind.movie, id: 'm1', name: 'Dune', categoryId: 'c', extension: 'mkv');

    setUp(() async {
      SharedPreferences.setMockInitialValues({'lastRefresh': DateTime.now().millisecondsSinceEpoch});
      FlutterSecureStorage.setMockInitialValues({});
      final db = AppDatabase(
        await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(singleInstance: false),
        ),
      );
      await AppDatabase.createTables(db.db);
      player = _FakePlayer();
      s = AppState(db: db, prefs: await SharedPreferences.getInstance(), deviceId: 't', vlc: player, own: player)
        ..creds = Credentials(server: 'http://x:8080', username: 'u', password: 'secreta');
      await s.init();
    });

    test('what plays is sent with its position, and plays there from that point', () async {
      Map<String, Object?>? sent;
      player.whilePlaying = (onProgress) async {
        onProgress!(600, 3000);
        onProgress(1200, 3000);
        sent = s.handoffItem();
      };
      final e = s.entry(Kind.movie, 'm1');
      expect(e, isNull);
      // Known length: no question to the server.
      await s.toggleFavorite(movie);
      s.entry(Kind.movie, 'm1')!.durationSecs = 3000;
      await s.playMovie(movie);
      expect(sent!['id'], 'm1');
      expect(sent!['pos'], 1200);
      expect(sent!['profile'], s.profileId);
      expect(s.handoffItem(), isNull, reason: 'nothing plays now');

      player.whilePlaying = null;
      await s.playHandoff(Map<String, dynamic>.from(sent!));
      expect(player.startedAt, 1195, reason: 'resumes 5 s before, like «Continuar viendo»');
    });

    test('the same account over http or https gives the same key', () async {
      final a = await s.handoffSecret();
      s.creds = Credentials(server: 'https://X:8080', username: 'u', password: 'secreta');
      final b = await s.handoffSecret();
      expect(await a!.extractBytes(), await b!.extractBytes());
    });
  });
}
