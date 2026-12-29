// SPDX-License-Identifier: MIT
/// Representative fixture data; no live prices, ratings or schedules claimed.
const infoBlockPayloads = <String, Map<String, Object?>>{
  'callout': {
    'type': 'callout',
    'kind': 'warning',
    'title': 'Before you go',
    'text':
        'Bring **water** and a *jacket*. Check the [park guide](https://example.org/park).',
  },
  'facts': {
    'type': 'facts',
    'title': 'Anaga walk',
    'kicker': 'Trip notes',
    'items': [
      {'label': 'Route', 'value': 'Sendero de los Sentidos'},
      {'label': 'Time', 'value': '45 minutes'},
      {'label': 'Pace', 'value': 'Easy, with photo stops'},
      {'label': 'Bring', 'value': 'Water and a warm layer'},
      {'label': 'Footwear', 'value': 'Shoes with good grip'},
      {'label': 'Plan B', 'value': 'A café and a short city walk'},
    ],
  },
  'proscons': {
    'type': 'proscons',
    'title': 'Stay in Santa Cruz?',
    'pros': ['Walk to cafés and the seafront', 'A base for public transport'],
    'cons': [
      'City traffic at busy times',
      'A longer trip to the southern beaches',
    ],
  },
  'scorecard': {
    'type': 'scorecard',
    'title': 'How it fits your trip',
    'score': 8.5,
    'caption': 'Based on your priorities, not a public rating',
    'criteria': [
      {'label': 'Walkable centre', 'score': 9},
      {'label': 'Quiet evenings', 'score': 7},
      {'label': 'Transport links', 'score': 8.5},
    ],
  },
  'timeline': {
    'type': 'timeline',
    'title': 'Your long weekend',
    'items': [
      {
        'date': 'Fri 23 Oct',
        'title': 'Arrive in Santa Cruz',
        'detail': 'Settle in, then take a short seafront walk.',
      },
      {
        'date': 'Sat 24 Oct',
        'title': 'Explore Anaga',
        'detail': 'Keep the afternoon free if the weather changes.',
      },
      {
        'date': 'Sun 25 Oct',
        'title': 'A slow city morning',
        'detail': 'Pack after breakfast and leave time for the journey.',
      },
    ],
  },
  'compare': {
    'type': 'compare',
    'title': 'Choose a base',
    'items': [
      {
        'name': 'Santa Cruz',
        'badge': 'City break',
        'price': '€90 / night',
        'highlights': ['Walkable centre', 'Good bus links'],
        'pros': ['Cafés nearby'],
        'cons': ['City traffic'],
      },
      {
        'name': 'La Laguna',
        'badge': 'Your pick',
        'pick': true,
        'price': '€85 / night',
        'subtitle': 'A quieter historic centre',
        'highlights': ['Old-town walks', 'Tram connection'],
        'pros': ['Relaxed evenings'],
        'cons': ['Cooler nights'],
      },
      {
        'name': 'Puerto de la Cruz',
        'highlights': ['Seafront walks'],
        'pros': ['Coastal setting'],
        'cons': ['Further from Anaga'],
      },
    ],
  },
};
