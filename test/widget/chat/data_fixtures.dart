// SPDX-License-Identifier: MIT
/// Representative fixtures only. Quotes are not live market data.
const dataFixtures = <String, Map<String, Object?>>{
  'eur_usd': {
    'type': 'ticker',
    'symbol': 'EUR/USD',
    'name': 'Euro / US Dollar',
    'price': 1.0842,
    'currency': 'USD',
    'change': 0.0021,
    'changePct': 0.19,
    'asOf': '2026-10-16T17:30:00+02:00',
    'source': 'Representative FX quote',
    'stats': [
      {'label': 'Open', 'value': '1.0821'},
      {'label': 'Day range', 'value': '1.0808–1.0856'},
    ],
  },
  'ibex': {
    'type': 'ticker',
    'symbol': 'IBEX 35',
    'name': 'Spanish equity index',
    'price': 11842.70,
    'currency': 'points',
    'change': -62.4,
    'changePct': -0.52,
    'asOf': '2026-10-16T17:35:00+02:00',
    'range': '1D',
    'source': 'Representative index quote',
    'series': [11905, 11920, 11890, 11898, 11860, 11874, 11830, 11842.7],
    'stats': [
      {'label': 'Open', 'value': '11,905.10'},
      {'label': 'High', 'value': '11,920.00'},
      {'label': 'Low', 'value': '11,830.00'},
      {'label': 'Previous close', 'value': '11,905.10'},
    ],
  },
  'job': {
    'type': 'progress',
    'title': 'Build release 1.5.167',
    'eta': 'About 8 minutes remaining',
    'items': [
      {'label': 'Prepare release', 'status': 'done', 'time': '14:02'},
      {
        'label': 'Build Windows package',
        'status': 'done',
        'detail': 'Store package ready',
        'time': '14:08',
      },
      {
        'label': 'Build Android release',
        'status': 'active',
        'detail': 'Hermes is compiling the release bundle',
        'time': '14:09',
      },
      {
        'label': 'Upload symbols',
        'status': 'failed',
        'detail': 'Upload rejected; retry needed',
        'time': '14:10',
      },
      {'label': 'Archive artifacts', 'status': 'pending'},
      {
        'label': 'Direct Windows download',
        'status': 'skipped',
        'detail': 'Microsoft Store distribution only',
      },
    ],
  },
  'files': {
    'type': 'tree',
    'title': 'Flutter project',
    'mono': true,
    'nodes': [
      {
        'label': 'unboundchat/',
        'children': [
          {
            'label': 'lib/',
            'children': [
              {
                'label': 'features/',
                'children': [
                  {
                    'label': 'chat/',
                    'children': [
                      {'label': 'chat_screen.dart'},
                    ],
                  },
                ],
              },
              {'label': 'main.dart', 'detail': 'App entry point'},
            ],
          },
          {
            'label': 'test/',
            'children': [
              {'label': 'widget_test.dart'},
            ],
          },
          {'label': 'pubspec.yaml', 'detail': 'Dependencies and assets'},
        ],
      },
    ],
  },
  'org': {
    'type': 'tree',
    'title': 'Release team',
    'expanded': 3,
    'nodes': [
      {
        'label': 'Release lead',
        'detail': 'Coordinates the release',
        'children': [
          {
            'label': 'Engineering',
            'children': [
              {'label': 'Mobile', 'detail': 'Android and iOS'},
              {'label': 'Desktop', 'detail': 'Windows and macOS'},
            ],
          },
          {
            'label': 'Quality',
            'children': [
              {'label': 'Verification', 'detail': 'Tests and release checks'},
            ],
          },
        ],
      },
    ],
  },
};
