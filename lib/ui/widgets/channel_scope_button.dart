import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../providers/radio_providers.dart';
import '../../providers/region_provider.dart';

/// Human-readable effective region label for channel header subtitle.
String? formatEffectiveScope(
  BuildContext context,
  ({String? region, String source}) scope,
) {
  final r = scope.region;
  if (r == null) return null;
  final l10n = context.l10n;
  if (scope.source == 'default') return l10n.regionsSourceDefault(r);
  if (scope.source == 'radio') return l10n.regionsSourceRadioDefault(r);
  return r;
}

/// Per-channel flood-scope picker (header action in channel chat).
class ChannelScopeButton extends ConsumerWidget {
  const ChannelScopeButton({super.key, required this.channelIndex});

  final int channelIndex;

  static const _clear = '\u0000'; // sentinel: remove override

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final pk = ref.watch(selfInfoProvider.select((s) => s?.publicKey));
    final fw = ref.watch(deviceInfoProvider)?.firmwareVersion ?? 0;
    if (pk == null || fw < 8) return const SizedBox.shrink();

    final radio = radioId(pk);
    final st = ref.watch(regionProvider);
    final knownRegions = ref.watch(knownRegionsProvider);
    final radioDef = ref.watch(defaultFloodScopeNameProvider);
    // Watch derived scope key so secret changes rebuild even with same name.
    final scopeKey = ref.watch(
      channelsProvider.select(
        (channels) => channelScopeKey(
          radio,
          channelIndex,
          channels.where((c) => c.index == channelIndex).firstOrNull?.secret,
        ),
      ),
    );
    final channelSecret =
        ref
            .read(channelsProvider)
            .where((c) => c.index == channelIndex)
            .firstOrNull
            ?.secret;
    final cur = st.channels[scopeKey];
    final eff = ref
        .read(regionProvider.notifier)
        .effectiveScope(
          radio,
          channelIndex,
          radioDef,
          firmwareVersion: fw,
          secret: channelSecret,
        );
    final primary = Theme.of(context).colorScheme.primary;

    return PopupMenuButton<String>(
      tooltip: l10n.regionsTooltip,
      onSelected: (v) {
        final secret =
            ref
                .read(channelsProvider)
                .where((c) => c.index == channelIndex)
                .firstOrNull
                ?.secret;
        ref
            .read(regionProvider.notifier)
            .setChannel(
              radio,
              channelIndex,
              v == _clear ? null : v,
              secret: secret,
            );
      },
      itemBuilder:
          (_) => [
            PopupMenuItem(
              value: _clear,
              child: Text(
                fw == 11 && radioDef != null
                    ? l10n.regionsClearUsesRadioDefault(radioDef)
                    : l10n.regionsClearOverride,
              ),
            ),
            if (fw >= 12)
              PopupMenuItem(
                value: '',
                child: Text(l10n.regionsNoRegionUnscoped),
              ),
            for (final r in knownRegions)
              PopupMenuItem(
                value: r,
                child: Text(r == cur ? '$r ✓' : r),
              ),
          ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Icon(
          Icons.public,
          size: 18,
          color: eff.region == null ? null : primary,
        ),
      ),
    );
  }
}
