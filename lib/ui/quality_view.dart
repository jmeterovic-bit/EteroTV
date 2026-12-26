import 'package:flutter/material.dart';

import '../logic/media_quality.dart';
import 'i18n.dart';
import 'widgets.dart';

/// «Estéreo», «5.1»… for people.
String channelsText(int n) => switch (n) {
  0 => '',
  1 => tr('mono'),
  2 => tr('estéreo'),
  _ => channelsLabel(n),
};

/// The picture and sound of a movie, series or episode, on its page
/// (2.7.0, Jose, 2026-12-26). Says where it was learnt, and when nothing is
/// known yet, that playing it tells.
class QualityDetails extends StatelessWidget {
  const QualityDetails(this.quality, {super.key, this.series = false});
  final MediaQuality? quality;

  /// For a series: what most of its episodes have.
  final bool series;

  @override
  Widget build(BuildContext context) {
    final q = quality;
    final small = Theme.of(context).textTheme.bodySmall?.copyWith(color: Colors.white60);
    if (q == null || q.isEmpty) {
      return Text(tr('Calidad: el proveedor no la informa. Se sabrá al reproducir.'), style: small);
    }
    final picture = [
      ?q.resLabel,
      ?q.hdr,
      ?q.videoCodec,
      if (q.width > 0 && q.height > 0 && q.source != QualitySource.name) '${q.width}×${q.height}',
    ];
    final sound = [?q.audio, if (q.channels > 0) channelsText(q.channels)];
    final from = switch (q.source) {
      QualitySource.name => tr('Según el nombre del proveedor'),
      QualitySource.provider => tr('Según los datos del archivo que da el proveedor'),
      QualitySource.player => tr('Medido al reproducir en este aparato'),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (q.badges.isNotEmpty) ...[QualityMarks(q.badges, size: 12), const SizedBox(height: 6)],
        if (q.cam != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              children: [
                const Icon(Icons.videocam, color: Color(0xFFEF5350), size: 18),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    tr('Filmada en el cine ({0}): imagen y sonido de baja calidad', [q.cam]),
                    style: const TextStyle(color: Color(0xFFEF9A9A)),
                  ),
                ),
              ],
            ),
          ),
        if (picture.isNotEmpty) Text(tr('Imagen: {0}', [picture.join(' · ')])),
        if (sound.isNotEmpty) Text(tr('Sonido: {0}', [sound.join(' · ')])),
        Text(series ? '$from · ${tr('la mayoría de los capítulos')}' : from, style: small),
      ],
    );
  }
}
