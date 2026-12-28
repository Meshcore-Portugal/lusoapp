import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../l10n/l10n.dart';
import '../../protocol/protocol.dart';
import '../../providers/radio_providers.dart';
import '../../providers/region_provider.dart';
import '../../services/storage_service.dart';
import 'discover_contacts_screen.dart';

part 'parts/radio_summary_card.dart';
part 'parts/radio_device_info_card.dart';
part 'parts/radio_advert_card.dart';

/// Drill-down page for radio configuration and telemetry.
///
/// Accessed from Settings → Rádio. Shows config summary, device info,
/// LoRa parameter form, and telemetry in a single scrollable page.
class RadioSettingsScreen extends ConsumerStatefulWidget {
  const RadioSettingsScreen({super.key});

  @override
  ConsumerState<RadioSettingsScreen> createState() =>
      _RadioSettingsScreenState();
}

class _RadioSettingsScreenState extends ConsumerState<RadioSettingsScreen> {
  final _formKey = GlobalKey<FormState>();

  final _freqController = TextEditingController();
  final _txPowerController = TextEditingController();

  int? _bandwidthHz;
  int? _spreadingFactor;
  int? _codingRate;

  bool _dirty = false;
  bool _saving = false;
  String _appVersion = '';

  static const _bandwidths = [
    (label: '7.8 kHz', hz: 7800),
    (label: '10.4 kHz', hz: 10400),
    (label: '15.6 kHz', hz: 15600),
    (label: '20.8 kHz', hz: 20800),
    (label: '31.25 kHz', hz: 31250),
    (label: '41.7 kHz', hz: 41700),
    (label: '62.5 kHz', hz: 62500),
    (label: '125 kHz', hz: 125000),
    (label: '250 kHz', hz: 250000),
    (label: '500 kHz', hz: 500000),
  ];

  static const _spreadingFactors = [5, 6, 7, 8, 9, 10, 11, 12];
  static const _codingRates = [
    (label: '4/5', val: 5),
    (label: '4/6', val: 6),
    (label: '4/7', val: 7),
    (label: '4/8', val: 8),
  ];

  // 433.375 MHz and 869.618 MHz are the MeshCore community defaults for PT/EU.
  // freqKHz is stored in MHz×1000 units (same as RadioConfig.frequencyHz).
  static const _bandPresets = [
    (
      label: '433 MHz',
      freqKHz: 433375,
      bandwidthHz: 62500,
      sf: 9,
      cr: 6,
      txPower: 10,
    ),
    (
      label: '868 MHz',
      freqKHz: 869618,
      bandwidthHz: 62500,
      sf: 7,
      cr: 6,
      txPower: 27,
    ),
  ];

  /// Returns the index of the matching band preset, or null if the current
  /// form values don't match any preset (i.e. user has custom settings).
  int? get _activePresetIndex {
    final freqKHz =
        ((double.tryParse(_freqController.text) ?? 0) * 1e3).round();
    final txPower = int.tryParse(_txPowerController.text);
    for (var i = 0; i < _bandPresets.length; i++) {
      final p = _bandPresets[i];
      if (freqKHz == p.freqKHz &&
          _bandwidthHz == p.bandwidthHz &&
          _spreadingFactor == p.sf &&
          _codingRate == p.cr &&
          txPower == p.txPower) {
        return i;
      }
    }
    return null;
  }

  void _applyPreset(int index) {
    final p = _bandPresets[index];
    setState(() {
      _freqController.text = (p.freqKHz / 1e3).toStringAsFixed(4);
      _bandwidthHz = p.bandwidthHz;
      _spreadingFactor = p.sf;
      _codingRate = p.cr;
      _txPowerController.text = '${p.txPower}';
      _dirty = true;
    });
  }

  @override
  void initState() {
    super.initState();
    final config = ref.read(radioConfigProvider);
    _populateFrom(config);
    PackageInfo.fromPlatform().then((info) {
      if (mounted) setState(() => _appVersion = info.version);
    });
  }

