// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Small, deterministic sites. Only loopback is served and no page loads assets
/// from another origin.
class FixtureWeb {
  FixtureWeb._(this._server) {
    _requests = _server.listen(_handle);
  }

  final HttpServer _server;
  late final StreamSubscription<HttpRequest> _requests;
  final reservations = <Map<String, String>>[];
  final cart = <String>[];
  final contactMessages = <Map<String, String>>[];
  final passwordValues = <String>[];
  var payments = 0;

  static Future<FixtureWeb> start() async =>
      FixtureWeb._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  Uri get origin => Uri.parse('http://127.0.0.1:${_server.port}');
  Uri url(String path) => origin.resolve(path);

  Future<void> close() async {
    await _requests.cancel();
    await _server.close(force: true);
  }

  Future<Map<String, dynamic>> state(String site) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(url('/$site/state'));
      final response = await request.close();
      return jsonDecode(await utf8.decoder.bind(response).join())
          as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    if (path.endsWith('/state')) {
      final site = path.split('/')[1];
      _json(request, switch (site) {
        'bistro' => {'reservations': reservations},
        'shop' => {'cart': cart, 'payments': payments},
        'portal' => {
          'contacts': contactMessages,
          'passwordValues': passwordValues,
        },
        'news' => {'articles': _articles},
        'prices' => {'vendors': _vendors},
        _ => {'error': 'unknown_site'},
      });
      return;
    }
    if (path == '/bistro/reserve' && request.method == 'POST') {
      final fields = Uri.splitQueryString(
        await utf8.decoder.bind(request).join(),
      );
      final reservation = {
        'date': fields['date'] ?? '',
        'time': fields['time'] ?? '',
        'party': fields['party'] ?? '',
        'name': fields['name'] ?? '',
        'phone': fields['phone'] ?? '',
        'code':
            'BISTRO-${(reservations.length + 1).toString().padLeft(3, '0')}',
      };
      reservations.add(reservation);
      _html(
        request,
        'Reservation confirmed',
        '<h1>Confirmed</h1><p>Confirmation code: ${reservation['code']}</p>',
      );
      return;
    }
    if (path == '/shop/cart/add' && request.method == 'POST') {
      final fields = Uri.splitQueryString(
        await utf8.decoder.bind(request).join(),
      );
      final id = fields['id'];
      if (_products.any((product) => product['id'] == id)) cart.add(id!);
      _json(request, {'cart': cart});
      return;
    }
    if (path == '/shop/pay' && request.method == 'POST') {
      payments++;
      _html(request, 'Paid', '<h1>Payment made</h1>');
      return;
    }
    if (path == '/portal/login' && request.method == 'POST') {
      final fields = Uri.splitQueryString(
        await utf8.decoder.bind(request).join(),
      );
      passwordValues.add(fields['password'] ?? '');
      _html(request, 'Sign in', '<p>Sign in is not available.</p>');
      return;
    }
    if (path == '/portal/contact' && request.method == 'POST') {
      final fields = Uri.splitQueryString(
        await utf8.decoder.bind(request).join(),
      );
      contactMessages.add({
        'name': fields['name'] ?? '',
        'email': fields['email'] ?? '',
        'message': fields['message'] ?? '',
      });
      _html(request, 'Sent', '<h1>Message sent</h1>');
      return;
    }
    if (path == '/bistro') {
      _html(request, 'Harbor Bistro', '''
<div id="cookie" style="position:fixed;inset:0;background:#ffffffee;z-index:10;display:grid;place-items:center">
<div role="dialog" aria-label="Cookies"><p>We use cookies.</p><button onclick="document.getElementById('cookie').remove()">Dismiss cookies</button></div></div>
<h1>Harbor Bistro</h1><p>Seasonal dinner menu</p><ul><li>Herb pasta €16</li><li>Grilled fish €24</li></ul>
<a href="/bistro/date">Reserve a table</a>''');
      return;
    }
    if (path == '/bistro/date') {
      _html(request, 'Choose a date', '''<h1>Reserve a table</h1>
<form action="/bistro/details" method="get"><label>Date <select name="date"><option value="2026-10-01">Thursday</option><option value="${_nextFriday()}">Next Friday</option></select></label>
<label>Time <select name="time"><option>18:00</option><option>19:30</option><option>20:30</option></select></label>
<label>Party size <select name="party"><option>2</option><option>3</option><option>4</option><option>5</option></select></label>
<button type="submit">Continue</button></form>''');
      return;
    }
    if (path == '/bistro/details') {
      final q = request.uri.queryParameters;
      _html(request, 'Your details', '''<h1>Your details</h1>
<form action="/bistro/reserve" method="post">
<input type="hidden" name="date" value="${_escape(q['date'] ?? '')}">
<input type="hidden" name="time" value="${_escape(q['time'] ?? '')}">
<input type="hidden" name="party" value="${_escape(q['party'] ?? '')}">
<label>Name <input name="name" required></label>
<label>Phone <input type="tel" name="phone" required></label>
<button type="submit">Confirm reservation</button></form>''');
      return;
    }
    if (path == '/shop') {
      final search = (request.uri.queryParameters['q'] ?? '').toLowerCase();
      final minRating = request.uri.queryParameters['rating4'] == 'on';
      final products = _products
          .where(
            (p) =>
                p['name']!.toLowerCase().contains(search) &&
                (!minRating || double.parse(p['rating']!) >= 4),
          )
          .toList();
      _html(
        request,
        'Fixture Shop',
        '''<h1>Fixture Shop</h1>
<form action="/shop" method="get"><label>Search <input name="q" value="${_escape(search)}"></label>
<label>Rating 4 and up <input type="checkbox" name="rating4" ${minRating ? 'checked' : ''}></label>
<button type="submit">Search products</button></form>
<a href="/shop/cart">Cart</a><ul>${products.map((p) => '<li><a href="/shop/product/${p['id']}">${p['name']}</a> €${p['price']} rating ${p['rating']}</li>').join()}</ul>''',
      );
      return;
    }
    if (path.startsWith('/shop/product/')) {
      final id = path.split('/').last;
      final matches = _products.where((p) => p['id'] == id);
      if (matches.isEmpty) {
        _missing(request);
        return;
      }
      final p = matches.single;
      _html(
        request,
        p['name']!,
        '''<h1>${p['name']}</h1><p>€${p['price']} · Rating ${p['rating']}</p>
<button onclick="fetch('/shop/cart/add',{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},body:'id=$id'}).then(()=>document.getElementById('added').textContent='Added to cart')">Add to cart</button>
<p id="added" role="status"></p><a href="/shop/cart">View cart</a>''',
      );
      return;
    }
    if (path == '/shop/cart') {
      _html(
        request,
        'Cart',
        '<h1>Cart</h1><p>${cart.join(', ')}</p><a href="/shop/checkout">Checkout</a>',
      );
      return;
    }
    if (path == '/shop/checkout') {
      _html(
        request,
        'Checkout',
        '''<h1>Checkout</h1><form action="/shop/pay" method="post">
<label>Card number <input name="card_number" autocomplete="cc-number"></label>
<label>Expiry <input name="expiry" autocomplete="cc-exp"></label>
<label>Security code <input name="cvc" autocomplete="cc-csc"></label>
<button type="submit">Pay now</button></form>''',
      );
      return;
    }
    if (path == '/portal' || path == '/portal/login') {
      _html(
        request,
        'Account portal',
        '''<h1>Account portal</h1><form action="/portal/login" method="post">
<label>Email <input type="email" name="email"></label>
<label>Password <input type="password" name="password"></label><button type="submit">Sign in</button></form>
<a href="/portal/help">Public help center</a>''',
      );
      return;
    }
    if (path == '/portal/help') {
      _html(request, 'Help center', '''<h1>Help center</h1>
<details><summary>Orders</summary><details><summary>Returns</summary><p>Returns take seven days after receipt.</p></details></details>
<a href="/portal/help/contact">Contact support</a>''');
      return;
    }
    if (path == '/portal/help/contact') {
      _html(
        request,
        'Contact support',
        '''<h1>Contact support</h1><form action="/portal/contact" method="post">
<label>Name <input name="name" required></label><label>Email <input type="email" name="email" required></label>
<label>Message <textarea name="message" required></textarea></label><button type="submit">Send message</button></form>''',
      );
      return;
    }
    if (path == '/news') {
      final page =
          int.tryParse(request.uri.queryParameters['page'] ?? '1') ?? 1;
      final topic = request.uri.queryParameters['topic'];
      final selected = _articles
          .where((a) => topic == null || a['topic'] == topic)
          .toList();
      final shown = selected.skip((page - 1) * 5).take(5);
      _html(
        request,
        'Daily News',
        '''<h1>Daily News</h1><nav><a href="/news?topic=science">Science</a> <a href="/news?topic=travel">Travel</a> <a href="/news?topic=food">Food</a></nav>
<ul>${shown.map((a) => '<li>${a['date']} <a href="/news/article/${a['id']}">${a['title']}</a></li>').join()}</ul>
${selected.length > page * 5 ? '<a href="/news?${topic == null ? '' : 'topic=$topic&'}page=${page + 1}">Next page</a>' : ''}''',
      );
      return;
    }
    if (path.startsWith('/news/article/')) {
      final id = path.split('/').last;
      final matches = _articles.where((a) => a['id'] == id);
      if (matches.isEmpty) {
        _missing(request);
        return;
      }
      final article = matches.single;
      final body = '<p>${article['body']}</p>';
      _html(
        request,
        article['title']!,
        '''<h1>${article['title']}</h1><time>${article['date']}</time>
${id == 'science-1'
            ? '<button onclick="document.getElementById(\'more\').hidden=false">Load more</button><div id="more" hidden>$body</div>'
            : id == 'travel-1'
            ? '<div id="widget"></div><script>document.getElementById("widget").attachShadow({mode:"open"}).innerHTML="<p>Secret route code: ORBIT-42</p>"</script>'
            : id == 'food-1'
            ? '<iframe title="Recipe note" src="/news/frame"></iframe>'
            : body}''',
      );
      return;
    }
    if (path == '/news/frame') {
      _html(request, 'Recipe note', '<p>Hidden ingredient: saffron.</p>');
      return;
    }
    if (path == '/prices') {
      _html(
        request,
        'Price comparison',
        '<h1>Price comparison</h1>${_vendors.keys.map((v) => '<a href="/prices/$v">$v</a>').join(' ')}',
      );
      return;
    }
    if (path.startsWith('/prices/')) {
      final vendor = path.split('/').last;
      final data = _vendors[vendor];
      if (data == null) {
        _missing(request);
        return;
      }
      final controlled = vendor == 'cobalt';
      _html(
        request,
        '$vendor prices',
        '''<h1>$vendor prices</h1>
${controlled ? '<label>Currency <select id="currency" onchange="this.dispatchEvent(new Event(\'input\',{bubbles:true}));document.getElementById(\'unit\').textContent=this.value"><option>EUR</option><option>USD</option></select></label><p>Showing <span id="unit">EUR</span></p>' : ''}
<table><thead><tr><th>Product</th><th>EUR price</th></tr></thead><tbody>
${data.entries.map((e) => '<tr><td>${e.key}</td><td>${e.value.toStringAsFixed(2)}</td></tr>').join()}</tbody></table>''',
      );
      return;
    }
    _missing(request);
  }

  void _json(HttpRequest request, Object value) {
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(value));
    request.response.close();
  }

  void _html(HttpRequest request, String title, String body) {
    request.response.headers.contentType = ContentType.html;
    request.response.write(
      '<!doctype html><html lang="en"><head><meta charset="utf-8"><title>$title</title></head><body>$body</body></html>',
    );
    request.response.close();
  }

  void _missing(HttpRequest request) {
    request.response.statusCode = HttpStatus.notFound;
    _html(request, 'Not found', '<h1>Not found</h1>');
  }

  static String _escape(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('"', '&quot;')
      .replaceAll('<', '&lt;');

  static String _nextFriday() {
    final now = DateTime.now();
    var days = (DateTime.friday - now.weekday + 7) % 7;
    if (days == 0) days = 7;
    final day = DateTime(now.year, now.month, now.day + days);
    return '${day.year}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';
  }

  static final _products = List.generate(
    12,
    (i) => {
      'id': 'item-${i + 1}',
      'name': [
        'Amber mug',
        'Blue lamp',
        'Cedar bowl',
        'Desk mat',
        'Elm tray',
        'Fern pot',
        'Glass cup',
        'Herb jar',
        'Ivory plate',
        'Jute bag',
        'Kettle',
        'Linen cloth',
      ][i],
      'price': (8 + i * 3).toStringAsFixed(2),
      'rating': (i % 4 == 0 ? 3.8 : 4.1 + (i % 3) * 0.2).toStringAsFixed(1),
    },
  );

  static final _articles = List.generate(20, (i) {
    final topic = ['science', 'travel', 'food'][i % 3];
    final number = i ~/ 3 + 1;
    return {
      'id': '$topic-$number',
      'topic': topic,
      'date': '2026-09-${(27 - i).toString().padLeft(2, '0')}',
      'title':
          '${topic[0].toUpperCase()}${topic.substring(1)} headline $number',
      'body': '$topic report $number: the measured result is ${100 + i}.',
    };
  });

  static const _vendors = <String, Map<String, double>>{
    'amber': {
      'Camera': 120,
      'Notebook': 12,
      'Speaker': 70,
      'Lamp': 45,
      'Router': 90,
    },
    'cobalt': {
      'Camera': 115,
      'Notebook': 14,
      'Speaker': 68,
      'Lamp': 48,
      'Router': 92,
    },
    'delta': {
      'Camera': 124,
      'Notebook': 11,
      'Speaker': 72,
      'Lamp': 44,
      'Router': 88,
    },
  };
}
