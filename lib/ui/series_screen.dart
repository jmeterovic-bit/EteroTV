import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../iptv/xtream.dart';
import '../logic/progress.dart';
import '../state/app_state.dart';
import 'play.dart';
import 'quality_view.dart';
import 'remote.dart';
import 'theme.dart';
import 'widgets.dart';
import 'i18n.dart';

/// The last episode played if unfinished; otherwise the first one not
/// seen after it (or from the start, if nothing was played here).
Episode? nextEpisode(SeriesInfo info, AppState s) {
  final all = [for (final k in (info.seasons.keys.toList()..sort())) ...info.seasons[k]!];
  bool seen(Episode ep) => s.entry(Kind.episode, ep.id)?.watched ?? false;
  var lastIdx = -1, lastAt = 0;
  for (var i = 0; i < all.length; i++) {
    final e = s.entry(Kind.episode, all[i].id);
    if (e != null && e.lastPlayed > lastAt) {
      lastAt = e.lastPlayed;
      lastIdx = i;
    }
  }
  if (lastIdx >= 0 && !seen(all[lastIdx])) return all[lastIdx];
  for (var i = lastIdx + 1; i < all.length; i++) {
    if (!seen(all[i])) return all[i];
  }
  return null;
}

class SeriesScreen extends StatefulWidget {
  const SeriesScreen({super.key, required this.item});
  final CatalogItem item;

  @override
  State<SeriesScreen> createState() => _SeriesScreenState();
}

class _SeriesScreenState extends State<SeriesScreen> {
  SeriesInfo? _info;
  Object? _error;
  int? _season;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final s = context.read<AppState>();
    final x = s.client;
    if (x == null) return;
    try {
      final info = await x.seriesInfo(widget.item.id);
      if (!mounted) return;
      unawaited(s.noteSeriesInfo(widget.item.id, info));
      // Open on the season of the next episode to watch.
      final next = nextEpisode(info, s);
      setState(() {
        _info = info;
        _season = next?.season ?? (info.seasons.keys.isEmpty ? null : (info.seasons.keys.toList()..sort()).first);
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      x.close();
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = context.watch<AppState>();
    final fav = s.isFavorite(Kind.series, widget.item.id);
    final info = _info;
    final next = info == null ? null : nextEpisode(info, s);
    final seasons = info == null ? <int>[] : (info.seasons.keys.toList()..sort());
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.item.name),
        actions: [
          IconButton(
            tooltip: fav ? tr('Quitar de favoritos') : tr('Agregar a favoritos'),
            icon: Icon(fav ? Icons.star : Icons.star_border, color: fav ? Colors.amber : null),
            onPressed: () => s.toggleFavorite(widget.item),
          ),
        ],
      ),
      body: _error != null
          ? Center(child: Text(tr('No se pudo cargar la serie: {0}', [_error])))
          : info == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (info.plot.isNotEmpty) Text(info.plot, maxLines: 4, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 8),
                QualityDetails(s.qualityFor(Kind.series, widget.item.id, name: widget.item.name), series: true),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    if (next != null)
                      FilledButton.icon(
                        autofocus: true,
                        icon: const Icon(Icons.play_arrow),
                        label: Text(tr('Ver T{0} E{1}', [next.season, next.number])),
                        onPressed: () => playWithChecks(context, (st) => st.playEpisode(widget.item, next)),
                      ),
                    if (s.isInProgress(widget.item))
                      OutlinedButton.icon(
                        icon: const Icon(Icons.close),
                        label: Text(tr('Quitar de Seguir viendo')),
                        onPressed: () => s.removeSeriesFromContinue(widget.item.id),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                FocusTraversalGroup(
                  child: Wrap(
                    spacing: 8,
                    children: [
                      for (final n in seasons)
                        ChoiceChip(
                          label: Text(tr('Temporada {0}', [n])),
                          selected: n == _season,
                          onSelected: (_) => setState(() => _season = n),
                        ),
                    ],
                  ),
                ),
                if (_season != null) _SeasonWatched(series: widget.item, episodes: info.seasons[_season] ?? const []),
                for (final ep in info.seasons[_season] ?? const <Episode>[]) _EpisodeTile(series: widget.item, ep: ep),
              ],
            ),
    );
  }
}

/// "Marcar temporada como vista" / "como no vista".
class _SeasonWatched extends StatelessWidget {
  const _SeasonWatched({required this.series, required this.episodes});
  final CatalogItem series;
  final List<Episode> episodes;

  @override
  Widget build(BuildContext context) {
    final s = context.watch<AppState>();
    final all = episodes.isNotEmpty && episodes.every((ep) => s.entry(Kind.episode, ep.id)?.watched ?? false);
    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton.icon(
        icon: Icon(all ? Icons.remove_done : Icons.done_all),
        label: Text(all ? tr('Marcar temporada como no vista') : tr('Marcar temporada como vista')),
        onPressed: () async {
          for (final ep in episodes) {
            await s.setEpisodeWatched(series, ep, !all);
          }
        },
      ),
    );
  }
}

class _EpisodeTile extends StatelessWidget {
  const _EpisodeTile({required this.series, required this.ep});
  final CatalogItem series;
  final Episode ep;

  @override
  Widget build(BuildContext context) {
    final s = context.watch<AppState>();
    final e = s.entry(Kind.episode, ep.id);
    final dur = (e?.durationSecs ?? 0) > 0 ? e!.durationSecs : ep.durationSecs;
    final watched = e?.watched ?? false;
    final started = e != null && e.positionSecs > 0 && !watched;
    final q = s.qualityFor(Kind.episode, ep.id, name: ep.title)?.badges;
    void play() => playWithChecks(context, (st) => st.playEpisode(series, ep));
    void toggle() => s.setEpisodeWatched(series, ep, !watched);
    // Holding OK (TV) or a long press marks it watched / not watched; the
    // check on the right (reached with →) does the same.
    return RemoteMenu(
      onSelect: play,
      onMenu: toggle,
      child: ListTile(
        leading: CircleAvatar(child: Text('${ep.number}')),
        title: Text(ep.title.isEmpty ? tr('Episodio {0}', [ep.number]) : ep.title),
        subtitle: started
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: 4),
                  LinearProgressIndicator(value: fraction(e.positionSecs, dur), color: accent),
                  Text(progressLabel(e.positionSecs, dur)),
                ],
              )
            : Row(
                children: [
                  Text(
                    [
                      if (dur > 0) formatTime(dur),
                      if (watched) tr('Visto') else if (e != null && e.lastPlayed > 0) tr('Empezado'),
                    ].join(' · '),
                  ),
                  if (q != null && q.isNotEmpty) ...[const SizedBox(width: 8), Flexible(child: QualityMarks(q))],
                ],
              ),
        onTap: play,
        onLongPress: toggle,
        trailing: IconButton(
          tooltip: watched ? tr('Marcar como no visto') : tr('Marcar como visto'),
          icon: Icon(
            watched ? Icons.check_circle : Icons.check_circle_outline,
            color: watched ? Colors.greenAccent : Colors.white38,
          ),
          onPressed: toggle,
        ),
      ),
    );
  }
}
