import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:cryptography/cryptography.dart' show SecretKey;
import 'package:flutter/foundation.dart' hide Category;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/database.dart';
import '../data/library.dart';
import '../data/profiles.dart';
import '../iptv/xtream.dart';
import '../logic/media_quality.dart';
import '../logic/progress.dart';
import '../iptv/xmltv.dart';
import '../logic/rematch.dart';
import '../logic/saved_search.dart';
import '../logic/series_news.dart';
import '../player/own_player.dart';
import '../player/vlc.dart';
import '../sync/handoff.dart';
import '../ui/i18n.dart';

/// What is known of a live channel (2.2.0).
enum ChannelStatus { unknown, checking, up, down }

class AppState extends ChangeNotifier {
  AppState({required this.db, required this.prefs, required this.deviceId, VlcLauncher? vlc, VlcLauncher? own})
    : vlc = vlc ?? VlcLauncher.forPlatform(),
      own = own ?? OwnPlayer();

  final AppDatabase db;
  final SharedPreferences prefs;
  final String deviceId;

  /// The outside player: VLC, or on Android Just Player / MX Player.
  final VlcLauncher vlc;

  /// EteroTV's own player (1.1.0), the default.
  final VlcLauncher own;

  static const _ownKey = 'ownPlayer';
  static const _hwKey = 'hwDecoding';
  static const _decodeKey = 'videoDecode';
  static const _subSizeKey = 'subSize';

  /// Own player: subtitle size on this device (not synced).
  SubSize get subSize => SubSize.fromName(prefs.getString(_subSizeKey));

  Future<void> setSubSize(SubSize z) async {
    await prefs.setString(_subSizeKey, z.name);
    final o = own;
    if (o is OwnPlayer) o.subSize = z;
    notifyListeners();
  }

  static const _audioDelayKey = 'audioDelayMs';

  /// Own player: how late (+) or early (−) the sound plays, in ms, for every
  /// video on this device (2.3.0). Per device: the delay comes from its TV,
  /// sound bar or headphones, not from the video.
  int get audioDelayMs => prefs.getInt(_audioDelayKey) ?? 0;

  Future<void> setAudioDelayMs(int ms) async {
    ms = clampAudioDelay(ms);
    await prefs.setInt(_audioDelayKey, ms);
    final o = own;
    if (o is OwnPlayer) o.audioDelayMs = ms;
    notifyListeners();
  }

  /// This device plays with EteroTV's own player (not synced).
  bool get useOwnPlayer => prefs.getBool(_ownKey) ?? true;

  /// The player in use on this device.
  VlcLauncher get player => useOwnPlayer ? own : vlc;

  Future<void> setUseOwnPlayer(bool v) async {
    await prefs.setBool(_ownKey, v);
    notifyListeners();
  }

  /// Own player: how the video is decoded on this device (not synced).
  VideoDecode get videoDecode {
    final v = prefs.getString(_decodeKey);
    if (v != null) return VideoDecode.fromName(v);
    return prefs.getBool(_hwKey) == false ? VideoDecode.software : VideoDecode.auto; // 1.1.0 test build
  }

  Future<void> setVideoDecode(VideoDecode d) async {
    await prefs.setString(_decodeKey, d.name);
    final o = own;
    if (o is OwnPlayer) o.decode = d;
    notifyListeners();
  }

  static const _storage = FlutterSecureStorage();
  static const _credsKey = 'iptv_credentials';
  static const refreshEvery = Duration(hours: 24);
  static const _playerKey = 'player';

  /// Android: which player this device uses (not synced: it depends on the device).
  AndroidPlayer? get androidPlayer {
    final v = vlc;
    return v is AndroidVlc ? v.player : null;
  }

  static const _uiLangKey = 'uiLang';
  static const _audioKey = 'audioLang';
  static const _subsKey = 'subLang';

  /// The app's language, of the profile in use. Changing it rebuilds the
  /// whole app.
  UiLang get uiLanguage => uiLang;
  Future<void> setUiLanguage(UiLang l) => _editProfile((p) => p.lang = l.name);

  TrackLang get audioLang => vlc.audioLang;
  TrackLang get subLang => vlc.subLang;
  Future<void> setAudioLang(TrackLang l) => _editProfile((p) => p.audio = l.name);
  Future<void> setSubLang(TrackLang l) => _editProfile((p) => p.subs = l.name);

  // ---- Profiles (1.0.0) ----

  static const _profilesKey = 'profiles';
  static const _lastProfileKey = 'lastProfile';
  static const maxProfiles = 5;

  final Map<String, Profile> _profiles = {};

  /// The profile in use. [profileChosen] is false until someone picks one
  /// in «¿Quién va a ver?» (each time the app opens).
  String profileId = defaultProfile;
  bool profileChosen = false;

  /// The profiles, oldest first.
  List<Profile> get profiles {
    if (_profiles.values.every((p) => p.deleted)) _profiles[defaultProfile] = Profile(id: defaultProfile);
    return _profiles.values.where((p) => !p.deleted).toList()..sort((a, b) => _order(a.id, b.id));
  }

  static int _order(String a, String b) => a == defaultProfile ? -1 : (b == defaultProfile ? 1 : a.compareTo(b));

  Profile get profile => _profiles[profileId] ?? profiles.first;

  /// The name to show: the first profile may have none yet.
  static String profileName(Profile p) => p.name.isNotEmpty ? p.name : tr('Mi perfil');

  void _loadProfiles() {
    _profiles.clear();
    try {
      for (final j in (jsonDecode(prefs.getString(_profilesKey) ?? '[]') as List)) {
        final p = Profile.fromJson(Map<String, dynamic>.from(j as Map));
        _profiles[p.id] = p;
      }
    } catch (_) {}
    if (profiles.isEmpty) {
      // Before 1.0.0: one profile with what this device had, dated 0 so any
      // other device's profiles win.
      _profiles[defaultProfile] = Profile(
        id: defaultProfile,
        lang: prefs.getString(_uiLangKey) ?? UiLang.es.name,
        audio: prefs.getString(_audioKey) ?? TrackLang.original.name,
        subs: prefs.getString(_subsKey) ?? TrackLang.none.name,
      );
    }
    final last = prefs.getString(_lastProfileKey);
    profileId = _profiles[last]?.deleted == false ? last! : profiles.first.id;
    _applyProfile();
  }

  Future<void> _saveProfiles() async {
    await prefs.setString(_profilesKey, jsonEncode([for (final p in _profiles.values) p.toJson()]));
    _changed();
  }

  /// The profile's languages go to the app and the player.
  void _applyProfile() {
    final p = profile;
    uiLang = UiLang.fromName(p.lang);
    for (final v in [vlc, own]) {
      v
        ..audioLang = TrackLang.fromName(p.audio, TrackLang.original)
        ..subLang = TrackLang.fromName(p.subs, TrackLang.none);
    }
  }

  Future<void> _editProfile(void Function(Profile) edit, [String? id]) async {
    final p = _profiles[id ?? profileId];
    if (p == null) return;
    edit(p);
    p.updatedAt = _now;
    await _saveProfiles();
    if (p.id == profileId) _applyProfile();
    notifyListeners();
  }

  Future<void> selectProfile(String id) async {
    if (_profiles[id] == null || _profiles[id]!.deleted) return;
    profileId = id;
    profileChosen = true;
    await prefs.setString(_lastProfileKey, id);
    _applyProfile();
    notifyListeners();
    unawaited(_findLost());
  }

  /// Back to «¿Quién va a ver?».
  void leaveProfile() {
    profileChosen = false;
    notifyListeners();
  }

  /// A new profile, with the languages of the one in use. Null when there
  /// are already [maxProfiles].
  Future<Profile?> addProfile(String name, String avatar) async {
    if (profiles.length >= maxProfiles) return null;
    final from = profile;
    var t = _now;
    while (_profiles.containsKey('p${t.toRadixString(36)}')) {
      t++;
    }
    final p = Profile(
      id: 'p${t.toRadixString(36)}',
      name: name.trim(),
      avatar: avatar,
      lang: from.lang,
      audio: from.audio,
      subs: from.subs,
      updatedAt: _now,
    );
    _profiles[p.id] = p;
    await _saveProfiles();
    notifyListeners();
    return p;
  }

  Future<void> editProfile(String id, {String? name, String? avatar}) => _editProfile((p) {
    if (name != null) p.name = name.trim();
    if (avatar != null) p.avatar = avatar;
  }, id);

  /// Removes a profile and its favourites and progress, on every device.
  /// The last profile stays.
  Future<void> deleteProfile(String id) async {
    if (profiles.length <= 1 || _profiles[id] == null) return;
    await _editProfile((p) => p.deleted = true, id);
    await _dropProfileData(id);
    if (profileId == id) {
      profileId = profiles.first.id;
      profileChosen = false;
      _applyProfile();
    }
    notifyListeners();
  }

  Future<void> _dropProfileData(String id) async {
    _libs.remove(id);
    await db.deleteProfile(id);
  }

  Future<void> setAndroidPlayer(AndroidPlayer p) async {
    final v = vlc;
    if (v is! AndroidVlc) return;
    v.player = p;
    await prefs.setString(_playerKey, p.name);
    await prefs.setBool(_ownKey, false);
    notifyListeners();
  }

  Credentials? creds;
  XtreamClient? get client => creds == null ? null : XtreamClient(creds!);

  /// Each profile's library, by [LibraryEntry.key].
  final Map<String, Map<String, LibraryEntry>> _libs = {};

  /// The library of the profile in use.
  Map<String, LibraryEntry> get _library => _libs.putIfAbsent(profileId, () => {});

