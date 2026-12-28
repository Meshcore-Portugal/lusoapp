import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../protocol/region.dart';

/// Stable per-radio id: hex of first 6 public-key bytes.
String radioId(Uint8List publicKey) =>
    publicKey.take(6).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// Per-channel key for region overrides: `<radioId>:<secretHex>` when [secret]
/// is non-null and non-zero, otherwise `<radioId>:<channelIndex>`.
/// Keying by secret prevents deleted or replaced channels in the same slot
/// from inheriting the previous channel's region override.
String channelScopeKey(String radio, int channelIndex, Uint8List? secret) {
  if (secret != null && secret.isNotEmpty && secret.any((b) => b != 0)) {
    final hex = secret.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '$radio:$hex';
  }
  return '$radio:$channelIndex';
}

/// Per-channel overrides and per-radio app defaults.
/// Known region names live in `knownRegionsProvider` and the radio-stored
/// default lives in `defaultFloodScopeNameProvider` (both from `origin/dev`).
class RegionState {
  const RegionState({
    this.channels = const {},
    this.appDefaults = const {},
  });

  /// `"<radioId>:<secretHex>"` (or `"<radioId>:<channelIdx>"` when secret is
  /// empty) -> region name, or `''` = force unscoped.
  /// Absent = no override (app default or radio default applies).
  final Map<String, String> channels;

  /// `<radioId>` -> app default region name, or `''` = force unscoped.
  /// Absent = none (radio default applies).
  final Map<String, String> appDefaults;
}

class RegionNotifier extends StateNotifier<RegionState> {
  RegionNotifier() : super(const RegionState()) {
    ensureLoaded();
  }

  static const _prefsKey = 'region_overrides_v1';
  Future<void>? _loadFuture;

  /// Ensures persisted overrides are loaded into [state] at most once.
  Future<void> ensureLoaded() => _loadFuture ??= _load();

  Future<void> _load() async {
    final raw = (await SharedPreferences.getInstance()).getString(_prefsKey);
    if (raw == null || !mounted) return;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      state = RegionState(
        channels: (j['channels'] as Map? ?? const {}).cast<String, String>(),
        appDefaults:
            (j['appDefaults'] as Map? ?? const {}).cast<String, String>(),
      );
    } catch (_) {} // corrupt prefs: start empty
  }

  Future<void> _save() async => (await SharedPreferences.getInstance())
      .setString(
        _prefsKey,
        jsonEncode({
          'channels': state.channels,
          'appDefaults': state.appDefaults,
        }),
      );

  /// Remove channel overrides and app default pointing to [name] for [radio].
  void clearValue(String radio, String name) {
    final prefix = '$radio:';
    final nextChannels = {
      for (final e in state.channels.entries)
        if (!(e.key.startsWith(prefix) && e.value == name)) e.key: e.value,
    };
    final nextDefaults = {
      for (final e in state.appDefaults.entries)
        if (!(e.key == radio && e.value == name)) e.key: e.value,
    };
    if (nextChannels.length == state.channels.length &&
        nextDefaults.length == state.appDefaults.length) {
      return;
    }
    state = RegionState(channels: nextChannels, appDefaults: nextDefaults);
    _save();
  }

  /// [value] null clears the override, `''` forces unscoped.
  void setChannel(
    String radio,
    int channelIndex,
    String? value, {
    Uint8List? secret,
  }) {
    final key = channelScopeKey(radio, channelIndex, secret);
    final m = {...state.channels};
    if (value == null) {
      m.remove(key);
    } else {
      m[key] = value;
    }
    state = RegionState(channels: m, appDefaults: state.appDefaults);
    _save();
  }

  /// [value] null clears the app default, `''` forces unscoped.
  void setAppDefault(String radio, String? value) {
    final m = {...state.appDefaults};
    if (value == null) {
      m.remove(radio);
    } else {
      m[radio] = value;
    }
    state = RegionState(channels: state.channels, appDefaults: m);
    _save();
  }

  /// Precedence: channel override -> app default -> radio default -> none.
  /// Returned [region] is `'unscoped'` when forced unscoped, or null when none.
  /// Returned [source] is `'channel'`, `'default'`, `'radio'`, or `'none'`.
  ({String? region, String source}) effectiveScope(
    String radio,
    int channelIndex,
    String? radioDefault, {
    int firmwareVersion = 0,
    Uint8List? secret,
  }) {
    final ch = state.channels[channelScopeKey(radio, channelIndex, secret)];
    if (ch != null) {
      if (ch.isEmpty) {
        if (firmwareVersion >= 12) {
          return (region: regionUnscoped, source: 'channel');
        }
      } else {
        return (region: ch, source: 'channel');
      }
    }
    final def = state.appDefaults[radio];
    if (def != null) {
      if (def.isEmpty) {
        if (firmwareVersion >= 12) {
          return (region: regionUnscoped, source: 'default');
        }
      } else {
        return (region: def, source: 'default');
      }
    }
    if (radioDefault != null && radioDefault.isNotEmpty) {
      return (region: radioDefault, source: 'radio');
    }
    return (region: null, source: 'none');
  }

  /// Scope key bytes for a send: null = no scope command (radio default applies),
  /// empty = force unscoped (fw v12+), 16 bytes = region key.
  Uint8List? keyFor(
    String radio,
    int channelIndex, {
    int firmwareVersion = 0,
    Uint8List? secret,
  }) {
    final eff = effectiveScope(
      radio,
      channelIndex,
      null,
      firmwareVersion: firmwareVersion,
      secret: secret,
    ).region;
    if (eff == null) return null;
    return eff == regionUnscoped ? Uint8List(0) : regionKey(eff);
  }

  /// Candidate region names for matching incoming `0x88` transport codes.
  Set<String> candidates(
    Iterable<String> knownNames, {
    String? radioDefault,
  }) => {
    ...knownNames,
    ...state.channels.values.where((v) => v.isNotEmpty),
    ...state.appDefaults.values.where((v) => v.isNotEmpty),
    if (radioDefault != null && radioDefault.isNotEmpty) radioDefault,
  };
}

final regionProvider = StateNotifierProvider<RegionNotifier, RegionState>(
  (_) => RegionNotifier(),
);
