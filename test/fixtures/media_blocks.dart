// SPDX-License-Identifier: MIT
// Representative fixtures; these are not live tool results.
final mediaExamples = <String, Map<String, dynamic>>{
  'checklist': {
    'title': 'Pack',
    'groups': [
      {
        'name': 'Beach',
        'items': [
          {'text': 'Water', 'checked': true},
          {'text': 'Hat'},
        ],
      },
    ],
  },
  'faq': {
    'items': [
      {'q': 'Where?', 'a': '**Tenerife**'},
      {'q': 'When?', 'a': 'October'},
    ],
  },
  'tabs': {
    'tabs': [
      {'label': 'Budget', 'content': 'Take the bus'},
      {'label': 'Comfort', 'content': 'Take a taxi'},
    ],
  },
  'recipe': {
    'title': 'Tortilla',
    'servings': 4,
    'time': '30 min',
    'ingredients': [
      {'qty': 3, 'unit': '', 'name': 'eggs'},
      {'qty': 0.5, 'unit': 'tsp', 'name': 'salt'},
      {'qty': 'to taste', 'name': 'pepper'},
    ],
    'steps': ['Mix', 'Cook'],
  },
  'event': {
    'title': 'Walk',
    'start': '2026-10-20T10:00:00+01:00',
    'end': '2026-10-20T11:00:00+01:00',
    'location': 'Meeting point from our chat',
  },
  'links': {
    'items': [
      {'title': 'Tenerife', 'url': 'https://www.webtenerife.com/'},
    ],
  },
  'gallery': {
    'title': 'Coast',
    'images': [
      {'url': 'https://example.org/coast.png', 'caption': 'Coast'},
      {'url': 'https://example.org/trail.png'},
    ],
  },
};