  void _populateFrom(RadioConfig? config) {
    if (config == null) return;
    _freqController.text = (config.frequencyHz / 1e3).toStringAsFixed(4);
    _txPowerController.text = '${config.txPowerDbm}';
    _bandwidthHz = config.bandwidthHz;
    _spreadingFactor = config.spreadingFactor;
    _codingRate = config.codingRate;
  }

  @override
  void dispose() {
    _freqController.dispose();
    _txPowerController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final l10n = context.l10n;
    final service = ref.read(radioServiceProvider);
    if (service == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.commonRadioDisconnected)));
      return;
    }

    setState(() => _saving = true);

    final freqHz = ((double.tryParse(_freqController.text) ?? 0) * 1e3).round();
    final txPower = int.tryParse(_txPowerController.text) ?? 0;

    final config = RadioConfig(
      frequencyHz: freqHz,
      bandwidthHz: _bandwidthHz ?? 125000,
      spreadingFactor: _spreadingFactor ?? 9,
      codingRate: _codingRate ?? 5,
      txPowerDbm: txPower,
    );

    await service.setRadioParams(config);
    await service.setTxPower(txPower);

    ref.read(radioConfigProvider.notifier).state = config;

    setState(() {
      _saving = false;
      _dirty = false;
    });

    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.radioSettingsSaved)));
    }
  }

  void _markDirty() => setState(() => _dirty = true);

  @override
  Widget build(BuildContext context) {
    final config = ref.watch(radioConfigProvider);
    final deviceInfo = ref.watch(deviceInfoProvider);
    final selfInfo = ref.watch(selfInfoProvider);
    final radioContactsSnapshot = ref.watch(radioContactsSnapshotProvider);
    final channels = ref.watch(channelsProvider);
    final discovered = ref.watch(discoveredContactsProvider);
    final theme = Theme.of(context);

    // Keep form in sync with radio-pushed config while user hasn't edited.
    if (!_dirty && config != null) {
      final freqText = (config.frequencyHz / 1e3).toStringAsFixed(4);
      if (_freqController.text != freqText) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!_dirty && mounted) _populateFrom(config);
        });
      }
    }

    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.radioSettingsTitle)),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Form(
          key: _formKey,
          onChanged: _markDirty,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // ----- Active config summary -----
              if (config != null) _ConfigSummaryCard(config: config),
              if (config != null) const SizedBox(height: 16),

              // ----- Device info -----
              if (deviceInfo != null || selfInfo != null)
                _DeviceInfoCard(
                  selfInfo: selfInfo,
                  deviceInfo: deviceInfo,
                  contactCount: radioContactsSnapshot.length,
                  activeChannelCount: channels.where((c) => !c.isEmpty).length,
                  discoveredCount: discovered.length,
                  appVersion: _appVersion,
                ),
              if (deviceInfo != null || selfInfo != null)
                const SizedBox(height: 16),

              // ----- LoRa parameters -----
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        context.l10n.radioSettingsLoRa,
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: theme.colorScheme.primary,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 12),

                      // ----- Band presets -----
                      Text(
                        context.l10n.radioSettingsBandPresetsTitle,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 6),
                      SegmentedButton<int>(
                        emptySelectionAllowed: true,
                        segments: [
                          for (var i = 0; i < _bandPresets.length; i++)
                            ButtonSegment(
                              value: i,
                              label: Text(_bandPresets[i].label),
                              icon: const Icon(Icons.radio, size: 16),
                            ),
                        ],
                        selected: {
                          if (_activePresetIndex != null) _activePresetIndex!,
                        },
                        onSelectionChanged: (sel) {
                          if (sel.isNotEmpty) _applyPreset(sel.first);
                        },
                      ),
                      const SizedBox(height: 16),

                      // Frequency
                      TextFormField(
                        controller: _freqController,
                        decoration: InputDecoration(
                          labelText: context.l10n.radioSettingsFrequency,
                          helperText: context.l10n.radioSettingsFrequencyHint,
                          border: const OutlineInputBorder(),
                          suffixText: 'MHz',
                        ),
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        validator: (v) {
                          if (v == null || v.isEmpty) {
                            return context.l10n.radioSettingsFrequencyRequired;
                          }
                          final d = double.tryParse(v);
                          if (d == null || d < 150 || d > 2500) {
                            return context.l10n.radioSettingsFrequencyInvalid;
                          }
                          return null;
                        },
                      ),

                      const SizedBox(height: 16),

                      // Bandwidth
                      DropdownButtonFormField<int>(
                        key: ValueKey('bw_$_bandwidthHz'),
                        initialValue: _bandwidthHz,
                        decoration: InputDecoration(
                          labelText: context.l10n.radioSettingsBandwidth,
                          border: const OutlineInputBorder(),
                        ),
                        items:
                            _bandwidths
                                .map(
                                  (b) => DropdownMenuItem(
                                    value: b.hz,
                                    child: Text(b.label),
                                  ),
                                )
                                .toList(),
                        onChanged: (v) {
                          setState(() {
                            _bandwidthHz = v;
                            _dirty = true;
                          });
                        },
                        validator:
                            (v) =>
                                v == null
                                    ? context
                                        .l10n
                                        .radioSettingsBandwidthRequired
                                    : null,
                      ),

                      const SizedBox(height: 16),

                      // Spreading Factor
                      DropdownButtonFormField<int>(
                        key: ValueKey('sf_$_spreadingFactor'),
                        initialValue: _spreadingFactor,
                        decoration: InputDecoration(
                          labelText: context.l10n.radioSettingsSpreadingFactor,
                          border: const OutlineInputBorder(),
                        ),
                        items:
                            _spreadingFactors
                                .map(
                                  (sf) => DropdownMenuItem(
                                    value: sf,
                                    child: Text('SF$sf'),
                                  ),
                                )
                                .toList(),
                        onChanged: (v) {
                          setState(() {
                            _spreadingFactor = v;
                            _dirty = true;
                          });
                        },
                        validator:
                            (v) =>
                                v == null
                                    ? context.l10n.radioSettingsSFRequired
                                    : null,
                      ),

                      const SizedBox(height: 16),

                      // Coding Rate
                      DropdownButtonFormField<int>(
                        key: ValueKey('cr_$_codingRate'),
                        initialValue: _codingRate,
                        decoration: InputDecoration(
                          labelText: context.l10n.radioSettingsCodingRate,
                          border: const OutlineInputBorder(),
                        ),
                        items:
                            _codingRates
                                .map(
                                  (cr) => DropdownMenuItem(
                                    value: cr.val,
                                    child: Text(cr.label),
                                  ),
                                )
                                .toList(),
                        onChanged: (v) {
                          setState(() {
                            _codingRate = v;
                            _dirty = true;
                          });
                        },
                        validator:
                            (v) =>
                                v == null
                                    ? context.l10n.radioSettingsCRRequired
                                    : null,
                      ),

                      const SizedBox(height: 16),

                      // TX Power
                      TextFormField(
                        controller: _txPowerController,
                        decoration: InputDecoration(
                          labelText: context.l10n.radioSettingsTxPower,
                          helperText:
                              deviceInfo != null
                                  ? '${context.l10n.radioSettingsMax} ${selfInfo?.maxTxPower ?? "?"} ${context.l10n.radioSettingsDbm}'
                                  : null,
                          border: const OutlineInputBorder(),
                          suffixText: 'dBm',
                        ),
                        keyboardType: TextInputType.number,
                        validator: (v) {
                          if (v == null || v.isEmpty) {
                            return context.l10n.radioSettingsPowerRequired;
                          }
                          final i = int.tryParse(v);
                          if (i == null || i < 1 || i > 30) {
                            return context.l10n.radioSettingsPowerInvalid;
                          }
                          return null;
                        },
                      ),
                    ],
                  ),
                ),
              ),

              const SizedBox(height: 24),

              // Save button
              FilledButton.icon(
                onPressed: _saving ? null : _save,
                icon:
                    _saving
                        ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                        : const Icon(Icons.save),
                label: Text(
                  _saving ? context.l10n.commonSaving : context.l10n.commonSave,
                ),
              ),

              if (config != null) ...[
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed:
                      _dirty
                          ? () {
                            setState(() {
                              _populateFrom(config);
                              _dirty = false;
                            });
                          }
                          : null,
                  icon: const Icon(Icons.undo),
                  label: Text(context.l10n.radioSettingsResetValues),
                ),
              ],

              // ----- Advert auto-add settings -----
              const SizedBox(height: 24),
              const _AdvertAutoAddCard(),

              // ----- Region / default flood scope -----
              const SizedBox(height: 24),
              const _RegionScopeCard(),

              // ----- Experimental settings -----
              const SizedBox(height: 24),
              const _ExperimentalCard(),
            ],
          ),
        ),
      ),
    );
  }
}

