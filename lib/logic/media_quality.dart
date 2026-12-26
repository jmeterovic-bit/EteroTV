import 'dart:convert';

import '../iptv/xtream.dart';

/// Where a quality came from, from the least to the most reliable.
enum QualitySource {
  /// Words in the title («4K», «HDR», «CAM»).
  name,

  /// The provider's file details (`get_vod_info` / `get_series_info`:
  /// the `video` and `audio` blocks, read by the server with ffprobe).
  provider,

  /// Measured by EteroTV's own player while the video played.
  player,
}

/// Picture and sound of a movie or an episode (2.7.0, Jose, 2026-12-26).
/// Every part is optional: providers send some of it, or nothing.
class MediaQuality {
  MediaQuality({
    this.res,
    this.width = 0,
    this.height = 0,
    this.hdr,
    this.videoCodec,
    this.audio,
    this.channels = 0,
    this.cam,
    this.source = QualitySource.name,
  });

  /// 4K, FHD (1080p), HD (720p) or SD.
  Quality? res;
  int width;
  int height;

  /// «Dolby Vision», «HDR10+», «HDR10», «HDR» or «HLG».
  String? hdr;

  /// «HEVC», «H.264», «AV1»…
  String? videoCodec;

  /// «Dolby Atmos», «Dolby Digital Plus», «Dolby Digital», «DTS:X»,
  /// «DTS-HD MA», «DTS», «Dolby TrueHD», «AAC»…
  String? audio;

  /// Audio channels: 1, 2, 6 (5.1), 8 (7.1). 0 = not known.
  int channels;

  /// Filmed in a cinema: «CAM», «TS» (telesync) or «TC» (telecine).
  String? cam;

  QualitySource source;

  bool get isEmpty => res == null && hdr == null && videoCodec == null && audio == null && channels == 0 && cam == null;

  /// «1080p» (or the real lines when known).
  String? get resLabel {
    if (res == null) return null;
    final lines = switch (res!) {
      Quality.uhd => '2160p',
      Quality.fhd => '1080p',
      Quality.hd => '720p',
      Quality.sd => height > 0 && height < 600 ? '${height}p' : null,
    };
    return lines == null ? res!.label : '${res!.label} · $lines';
  }

  /// Short marks for a poster's corner, most important first.
  List<String> get badges => [
    if (cam != null) 'CAM',
    if (res != null && res != Quality.sd) res!.label,
    if (hdr != null) hdr == 'Dolby Vision' ? 'DV' : 'HDR',
    if (audio == 'Dolby Atmos' || audio == 'DTS:X') audio == 'Dolby Atmos' ? 'ATMOS' : 'DTS:X',
    if (channels >= 6) channelsLabel(channels),
  ];

  /// [other] fills what this one lacks, and wins where it comes from a more
  /// reliable source (the player over the provider over the title). A cinema
  /// copy said in the title always stays: the file details cannot tell.
  MediaQuality merge(MediaQuality? other) {
    if (other == null) return this;
    final (hi, lo) = other.source.index > source.index ? (other, this) : (this, other);
    final keepRes = hi.res != null;
    return MediaQuality(
      res: hi.res ?? lo.res,
      width: keepRes ? hi.width : lo.width,
      height: keepRes ? hi.height : lo.height,
      hdr: hi.hdr ?? lo.hdr,
      videoCodec: hi.videoCodec ?? lo.videoCodec,
      // Atmos is often only in the title: a plain «Dolby Digital Plus» from
      // the file does not undo it.
      audio: _betterAudio(hi.audio, lo.audio),
      channels: hi.channels > 0 ? hi.channels : lo.channels,
      cam: hi.cam ?? lo.cam,
      source: hi.source,
    );
  }

  static String? _betterAudio(String? hi, String? lo) {
    if (hi == null) return lo;
    if (lo == 'Dolby Atmos' && (hi == 'Dolby Digital Plus' || hi == 'Dolby TrueHD')) return lo;
    if (lo == 'DTS:X' && hi.startsWith('DTS')) return lo;
    return hi;
  }

  Map<String, Object?> toJson() => {
    if (res != null) 'res': res!.name,
    if (width > 0) 'w': width,
    if (height > 0) 'h': height,
    if (hdr != null) 'hdr': hdr,
    if (videoCodec != null) 'vc': videoCodec,
    if (audio != null) 'a': audio,
    if (channels > 0) 'ch': channels,
    if (cam != null) 'cam': cam,
    'src': source.name,
  };

