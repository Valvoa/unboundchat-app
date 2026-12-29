// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';
import '../news/news.dart' show newsText, newsOptionalText, newsDate;

enum UiScoreStatus {
  scheduled,
  live,
  halftime,
  final_,
  postponed,
  cancelled;

  String get code => this == final_ ? 'final' : name;
}

enum UiScoreSide { home, away }

enum UiScoreKind { goal, card, sub, other }

/// A result or fixture from a real source. No zero-score defaults.
final class UiScoreBlock extends UiBlock {
  UiScoreBlock({
    required this.status,
    required this.home,
    required this.away,
    this.competition,
    this.minute,
    this.start,
    this.venue,
    List<UiScoreEvent> events = const [],
  }) : events = List.unmodifiable(events);
  final UiScoreStatus status;
  final UiScoreTeam home, away;
  final String? competition, minute, start, venue;
  final List<UiScoreEvent> events;
}

final class UiScoreTeam {
  const UiScoreTeam({required this.name, this.short, this.score});
  final String name;
  final String? short;
  final int? score;
}

final class UiScoreEvent {
  const UiScoreEvent({
    required this.minute,
    required this.side,
    required this.kind,
    required this.text,
  });
  final String minute, text;
  final UiScoreSide side;
  final UiScoreKind kind;
}

String _minute(Map<String, dynamic> map) {
  final value = v.required(map, 'minute');
  if (value is int && value >= 0 && value <= 999) return '$value';
  final text = newsText(map, 'minute', 12);
  if (!RegExp(r"^\d{1,3}(\+\d{1,2})?['′]?$").hasMatch(text)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return text.replaceFirst(RegExp(r"['′]$"), '');
}

UiScoreTeam _team(Object? raw) {
  if (raw is! Map<String, dynamic>) throw UiBlockInvalidReason.wrongType;
  final score = raw['score'];
  if (raw.containsKey('score') && (score is! int || score < 0)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return UiScoreTeam(
    name: newsText(raw, 'name', 60),
    short: newsOptionalText(raw, 'short', 5),
    score: score as int?,
  );
}

UiScoreBlock parseUiScore(Map<String, dynamic> map) {
  final statusCode = v.text(map, 'status', truncate: false);
  final statuses = UiScoreStatus.values.where((s) => s.code == statusCode);
  if (statuses.isEmpty) throw UiBlockInvalidReason.outOfRange;
  final status = statuses.single;
  if (map.containsKey('minute') && status != UiScoreStatus.live) {
    throw UiBlockInvalidReason.outOfRange;
  }
  final home = _team(v.required(map, 'home'));
  final away = _team(v.required(map, 'away'));
  // Partial scorelines imply a result the source did not actually supply.
  if ((home.score == null) != (away.score == null)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return UiScoreBlock(
    status: status,
    home: home,
    away: away,
    competition: newsOptionalText(map, 'competition', 120),
    minute: map.containsKey('minute') ? _minute(map) : null,
    start: map.containsKey('start') ? newsDate(map['start']) : null,
    venue: newsOptionalText(map, 'venue', 160),
    events: [
      if (map.containsKey('events'))
        for (final e in v.objects(map, 'events', 0, 16))
          UiScoreEvent(
            minute: _minute(e),
            side: v.enumValue(e, 'side', UiScoreSide.values),
            kind: v.enumValue(e, 'kind', UiScoreKind.values),
            text: newsText(e, 'text', 200),
          ),
    ],
  );
}

List<String> plainUiScore(UiScoreBlock block, UiPlainTextOptions options) => [
  if (block.competition != null) block.competition!,
  '${block.home.name} ${block.home.score == null ? 'vs' : '${block.home.score} – ${block.away.score}'} ${block.away.name}',
  '${block.status.code}${block.minute == null ? '' : ' · ${block.minute}′'}',
  if (block.start != null) block.start!,
  if (block.venue != null) block.venue!,
  for (final e in block.events)
    '${e.minute} · ${e.side == UiScoreSide.home ? block.home.name : block.away.name} · ${e.kind.name} · ${e.text}',
];

const uiBlockDefinition = UiBlockDefinition<UiScoreBlock>(
  type: 'score',
  parse: parseUiScore,
  plainText: plainUiScore,
);
