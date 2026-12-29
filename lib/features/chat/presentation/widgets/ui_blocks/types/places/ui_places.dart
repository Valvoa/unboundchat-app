// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import '../../../../../domain/ui_blocks/types/places/places.dart';
import '../place/ui_place.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';

/// Keeps place details inline so opening one never replaces the list.
class UiPlaces extends StatefulWidget {
  const UiPlaces({
    super.key,
    required this.block,
    this.initialState = const {},
    this.onChanged,
    this.enabled = true,
  });
  final UiPlacesBlock block;
  final Map<String, dynamic> initialState;
  final ValueChanged<Map<String, dynamic>?>? onChanged;
  final bool enabled;
  @override
  State<UiPlaces> createState() => _UiPlacesState();
}

class _UiPlacesState extends State<UiPlaces> {
  late Set<int> _expanded;
  final _images = <int, Uint8List>{};
  @override
  void initState() {
    super.initState();
    _restore();
  }

  void _restore() => _expanded = Set<int>.from(
    restoreUiPlaces(widget.block, widget.initialState)['expanded'] as List,
  );
  @override
  void didUpdateWidget(UiPlaces oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.block != widget.block) _images.clear();
    if (oldWidget.block != widget.block ||
        oldWidget.initialState != widget.initialState) {
      _restore();
    }
  }

  void _toggle(int i) => setState(() {
    if (!_expanded.remove(i)) _expanded.add(i);
    widget.onChanged?.call({'expanded': _expanded.toList()});
  });
  @override
  Widget build(BuildContext context) => UiBlockShell(
    title: widget.block.title,
    kicker: widget.block.location,
    padding: const EdgeInsets.only(top: AppSpacing.m),
    child: Column(
      children: [
        for (var i = 0; i < widget.block.items.length; i++) ...[
          Divider(height: 1, thickness: 1, color: context.chroma.borderSubtle),
          Semantics(
            expanded: _expanded.contains(i),
            child: Interactive(
              key: ValueKey('place-row-$i'),
              // The list owns its dividers; this row preset paints no border.
              style: InteractiveStyle.settingsRow,
              enabled: widget.enabled,
              onTap: () => _toggle(i),
              semanticLabel: widget.block.items[i].name,
              padding: UiBlockShell.contentPadding,
              child: LayoutBuilder(
                builder: (context, constraints) => Row(
                  children: [
                    Container(
                      width: 24,
                      height: 24,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: context.chroma.accentContainer,
                        borderRadius: AppRadius.rS,
                      ),
                      child: Text(
                        '${i + 1}',
                        style: AppTypography.mono.copyWith(
                          color: context.chroma.accentInk,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.m),
                    if (widget.block.items[i].image != null) ...[
                      PlaceImage(
                        place: widget.block.items[i],
                        thumbnail: true,
                        thumbnailBytes: _images[i],
                      ),
                      const SizedBox(width: AppSpacing.m),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.block.items[i].name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.rowTitle,
                          ),
                          PlaceMeta(
                            place: widget.block.items[i],
                            showDistance: false,
                          ),
                        ],
                      ),
                    ),
                    if (widget.block.items[i].distance != null) ...[
                      const SizedBox(width: AppSpacing.s),
                      ConstrainedBox(
                        // Normal distances use their natural width. Long supplied
                        // labels leave room for the name, even with larger text.
                        constraints: BoxConstraints(
                          maxWidth: constraints.maxWidth / 2,
                        ),
                        child: Text(
                          widget.block.items[i].distance!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.end,
                          style: AppTypography.mono.copyWith(
                            color: context.chroma.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          if (_expanded.contains(i))
            Padding(
              padding: UiBlockShell.contentPadding,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.block.items[i].image != null)
                    PlaceImage(
                      place: widget.block.items[i],
                      onLoaded: (bytes) {
                        if (mounted) setState(() => _images[i] = bytes);
                      },
                    ),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: PlaceStatus(place: widget.block.items[i]),
                  ),
                  if (widget.block.items[i].address != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: AppSpacing.s,
                      ),
                      child: Text(
                        widget.block.items[i].address!,
                        style: AppTypography.supporting,
                      ),
                    ),
                  PlaceActions(
                    place: widget.block.items[i],
                    enabled: widget.enabled,
                  ),
                ],
              ),
            ),
        ],
      ],
    ),
  );
}

Widget buildUiBlock(UiBlockRenderArgs args) => UiPlaces(
  block: args.block as UiPlacesBlock,
  initialState: args.initialState,
  onChanged: args.onChanged,
  enabled: args.enabled,
);
