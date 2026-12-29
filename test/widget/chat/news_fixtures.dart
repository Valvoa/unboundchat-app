// SPDX-License-Identifier: MIT
// Representative fixture data. These are design examples, not live reporting,
// a real agency statement, or verified match results.
final newsBlockFixtures = <String, Map<String, dynamic>>{
  'news_breaking_ru': {
    'type': 'news',
    'urgency': 'breaking',
    'region': 'Европа',
    'date': '2026-10-18',
    'topic': 'Маяки',
    'title': 'Совет острова Примерного принял план ремонта маяков',
    'summary':
        'Советники поддержали **продолжение ремонта** и призвали соседей к совместным действиям.',
    'points': [
      'План принят после обсуждения в совете.',
      'Следующий шаг — рассмотрение предложений смотрителями.',
    ],
    'unknown': 'Сроки и объём новых мер пока не подтверждены.',
    'sources': [
      {'title': 'Совет острова', 'url': 'https://council.example.org/'},
      {'title': 'Example News Agency', 'url': 'https://news.example.com/'},
    ],
  },
  'news_update_en': {
    'type': 'news',
    'urgency': 'update',
    'region': 'Europe',
    'date': '2026-10-18T16:45:00+02:00',
    'title': 'Example Island council publishes its lighthouse plan',
    'summary':
        'The full text is now available. **The vote is complete**; implementation details remain open.',
    'points': ['The published text sets out the council’s position.'],
    'unknown': 'The keepers have not confirmed a timetable.',
    'sources': [
      {
        'title': 'Council of Example Island',
        'url': 'https://council.example.org/',
      },
    ],
  },
  'news_normal_ru': {
    'type': 'news',
    'region': 'Тенерифе',
    'date': '2026-10-18',
    'title': 'В Санта-Крусе готовятся к домашнему матчу',
    'summary':
        'В центре внимания — встреча **CD Tenerife и Málaga CF**. Организаторы советуют заранее проверить маршрут.',
    'sources': [
      {'title': 'CD Tenerife', 'url': 'https://club.example.org/'},
    ],
    'image': 'https://example.org/tenerife-match.jpg',
  },
  'quote_en': {
    'type': 'quote',
    'text': 'We will report more when the details are confirmed.',
    'author': 'Example newsroom',
    'role': 'Representative attribution',
    'source': 'Example News Agency',
    'url': 'https://news.example.com/',
    'date': '2026-10-18',
  },
  'score_live': {
    'type': 'score',
    'competition': 'LaLiga Hypermotion',
    'status': 'live',
    'minute': '67',
    'venue': 'Heliodoro Rodríguez López',
    'start': '2026-10-18T17:30:00+01:00',
    'home': {'name': 'CD Tenerife', 'short': 'TEN', 'score': 2},
    'away': {'name': 'Málaga CF', 'short': 'MAL', 'score': 1},
    'events': [
      {
        'minute': '12',
        'side': 'home',
        'kind': 'goal',
        'text': 'Player One · 1–0',
      },
      {
        'minute': '34',
        'side': 'away',
        'kind': 'goal',
        'text': 'Player Two · 1–1',
      },
      {'minute': '52', 'side': 'home', 'kind': 'card', 'text': 'Player Four'},
      {
        'minute': '61',
        'side': 'home',
        'kind': 'goal',
        'text': 'Player Three · 2–1',
      },
      {
        'minute': '65',
        'side': 'away',
        'kind': 'sub',
        'text': 'Cambio en el centro del campo',
      },
      {
        'minute': '67',
        'side': 'away',
        'kind': 'other',
        'text': 'Revisión de la jugada',
      },
    ],
  },
  'score_final': {
    'type': 'score',
    'competition': 'LaLiga Hypermotion',
    'status': 'final',
    'home': {'name': 'CD Tenerife', 'score': 2},
    'away': {'name': 'Málaga CF', 'score': 1},
    'venue': 'Heliodoro Rodríguez López',
  },
  'score_scheduled': {
    'type': 'score',
    'competition': 'LaLiga Hypermotion',
    'status': 'scheduled',
    'start': '2026-10-25T17:30:00+00:00',
    'home': {'name': 'CD Tenerife'},
    'away': {'name': 'Málaga CF'},
    'venue': 'Heliodoro Rodríguez López',
  },
};
