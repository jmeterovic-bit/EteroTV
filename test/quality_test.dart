// Picture and sound quality (2.7.0): from the title, the provider's file
// details and the player; kept per item, the player's never replaced.
import 'package:eterotv/data/database.dart';
import 'package:eterotv/iptv/xtream.dart';
import 'package:eterotv/logic/media_quality.dart';
import 'package:eterotv/player/own_player.dart' show audioTrackSound;
import 'package:eterotv/player/vlc.dart';
import 'package:eterotv/state/app_state.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _NoPlayer extends VlcLauncher {
  @override
  Future<bool> available() async => true;
  @override
  Future<PlayResult?> play(
    String url, {
    required String title,
    int startSecs = 0,
    void Function(int, int)? onProgress,
  }) async => null;
}

void main() {
  group('from the title', () {
    test('resolution, HDR, sound and cinema copies', () {
      final a = qualityFromName('Dune: Parte Dos (2024) 4K HDR10 Atmos')!;
      expect(a.res, Quality.uhd);
      expect(a.hdr, 'HDR10');
      expect(a.audio, 'Dolby Atmos');
      expect(a.badges, ['4K', 'HDR', 'ATMOS']);

      final b = qualityFromName('Película nueva [CAM]')!;
      expect(b.cam, 'CAM');
      expect(b.badges.first, 'CAM');
      expect(qualityFromName('Otra (HDTS) LAT')!.cam, 'TS');

      final c = qualityFromName('Serie 1080p DDP5.1')!;
      expect(c.res, Quality.fhd);
      expect(c.audio, 'Dolby Digital Plus');
      expect(c.channels, 6);
      expect(qualityFromName('Algo DV 2160p')!.hdr, 'Dolby Vision');
    });

    test('words inside other words and plain titles say nothing', () {
      expect(qualityFromName('Campeones'), isNull);
      expect(qualityFromName('Toy Story 2 (1999)'), isNull);
      expect(qualityFromName('Los Tsunamis'), isNull);
      expect(qualityFromName('Hawaii 5.0'), isNull);
    });
  });

  group('from the provider (ffprobe blocks)', () {
    test('4K Dolby Vision with Atmos', () {
      final q = qualityFromXtream({
        'video': {
          'codec_name': 'hevc',
          'width': 3840,
          'height': 1600,
          'color_transfer': 'smpte2084',
          'side_data_list': [
            {'side_data_type': 'DOVI configuration record'},
          ],
        },
        'audio': {'codec_name': 'eac3', 'profile': 'Dolby Digital Plus + Dolby Atmos', 'channels': 6},
      })!;
      expect(q.res, Quality.uhd);
      expect(q.hdr, 'Dolby Vision');
      expect(q.videoCodec, 'HEVC');
      expect(q.audio, 'Dolby Atmos');
      expect(q.channels, 6);
      expect(q.source, QualitySource.provider);
      expect(q.badges, ['4K', 'DV', 'ATMOS', '5.1']);
    });

    test('a wide 1080p movie, stereo AAC; empty blocks are nothing', () {
      final q = qualityFromXtream({
        'video': {'codec_name': 'h264', 'width': 1920, 'height': 800},
        'audio': {'codec_name': 'aac', 'channels': 2},
      })!;
      expect(q.res, Quality.fhd);
      expect(q.resLabel, 'FHD · 1080p');
      expect(q.audio, 'AAC');
      expect(qualityFromXtream({'video': [], 'audio': []}), isNull);
      expect(qualityFromXtream({}), isNull);
    });

    test('parseMovieInfo and parseSeriesInfo carry it; a series takes what most episodes have', () {
      final m = parseMovieInfo({
        'info': {
          'plot': 'x',
          'video': {'codec_name': 'hevc', 'width': 3840, 'height': 2160},
        },
      });
      expect(m.quality?.res, Quality.uhd);
      Map<String, Object> ep(String id, int w, int h) => {
        'id': id,
        'season': 1,
        'episode_num': id,
        'info': {
          'video': {'codec_name': 'h264', 'width': w, 'height': h},
        },
      };
      final s = parseSeriesInfo({
        'episodes': {
          '1': [ep('1', 1280, 720), ep('2', 1920, 1080), ep('3', 1920, 1080)],
        },
      });
      expect(s.seasons[1]!.first.quality?.res, Quality.hd);
      expect(s.quality?.res, Quality.fhd);
    });
  });

  test('merge: the more reliable source wins; a cinema copy or Atmos from the title stays', () {
    final fromName = qualityFromName('Película CAM Atmos')!;
    final provider = MediaQuality(
      res: Quality.fhd,
      audio: 'Dolby Digital Plus',
      channels: 6,
      source: QualitySource.provider,
    );
    final m = provider.merge(fromName);
    expect(m.cam, 'CAM');
    expect(m.audio, 'Dolby Atmos');
    expect(m.res, Quality.fhd);
    expect(m.source, QualitySource.provider);
    final player = MediaQuality(res: Quality.hd, width: 1280, height: 720, source: QualitySource.player);
    expect(provider.merge(player).res, Quality.hd);
    expect(player.merge(provider).res, Quality.hd);
    expect(MediaQuality.fromJson(m.toJson()).toJson(), m.toJson());
  });

  test('audio tracks say their format and channels, without repeating the title', () {
    expect(audioTrackSound('eac3', 6, 'Español'), 'Dolby Digital Plus 5.1');
    expect(audioTrackSound('aac', 2, null), 'AAC estéreo');
    expect(audioTrackSound('ac3', 6, 'Dolby Digital 5.1'), '');
    expect(audioTrackSound('truehd', 8, 'English Atmos'), 'Dolby Atmos 7.1');
    expect(audioTrackSound(null, null, null), '');
  });

  group('AppState', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    late AppState s;
    late AppDatabase db;

    setUp(() async {
      SharedPreferences.setMockInitialValues({'lastRefresh': DateTime.now().millisecondsSinceEpoch});
      FlutterSecureStorage.setMockInitialValues({});
      db = AppDatabase(
        await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(singleInstance: false),
        ),
      );
      await AppDatabase.createTables(db.db);
      final p = _NoPlayer();
      s = AppState(db: db, prefs: await SharedPreferences.getInstance(), deviceId: 't', vlc: p, own: p);
      await s.init();
    });

    test('asks the provider once, keeps it, and the player measure is not replaced', () async {
      var asked = 0;
      Future<MovieInfo> movie(String id) async {
        asked++;
        return MovieInfo(
          durationSecs: 0,
          plot: '',
          tmdbId: '',
          quality: MediaQuality(res: Quality.uhd, audio: 'Dolby Atmos', source: QualitySource.provider),
        );
      }

      Future<SeriesInfo> series(String id) async => SeriesInfo({}, '');
      final m = CatalogItem(kind: Kind.movie, id: 'm1', name: 'Dune CAM', categoryId: '');
      s.analyzeQuality([m], fetchMovie: movie, fetchSeries: series);
      await s.qualityIdle;
      s.analyzeQuality([m], fetchMovie: movie, fetchSeries: series);
      await s.qualityIdle;
      expect(asked, 1);
      final q = s.qualityFor(Kind.movie, 'm1', name: m.name)!;
      expect(q.res, Quality.uhd);
      expect(q.cam, 'CAM');

      await s.noteQuality(
        Kind.movie,
        'm1',
        MediaQuality(res: Quality.fhd, channels: 6, source: QualitySource.player),
        asked: false,
      );
      await s.noteQuality(Kind.movie, 'm1', MediaQuality(res: Quality.uhd, source: QualitySource.provider));
      final after = s.qualityFor(Kind.movie, 'm1')!;
      expect(after.res, Quality.fhd);
      expect(after.audio, 'Dolby Atmos');
      expect((await db.qualities()).containsKey('movie:m1'), isTrue);
    });
  });
}