  static MediaQuality fromJson(Map<String, dynamic> j) => MediaQuality(
    res: Quality.values.where((q) => q.name == j['res']).firstOrNull,
    width: asInt(j['w']),
    height: asInt(j['h']),
    hdr: j['hdr'] as String?,
    videoCodec: j['vc'] as String?,
    audio: j['a'] as String?,
    channels: asInt(j['ch']),
    cam: j['cam'] as String?,
    source: QualitySource.values.where((s) => s.name == j['src']).firstOrNull ?? QualitySource.name,
  );

  String encode() => jsonEncode(toJson());
  static MediaQuality? decode(String? s) {
    if (s == null || s.isEmpty) return null;
    try {
      return fromJson(jsonDecode(s) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }
}

/// «Estéreo» is said by the caller (translated); this is the number form.
String channelsLabel(int n) => switch (n) {
  1 => '1.0',
  2 => '2.0',
  3 => '2.1',
  6 => '5.1',
  7 => '6.1',
  8 => '7.1',
  _ => '$n ch',
};

/// By the picture's size. Wide movies (1920×800) are still 1080p, so the
/// width counts first.
Quality? resOf(int width, int height) {
  if (width <= 0 && height <= 0) return null;
  if (width >= 3200 || height >= 1700) return Quality.uhd;
  if (width >= 1700 || height >= 1000) return Quality.fhd;
  if (width >= 1200 || height >= 700) return Quality.hd;
  return Quality.sd;
}

RegExp _word(String p) => RegExp('(?<![A-Z0-9])(?:$p)(?![A-Z0-9])', caseSensitive: false);

final _hdrTags = <(RegExp, String)>[
  (_word(r'DOLBY ?VISION|DOVI|DV'), 'Dolby Vision'),
  (_word(r'HDR10\+|HDR10PLUS'), 'HDR10+'),
  (_word(r'HDR10'), 'HDR10'),
  (_word(r'HDR'), 'HDR'),
  (_word(r'HLG'), 'HLG'),
];

final _camTags = <(RegExp, String)>[
  (_word(r'HD-?CAM|CAM-?RIP|CAM'), 'CAM'),
  (_word(r'HD-?TS|TELESYNC|TS-?RIP|TS'), 'TS'),
  (_word(r'HD-?TC|TELECINE'), 'TC'),
];

final _audioTags = <(RegExp, String)>[
  (_word(r'ATMOS'), 'Dolby Atmos'),
  (_word(r'DTS[ -:]?X'), 'DTS:X'),
  (_word(r'DTS-?HD(?:[ .-]?MA)?'), 'DTS-HD MA'),
  (_word(r'TRUE-?HD'), 'Dolby TrueHD'),
  (RegExp(r'(?<![A-Z0-9])(?:DD\+|DDP|E-?AC-?3)', caseSensitive: false), 'Dolby Digital Plus'),
  (_word(r'DTS'), 'DTS'),
  (_word(r'DD|AC-?3|DOLBY ?DIGITAL'), 'Dolby Digital'),
];

final _channelTags = RegExp(r'(?<![0-9.])([257])[ .]?([01])(?![0-9])');

/// What a title says about its quality («Dune 2 (2024) 4K HDR Atmos»,
/// «Película [CAM]»). Null when it says nothing.
MediaQuality? qualityFromName(String name) {
  if (name.isEmpty) return null;
  final q = MediaQuality(res: qualityOf(name));
  for (final (re, label) in _hdrTags) {
    if (re.hasMatch(name)) {
      q.hdr = label;
      break;
    }
  }
  for (final (re, label) in _camTags) {
    if (re.hasMatch(name)) {
      q.cam = label;
      break;
    }
  }
  // «DD+ 5.1» or «DDP5.1»: the codec may touch the numbers.
  final spaced = name.replaceAllMapped(
    RegExp(r'(DDP|DD\+?|AC3|DTS)([257]\.[01])', caseSensitive: false),
    (m) => '${m[1]} ${m[2]}',
  );
  for (final (re, label) in _audioTags) {
    if (re.hasMatch(spaced)) {
      q.audio = label;
      break;
    }
  }
  final ch = _channelTags.firstMatch(spaced);
  if (ch != null && (q.audio != null || ch[2] == '1')) {
    q.channels = int.parse(ch[1]!) + int.parse(ch[2]!);
  }
  return q.isEmpty ? null : q;
}

/// «hevc» → «HEVC». Null for nothing.
String? videoCodecName(String codec) {
  final c = codec.toLowerCase();
  if (c.isEmpty) return null;
  if (c.contains('hevc') || c.contains('265')) return 'HEVC';
  if (c.contains('264') || c == 'avc' || c.contains('avc1')) return 'H.264';
  if (c.contains('av1')) return 'AV1';
  if (c.contains('vp9')) return 'VP9';
  if (c.contains('mpeg2')) return 'MPEG-2';
  if (c.contains('mpeg4') || c.contains('xvid') || c.contains('divx')) return 'MPEG-4';
  return codec.toUpperCase();
}

/// The sound format from the codec name and, when there is one, its
/// profile («Dolby Digital Plus + Dolby Atmos», «DTS-HD MA») or the
/// track's title.
String? audioCodecName(String codec, {String profile = '', String title = ''}) {
  final c = codec.toLowerCase();
  final extra = '$profile $title';
  final atmos = RegExp('atmos', caseSensitive: false).hasMatch(extra);
  if (c.contains('truehd') || c.contains('mlp')) return atmos ? 'Dolby Atmos' : 'Dolby TrueHD';
  if (c.contains('eac3') || c.contains('e-ac-3') || c == 'ec-3') return atmos ? 'Dolby Atmos' : 'Dolby Digital Plus';
  if (c.contains('ac3') || c.contains('ac-3')) return 'Dolby Digital';
  if (c.contains('dts') || c.contains('dca')) {
    if (RegExp(r'DTS[ -:]?X', caseSensitive: false).hasMatch(extra)) return 'DTS:X';
    if (RegExp(r'MA|HD', caseSensitive: false).hasMatch(profile)) return 'DTS-HD MA';
    return 'DTS';
  }
  if (c.contains('aac')) return 'AAC';
  if (c.contains('opus')) return 'Opus';
  if (c.contains('mp3')) return 'MP3';
  if (c.contains('flac')) return 'FLAC';
  if (c.contains('pcm')) return 'PCM';
  if (c.isEmpty) return atmos ? 'Dolby Atmos' : null;
  return codec.toUpperCase();
}

/// HDR from ffprobe's / mpv's colour transfer («smpte2084» or «pq» = HDR10,
/// «arib-std-b67» or «hlg» = HLG) and Dolby Vision's side data.
String? hdrOf({String transfer = '', bool dolbyVision = false, bool hdr10plus = false}) {
  if (dolbyVision) return 'Dolby Vision';
  final t = transfer.toLowerCase();
  if (t.contains('2084') || t == 'pq') return hdr10plus ? 'HDR10+' : 'HDR10';
  if (t.contains('b67') || t == 'hlg') return 'HLG';
  return null;
}

/// The `video` and `audio` blocks of an Xtream `info` (movie or episode).
/// Many providers leave them empty; then null.
MediaQuality? qualityFromXtream(Map<dynamic, dynamic> info) {
  final v = info['video'] is Map ? info['video'] as Map : const {};
  final a = info['audio'] is Map ? info['audio'] as Map : const {};
  final w = asInt(v['width']), h = asInt(v['height']);
  final side = jsonEncode(v['side_data_list'] ?? const []).toLowerCase();
  final aTags = a['tags'] is Map ? a['tags'] as Map : const {};
  final q = MediaQuality(
    res: resOf(w, h),
    width: w,
    height: h,
    hdr: hdrOf(
      transfer: asStr(v['color_transfer']),
      dolbyVision:
          side.contains('dovi') || side.contains('dolby vision') || asStr(v['codec_tag_string']).startsWith('dv'),
      hdr10plus: side.contains('hdr10+') || side.contains('dynamic metadata'),
    ),
    videoCodec: videoCodecName(asStr(v['codec_name'])),
    audio: audioCodecName(asStr(a['codec_name']), profile: asStr(a['profile']), title: asStr(aTags['title'])),
    channels: asInt(a['channels']),
    source: QualitySource.provider,
  );
  return q.isEmpty ? null : q;
}

/// One quality for a whole series: the one most of its episodes share.
MediaQuality? seriesQuality(Iterable<MediaQuality?> episodes) {
  final known = [
    for (final q in episodes)
      if (q != null && !q.isEmpty) q,
  ];
  if (known.isEmpty) return null;
  final byRes = <Quality?, List<MediaQuality>>{};
  for (final q in known) {
    byRes.putIfAbsent(q.res, () => []).add(q);
  }
  final most = byRes.values.reduce((a, b) => b.length > a.length ? b : a);
  // Within those, the richest one (with HDR or the best sound, when any has it).
  most.sort((a, b) => _score(b).compareTo(_score(a)));
  return most.first;
}

int _score(MediaQuality q) => (q.hdr != null ? 4 : 0) + (q.channels >= 6 ? 2 : 0) + (q.audio != null ? 1 : 0);