  bool refreshing = false;
  String refreshStep = '';
  String? error;

  /// Favourites / progress whose id disappeared in the last list refresh.
  List<LibraryEntry> lost = [];

  DateTime? get lastRefresh {
    final ms = prefs.getInt('lastRefresh');
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  int get _now => DateTime.now().millisecondsSinceEpoch;

  Future<void> init() async {
    try {
      final raw = await _storage.read(key: _credsKey);
      if (raw != null) creds = Credentials.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      creds = null;
    }
    for (final e in await db.library()) {
      _libs.putIfAbsent(e.profile, () => {})[e.key] = e;
    }
    await _loadLocks();
    final v = vlc;
    if (v is AndroidVlc) v.player = AndroidPlayer.fromName(prefs.getString(_playerKey));
    final o = own;
    if (o is OwnPlayer) {
      o
        ..decode = videoDecode
        ..subSize = subSize
        ..onSubSize = setSubSize
        ..audioDelayMs = audioDelayMs
        ..onAudioDelay = setAudioDelayMs;
    }
    _loadProfiles();
    _loadNews();
    _loadSaved();
    _loadHealth();
    await _loadQualities();
    notifyListeners();
    final last = lastRefresh;
    if (creds != null && (last == null || DateTime.now().difference(last) > refreshEvery)) {
      unawaited(refreshCatalog());
    } else if (creds != null) {
      unawaited(_findLost());
      // First run of 1.1.0: take note of the series now, so the next list
      // refresh can already tell what is new.
      if (_known.isEmpty) unawaited(checkSeriesNews());
      analyzeLibraryQuality();
    }
  }

  // ---- Account ----

  /// Checks the credentials with the server, then saves them.
  Future<AccountInfo> signIn(Credentials c) async {
    AccountInfo info;
    try {
      info = await XtreamClient(c).account();
    } on XtreamException catch (e) {
      // "https://" typed for a port that only speaks http: retry as http.
      if (!e.tlsMismatch || !c.server.startsWith('https://')) rethrow;
      c = c.withHttp();
      info = await XtreamClient(c).account();
    }
    await _storage.write(key: _credsKey, value: jsonEncode(c.toJson()));
    await prefs.setInt(_credsAtKey, _now);
    creds = c;
    _changed();
    notifyListeners();
    unawaited(refreshCatalog());
    return info;
  }

  Future<void> signOut() async {
    await _storage.delete(key: _credsKey);
    creds = null;
    notifyListeners();
  }

  Future<AccountInfo?> account() async {
    final c = client;
    if (c == null) return null;
    try {
      return await c.account();
    } finally {
      c.close();
    }
  }

  // ---- Catalog ----

  Future<void> refreshCatalog() async {
    final c = creds;
    if (c == null || refreshing) return;
    refreshing = true;
    error = null;
    notifyListeners();
    try {
      for (final kind in [Kind.live, Kind.movie, Kind.series]) {
        refreshStep = switch (kind) {
          Kind.live => tr('Descargando canales…'),
          Kind.movie => tr('Descargando películas…'),
          _ => tr('Descargando series…'),
        };
        notifyListeners();
        // Download and parse in another isolate: a big list must not freeze the screen.
        final (cats, items) = await downloadKind(c, kind);
        await db.replaceCatalog(kind, cats, items);
      }
      await prefs.setInt('lastRefresh', _now);
      await _refreshHidden();
      await _findLost();
      unawaited(checkSeriesNews());
      analyzeLibraryQuality();
    } catch (e) {
      error = e.toString();
    } finally {
      refreshing = false;
      refreshStep = '';
      notifyListeners();
    }
  }

  Future<void> _findLost() async {
    final out = <LibraryEntry>[];
    for (final e in _library.values) {
      if (!e.favorite && e.lastPlayed == 0) continue;
      final kind = e.kind == Kind.episode ? Kind.series : e.kind;
      final id = e.kind == Kind.episode ? e.seriesId : e.id;
      if (id.isEmpty) continue;
      if (await db.item(kind, id) == null) out.add(e);
    }
    // One lost series shows once, even with several episodes in progress.
    final seen = <String>{};
    lost = [
      for (final e in out)
        if (seen.add(e.kind == Kind.episode ? 'series:${e.seriesId}' : e.key)) e,
    ];
    notifyListeners();
  }

  /// Candidates for one lost entry, best first. Movies get their duration
  /// asked to the server for the top few, to tell remakes and versions apart.
  Future<List<Candidate>> candidatesFor(LibraryEntry e) async {
    final kind = e.kind == Kind.episode ? Kind.series : e.kind;
    final lostItem = LostItem(
      kind: kind,
      name: e.kind == Kind.episode ? e.seriesName : e.name,
      durationSecs: e.kind == Kind.movie ? e.durationSecs : 0,
      tmdbId: e.kind == Kind.episode ? '' : e.tmdbId,
      year: e.year,
      epgId: e.epgId,
    );
    var list = bestByName(lostItem, await db.allOf(kind));
    if (kind == Kind.movie && lostItem.durationSecs > 0 && client != null) {
      final x = client!;
      try {
        list = [
          for (final c in list)
            scoreCandidate(
              lostItem,
              c.item,
              candidateDuration: await x
                  .movieInfo(c.item.id)
                  .then((m) => m.durationSecs)
                  .timeout(const Duration(seconds: 8), onTimeout: () => 0)
                  .catchError((_) => 0),
            ),
        ]..sort((a, b) => b.score.compareTo(a.score));
      } finally {
        x.close();
      }
    }
    return list;
  }

  /// The user picked [replacement] for [old]: favourite and progress move over.
  Future<void> replaceLost(LibraryEntry old, CatalogItem replacement) async {
    if (old.kind == Kind.episode) {
      // Episodes keep their own ids inside the new series; move the series
      // favourite and drop the old episode rows (their ids are gone too).
      for (final e in _library.values.where((x) => x.seriesId == old.seriesId).toList()) {
        await _remove(e.key);
      }
      final fav = _library[LibraryEntry.keyOf(Kind.series, old.seriesId)];
      if (fav != null) await _remove(fav.key);
      await _save(LibraryEntry.fromCatalog(replacement, now: _now, device: deviceId)..favorite = true);
    } else {
      final n = LibraryEntry.fromCatalog(replacement, now: _now, device: deviceId)
        ..favorite = old.favorite
        ..positionSecs = old.positionSecs
        ..durationSecs = old.durationSecs
        ..watched = old.watched
        ..lastPlayed = old.lastPlayed;
      await _remove(old.key);
      await _save(n);
    }
    lost.remove(old);
    notifyListeners();
  }

  Future<void> dismissLost(LibraryEntry old) async {
    lost.remove(old);
    if (old.kind == Kind.episode) {
      for (final e in _library.values.where((x) => x.seriesId == old.seriesId).toList()) {
        await _remove(e.key);
      }
    } else {
      await _remove(old.key);
    }
    notifyListeners();
  }

  // ---- Library ----

  @visibleForTesting
  void debugAdd(LibraryEntry e) => _libs.putIfAbsent(e.profile, () => {})[e.key] = e;

  LibraryEntry? entry(Kind kind, String id) => _library[LibraryEntry.keyOf(kind, id)];

  bool isFavorite(Kind kind, String id) => entry(kind, id)?.favorite ?? false;

  List<LibraryEntry> favorites(Kind kind) =>
      _library.values.where((e) => e.kind == kind && e.favorite && !isHiddenEntry(e)).toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

  /// Netflix-style row: unfinished movies and episodes, newest first.
  List<LibraryEntry> get continueWatching =>
      _library.values
          .where(
            (e) =>
                (e.kind == Kind.movie || e.kind == Kind.episode) &&
                e.lastPlayed > 0 &&
                !e.watched &&
                e.positionSecs > 0 &&
                !isHiddenEntry(e),
          )
          .toList()
        ..sort((a, b) => b.lastPlayed.compareTo(a.lastPlayed));

  /// "Seguir viendo" folder: unfinished movies, or series with an episode
  /// played and not marked as finished, newest first.
  List<CatalogItem> inProgress(Kind kind) {
    if (kind == Kind.movie) {
      return [
        for (final e in continueWatching.where((e) => e.kind == Kind.movie))
          CatalogItem(
            kind: Kind.movie,
            id: e.id,
            name: e.name,
            categoryId: '',
            icon: e.icon,
            extension: e.extension,
            tmdbId: e.tmdbId,
            year: e.year,
          ),
      ];
    }
    if (kind != Kind.series) return const [];
    final eps = _library.values.where((e) => e.kind == Kind.episode && e.lastPlayed > 0 && !isHiddenEntry(e)).toList()
      ..sort((a, b) => b.lastPlayed.compareTo(a.lastPlayed));
    final seen = <String>{};
    return [
      for (final e in eps)
        if (e.seriesId.isNotEmpty && seen.add(e.seriesId))
          CatalogItem(
            kind: Kind.series,
            id: e.seriesId,
            name: e.seriesName,
            categoryId: '',
            icon: e.icon,
            year: e.year,
          ),
    ];
  }

  List<LibraryEntry> get recentChannels =>
      _library.values.where((e) => e.kind == Kind.live && e.lastPlayed > 0).toList()
        ..sort((a, b) => b.lastPlayed.compareTo(a.lastPlayed));

  List<LibraryEntry> episodesOf(String seriesId) =>
      _library.values.where((e) => e.kind == Kind.episode && e.seriesId == seriesId).toList();

  Future<void> toggleFavorite(CatalogItem item) async {
    final e = entry(item.kind, item.id) ?? LibraryEntry.fromCatalog(item, now: _now, device: deviceId);
    e
      ..favorite = !e.favorite
      ..updatedAt = _now
      ..device = deviceId;
    await _save(e);
    notifyListeners();
  }

  Future<void> setWatched(LibraryEntry e, bool watched) async {
    if (watched) _leaveMyListIfSeen(e);
    e
      ..watched = watched
      ..positionSecs = watched ? e.durationSecs : 0
      ..updatedAt = _now
      ..device = deviceId;
    await _save(e);
    notifyListeners();
  }

  /// "Quitar de Continuar viendo": forget the position, keep the rest. For an
  /// episode the whole series leaves "Seguir viendo" (episodes marked as
  /// seen stay seen).
  Future<void> removeFromContinue(LibraryEntry e) async {
    if (e.kind == Kind.episode && e.seriesId.isNotEmpty) return removeSeriesFromContinue(e.seriesId);
    e
      ..positionSecs = 0
      ..updatedAt = _now
      ..device = deviceId;
    await _save(e);
    notifyListeners();
  }

  Future<void> removeSeriesFromContinue(String seriesId) async {
    for (final e in episodesOf(seriesId)) {
      if (e.lastPlayed == 0 && e.positionSecs == 0) continue;
      e
        ..lastPlayed = 0
        ..positionSecs = e.watched ? e.positionSecs : 0
        ..updatedAt = _now
        ..device = deviceId;
      await _save(e);
    }
    notifyListeners();
  }

  /// From the "Seguir viendo" folder or a poster menu.
  Future<void> removeFromInProgress(CatalogItem item) async {
    if (item.kind == Kind.series) return removeSeriesFromContinue(item.id);
    final e = entry(item.kind, item.id);
    if (e != null) await removeFromContinue(e);
  }

  bool isInProgress(CatalogItem item) => item.kind == Kind.series
      ? episodesOf(item.id).any((e) => e.lastPlayed > 0)
      : continueWatching.any((e) => e.kind == item.kind && e.id == item.id);

  /// Marks an episode as seen (or not) without playing it.
  Future<void> setEpisodeWatched(CatalogItem series, Episode ep, bool watched) async {
    final e = _episodeEntry(series, ep);
    await setWatched(e, watched);
  }

  LibraryEntry _episodeEntry(CatalogItem series, Episode ep) {
    final e =
        entry(Kind.episode, ep.id) ??
        LibraryEntry(
          kind: Kind.episode,
          id: ep.id,
          name: ep.title,
          icon: series.icon,
          extension: ep.extension,
          seriesId: series.id,
          seriesName: series.name,
          season: ep.season,
          episode: ep.number,
          tmdbId: series.tmdbId,
          year: series.year,
          updatedAt: _now,
          device: deviceId,
        );
    if (e.durationSecs == 0) e.durationSecs = ep.durationSecs;
    return e;
  }

  /// Movies (not series) can be marked from a poster too.
  Future<void> setMovieWatched(CatalogItem m, bool watched) async {
    final e = entry(Kind.movie, m.id) ?? LibraryEntry.fromCatalog(m, now: _now, device: deviceId);
    await setWatched(e, watched);
  }

  /// Movies and series marked as favourite, most recently added first ("Mi lista").
  List<LibraryEntry> get myList =>
      _library.values
          .where((e) => e.favorite && (e.kind == Kind.movie || e.kind == Kind.series) && !isHiddenEntry(e))
          .toList()
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

  Future<void> _save(LibraryEntry e) async {
    e.profile = profileId;
    _library[e.key] = e;
    await db.saveEntry(e);
    _changed();
  }

  Future<void> _remove(String key, {int? at}) async {
    _library.remove(key);
    await db.deleteEntry(profileId, key);
    // Remember the deletion, so other devices drop it too (and do not bring it back).
    final dead = _deleted..[_deadKey(profileId, key)] = at ?? _now;
    await prefs.setString(_deletedKey, jsonEncode(dead));
    _changed();
  }

  // ---- Sync (stage 2) ----

  static const _deletedKey = 'deletedKeys';
  static const _credsAtKey = 'credsUpdatedAt';
  static const _pinAtKey = 'pinUpdatedAt';
  static const _lockedAtKey = 'lockedUpdatedAt';

  /// 2 (1.0.0) adds profiles; a snapshot from 1 is the first profile's.
  static const snapshotSchema = 2;

  /// A deletion's key: the first profile keeps the old form.
  static String _deadKey(String profile, String key) => profile == defaultProfile ? key : '$profile|$key';
  static (String, String) _splitDead(String k) {
    final i = k.indexOf('|');
    return i < 0 ? (defaultProfile, k) : (k.substring(0, i), k.substring(i + 1));
  }

  /// Called after every local change to the library or the shared settings
  /// (the sync service uploads a few seconds later).
  VoidCallback? onLocalChange;
  bool _merging = false;

  void _changed() {
    if (!_merging) onLocalChange?.call();
  }

  Map<String, int> get _deleted {
    try {
      return (jsonDecode(prefs.getString(_deletedKey) ?? '{}') as Map<String, dynamic>).map(
        (k, v) => MapEntry(k, (v as num).toInt()),
      );
    } catch (_) {
      return {};
    }
  }

  /// Everything this device shares: "my library", the IPTV account, the PIN
  /// and the protected folders. The catalog is never shared.
  Map<String, dynamic> exportSnapshot() => {
    'schema': snapshotSchema,
    'app': 'eterotv',
    'device': deviceId,
    'library': [
      for (final lib in _libs.values)
        for (final e in lib.values) e.toRow(),
    ],
    'profiles': [for (final p in _profiles.values) p.toJson()],
    'deleted': _deleted,
    'creds': {'value': creds?.toJson(), 'at': _settingAt(_credsAtKey, creds != null)},
    'pin': {'value': _pin, 'at': _settingAt(_pinAtKey, _pin != null)},
    'locked': {'value': _locked.toList()..sort(), 'at': _settingAt(_lockedAtKey, _locked.isNotEmpty)},
    // 1.1.0: «Lo nuevo». Older versions ignore these keys.
    'seriesKnown': _knownJson(),
    'seriesNews': _newsJson(),
    // 2.2.0: saved searches (per profile) and channels that failed or played.
    'savedSearches': _savedJson(),
    'channelHealth': _healthJson(),
  };

  /// When a shared setting was last changed. Settings saved before 0.4.0
  /// have no date: they count as the oldest (1), so they still reach a new
  /// device but any later change wins.
  int _settingAt(String key, bool hasValue) => prefs.getInt(key) ?? (hasValue ? 1 : 0);

  /// Takes what is newer in another device's snapshot. Returns how many
  /// things changed here.
  Future<int> mergeSnapshot(Map<String, dynamic> data) async {
    final schema = data['schema'];
    if (schema != snapshotSchema && schema != 1) return 0; // written by a newer version
    var n = 0;
    _merging = true;
    try {
      // Profiles first: the newest change of each wins; a removed one takes
      // its library with it.
      var profilesChanged = false;
      for (final raw in (data['profiles'] as List?) ?? const []) {
        final p = Profile.fromJson(Map<String, dynamic>.from(raw as Map));
        final local = _profiles[p.id];
        if (local != null && local.updatedAt >= p.updatedAt) continue;
        _profiles[p.id] = p;
        profilesChanged = true;
        if (p.deleted) await _dropProfileData(p.id);
        n++;
      }
      if (profilesChanged) {
        await prefs.setString(_profilesKey, jsonEncode([for (final p in _profiles.values) p.toJson()]));
        if (_profiles[profileId]?.deleted != false) {
          profileId = profiles.first.id;
          profileChosen = false;
        }
        _applyProfile();
      }
      // Deletions first, so a deleted favourite is not brought back.
      final dead = _deleted;
      var deadChanged = false;
      for (final MapEntry(:key, :value) in ((data['deleted'] as Map?) ?? const {}).entries) {
        final at = (value as num).toInt();
        if (at <= (dead[key] ?? 0)) continue;
        dead[key as String] = at;
        deadChanged = true;
        final (profile, k) = _splitDead(key);
        final local = _libs[profile]?[k];
        if (local != null && local.updatedAt <= at) {
          _libs[profile]!.remove(k);
          await db.deleteEntry(profile, k);
          n++;
        }
      }
      if (deadChanged) await prefs.setString(_deletedKey, jsonEncode(dead));
      for (final raw in (data['library'] as List?) ?? const []) {
        final e = LibraryEntry.fromRow(Map<String, Object?>.from(raw as Map));
        if (_profiles[e.profile]?.deleted ?? false) continue;
        if (e.updatedAt <= (dead[_deadKey(e.profile, e.key)] ?? 0)) continue;
        final lib = _libs.putIfAbsent(e.profile, () => {});
        final local = lib[e.key];
        if (local != null && local.updatedAt >= e.updatedAt) continue;
        lib[e.key] = e;
        await db.saveEntry(e);
        n++;
      }
      // Shared settings: the newest wins as a whole.
      int at(String k) => ((data[k] as Map?)?['at'] as num?)?.toInt() ?? 0;
      Object? value(String k) => (data[k] as Map?)?['value'];
      final remoteCreds = value('creds') is Map
          ? Credentials.fromJson(Map<String, dynamic>.from(value('creds')! as Map))
          : null;
      // A device with nothing yet takes the other one's even without a date
      // (devices still on 0.4.0-0.6.0 send 0 for settings from before 0.4.0).
      if (remoteCreds != null && (at('creds') > (prefs.getInt(_credsAtKey) ?? 0) || creds == null)) {
        final c = remoteCreds;
        await _storage.write(key: _credsKey, value: jsonEncode(c.toJson()));
        await prefs.setInt(_credsAtKey, max(at('creds'), 1));
        final first = creds == null;
        creds = c;
        n++;
        if (first || lastRefresh == null) unawaited(refreshCatalog());
      }
      if (at('pin') > (prefs.getInt(_pinAtKey) ?? 0) || (_pin == null && value('pin') is String)) {
        final pin = value('pin') as String?;
        if (pin == null) {
          await _storage.delete(key: _pinKey);
        } else {
          await _storage.write(key: _pinKey, value: pin);
        }
        _pin = pin;
        await prefs.setInt(_pinAtKey, max(at('pin'), 1));
        n++;
      }
      if (at('locked') > (prefs.getInt(_lockedAtKey) ?? 0) ||
          (_locked.isEmpty && (value('locked') as List? ?? const []).isNotEmpty)) {
        _locked = {for (final f in (value('locked') as List? ?? const [])) f as String};
        await prefs.setStringList(_lockedKey, _locked.toList()..sort());
        await prefs.setInt(_lockedAtKey, max(at('locked'), 1));
        await _refreshHidden();
        n++;
      }
      n += await _mergeNews(data);
      n += await _mergeSaved(data);
      n += await _mergeHealth(data);
    } finally {
      _merging = false;
    }
    if (n > 0) notifyListeners();
    return n;
  }

  // ---- Playing ----

  /// Null when it is fine to play; otherwise a message for the user.
  Future<String?> connectionWarning() async {
    try {
      final a = await account().timeout(const Duration(seconds: 6));
      if (a != null && a.full) {
        return tr(
          'Tu proveedor permite {0} reproducciones a la vez y ya hay {1} en uso. Cierra VLC en otro dispositivo o espera un momento.',
          [a.maxConnections, a.activeConnections],
        );
      }
    } catch (_) {
      // No answer: let VLC try anyway.
    }
    return null;
  }

  Future<void> playLive(CatalogItem ch) async {
    final x = client!;
    final e = entry(Kind.live, ch.id) ?? LibraryEntry.fromCatalog(ch, now: _now, device: deviceId);
    e
      ..lastPlayed = _now
      ..updatedAt = _now
      ..device = deviceId;
    await _save(e);
    notifyListeners();
    final p = player;
    if (p is OwnPlayer) {
      p
        ..nextEpg = (() => epgFor(ch.id, epgId: ch.epgId))
        ..nextHealth = ((ok) => markChannel(ch.id, ok));
    }
    _nowPlaying = e;
    _nowPos = 0;
    try {
      await p.play(x.liveUrl(ch.id), title: ch.name);
    } finally {
      _nowPlaying = null;
      _handedOff = false;
    }
    _playerClosedAt = _now;
    _lastWatched = ch.id;
    x.close();
  }

  // ---- Picture and sound quality (2.7.0) ----

  /// What is known of each movie, series and episode, by «kind:id».
  final Map<String, MediaQuality> _qualities = {};

  /// When the provider was last asked about each one (also when it said nothing).
  final Map<String, int> _qualityChecked = {};
  final List<CatalogItem> _qualityQueue = [];
  int _qualityWorkers = 0;

  /// The provider is asked again after this long (a file can be replaced).
  static const qualityRecheck = Duration(days: 14);
  static const _maxQualityQueue = 400;

  Future<void> _loadQualities() async {
    try {
      for (final e in (await db.qualities()).entries) {
        _qualityChecked[e.key] = e.value.$2;
        final q = MediaQuality.decode(e.value.$1);
        if (q != null) _qualities[e.key] = q;
      }
    } catch (_) {}
  }

  /// Picture and sound of a movie, series or episode: what the provider or
  /// the player said, plus what its title says. Null when nothing is known.
  MediaQuality? qualityFor(Kind kind, String id, {String name = ''}) {
    final stored = _qualities['${kind.name}:$id'];
    final fromName = qualityFromName(name);
    if (stored == null) return fromName;
    return stored.merge(fromName);
  }

  /// An entry of the library: an episode falls back on its series.
  MediaQuality? qualityOfEntry(LibraryEntry e) {
    if (e.kind != Kind.episode) return qualityFor(e.kind, e.id, name: e.name);
    final ep = qualityFor(Kind.episode, e.id, name: e.name);
    final series = qualityFor(Kind.series, e.seriesId, name: e.seriesName);
    return ep == null ? series : ep.merge(series);
  }

  /// Keeps [q] for one item. What the player measured is not replaced by
  /// the provider's details.
  Future<void> noteQuality(Kind kind, String id, MediaQuality? q, {bool asked = true}) =>
      _noteQualities([(kind, id, q)], asked: asked);

  Future<void> _noteQualities(List<(Kind, String, MediaQuality?)> list, {bool asked = true}) async {
    final rows = <(String, String, String, int)>[];
    for (final (kind, id, q) in list) {
      if (id.isEmpty) continue;
      final key = '${kind.name}:$id';
      final old = _qualities[key];
      final merged = q == null ? old : (old == null ? q : q.merge(old));
      final at = asked ? _now : (_qualityChecked[key] ?? 0);
      if (merged != null && !merged.isEmpty) _qualities[key] = merged;
      _qualityChecked[key] = at;
      rows.add((kind.name, id, merged?.encode() ?? '', at));
    }
    if (rows.isEmpty) return;
    notifyListeners();
    try {
      await db.saveQualities(rows);
    } catch (_) {}
  }

  /// The movie's page asked the provider: keep what it said.
  void noteMovieInfo(String id, MovieInfo info) => unawaited(noteQuality(Kind.movie, id, info.quality));

  /// The series' page asked the provider: keep the series and each episode.
  Future<void> noteSeriesInfo(String id, SeriesInfo info) => _noteQualities([
    (Kind.series, id, info.quality),
    for (final l in info.seasons.values)
      for (final ep in l)
        if (ep.quality != null) (Kind.episode, ep.id, ep.quality),
  ]);

  /// Measured while playing: for the movie or episode, and the episode's
  /// series when nothing better is known of it.
  void _notePlayedQuality(LibraryEntry e, MediaQuality q) {
    unawaited(
      _noteQualities([
        (e.kind, e.id, q),
        if (e.kind == Kind.episode && e.seriesId.isNotEmpty) (Kind.series, e.seriesId, q),
      ], asked: false),
    );
  }

  bool _qualityDue(CatalogItem it) {
    if (it.kind != Kind.movie && it.kind != Kind.series) return false;
    final at = _qualityChecked['${it.kind.name}:${it.id}'];
    return at == null || _now - at > qualityRecheck.inMilliseconds;
  }

  /// Asks the provider, in the background and two at a time, for the
  /// details of [items] not asked recently (search results, the library).
  /// [fetchMovie]/[fetchSeries] are for tests.
  /// [first]: before what is waiting (what the user is looking at now).
  void analyzeQuality(
    Iterable<CatalogItem> items, {
    bool first = false,
    Future<MovieInfo> Function(String id)? fetchMovie,
    Future<SeriesInfo> Function(String id)? fetchSeries,
  }) {
    final add = <CatalogItem>[
      for (final it in items)
        if (_qualityDue(it)) it,
    ];
    _qualityQueue.removeWhere((q) => add.any((it) => it.kind == q.kind && it.id == q.id));
    if (first) {
      _qualityQueue.insertAll(0, add);
    } else {
      _qualityQueue.addAll(add);
    }
    if (_qualityQueue.length > _maxQualityQueue) _qualityQueue.removeRange(_maxQualityQueue, _qualityQueue.length);
    while (_qualityWorkers < 2 && _qualityQueue.isNotEmpty) {
      _qualityWorkers++;
      unawaited(_qualityWorker(fetchMovie, fetchSeries));
    }
  }

  /// Done when nothing is waiting (for tests).
  Future<void> get qualityIdle async {
    while (_qualityWorkers > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> _qualityWorker(
    Future<MovieInfo> Function(String id)? fetchMovie,
    Future<SeriesInfo> Function(String id)? fetchSeries,
  ) async {
    final x = fetchMovie == null || fetchSeries == null ? client : null;
    try {
      while (_qualityQueue.isNotEmpty) {
        final it = _qualityQueue.removeAt(0);
        if (!_qualityDue(it)) continue;
        try {
          if (it.kind == Kind.movie) {
            final info = await (fetchMovie ?? x!.movieInfo)(it.id).timeout(const Duration(seconds: 20));
            await noteQuality(Kind.movie, it.id, info.quality);
          } else {
            final info = await (fetchSeries ?? x!.seriesInfo)(it.id).timeout(const Duration(seconds: 20));
            await noteSeriesInfo(it.id, info);
          }
        } catch (_) {
          // No answer: tried again another time.
        }
      }
    } finally {
      x?.close();
      _qualityWorkers--;
    }
  }

  /// Favourites, «Seguir viendo» and everything played, of every profile.
  void analyzeLibraryQuality() {
    if (creds == null) return;
    final items = <CatalogItem>[];
    final all = [for (final l in _libs.values) ...l.values]..sort((a, b) => b.lastPlayed.compareTo(a.lastPlayed));
    for (final e in all) {
      if (!e.favorite && e.lastPlayed == 0 && e.positionSecs == 0) continue;
      if (e.kind == Kind.movie || e.kind == Kind.series) {
        items.add(CatalogItem(kind: e.kind, id: e.id, name: e.name, categoryId: ''));
      } else if (e.kind == Kind.episode && e.seriesId.isNotEmpty) {
        items.add(CatalogItem(kind: Kind.series, id: e.seriesId, name: e.seriesName, categoryId: ''));
      }
    }
    analyzeQuality(items);
  }

  // ---- Lo nuevo (series with a new season or episodes) ----

  static const _knownKey = 'seriesKnown';
  static const _newsKey = 'seriesNews';
  static const maxNewsChecks = 80;

  /// What was last seen of each series someone watched (shared by all
  /// profiles and devices, through the sync).
  final Map<String, SeriesShape> _known = {};

  /// Each profile's marks, by series id (synced).
  final Map<String, Map<String, SeriesNews>> _news = {};
  final Map<String, CatalogItem> _newsItems = {};
  bool _checkingNews = false;

  void _loadNews() {
    try {
      final k = jsonDecode(prefs.getString(_knownKey) ?? '{}') as Map<String, dynamic>;
      _known.addAll({for (final e in k.entries) e.key: SeriesShape.fromJson(e.value)});
      _readNews(jsonDecode(prefs.getString(_newsKey) ?? '{}') as Map<String, dynamic>, _news);
    } catch (_) {}
    unawaited(_loadNewsItems());
  }

  static void _readNews(Map<String, dynamic> j, Map<String, Map<String, SeriesNews>> into) {
    for (final p in j.entries) {
      final m = into.putIfAbsent(p.key, () => {});
      for (final e in (p.value as Map).entries) {
        m[e.key as String] = SeriesNews.fromJson(Map<String, dynamic>.from(e.value as Map));
      }
    }
  }

  Map<String, Object?> _knownJson() => {for (final e in _known.entries) e.key: e.value.toJson()};
  Map<String, Object?> _newsJson() => {
    for (final p in _news.entries) p.key: {for (final e in p.value.entries) e.key: e.value.toJson()},
  };

  Future<void> _saveNews() async {
    await prefs.setString(_knownKey, jsonEncode(_knownJson()));
    await prefs.setString(_newsKey, jsonEncode(_newsJson()));
    _changed();
  }

  Future<void> _loadNewsItems() async {
    for (final id in {for (final m in _news.values) ...m.keys}) {
      if (_newsItems.containsKey(id)) continue;
      final it = await db.item(Kind.series, id);
      if (it != null) _newsItems[id] = it;
    }
    notifyListeners();
  }

  /// Series a profile watched (an episode played or marked), newest first.
  List<String> _watchedSeries(Iterable<LibraryEntry> lib) {
    final last = <String, int>{};
    for (final e in lib) {
      if (e.kind != Kind.episode || e.seriesId.isEmpty || (e.lastPlayed == 0 && !e.watched)) continue;
      final t = e.lastPlayed > (last[e.seriesId] ?? -1) ? e.lastPlayed : last[e.seriesId]!;
      last[e.seriesId] = t;
    }
    return last.keys.toList()..sort((a, b) => last[b]!.compareTo(last[a]!));
  }

  /// «Lo nuevo» of the profile in use: series from its history with a new
  /// season or new episodes, newest find first.
  List<(CatalogItem, NewsKind)> get whatsNew {
    final out = [
      for (final e in (_news[profileId] ?? const <String, SeriesNews>{}).entries)
        if (!e.value.seen && _newsItems[e.key] != null) (e.key, e.value),
    ]..sort((a, b) => b.$2.at.compareTo(a.$2.at));
    return [for (final (id, n) in out) (_newsItems[id]!, n.kind)];
  }

  /// After a list refresh: asks the provider for the seasons of the series
  /// any profile watched (the most recent [maxNewsChecks]) and compares them
  /// with what was seen last time, on any device. [fetch] is for tests.
  Future<void> checkSeriesNews({Future<SeriesInfo> Function(String id)? fetch}) async {
    if (_checkingNews) return;
    _checkingNews = true;
    try {
      final now = _now;
      for (final m in _news.values) {
        m.removeWhere((_, n) => now - n.at > SeriesNews.keepFor.inMilliseconds);
      }
      final watchers = <String, Set<String>>{}; // series → profiles that watched it
      for (final p in _libs.entries) {
        if (_profiles[p.key]?.deleted ?? false) continue;
        for (final id in _watchedSeries(p.value.values)) {
          watchers.putIfAbsent(id, () => {}).add(p.key);
        }
      }
      final x = fetch == null ? client : null;
      if (fetch == null && x == null) return;
      Future<SeriesInfo> get(String id) => fetch != null ? fetch(id) : x!.seriesInfo(id);
      final queue = watchers.keys.take(maxNewsChecks).toList();
      Future<void> worker() async {
        while (queue.isNotEmpty) {
          final id = queue.removeLast();
          try {
            final info = await get(id).timeout(const Duration(seconds: 20));
            // The same answer says the episodes' quality (2.7.0).
            unawaited(noteSeriesInfo(id, info));
            final shape = SeriesShape.of(info);
            final before = _known[id];
            final kind = newsBetween(before, shape);
            if (kind != null) {
              for (final p in watchers[id]!) {
                final m = _news.putIfAbsent(p, () => {});
                final old = m[id];
                final pending = old != null && !old.seen;
                // Keep the older "before" while the earlier news is not seen yet.
                m[id] = SeriesNews(
                  pending && old.kind == NewsKind.season ? NewsKind.season : kind,
                  pending ? old.before : before!,
                  now,
                );
              }
            }
            if (shape.lastSeason > 0) _known[id] = before == null ? shape : furthest(before, shape);
          } catch (_) {
            // Not answered: try again next refresh.
          }
        }
      }

      await Future.wait([for (var i = 0; i < 4; i++) worker()]);
      x?.close();
      await _saveNews();
      await _loadNewsItems();
    } finally {
      _checkingNews = false;
    }
  }

  /// Playing a new episode clears the series' mark for that profile.
  void _seenNews(LibraryEntry e) {
    final n = _news[e.profile]?[e.seriesId];
    if (e.kind != Kind.episode || n == null || n.seen || !n.seenWith(e.season, e.episode)) return;
    _news[e.profile]![e.seriesId] = SeriesNews(n.kind, n.before, _now, seen: true);
    notifyListeners();
    unawaited(_saveNews());
  }

  /// From another device: the furthest look at each series, and the newest
  /// change of each mark.
  Future<int> _mergeNews(Map<String, dynamic> data) async {
    var n = 0;
    for (final e in ((data['seriesKnown'] as Map?) ?? const {}).entries) {
      final remote = SeriesShape.fromJson(e.value);
      final local = _known[e.key];
      final best = local == null ? remote : furthest(local, remote);
      if (identical(best, local) || remote.lastSeason == 0) continue;
      _known[e.key as String] = best;
      n++;
    }
    final remote = <String, Map<String, SeriesNews>>{};
    _readNews(Map<String, dynamic>.from((data['seriesNews'] as Map?) ?? const {}), remote);
    for (final p in remote.entries) {
      if (_profiles[p.key]?.deleted ?? false) continue;
      final m = _news.putIfAbsent(p.key, () => {});
      for (final e in p.value.entries) {
        if ((m[e.key]?.at ?? -1) >= e.value.at) continue;
        m[e.key] = e.value;
        n++;
      }
    }
    if (n > 0) {
      await prefs.setString(_knownKey, jsonEncode(_knownJson()));
      await prefs.setString(_newsKey, jsonEncode(_newsJson()));
      await _loadNewsItems();
    }
    return n;
  }

  // ---- Guide (live channels) ----

  final Map<String, (DateTime, Future<List<EpgEntry>>)> _epg = {};
  int _epgRunning = 0;
  final List<Completer<void>> _epgQueue = [];

  /// Now and next of a channel, from the provider. Kept 10 minutes; at most 4
  /// requests at a time (a list shows many channels at once). Empty when the
  /// provider has no guide for it or does not answer.
  Future<List<EpgEntry>> epgFor(String channelId, {String epgId = ''}) {
    final hit = _epg[channelId];
    if (hit != null && DateTime.now().difference(hit.$1) < const Duration(minutes: 10)) return hit.$2;
    final f = _loadEpg(channelId, epgId);
    _epg[channelId] = (DateTime.now(), f);
    return f;
  }

  Future<List<EpgEntry>> _loadEpg(String channelId, String epgId) async {
    // The full guide, when this device has a recent one, saves a request.
    if (epgId.isNotEmpty && guideFresh) {
      final g = await db.guideOf(epgId, _now);
      if (g.isNotEmpty && g.first.isOn(DateTime.now())) return g;
    }
    final x = client;
    if (x == null) return [];
    if (_epgRunning >= 4) {
      final turn = Completer<void>();
      _epgQueue.add(turn);
      await turn.future;
    }
    _epgRunning++;
    try {
      return await x.shortEpg(channelId).timeout(const Duration(seconds: 15));
    } catch (_) {
      _epg.remove(channelId); // try again next time
      return [];
    } finally {
      x.close();
      _epgRunning--;
      if (_epgQueue.isNotEmpty) _epgQueue.removeAt(0).complete();
    }
  }

  // ---- Full guide (2.2.0: to search what is on now) ----

  static const _guideAtKey = 'guideAt';
  static const _guideFailedKey = 'guideFailedAt';

  /// A guide this old is downloaded again before searching in it. It keeps
  /// [guideSpan] ahead, so what is on stays right in between.
  static const guideMaxAge = Duration(hours: 4);
  static const guideSpan = Duration(hours: 10);

  bool guideLoading = false;

  /// The provider did not give its full guide (some do not): the searches
  /// look only in the channel names then.
  bool guideFailed = false;
  Future<bool>? _guideJob;

  bool get guideFresh => _now - (prefs.getInt(_guideAtKey) ?? 0) < guideMaxAge.inMilliseconds;

  /// Downloads the provider's full guide (`xmltv.php`) when this device has
  /// none recent. Only what is on in the next hours is kept, and only for
  /// the channels of the list. It is asked only by searches that look in
  /// the guide, never with the list (it can be big). [fetch] is for tests.
  Future<bool> ensureGuide({Future<List<GuideRow>> Function(int from, int to, Set<String> ids)? fetch}) {
    if (guideFresh) return Future.value(true);
    final failedAt = prefs.getInt(_guideFailedKey) ?? 0;
    if (fetch == null && _now - failedAt < const Duration(hours: 1).inMilliseconds) {
      guideFailed = true;
      return Future.value(false);
    }
    return _guideJob ??= _downloadGuide(fetch).whenComplete(() => _guideJob = null);
  }

  Future<bool> _downloadGuide(Future<List<GuideRow>> Function(int, int, Set<String>)? fetch) async {
    final c = creds;
    if (c == null && fetch == null) return false;
    guideLoading = true;
    notifyListeners();
    try {
      final now = _now;
      final to = now + guideSpan.inMilliseconds;
      final ids = await db.liveEpgIds();
      final rows = fetch != null
          ? await fetch(now, to, ids)
          : await downloadGuide(c!, from: now, to: to, channels: ids).timeout(const Duration(minutes: 5));
      await db.replaceGuide(rows);
      await prefs.setInt(_guideAtKey, now);
      guideFailed = false;
      return true;
    } catch (_) {
      await prefs.setInt(_guideFailedKey, _now);
      guideFailed = true;
      return false;
    } finally {
      guideLoading = false;
      notifyListeners();
    }
  }

  // ---- Channels that work (2.2.0) ----

  static const _healthKey = 'channelHealth';

  /// Channels that failed or played lately, by id (all profiles, synced).
  final Map<String, ChannelHealth> _health = {};
  final Set<String> _probing = {};

  /// A channel checked this recently is not checked again.
  static const probeAgainAfter = Duration(minutes: 15);

  /// Right after a channel closes the server still counts that connection
  /// and may refuse the next one (Jose: a channel just watched went grey on
  /// going back). 2.2.2: the channel just watched is not checked (the player
  /// already told), and a miss in this time marks nothing; other channels
  /// are still checked (2.2.1 checked none for 90 s, Jose did not like it).
  static const probeQuietAfterPlay = Duration(seconds: 60);
  static const skipWatchedFor = Duration(minutes: 15);
  int _playerClosedAt = 0;
  String? _lastWatched;

  @visibleForTesting
  static Duration probeRetryAfter = const Duration(seconds: 3);

  void _loadHealth() {
    try {
      final j = jsonDecode(prefs.getString(_healthKey) ?? '{}') as Map<String, dynamic>;
      for (final e in j.entries) {
        if (ChannelHealth.fromJson(e.value) case final h?) _health[e.key] = h;
      }
    } catch (_) {}
  }

  Map<String, Object> _healthJson() {
    final now = _now;
    return {
      for (final e in _health.entries)
        if (e.value.fresh(now)) e.key: e.value.toJson(),
    };
  }

  Future<void> _saveHealth() async {
    _health.removeWhere((_, h) => !h.fresh(_now));
    await prefs.setString(_healthKey, jsonEncode(_healthJson()));
    _changed();
  }

  ChannelStatus channelStatus(String id) {
    if (_probing.contains(id)) return ChannelStatus.checking;
    final h = _health[id];
    if (h == null || !h.fresh(_now)) return ChannelStatus.unknown;
    return h.ok ? ChannelStatus.up : ChannelStatus.down;
  }

  /// When the channel was last marked (for «sin señal hace 20 min»).
  DateTime? channelCheckedAt(String id) {
    final h = _health[id];
    return h == null ? null : DateTime.fromMillisecondsSinceEpoch(h.at);
  }

  bool isChannelDown(String id) => channelStatus(id) == ChannelStatus.down;

  /// The player says whether the channel opened (or the check did).
  Future<void> markChannel(String id, bool ok) async {
    _health[id] = ChannelHealth(ok, _now);
    notifyListeners();
    await _saveHealth();
  }

  /// Checks one channel (the one the remote stays on, or a search result).
  /// One at a time, never while EteroTV plays, and not again for
  /// [probeAgainAfter]. [probe] is for tests.
  Future<void> probeChannel(String id, {Future<bool?> Function(String id)? probe}) async {
    final h = _health[id];
    if (h != null && _now - h.at < probeAgainAfter.inMilliseconds) return;
    if (_probing.isNotEmpty) return;
    final sincePlay = _now - _playerClosedAt;
    if (id == _lastWatched && sincePlay < skipWatchedFor.inMilliseconds) return;
    final o = own;
    if (o is OwnPlayer && o.isOpen) return;
    final x = probe == null ? client : null;
    if (probe == null && x == null) return;
    _probing.add(id);
    notifyListeners();
    try {
      Future<bool?> once() => probe != null ? probe(id) : x!.probeLive(id);
      var ok = await once();
      // One miss can be the server being slow: down only if it misses twice.
      if (ok == false) {
        await Future<void>.delayed(probeRetryAfter);
        ok = await once();
      }
      // A full account refuses any channel: that says nothing of this one.
      if (ok == false && probe == null && await connectionWarning() != null) ok = null;
      if (ok == false && sincePlay < probeQuietAfterPlay.inMilliseconds) ok = null;
      if (ok != null) await markChannel(id, ok);
    } finally {
      x?.close();
      _probing.remove(id);
      notifyListeners();
    }
  }

  Future<int> _mergeHealth(Map<String, dynamic> data) async {
    var n = 0;
    final now = _now;
    for (final e in ((data['channelHealth'] as Map?) ?? const {}).entries) {
      final h = ChannelHealth.fromJson(e.value);
      if (h == null || !h.fresh(now) || (_health[e.key]?.at ?? -1) >= h.at) continue;
      _health[e.key as String] = h;
      n++;
    }
    if (n > 0) await prefs.setString(_healthKey, jsonEncode(_healthJson()));
    return n;
  }

  // ---- Saved searches (2.2.0) ----

  static const _savedKey = 'savedSearches';

  /// Each profile's saved searches, by id (synced; deleted ones stay marked).
  final Map<String, Map<String, SavedSearch>> _saved = {};

  void _loadSaved() {
    try {
      _readSaved(jsonDecode(prefs.getString(_savedKey) ?? '{}') as Map<String, dynamic>, _saved);
    } catch (_) {}
  }

  static void _readSaved(Map<String, dynamic> j, Map<String, Map<String, SavedSearch>> into) {
    for (final p in j.entries) {
      final m = into.putIfAbsent(p.key, () => {});
      for (final e in (p.value as Map).values) {
        final s = SavedSearch.fromJson(Map<String, dynamic>.from(e as Map));
        m[s.id] = s;
      }
    }
  }

  Map<String, Object?> _savedJson() => {
    for (final p in _saved.entries) p.key: {for (final e in p.value.entries) e.key: e.value.toJson()},
  };

  Future<void> _storeSaved() => prefs.setString(_savedKey, jsonEncode(_savedJson()));

  /// The profile's saved searches, by name. The first time a profile looks,
  /// it gets the example «Real Madrid Vivo» (deleting it keeps it away).
  List<SavedSearch> get savedSearches {
    final m = _saved.putIfAbsent(profileId, () => {});
    if (!m.containsKey(SavedSearch.exampleId)) {
      m[SavedSearch.exampleId] = SavedSearch.example();
      unawaited(_storeSaved());
    }
    return m.values.where((s) => !s.deleted).toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  String newSearchId() {
    var t = _now;
    final m = _saved[profileId] ?? const {};
    while (m.containsKey('s${t.toRadixString(36)}')) {
      t++;
    }
    return 's${t.toRadixString(36)}';
  }

  Future<void> saveSearch(SavedSearch s) async {
    s
      ..updatedAt = _now
      ..deleted = false;
    _saved.putIfAbsent(profileId, () => {})[s.id] = s;
    notifyListeners();
    await _storeSaved();
    _changed();
  }

  Future<void> deleteSearch(String id) async {
    final s = _saved[profileId]?[id];
    if (s == null) return;
    s
      ..deleted = true
      ..updatedAt = _now;
    notifyListeners();
    await _storeSaved();
    _changed();
  }

  Future<int> _mergeSaved(Map<String, dynamic> data) async {
    final remote = <String, Map<String, SavedSearch>>{};
    _readSaved(Map<String, dynamic>.from((data['savedSearches'] as Map?) ?? const {}), remote);
    remote.removeWhere((p, _) => _profiles[p]?.deleted ?? false);
    final n = mergeSaved(_saved, remote);
    if (n > 0) await _storeSaved();
    return n;
  }

  /// What the library of the profile in use knows of [it], for the filters.
  ItemState itemState(CatalogItem it) {
    final e = entry(it.kind, it.id);
    if (it.kind == Kind.series) {
      final eps = episodesOf(it.id);
      return ItemState(
        seen: eps.any((x) => x.watched),
        started: eps.any((x) => x.watched || x.lastPlayed > 0 || x.positionSecs > 0),
        inProgress: isInProgress(it),
        myList: e?.favorite ?? false,
      );
    }
    final played = e != null && (e.lastPlayed > 0 || e.watched || e.positionSecs > 0);
    return ItemState(
      seen: it.kind == Kind.live ? (e?.lastPlayed ?? 0) > 0 : (e?.watched ?? false),
      started: played,
      inProgress: it.kind == Kind.movie && isInProgress(it),
      myList: e?.favorite ?? false,
    );
  }

  /// Channels whose programme on now is known (they show the progress bar),
  /// from the last [runSearch].
  final Set<String> onNowIds = {};

  /// Runs a search with its filters. Channels: the words may also be in what
  /// is on now (the full guide), and those with the progress bar may go
  /// first. Without words, the filters pick from the library (seen, in
  /// progress, «Mi lista») or from the catalog.
  Future<List<CatalogItem>> runSearch(SavedSearch s, {int limit = 300}) async {
    final now = _now;
    final text = s.text.trim();
    final kinds = s.channelsOnly ? [Kind.live] : (s.kind == null ? null : [s.kind!]);
    bool wants(Kind k) => kinds == null || kinds.contains(k);
    final found = <String, CatalogItem>{};
    void add(Iterable<CatalogItem> l) {
      for (final it in l) {
        found.putIfAbsent('${it.kind.name}:${it.id}', () => it);
      }
    }

    final useGuide = wants(Kind.live) && (s.inGuide || s.filters.contains(SearchFilter.onNow) || s.guideFirst);
    final hasGuide = useGuide && await ensureGuide();
    if (text.isNotEmpty) {
      if (kinds == null) {
        add(await db.search(text, limit: limit));
      } else {
        for (final k in kinds) {
          add(await db.search(text, kind: k, limit: limit));
        }
      }
      if (s.inGuide && hasGuide) add(await db.channelsByEpg(await db.guideMatching(text, now)));
    } else if (s.filters.any(
      (f) => const {SearchFilter.seen, SearchFilter.inProgress, SearchFilter.myList}.contains(f),
    )) {
      final ids = <(Kind, String)>{};
      for (final e in _library.values) {
        final k = e.kind == Kind.episode ? Kind.series : e.kind;
        final id = e.kind == Kind.episode ? e.seriesId : e.id;
        if (id.isNotEmpty && wants(k)) ids.add((k, id));
      }
      for (final (k, id) in ids) {
        if (await db.item(k, id) case final it?) add([it]);
      }
    } else if (s.filters.contains(SearchFilter.onNow) && hasGuide) {
      add(await db.channelsByEpg((await db.guideAt(now)).keys));
    } else {
      for (final k in kinds ?? const [Kind.live, Kind.movie, Kind.series]) {
        add(await db.firstOf(k, limit));
      }
    }
    // What is on now: the full guide, or each channel's short guide for the
    // first ones (a request each, 4 at a time and kept 10 minutes).
    final live = [
      for (final it in found.values)
        if (it.kind == Kind.live) it,
    ];
    final guideNow = hasGuide ? await db.guideAt(now, epgIds: [for (final it in live) it.epgId]) : const {};
    onNowIds.clear();
    final t = DateTime.now();
    final ask = <Future<void>>[];
    for (final it in live) {
      if (guideNow[it.epgId] != null) {
        onNowIds.add(it.id);
      } else if (ask.length < 60 && (s.guideFirst || s.filters.contains(SearchFilter.onNow))) {
        ask.add(
          epgFor(it.id, epgId: it.epgId).then((g) {
            if (nowAndNext(g, t).$1 != null) onNowIds.add(it.id);
          }),
        );
      }
    }
    await Future.wait(ask);
    var out = [
      for (final it in found.values)
        if (!isHiddenItem(it) &&
            passesFilters(
              s,
              it,
              state: itemState(it),
              down: it.kind == Kind.live && isChannelDown(it.id),
              onNow: onNowIds.contains(it.id),
            ))
          it,
    ];
    if (s.guideFirst) out = guideFirst(out, (it) => onNowIds.contains(it.id));
    return out.take(limit).toList();
  }

  Future<String?> playMovie(CatalogItem m) {
    final e = entry(Kind.movie, m.id) ?? LibraryEntry.fromCatalog(m, now: _now, device: deviceId);
    return _play(e, client!.movieUrl(m.id, m.extension));
  }

  Future<String?> playEpisode(CatalogItem series, Episode ep) =>
      _play(_episodeEntry(series, ep), client!.episodeUrl(ep.id, ep.extension));

  /// From the "Continue watching" row.
  ///
  /// An episode is looked up again in its series first (2.4.2): the entry
  /// keeps the file's id and extension from when it was first played, and
  /// the provider can replace the file since. Jose saw, only when resuming
  /// from Inicio, subtitles of another episode mixed with the right ones,
  /// on the TV and the phone (the entry is synced); opening the episode
  /// from its series played it right.
  Future<String?> resume(LibraryEntry e, {Future<SeriesInfo> Function(String seriesId)? fetch}) async {
    final x = client!;
    final String url;
    try {
      if (e.kind == Kind.episode && e.seriesId.isNotEmpty) {
        Episode? now;
        try {
          final info = await (fetch ?? x.seriesInfo)(e.seriesId).timeout(const Duration(seconds: 5));
          unawaited(noteSeriesInfo(e.seriesId, info));
          now = currentEpisodeOf(e, info);
        } catch (_) {
          // No answer: play what the entry has, as before.
        }
        if (now != null && now.id != e.id) {
          e = await _moveEpisode(e, now);
        } else if (now != null && now.extension.isNotEmpty && now.extension != e.extension) {
          e.extension = now.extension;
        }
      }
      url = e.kind == Kind.movie ? x.movieUrl(e.id, e.extension) : x.episodeUrl(e.id, e.extension);
    } finally {
      x.close();
    }
    return _play(e, url);
  }

  /// The provider gave the episode a new id: its progress goes to the new
  /// one, and the old entry leaves «Continuar viendo» (what was seen stays).
  Future<LibraryEntry> _moveEpisode(LibraryEntry old, Episode now) async {
    final e =
        entry(Kind.episode, now.id) ??
        LibraryEntry(
          kind: Kind.episode,
          id: now.id,
          name: now.title,
          icon: old.icon,
          extension: now.extension,
          seriesId: old.seriesId,
          seriesName: old.seriesName,
          season: now.season,
          episode: now.number,
          tmdbId: old.tmdbId,
          year: old.year,
          updatedAt: _now,
          device: deviceId,
        );
    if (e.positionSecs == 0) {
      e
        ..positionSecs = old.positionSecs
        ..durationSecs = old.durationSecs > 0 ? old.durationSecs : now.durationSecs;
    }
    old
      ..positionSecs = 0
      ..lastPlayed = 0
      ..updatedAt = _now
      ..device = deviceId;
    await _save(old);
    return e;
  }

  // ---- Next episode ----

  LibraryEntry? _upNext;

  /// Windows: set when the credits of an episode start, while VLC plays.
  final ValueNotifier<LibraryEntry?> nearEnd = ValueNotifier(null);

  /// The episode that was just finished, once (for "Siguiente episodio").
  LibraryEntry? takeUpNext() {
    final e = _upNext;
    _upNext = null;
    return e;
  }

  /// Closes VLC (Windows), e.g. to start the next episode from the credits.
  Future<void> stopPlayer() => player.stop();

  /// The episode after [e] in its series (next season included), or null.
  Future<(CatalogItem, Episode)?> nextAfter(LibraryEntry e) async {
    if (e.kind != Kind.episode || e.seriesId.isEmpty) return null;
    final x = client;
    if (x == null) return null;
    try {
      final info = await x.seriesInfo(e.seriesId).timeout(const Duration(seconds: 10));
      final all = [for (final k in (info.seasons.keys.toList()..sort())) ...info.seasons[k]!];
      final i = all.indexWhere((ep) => ep.id == e.id);
      if (i < 0 || i + 1 >= all.length) return null;
      final series =
          await db.item(Kind.series, e.seriesId) ??
          CatalogItem(
            kind: Kind.series,
            id: e.seriesId,
            name: e.seriesName,
            categoryId: '',
            icon: e.icon,
            tmdbId: e.tmdbId,
            year: e.year,
          );
      return (series, all[i + 1]);
    } catch (_) {
      return null;
    } finally {
      x.close();
    }
  }

  /// Plays and saves where the user stopped. Returns a note for the user
  /// only when the player did not say where that was.
  Future<String?> _play(LibraryEntry e, String url) async {
    if (e.kind == Kind.movie && e.durationSecs == 0) {
      // Remember the length: it helps to find the movie again after a list change.
      final x = client!;
      try {
        final info = await x.movieInfo(e.id).timeout(const Duration(seconds: 5));
        e.durationSecs = info.durationSecs;
        noteMovieInfo(e.id, info);
      } catch (_) {
      } finally {
        x.close();
      }
    }
    final start = resumeFrom(e.positionSecs, e.durationSecs, watched: e.watched);
    e
      ..lastPlayed = _now
      ..updatedAt = _now
      ..device = deviceId;
    if (e.watched) e.watched = false; // watching again
    await _save(e);
    notifyListeners();

    _upNext = null;
    _seenNews(e);
    var nearEndFired = false;
    var savedPos = start;
    final pl = player;
    if (pl is OwnPlayer) pl.nextQuality = (q) => _notePlayedQuality(e, q);
    _nowPlaying = e;
    _nowPos = start;
    final PlayResult? r;
    try {
      r = await pl.play(
        url,
        title: e.title,
        startSecs: start,
        onProgress: (pos, len) {
          _nowPos = pos;
          // Credits reached while the video still plays (own player, VLC on Windows).
          if (e.kind == Kind.episode && !nearEndFired && creditsReached(pos, len)) {
            nearEndFired = true;
            nearEnd.value = e;
          }
          // Every 10 s of video, the position is written down, so a crash or
          // closing the app without leaving the video keeps it (Jose, 2026-11-19).
          if ((pos - savedPos).abs() >= progressSaveEverySecs) {
            savedPos = pos;
            unawaited(_saveWhilePlaying(e, pos, len));
          }
        },
      );
    } finally {
      _nowPlaying = null;
    }
    // Sent to another device: no «Siguiente episodio» here (2.6.0).
    final handedOff = _handedOff;
    _handedOff = false;
    // VLC did not report: keep what we had and say so.
    if (r == null || r.positionSecs == null) {
      final info = r == null || r.info.isEmpty ? '' : ' (${r.info})';
      return tr('{0} no avisó hasta dónde viste; el avance no se guardó.{1}', [pl.name, info]);
    }
    applyResult(e, r);
    e
      ..updatedAt = _now
      ..device = deviceId;
    await _save(e);
    notifyListeners();
    if (e.watched && e.kind == Kind.episode && !handedOff) _upNext = e;
    // No message when it went well: Jose did not want to see the time
    // after each video (2026-11-10). The list shows the progress.
    return null;
  }

  /// Saves where the video is while it plays. Only on this device: the
  /// synced copy goes when the video ends (or at the next sync after a
  /// crash), not every 10 s over the network. "Seen" is decided at the end:
  /// a movie seen mid-way would leave «Mi lista» even if the user then goes
  /// back and stops half-way.
  Future<void> _saveWhilePlaying(LibraryEntry e, int pos, int len) async {
    e
      ..positionSecs = pos
      ..updatedAt = _now
      ..device = deviceId;
    if (len > 0) e.durationSecs = len;
    e.profile = profileId;
    _library[e.key] = e;
    try {
      await db.saveEntry(e);
    } catch (_) {
      // The next one (or the end of the video) saves it.
    }
  }

  // ---- «Seguir viendo en…» (2.6.0) ----

  LibraryEntry? _nowPlaying;
  int _nowPos = 0;
  bool _handedOff = false;
  (Credentials, SecretKey)? _handoffKey;

  /// The key shared by every device with this IPTV account; null without one.
  Future<SecretKey?> handoffSecret() async {
    final c = creds;
    if (c == null) return null;
    final k = _handoffKey;
    if (k != null && identical(k.$1, c)) return k.$2;
    // The same account over http or https is the same account.
    final server = c.server.replaceFirst(RegExp('^https?://', caseSensitive: false), '').toLowerCase();
    final key = await handoffKey(server, c.username, c.password);
    _handoffKey = (c, key);
    return key;
  }

  /// What plays now, to send to another device: the library entry with the
  /// position and the profile. Null when nothing plays.
  Map<String, Object?>? handoffItem() {
    final e = _nowPlaying;
    if (e == null) return null;
    return {...e.toRow(), 'pos': _nowPos, 'profile': profileId};
  }

  /// It plays on another device now: this one closes without offering the
  /// next episode.
  void markHandedOff() => _handedOff = true;

  static const _bgKey = 'handoffInBackground';

  /// Android: receive «Seguir viendo en…» with EteroTV in the background
  /// (2.6.1, per device; needs «Display over other apps»).
  bool get receiveInBackground => prefs.getBool(_bgKey) ?? false;

  Future<void> setReceiveInBackground(bool v) async {
    await prefs.setBool(_bgKey, v);
    notifyListeners();
  }

  /// The profile a device sent, when this device has it too.
  bool hasProfile(String id) => profiles.any((p) => p.id == id);

  /// Plays what another device sent, from where it was.
  Future<String?> playHandoff(Map<String, dynamic> item) async {
    final sent = LibraryEntry.fromRow(item);
    if (sent.kind == Kind.live) {
      final ch =
          await db.item(Kind.live, sent.id) ??
          CatalogItem(
            kind: Kind.live,
            id: sent.id,
            name: sent.name,
            categoryId: '',
            icon: sent.icon,
            epgId: sent.epgId,
          );
      await playLive(ch);
      return null;
    }
    final pos = (item['pos'] as num?)?.toInt() ?? sent.positionSecs;
    final e = entry(sent.kind, sent.id) ?? sent;
    e
      ..positionSecs = pos
      ..watched = false
      ..profile = profileId
      ..device = deviceId;
    if (e.durationSecs == 0) e.durationSecs = sent.durationSecs;
    if (sent.extension.isNotEmpty) e.extension = sent.extension;
    return resume(e);
  }

  // ---- Folders with PIN ----

  static const _pinKey = 'folder_pin';
  static const _lockedKey = 'locked_folders';

  String? _pin;
  Set<String> _locked = {};
  final Set<String> _unlocked = {};
  Set<String> _hiddenKeys = {};

  bool get hasPin => _pin != null;
  int get lockedCount => _locked.length;

  static String folderKey(Category c) => '${c.kind.name}:${c.id}';

  bool isProtected(Category c) => _locked.contains(folderKey(c));

  /// Protected and not opened with the PIN since the app started.
  bool isLocked(Category c) => isProtected(c) && !_unlocked.contains(folderKey(c));

  bool isHiddenItem(CatalogItem it) {
    final k = '${it.kind.name}:${it.categoryId}';
    return (_locked.contains(k) && !_unlocked.contains(k)) || _hiddenKeys.contains(LibraryEntry.keyOf(it.kind, it.id));
  }

  bool isHiddenEntry(LibraryEntry e) => e.kind == Kind.episode
      ? _hiddenKeys.contains(LibraryEntry.keyOf(Kind.series, e.seriesId))
      : _hiddenKeys.contains(e.key);

  Future<void> _loadLocks() async {
    try {
      _pin = await _storage.read(key: _pinKey);
    } catch (_) {
      _pin = null;
    }
    _locked = (prefs.getStringList(_lockedKey) ?? const []).toSet();
    await _refreshHidden();
  }

  /// Library keys of everything inside folders that are locked right now.
  Future<void> _refreshHidden() async {
    final keys = <String>{};
    for (final f in _locked.difference(_unlocked)) {
      final i = f.indexOf(':');
      final kind = Kind.values.byName(f.substring(0, i));
      for (final id in await db.idsIn(kind, f.substring(i + 1))) {
        keys.add(LibraryEntry.keyOf(kind, id));
      }
    }
    _hiddenKeys = keys;
  }

  bool checkPin(String pin) => _pin != null && pin == _pin;

  static bool validPin(String pin) => RegExp(r'^\d{4}$').hasMatch(pin);

  Future<void> setPin(String pin) async {
    assert(validPin(pin));
    await _storage.write(key: _pinKey, value: pin);
    _pin = pin;
    await prefs.setInt(_pinAtKey, _now);
    _changed();
    notifyListeners();
  }

  /// "Olvidé el PIN": the IPTV password proves it is the owner.
  bool checkAccountPassword(String password) => creds != null && password == creds!.password;

  Future<void> setProtected(Category c, bool protect) async {
    final k = folderKey(c);
    protect ? _locked.add(k) : _locked.remove(k);
    if (protect) _unlocked.remove(k);
    await prefs.setStringList(_lockedKey, _locked.toList()..sort());
    await prefs.setInt(_lockedAtKey, _now);
    _changed();
    await _refreshHidden();
    notifyListeners();
  }

  /// Opens a protected folder until the app closes or [lockAll] runs.
  Future<bool> unlock(Category c, String pin) async {
    if (!checkPin(pin)) return false;
    _unlocked.add(folderKey(c));
    await _refreshHidden();
    notifyListeners();
    return true;
  }

  Future<void> lockAll() async {
    if (_unlocked.isEmpty) return;
    _unlocked.clear();
    await _refreshHidden();
    notifyListeners();
  }

  @visibleForTesting
  static void applyResult(LibraryEntry e, PlayResult r) {
    if (r.durationSecs != null && r.durationSecs! > 0) e.durationSecs = r.durationSecs!;
    if (r.positionSecs != null && r.positionSecs! >= 0) e.positionSecs = r.positionSecs!;
    final wasWatched = e.watched;
    e.watched = isWatched(e.positionSecs, e.durationSecs);
    if (e.watched && !wasWatched) _leaveMyListIfSeen(e);
  }

  /// A movie that was seen leaves "Mi lista" but stays seen (pedido de Jose,
  /// 2026-11-15). Series stay: a seen episode does not finish the series.
  static void _leaveMyListIfSeen(LibraryEntry e) {
    if (e.kind == Kind.movie) e.favorite = false;
  }
}

/// Downloads and parses one list in another isolate, so that a big list does
/// not freeze the screen. Top-level so the closure only carries [c] and [kind].
Future<(List<Category>, List<CatalogItem>)> downloadKind(Credentials c, Kind kind) => Isolate.run(() async {
  final x = XtreamClient(c);
  try {
    return (await x.categories(kind), await x.items(kind));
  } finally {
    x.close();
  }
});

/// The episode of [e] in the series as the provider lists it now: the same
/// id, or else the same season and number. Null if it is not there.
Episode? currentEpisodeOf(LibraryEntry e, SeriesInfo info) {
  final all = [for (final eps in info.seasons.values) ...eps];
  for (final ep in all) {
    if (ep.id == e.id) return ep;
  }
  if (e.season <= 0 || e.episode <= 0) return null;
  for (final ep in all) {
    if (ep.season == e.season && ep.number == e.episode) return ep;
  }
  return null;
}
