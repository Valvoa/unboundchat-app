// SPDX-License-Identifier: MIT
// Representative fixtures, not claims about current availability or forecasts.
const travelPlace = <String, dynamic>{
  'type': 'place',
  'name': 'La Prueba',
  'category': 'Tapas · Regional food',
  'rating': 4.4,
  'reviews': 820,
  'price': '€€',
  'open': {'now': true, 'until': '23:30'},
  'distance': '12 min walk',
  'address': 'Calle de la Muestra Número Cero, Puerto Ejemplo de Demo',
  'phone': '+1 202 555 0147',
  'website': 'https://example.org/la-prueba',
  'lat': 30.1234,
  'lng': -40.5678,
};
const travelPlaces = <String, dynamic>{
  'type': 'places',
  'title': 'An evening in Demo Haven',
  'location': 'Demoport',
  'items': [
    {
      'name': 'Plaza de Muñeco',
      'category': 'Evening walk',
      'distance': '8 min',
      'lat': 30.1279,
      'lng': -40.5631,
    },
    travelPlace,
    {
      'name': 'Auditorio de Demoport',
      'category': 'Concert hall',
      'distance': '20 min',
      'address': 'Puerto Ejemplo de Demo',
    },
  ],
};
const travelDayplan = <String, dynamic>{
  'type': 'dayplan',
  'title': 'Saturday · Hills',
  'duration': '≈ 7 h',
  'items': [
    {
      'time': '08:20',
      'title': 'Breakfast in Demo Vale',
      'detail': 'Café Ejemplar',
      'cost': '€12',
    },
    {
      'time': '09:50',
      'title': 'Sendero de los Ejemplos',
      'detail': 'Easy trail · 50 min · shoes with good grip',
      'place': {'name': 'Cruz de Muestra', 'lat': 30.2468, 'lng': -40.1357},
    },
    {
      'time': '12:40',
      'title': 'Lunch in Maquetas',
      'detail': 'Fish of the day · Casa Modelo',
    },
    {
      'time': '14:50',
      'title': 'Sample beach',
      'detail': 'Leave time for sunset',
    },
  ],
  'legs': [
    {'mode': 'car', 'duration': '40 min', 'note': 'XX-00'},
    {'mode': 'bus', 'duration': '30 min'},
    {'mode': 'walk', 'duration': '15 min'},
  ],
};
const travelWeather = <String, dynamic>{
  'type': 'weather',
  'location': 'Demo Haven',
  'source': 'Demo Met',
  'unit': 'C',
  'now': {'temp': 24, 'condition': 'clear', 'wind': '18 km/h', 'feels': 25},
  'hourly': [
    {'time': '19:00', 'temp': 24, 'condition': 'clear', 'precip': 0},
    {'time': '20:00', 'temp': 22, 'condition': 'partly', 'precip': 10},
    {'time': '21:00', 'temp': 20, 'condition': 'night-clear'},
    {'time': '22:00', 'temp': 19, 'condition': 'night-clear'},
    {'time': '23:00', 'temp': 19, 'condition': 'night-cloudy'},
    {'time': '00:00', 'temp': 18, 'condition': 'cloudy'},
  ],
  'daily': [
    {'day': 'Sun', 'min': 18, 'max': 25, 'condition': 'clear', 'precip': 0},
    {'day': 'Mon', 'min': 17, 'max': 22, 'condition': 'showers', 'precip': 60},
    {'day': 'Tue', 'min': 19, 'max': 26, 'condition': 'clear', 'precip': 5},
  ],
};
final travelFixtures = <String, Map<String, dynamic>>{
  'place': travelPlace,
  'place_remote': {...travelPlace, 'image': 'https://example.org/demoport.jpg'},
  'places': travelPlaces,
  'places_remote': {
    ...travelPlaces,
    'items': [
      {...travelPlace, 'image': 'https://example.org/demoport.jpg'},
      {
        'name': 'Plaza de Muñeco',
        'category': 'Square',
        'distance': '8 min',
        'address': 'Demo Haven',
      },
    ],
  },
  'dayplan': travelDayplan,
  'weather': travelWeather,
};
