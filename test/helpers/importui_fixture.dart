// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/hermes/hermes_history_import_controller.dart';
import 'package:unboundchat/features/hermes/hermes_history_import_models.dart';

/// Representative 41-session stress inventory from the approved design.
List<HermesPastConversation> importuiConversations(
  String language, {
  String state = 'select',
}) {
  final ru = language == 'ru';
  // The row omits the current year; keep that board format stable each year.
  final currentYear = DateTime.now().year;
  final titles = ru
      ? <String?>[
          'Выходные в горах: поезда, домики и список для пикника на вторую неделю августа',
          'Астрономия: заметки о планетах и их спутниках',
          null,
          'Исправить учебную настройку nginx после того, как новый пример сломал демонстрационный сайт',
          'Идеи подарков на день рождения',
          'Перевести пример меню на французский, испанский и японский',
          'Покупки на неделю',
          null,
          'Почему небо на закате часто становится красным и оранжевым?',
          'Черновик благодарности библиотеке за книжный клуб',
          'Вопрос про borrow checker в Rust',
          'Настольные игры на дождливый день',
          'Спланировать грядку с травами',
          'Разбор короткого рассказа',
        ]
      : <String?>[
          'Mountain weekend: trains, cabins and a picnic list for the second week of August',
          'Astronomy: notes on the moons',
          null,
          'Fix the sample nginx config after the latest tutorial step broke the demo site',
          'Birthday gift ideas',
          'Translate the sample menu into French, Spanish and Japanese',
          'Weekly groceries',
          null,
          'Why does the sky turn red at sunset?',
          'Draft thank-you note to the library about the reading club',
          'Rust borrow checker question',
          'Board games for a rainy day',
          'Plan a small herb garden',
          'Read-through of a short story',
        ];
  return [
    for (var i = 0; i < 41; i++)
      HermesPastConversation(
        session: 'specimen-$i',
        title: titles[i % titles.length],
        platform: [3, 10, 18, 25, 32, 39].contains(i)
            ? 'cli'
            : [9, 26].contains(i)
            ? 'discord'
            : 'telegram',
        startedAt: DateTime.utc(
          currentYear,
          10,
          30,
        ).subtract(Duration(days: i * 5)),
        messageCount: [48, 6, 1, 212, 17, 33, 9, 2, 64, 11][i % 10],
        status: switch (state) {
          'all_done' => HermesPastConversationStatus.imported,
          'done' =>
            i == 1 || i == 2
                ? HermesPastConversationStatus.failed
                : HermesPastConversationStatus.imported,
          'running' =>
            i < 4
                ? HermesPastConversationStatus.imported
                : i == 4
                ? HermesPastConversationStatus.importing
                : HermesPastConversationStatus.queued,
          'paused' =>
            i < 4
                ? HermesPastConversationStatus.imported
                : HermesPastConversationStatus.queued,
          _ => HermesPastConversationStatus.available,
        },
      ),
  ];
}

HermesHistoryImportViewState importuiState(String name, String language) =>
    HermesHistoryImportViewState(
      phase: name == 'loading'
          ? HermesHistoryListPhase.loading
          : name == 'failed'
          ? HermesHistoryListPhase.failed
          : HermesHistoryListPhase.ready,
      conversations: ['loading', 'failed', 'empty'].contains(name)
          ? []
          : importuiConversations(language, state: name),
      selected: name == 'select'
          ? {for (var i = 0; i < 9; i++) 'specimen-$i'}
          : name == 'done'
          ? {'specimen-1', 'specimen-2'}
          : {},
      run: switch (name) {
        'running' => const HermesHistoryImportRun(done: 4, total: 9),
        'paused' => const HermesHistoryImportRun(
          done: 4,
          total: 9,
          paused: true,
        ),
        'done' => const HermesHistoryImportRun(done: 39, failed: 2, total: 41),
        _ => null,
      },
    );

class ImportuiFixtureController extends HermesHistoryImportController {
  ImportuiFixtureController(this.initial) : super('fixture');
  final HermesHistoryImportViewState initial;
  @override
  HermesHistoryImportViewState build() => initial;
  @override
  Future<void> open() async {}
  @override
  void recordOffer(String outcome, {String? reason}) {}
  @override
  void toggle(String session) {
    final selected = {...state.selected};
    if (!selected.remove(session)) selected.add(session);
    _selection(selected);
  }

  @override
  void selectAll() =>
      _selection(state.selectable.map((c) => c.session).toSet());
  @override
  void clearSelection() => _selection({});
  void _selection(Set<String> selected) {
    state = HermesHistoryImportViewState(
      phase: state.phase,
      conversations: state.conversations,
      selected: selected,
      run: state.run,
    );
  }
}