class _RegionScopeCard extends ConsumerStatefulWidget {
  const _RegionScopeCard();

  @override
  ConsumerState<_RegionScopeCard> createState() => _RegionScopeCardState();
}

class _RegionScopeCardState extends ConsumerState<_RegionScopeCard> {
  final _newRegionController = TextEditingController();
  bool _savingDefault = false;
  bool _discovering = false;
  String? _status;

  Future<void> _saveKnown(List<String> names) async {
    final sorted = names.toSet().toList()..sort();
    ref.read(knownRegionsProvider.notifier).state = sorted;
    final currentId = ref.read(currentRadioIdProvider);
    if (currentId != null) {
      await StorageService.instance.saveKnownRegionsForRadio(currentId, sorted);
    }
  }

  Future<void> _addKnownRegion() async {
    final l10n = context.l10n;
    final raw = _newRegionController.text;
    if (!isValidRegionName(raw)) {
      setState(() => _status = l10n.regionsInvalidName);
      return;
    }
    final normalized = normalizeRegion(raw);
    final known = ref.read(knownRegionsProvider);
    if (known.contains(normalized)) {
      setState(() => _status = l10n.regionsAlreadyAdded);
      return;
    }
    await _saveKnown([...known, normalized]);
    _newRegionController.clear();
    if (mounted) setState(() => _status = null);
  }

