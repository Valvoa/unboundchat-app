// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// A factual place. Missing facts stay absent.
final class UiPlace {
  const UiPlace({
    required this.name,
    this.category,
    this.rating,
    this.reviews,
    this.price,
    this.open,
    this.distance,
    this.address,
    this.phone,
    this.website,
    this.lat,
    this.lng,
    this.image,
  });
  final String name;
  final String? category, price, distance, address, phone, website, image;
  final double? rating, lat, lng;
  final int? reviews;
  final UiPlaceOpen? open;
  bool get hasCoordinates => lat != null && lng != null;
  bool get hasDestination => hasCoordinates || address != null;
}

/// Opening information supplied by a source, not calculated from device time.
final class UiPlaceOpen {
  const UiPlaceOpen({required this.now, this.until, this.opens});
  final bool now;
  final String? until, opens;
}

/// One place card with an optional answer title.
final class UiPlaceBlock extends UiBlock {
  const UiPlaceBlock({super.title, required this.place});
  final UiPlace place;
}

String placeText(Map<String, dynamic> map, String key) {
  final result = v.text(map, key);
  if (result.isEmpty) throw UiBlockInvalidReason.outOfRange;
  return result;
}

String? _optional(Map<String, dynamic> map, String key) =>
    map.containsKey(key) ? placeText(map, key) : null;

String? _url(Map<String, dynamic> map, String key) {
  if (!map.containsKey(key)) return null;
  final value = v.text(map, key, cap: 2048, truncate: false);
  final uri = Uri.tryParse(value);
  if (value.length > 2048 ||
      uri == null ||
      !['http', 'https'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return value;
}

/// Shared by a standalone card, numbered list and itinerary destinations.
UiPlace parsePlace(Map<String, dynamic> map) {
  final rating = v.optionalNumber(map, 'rating');
  if (rating != null) v.inRange(rating, 0, 5);
  final reviews = map['reviews'];
  if (map.containsKey('reviews') && (reviews is! int || reviews < 0)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  final price = _optional(map, 'price');
  if (price != null && !['€', '€€', '€€€', '€€€€'].contains(price)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  final lat = v.optionalNumber(map, 'lat');
  final lng = v.optionalNumber(map, 'lng');
  if ((lat == null) != (lng == null)) throw UiBlockInvalidReason.missingField;
  if (lat != null) v.inRange(lat, -90, 90);
  if (lng != null) v.inRange(lng, -180, 180);
  UiPlaceOpen? open;
  if (map.containsKey('open')) {
    final value = map['open'];
    if (value is! Map<String, dynamic>) throw UiBlockInvalidReason.wrongType;
    v.required(value, 'now');
    final now = v.boolean(value, 'now');
    final until = _optional(value, 'until');
    final opens = _optional(value, 'opens');
    for (final time in [until, opens].whereType<String>()) {
      if (!RegExp(r'^([01]\d|2[0-3]):[0-5]\d$').hasMatch(time)) {
        throw UiBlockInvalidReason.outOfRange;
      }
    }
    if ((now && opens != null) || (!now && until != null)) {
      throw UiBlockInvalidReason.outOfRange;
    }
    open = UiPlaceOpen(now: now, until: until, opens: opens);
  }
  final phone = _optional(map, 'phone');
  if (phone != null &&
      (!RegExp(r'^\+?[0-9 ()\-.]{3,40}$').hasMatch(phone) ||
          RegExp(r'[0-9]').allMatches(phone).length < 3)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return UiPlace(
    name: placeText(map, 'name'),
    category: _optional(map, 'category'),
    rating: rating,
    reviews: reviews as int?,
    price: price,
    open: open,
    distance: _optional(map, 'distance'),
    address: _optional(map, 'address'),
    phone: phone,
    website: _url(map, 'website'),
    image: _url(map, 'image'),
    lat: lat,
    lng: lng,
  );
}

UiPlaceBlock parseUiPlace(Map<String, dynamic> map) =>
    UiPlaceBlock(title: v.optionalText(map, 'title'), place: parsePlace(map));

List<String> placePlainText(UiPlace place) => [
  place.name,
  if (place.category != null) place.category!,
  if (place.rating != null)
    '★ ${place.rating}${place.reviews == null ? '' : ' (${place.reviews})'}',
  if (place.reviews != null && place.rating == null) '${place.reviews} reviews',
  if (place.price != null) place.price!,
  if (place.open case final open?)
    open.now
        ? 'Open${open.until == null ? '' : ' · ${open.until}'}'
        : 'Closed${open.opens == null ? '' : ' · ${open.opens}'}',
  if (place.distance != null) place.distance!,
  if (place.address != null) place.address!,
  if (place.hasCoordinates) '${place.lat}, ${place.lng}',
  if (place.phone != null) place.phone!,
  if (place.website != null) place.website!,
  if (place.image != null) place.image!,
];

List<String> plainUiPlace(UiPlaceBlock block, UiPlainTextOptions options) =>
    placePlainText(block.place);

const uiBlockDefinition = UiBlockDefinition<UiPlaceBlock>(
  type: 'place',
  parse: parseUiPlace,
  plainText: plainUiPlace,
);
