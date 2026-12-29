/// Flood-scope ("region") helpers: key derivation, PT presets, validation,
/// transport-code matching, and repeater CLI/anon response parsing.
///
/// Per https://meshcore.pt/en/docs/help/regions:
/// - Region key = first 16 bytes of SHA-256("#name") (same as hashtag channels).
/// - Plain names (`pt-lisboa`) produce the same key as `#pt-lisboa`.
/// - `$` private regions are not implemented on repeaters yet (rejected).
/// - `*` represents unscoped (not a region name).
/// - Transport code = first 2 bytes (LE) of HMAC-SHA256(key, [type] + payload),
///   with 0x0000/0xFFFF clamped to 0x0001/0xFFFE.
library;

import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'models.dart';
import 'packet_hash.dart';

const String regionUnscoped = 'unscoped';

/// Portugal regions from https://meshcore.pt/en/docs/help/regions and lusofw.md.
const List<String> ptRegionPresets = [
  'europe',
  'pt',
  'pt-433',
  'pt-868',
  // Macro regions
  'pt-norte',
  'pt-centro',
  'pt-lisboa-vale-do-tejo',
  'pt-alentejo',
  'pt-algarve',
  'pt-acores',
  'pt-madeira',
  // 18 mainland districts + 11 island regions
  'pt-aveiro',
  'pt-beja',
  'pt-braga',
  'pt-braganca',
  'pt-castelo-branco',
  'pt-coimbra',
  'pt-evora',
  'pt-faro',
  'pt-guarda',
  'pt-leiria',
  'pt-lisboa',
  'pt-portalegre',
  'pt-porto',
  'pt-santarem',
  'pt-setubal',
  'pt-viana-do-castelo',
  'pt-vila-real',
  'pt-viseu',
  'pt-ilha-da-madeira',
  'pt-ilha-de-porto-santo',
  'pt-ilha-de-santa-maria',
  'pt-ilha-de-sao-miguel',
  'pt-ilha-terceira',
  'pt-ilha-da-graciosa',
  'pt-ilha-de-sao-jorge',
  'pt-ilha-do-pico',
  'pt-ilha-do-faial',
  'pt-ilha-das-flores',
  'pt-ilha-do-corvo',
];

final _validRegionRe = RegExp(r'^[A-Za-z0-9_-]{1,30}$');

/// Trimmed, single leading '#' removed. Case is preserved because MeshCore
/// region keys are `SHA-256("#name")`, which is case-sensitive.
String normalizeRegion(String raw) =>
    raw.trim().replaceFirst(RegExp(r'^#'), '');

/// True for valid public region names (rejects `$`, `*`, >30 chars, symbols).
bool isValidRegionName(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.startsWith(r'$') || trimmed == '*') {
    return false;
  }
  return _validRegionRe.hasMatch(normalizeRegion(trimmed));
}

Uint8List regionKey(String name) => hashtagChannelKey(normalizeRegion(name));

/// Returns the per-send flood-scope override bytes for [region], or null when
/// the firmware cannot apply it (fw < 8, empty region, or `'unscoped'` on fw < 12).
Uint8List? scopeOverrideForRegion(String? region, int firmwareVersion) {
  if (firmwareVersion < 8 || region == null || region.isEmpty) return null;
  if (region == regionUnscoped) {
    return firmwareVersion >= 12 ? Uint8List(0) : null;
  }
  return regionKey(region);
}

int transportCode(Uint8List key, int payloadType, Uint8List payload) {
  final mac = Hmac(sha256, key).convert([payloadType, ...payload]).bytes;
  final c = mac[0] | (mac[1] << 8);
  if (c == 0) return 1;
  if (c == 0xFFFF) return 0xFFFE;
  return c;
}

/// Infer region for an incoming raw packet.
/// - Legacy flood (no transport code) or null code (0) -> `'unscoped'`.
/// - Transport flood with exactly 1 unique normalized match -> that name.
/// - Unknown, ambiguous (>1 match), or direct packets -> `null`.
String? inferRegion(RawMeshPacket p, Iterable<String> names) {
  if (p.routeType == routeFlood) return regionUnscoped;
  if (p.routeType != routeTransportFlood) return null;
  final code = p.transportCode0;
  if (code == null || code == 0) return regionUnscoped;

  final seen = <String>{};
  String? match;
  for (final raw in names) {
    final n = normalizeRegion(raw);
    if (!isValidRegionName(n) || !seen.add(n)) continue;
    if (transportCode(regionKey(n), p.payloadType, p.payload) == code) {
      if (match != null) return null; // ambiguous
      match = n;
    }
  }
  return match;
}

/// Parse comma-separated region names returned by ANON_REQ_TYPE_REGIONS.
List<String> parseRegionNamesCsv(String csv) {
  final out = <String>[];
  final seen = <String>{};
  for (final part in csv.split(RegExp(r'[,\s]+'))) {
    final n = normalizeRegion(part);
    if (isValidRegionName(n) && seen.add(n)) out.add(n);
  }
  return out;
}

/// Parsed entry from repeater `region` CLI output (`RegionMap::exportTo`).
class RepeaterRegionEntry {
  const RepeaterRegionEntry({
    required this.name,
    required this.allowFlood,
    required this.isHome,
    required this.depth,
  });

  final String name;
  final bool allowFlood;
  final bool isHome;
  final int depth;
}

/// Parse indented repeater `region` tree lines like `" pt-lisboa^ F"`.
List<RepeaterRegionEntry> parseRepeaterRegions(String raw) {
  final entries = <RepeaterRegionEntry>[];
  for (final line in raw.split(RegExp(r'\r?\n'))) {
    if (line.trim().isEmpty) continue;
    final clean = line.startsWith('> ') ? line.substring(2) : line;
    final depth = clean.length - clean.trimLeft().length;
    final tokens = clean.trim().split(RegExp(r'\s+'));
    if (tokens.isEmpty) continue;
    var name = tokens[0];
    if (name.startsWith('Err') || name.startsWith('(')) continue;
    final isHome = name.endsWith('^');
    if (isHome) name = name.substring(0, name.length - 1);
    if (name != '*' && !isValidRegionName(name)) continue;
    final allowFlood = tokens.length >= 2 && tokens[1] == 'F';
    entries.add(
      RepeaterRegionEntry(
        name: name,
        allowFlood: allowFlood,
        isHome: isHome,
        depth: depth,
      ),
    );
  }
  return entries;
}