  Future<void> _loadPtPresets() async {
    final l10n = context.l10n;
    final known = ref.read(knownRegionsProvider);
    final next = {...known};
    var added = 0;
    for (final preset in ptRegionPresets) {
      if (next.add(preset)) added++;
    }
    if (added > 0) await _saveKnown(next.toList());
    if (!mounted) return;
    setState(() {
      _status =
          added > 0
              ? l10n.regionsPresetsAdded(added)
              : l10n.regionsPresetsAlreadyLoaded;
    });
  }

  void _setAppDefault(String? v) {
    final pk = ref.read(selfInfoProvider)?.publicKey;
    if (pk == null) return;
    final val = (v == null || v == '\u0000') ? null : v;
    ref.read(regionProvider.notifier).setAppDefault(radioId(pk), val);
  }

  @override
  void dispose() {
    _newRegionController.dispose();
    super.dispose();
  }

  Future<void> _saveDefault(String? scopeName) async {
    final l10n = context.l10n;
    setState(() => _savingDefault = true);
    final ok = await ref
        .read(connectionProvider.notifier)
        .setDefaultFloodScopeName(scopeName);
    if (!mounted) return;
    setState(() => _savingDefault = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? l10n.radioSettingsRegionScopeSaved
              : l10n.radioSettingsRegionScopeSaveFailed,
        ),
      ),
    );
  }

  Future<void> _discover() async {
    final l10n = context.l10n;
    setState(() => _discovering = true);
    final merged =
        await ref
            .read(connectionProvider.notifier)
            .discoverRegionsFromRepeaters();
    if (!mounted) return;
    setState(() => _discovering = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          merged == null
              ? l10n.commonRadioDisconnected
              : l10n.radioSettingsRegionsKnownCount(merged.length),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final deviceInfo = ref.watch(deviceInfoProvider);
    final knownRegions = ref.watch(knownRegionsProvider);
    final defaultScope = ref.watch(defaultFloodScopeNameProvider);
    final repeaterCount =
        ref
            .watch(contactsProvider)
            .where((c) => c.type == advTypeRepeater)
            .length;
    final fw = deviceInfo?.firmwareVersion ?? 0;
    final radioSupported = fw >= 11;
    final appSupported = fw >= 8;
    final pk = ref.watch(selfInfoProvider.select((s) => s?.publicKey));
    final appDef =
        pk == null ? null : ref.watch(regionProvider).appDefaults[radioId(pk)];

    final options = <String?>[
      null,
      ...knownRegions,
      if (defaultScope != null &&
          defaultScope.isNotEmpty &&
          !knownRegions.contains(defaultScope))
        defaultScope,
    ];
    final selected =
        (defaultScope == null || defaultScope.isEmpty) ? null : defaultScope;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.public, size: 18, color: theme.colorScheme.primary),
                const SizedBox(width: 6),
                Text(
                  l10n.radioSettingsRegionScopeTitle,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              l10n.radioSettingsRegionScopeDesc,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (!radioSupported) ...[
              const SizedBox(height: 8),
              Text(
                l10n.radioSettingsRegionScopeUnsupported,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
            const Divider(height: 24),
            DropdownButtonFormField<String?>(
              key: ValueKey('scope_${selected ?? "all"}_${options.length}'),
              initialValue: selected,
              // isExpanded lets the selected label take the full field width and
              // ellipsize; without it long translations (e.g. pt "Todas as
              // regioes (limpar predefinicao)") overflow the Row horizontally.
              isExpanded: true,
              decoration: InputDecoration(
                labelText: l10n.radioSettingsRegionScopeDefaultLabel,
                border: const OutlineInputBorder(),
              ),
              items: [
                DropdownMenuItem<String?>(
                  value: null,
                  child: Text(
                    l10n.radioSettingsRegionScopeDefaultAll,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                ...options
                    .skip(1)
                    .map(
                      (r) => DropdownMenuItem<String?>(
                        value: r,
                        child: Text(
                          r!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
              ],
              onChanged:
                  (!radioSupported || _savingDefault)
                      ? null
                      : (value) {
                        _saveDefault(value);
                      },
            ),
            if (pk != null && appSupported) ...[
              const SizedBox(height: 10),
              DropdownButtonFormField<String>(
                key: ValueKey(
                  'app_scope_${appDef ?? "none"}_${knownRegions.length}',
                ),
                initialValue:
                    appDef == null
                        ? '\u0000'
                        : (appDef.isEmpty && fw >= 12)
                        ? ''
                        : knownRegions.contains(appDef)
                        ? appDef
                        : '\u0000',
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: l10n.regionsAppDefault,
                  border: const OutlineInputBorder(),
                ),
                items: [
                  DropdownMenuItem(
                    value: '\u0000',
                    child: Text(
                      l10n.regionsNone,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (fw >= 12)
                    DropdownMenuItem(
                      value: '',
                      child: Text(
                        l10n.regionsNoRegionUnscoped,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  for (final r in knownRegions)
                    DropdownMenuItem(
                      value: r,
                      child: Text(
                        r,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: _setAppDefault,
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _newRegionController,
                    enabled: appSupported,
                    decoration: InputDecoration(
                      labelText: l10n.radioSettingsRegionScopeAddKnownLabel,
                      border: const OutlineInputBorder(),
                    ),
                    onSubmitted: appSupported ? (_) => _addKnownRegion() : null,
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  onPressed: appSupported ? _addKnownRegion : null,
                  icon: const Icon(Icons.add),
                ),
              ],
            ),
            if (_status != null) ...[
              const SizedBox(height: 6),
              Text(
                _status!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final region in knownRegions)
                  InputChip(
                    label: Text(region),
                    onDeleted:
                        appSupported
                            ? () async {
                              final next =
                                  knownRegions
                                      .where((r) => r != region)
                                      .toList();
                              await _saveKnown(next);
                              final currentPk =
                                  ref.read(selfInfoProvider)?.publicKey;
                              if (currentPk != null) {
                                ref
                                    .read(regionProvider.notifier)
                                    .clearValue(radioId(currentPk), region);
                              }
                              if (defaultScope == region && radioSupported) {
                                await _saveDefault(null);
                              }
                            }
                            : null,
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: appSupported ? _loadPtPresets : null,
                  icon: const Icon(Icons.flag_outlined, size: 16),
                  label: Text(l10n.regionsPtPresets),
                ),
                OutlinedButton.icon(
                  onPressed:
                      (!radioSupported || _discovering || repeaterCount == 0)
                          ? null
                          : _discover,
                  icon:
                      _discovering
                          ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                          : const Icon(Icons.travel_explore),
                  label: Text(
                    repeaterCount == 0
                        ? l10n.radioSettingsRegionScopeNoRepeaters
                        : l10n.radioSettingsRegionScopeDiscoverButton,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Experimental, firmware-specific settings. Currently exposes the
/// `path_hash_mode` byte (firmware v10+, companion radio firmware) which
/// switches the per-hop path hash size between 1, 2 or 3 bytes.
class _ExperimentalCard extends ConsumerStatefulWidget {
  const _ExperimentalCard();

  @override
  ConsumerState<_ExperimentalCard> createState() => _ExperimentalCardState();
}

class _ExperimentalCardState extends ConsumerState<_ExperimentalCard> {
  bool _saving = false;

  Future<void> _setPathHashMode(int mode) async {
    final l10n = context.l10n;
    final service = ref.read(radioServiceProvider);
    if (service == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.commonRadioDisconnected)));
      return;
    }
    setState(() => _saving = true);
    try {
      await service.setPathHashMode(mode);
      // Optimistically update the cached DeviceInfo so the chooser reflects
      // the new value without waiting for a fresh DeviceQuery roundtrip.
      final current = ref.read(deviceInfoProvider);
      if (current != null) {
        ref.read(deviceInfoProvider.notifier).state = DeviceInfo(
          firmwareVersion: current.firmwareVersion,
          deviceName: current.deviceName,
          batteryMillivolts: current.batteryMillivolts,
          storageUsed: current.storageUsed,
          storageTotal: current.storageTotal,
          maxContacts: current.maxContacts,
          maxChannels: current.maxChannels,
          blePin: current.blePin,
          firmwareBuild: current.firmwareBuild,
          model: current.model,
          versionString: current.versionString,
          clientRepeat: current.clientRepeat,
          pathHashMode: mode,
        );
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.radioSettingsPathHashModeSaved)),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.radioSettingsPathHashModeFailed)),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final deviceInfo = ref.watch(deviceInfoProvider);
    // path_hash_mode is reported only by firmware v10+ companion radio.
    final supported = deviceInfo?.pathHashMode != null;
    final mode = deviceInfo?.pathHashMode ?? 0;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.science_outlined,
                  size: 18,
                  color: theme.colorScheme.tertiary,
                ),
                const SizedBox(width: 6),
                Text(
                  l10n.radioSettingsExperimentalTitle,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: theme.colorScheme.tertiary,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              l10n.radioSettingsExperimentalWarning,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const Divider(height: 24),
            Text(
              l10n.radioSettingsPathHashMode,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              l10n.radioSettingsPathHashModeDesc,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            if (!supported)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  l10n.radioSettingsPathHashModeUnsupported,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              )
            else ...[
              SegmentedButton<int>(
                showSelectedIcon: false,
                segments: [
                  ButtonSegment(
                    value: 0,
                    label: Text(l10n.radioSettingsPathHashMode1),
                  ),
                  ButtonSegment(
                    value: 1,
                    label: Text(l10n.radioSettingsPathHashMode2),
                  ),
                  ButtonSegment(
                    value: 2,
                    label: Text(l10n.radioSettingsPathHashMode3),
                  ),
                ],
                selected: {mode},
                onSelectionChanged:
                    _saving
                        ? null
                        : (sel) {
                          if (sel.isNotEmpty && sel.first != mode) {
                            _setPathHashMode(sel.first);
                          }
                        },
              ),
              const SizedBox(height: 6),
              Text(
                mode == 0
                    ? l10n.radioSettingsPathHashModeCaptionDefault
                    : l10n.radioSettingsPathHashModeCaptionExperimental,
                style: theme.textTheme.bodySmall?.copyWith(
                  color:
                      mode == 0
                          ? theme.colorScheme.onSurfaceVariant
                          : theme.colorScheme.tertiary,
                  fontStyle: FontStyle.italic,
                ),
              ),
            ],
            if (_saving) ...[
              const SizedBox(height: 8),
              const LinearProgressIndicator(),
            ],
          ],
        ),
      ),
    );
  }
}
