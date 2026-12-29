// SPDX-License-Identifier: MIT
/// A Hermes news item as Hermes sends it: `**…**`, `[label](url)`, and a source
/// label with a literal "&". The event, the outlet and the links are invented.
const hermesNewsTideAndHarbourUrl =
    'https://tideandharbour.example.com/news/lighthouse-count-2026/';

/// The second registry table.
const hermesNewsIslandsUrl =
    'https://registry.example.org/lighthouses/islands/byCategory';

/// The whole message body.
const hermesNewsItem =
    '🚨 СРОЧНО · 🛡️ БЕЗОПАСНОСТЬ · 10 октября\n\n'
    '**На острове Примерном уточнили число маяков: 21 действующий маяк, '
    'включая небольшие портовые**\n\n'
    'Выдуманный реестр обновил статистику: две официальные таблицы теперь '
    'суммарно содержат 21 маяк и 865 буёв в прибрежных водах. По '
    'сообщению Tide & Harbour от 10 октября, число маяков увеличилось на два '
    'за счёт ранее не включённых портовых огней.\n\n'
    '**Почему важно:** Существенное уточнение карты маяков в '
    'вымышленном архипелаге.\n\n'
    '**Пока неизвестно:** Изменение проверено по одному независимому изданию '
    '— Tide & Harbour; прежняя версия официальных таблиц не проверена.\n\n'
    '**Источники:** [DEMO — Lighthouse Survey]'
    '(https://registry.example.org/lighthouses/survey/byCategory) · '
    '[DEMO — Island Lighthouses]($hermesNewsIslandsUrl) · '
    '[Tide & Harbour]($hermesNewsTideAndHarbourUrl)';
