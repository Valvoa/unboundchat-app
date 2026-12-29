// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/big_code.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/composer_card_frame.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/empty_state.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/kbd_badge.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/key_field.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/kicker.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/option_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/password_strength_meter.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_segmented.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pixel_meter.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/radio_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/state_card.dart';

import '../../../../helpers/open_rail_golden_harness.dart';

void main() {
  for (final brightness in [Brightness.light, Brightness.dark]) {
    for (final direction in [TextDirection.ltr, TextDirection.rtl]) {
      testWidgets('kit ${brightness.name} ${direction.name} golden', (
        tester,
      ) async {
        final key = TextEditingController(text: 'sk-prototype-key');
        addTearDown(key.dispose);
        await pumpOpenRailGolden(
          tester,
          brightness: brightness,
          textDirection: direction,
          formFactor: OpenRailFormFactor.desktop,
          home: Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: Padding(
                padding: const EdgeInsets.all(40),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const Kicker('01 / 04'),
                          const SizedBox(height: 28),
                          CtaButton(
                            label: 'Continue',
                            trailingIcon: AppIcons.arrowForward,
                            onPressed: () {},
                          ),
                          const SizedBox(height: 24),
                          CtaButton(
                            label: 'Cancel',
                            variant: CtaVariant.secondary,
                            onPressed: () {},
                          ),
                          const SizedBox(height: 24),
                          KeyField(
                            controller: key,
                            label: 'API key',
                            hint: 'Enter key',
                          ),
                          const SizedBox(height: 24),
                          const StateCard(
                            icon: Icons.verified_outlined,
                            tone: StateCardTone.ok,
                            title: 'Connected',
                            subtitle: 'Your key is ready.',
                          ),
                          const SizedBox(height: 24),
                          const BigCode(code: '7Q4-X2M'),
                          const SizedBox(height: 24),
                          const ComposerCardFrame(
                            focused: true,
                            child: Padding(
                              padding: EdgeInsets.all(16),
                              child: Text('Message'),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 32),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          OptionCard(
                            icon: Icons.shield_outlined,
                            title: 'Semi-autonomous',
                            description:
                                'Reads, searches and drafts on its own.',
                            selected: true,
                            onTap: () {},
                          ),
                          const SizedBox(height: 16),
                          const RadioCard(
                            value: 1,
                            groupValue: 1,
                            title: 'English',
                            subtitle: 'English',
                            onChanged: _noopInt,
                          ),
                          const SizedBox(height: 24),
                          PillSegmented(
                            segments: const [
                              PillSegment(value: 0, label: 'Day'),
                              PillSegment(value: 1, label: 'Month'),
                              PillSegment(value: 2, label: 'Year'),
                            ],
                            value: 1,
                            onChanged: _noopInt,
                          ),
                          const SizedBox(height: 20),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              PillChip(
                                label: 'All chats',
                                on: true,
                                onTap: () {},
                              ),
                              PillChip(
                                label: 'Favorites',
                                icon: Icons.star_outline,
                                onTap: () {},
                              ),
                              const KbdBadge('Ctrl K'),
                            ],
                          ),
                          const SizedBox(height: 24),
                          const SegmentMeter(filled: 2),
                          const SizedBox(height: 20),
                          const PasswordStrengthMeter(criteriaMet: 3),
                          const SizedBox(height: 24),
                          const BigCode(code: 'WDJB-MJHT'),
                        ],
                      ),
                    ),
                    const SizedBox(width: 32),
                    const Expanded(
                      child: Column(
                        children: [
                          OpenRailEmptyState(
                            title: 'Nothing here yet',
                            message: 'Choose a model to start.',
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await expectLater(
          find.byType(Scaffold),
          matchesGoldenFile(
            'goldens/kit_${brightness.name}_${direction.name}.png',
          ),
        );
      });
    }
  }
}

void _noopInt(int _) {}
