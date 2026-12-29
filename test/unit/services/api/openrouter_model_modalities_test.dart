// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';

OpenRouterModel _model(Map<String, dynamic> architecture) =>
    OpenRouterModel.fromJson({
      'id': 'vendor/model',
      'name': 'Model',
      'architecture': architecture,
      'top_provider': <String, dynamic>{},
    });

void main() {
  group('OpenRouter vision means image input', () {
    test('an image-output-only model does not see images', () {
      final model = _model({
        'modality': 'text->image',
        'input_modalities': ['text'],
        'output_modalities': ['image'],
      });
      expect(model.supportsVision, isFalse);
    });

    test('input_modalities decide when present', () {
      final model = _model({
        'modality': 'text->text',
        'input_modalities': ['text', 'image'],
      });
      expect(model.supportsVision, isTrue);
    });

    test('without input_modalities only the input side of modality counts', () {
      expect(_model({'modality': 'text->text+image'}).supportsVision, isFalse);
      expect(_model({'modality': 'text+image->text'}).supportsVision, isTrue);
      expect(
        _model({'modality': 'text+image->text+image'}).supportsVision,
        isTrue,
      );
    });
  });
}
