import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lusoapp/protocol/protocol.dart';
import 'package:lusoapp/providers/radio_providers.dart';
import 'package:lusoapp/providers/region_provider.dart';
import 'package:lusoapp/services/db/app_database.dart';
import 'package:lusoapp/services/db/stores.dart';
import 'package:lusoapp/services/radio_service.dart';
import 'package:lusoapp/transport/radio_transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemTransport implements RadioTransport {
  final sent = <Uint8List>[];
  Future<void> Function(Uint8List data)? onSend;
  final _data = StreamController<Uint8List>.broadcast();
  final _lost = StreamController<void>.broadcast();
  bool _connected = false;

  @override
  String get displayName => 'mem';
  @override
  bool get isConnected => _connected;
  @override
  bool get usesFraming => false;
  @override
  Stream<Uint8List> get dataStream => _data.stream;
  @override
  Stream<void> get connectionLost => _lost.stream;
  void emit(Uint8List data) => _data.add(data);

  @override
  Future<bool> connect() async => _connected = true;
  @override
  Future<void> disconnect() async => _connected = false;
  @override
  Future<void> send(Uint8List data) async {
    final copy = Uint8List.fromList(data);
    sent.add(copy);
    if (onSend != null) await onSend!(copy);
  }
  @override
  Future<void> dispose() async {
    await _data.close();
    await _lost.close();
  }
}

void main() {
  final key = Uint8List.fromList(List.generate(16, (i) => i + 1));

  test('setFloodScopeKey frames: key / clear / unscoped', () {
    expect(
      CompanionEncoder.setFloodScopeKey(key),
      [0x3C, 18, 0, 54, 0, ...key],
    );
    expect(CompanionEncoder.setFloodScopeKey(null), [0x3C, 2, 0, 54, 0]);
    expect(
      CompanionEncoder.setFloodScopeKey(Uint8List(0)),
      [0x3C, 2, 0, 54, 1],
    );
    expect(
      () => CompanionEncoder.setFloodScopeKey(Uint8List(8)),
      throwsArgumentError,
    );
  });

  test('PT presets are valid, case and underscore preserved, invalid rejected', () {
    expect(ptRegionPresets.length, 40);
    expect(ptRegionPresets.every(isValidRegionName), isTrue);
    expect(isValidRegionName(r'$team'), isFalse);
    expect(isValidRegionName('*'), isFalse);
    expect(isValidRegionName('(sem'), isFalse);
    expect(isValidRegionName('pt_lisboa'), isTrue);
    expect(isValidRegionName('a' * 31), isFalse);
    expect(isValidRegionName('#PT-Lisboa'), isTrue);
    expect(normalizeRegion('#PT-Lisboa'), 'PT-Lisboa');
    expect(regionKey('Lisboa'), isNot(equals(regionKey('lisboa'))));
  });

  test('parseRegionsFromBinaryResponse preserves case and underscore', () {
    final csv = '*,pt,pt-norte,#PT-Porto,\$priv,bad_name'.codeUnits;
    final payload = Uint8List.fromList([0, 0, 0, 0, ...csv]);
    expect(
      CompanionDecoder.parseRegionsFromBinaryResponse(payload),
      ['PT-Porto', 'bad_name', 'pt', 'pt-norte'],
    );
  });

  test('transport code matching, case-sensitive dedup, unscoped, and ambiguity', () {
    final payload = Uint8List.fromList([1, 2, 3, 4, 5]);
    final code = transportCode(
      regionKey('pt-lisboa'),
      payloadTypeGrpTxt,
      payload,
    );
    final tf = parseRawPacket(
      Uint8List.fromList([
        (payloadTypeGrpTxt << 2) | routeTransportFlood,
        code & 0xFF,
        code >> 8,
        0,
        0,
        0,
        ...payload,
      ]),
    )!;
    expect(tf.transportCode0, code);
    expect(
      inferRegion(tf, ['pt-norte', '#PT-Lisboa', 'pt-lisboa']),
      'pt-lisboa',
    );
    expect(inferRegion(tf, ['pt-norte', 'PT-Lisboa']), isNull);

    final upperCode = transportCode(
      regionKey('Lisboa'),
      payloadTypeGrpTxt,
      payload,
    );
    final tfUpper = parseRawPacket(
      Uint8List.fromList([
        (payloadTypeGrpTxt << 2) | routeTransportFlood,
        upperCode & 0xFF,
        upperCode >> 8,
        0,
        0,
        0,
        ...payload,
      ]),
    )!;
    expect(inferRegion(tfUpper, ['lisboa', 'Lisboa']), 'Lisboa');
    expect(inferRegion(tfUpper, ['lisboa']), isNull);

    final legacyFlood = parseRawPacket(
      Uint8List.fromList([
        (payloadTypeGrpTxt << 2) | routeFlood,
        0,
        ...payload,
      ]),
    )!;
    expect(inferRegion(legacyFlood, ['pt-lisboa']), regionUnscoped);

    final zeroCode = parseRawPacket(
      Uint8List.fromList([
        (payloadTypeGrpTxt << 2) | routeTransportFlood,
        0,
        0,
        0,
        0,
        0,
        ...payload,
      ]),
    )!;
    expect(inferRegion(zeroCode, ['pt-lisboa']), regionUnscoped);
  });

  test('parseRegionNamesCsv and parseRepeaterRegions reject timeout/errors', () {
    expect(
      parseRegionNamesCsv('*,pt,pt-norte,#PT-Porto,\$priv,pt_east'),
      ['pt', 'pt-norte', 'PT-Porto', 'pt_east'],
    );
    final entries = parseRepeaterRegions(
      '*\n pt F\n  pt-lisboa^ F\n  PT_Faro',
    );
    expect(entries.length, 4);
    expect(entries[2].name, 'pt-lisboa');
    expect(entries[2].isHome, isTrue);
    expect(entries[2].allowFlood, isTrue);
    expect(entries[3].name, 'PT_Faro');
    expect(entries[3].allowFlood, isFalse);

    expect(parseRepeaterRegions('(sem resposta do nó)'), isEmpty);
    expect(
      parseRepeaterRegions(
        '> Err - unknown command\n(sem resposta do nó)\n*\n pt_norte^ F\n bad(name',
      ).map((e) => e.name).toList(),
      ['*', 'pt_norte'],
    );
  });

  test('scopeOverrideForRegion guards firmware versions and preserves case', () {
    expect(scopeOverrideForRegion('pt-porto', 7), isNull);
    expect(scopeOverrideForRegion(regionUnscoped, 7), isNull);
    expect(scopeOverrideForRegion('pt-porto', 11), regionKey('pt-porto'));
    expect(scopeOverrideForRegion(regionUnscoped, 11), isNull);
    expect(scopeOverrideForRegion(regionUnscoped, 12), Uint8List(0));
    expect(scopeOverrideForRegion('pt-porto', 12), regionKey('pt-porto'));
    expect(scopeOverrideForRegion('Lisboa', 12), regionKey('Lisboa'));
    expect(
      scopeOverrideForRegion('Lisboa', 12),
      isNot(equals(regionKey('lisboa'))),
    );
    expect(scopeOverrideForRegion('', 12), isNull);
    expect(scopeOverrideForRegion(null, 12), isNull);
  });

  test('ChatMessage.region round-trips through JSON and Drift MessageStore', () async {
    const msg = ChatMessage(
      text: 'oi',
      timestamp: 123,
      isOutgoing: true,
      channelIndex: 0,
      region: 'pt-lisboa',
    );
    expect(ChatMessage.fromJson(msg.toJson()).region, 'pt-lisboa');

    final db = AppDatabase.forTesting(NativeDatabase.memory());
    try {
      final store = MessageStore(db);
      await store.upsert('ch_r1_0', msg);
      final loaded = await store.load('ch_r1_0', limit: 10);
      expect(loaded.single.region, 'pt-lisboa');

      await store.upsert('ch_r1_0', msg.copyWith(region: 'pt-centro'));
      final updated = await store.load('ch_r1_0', limit: 10);
      expect(updated.single.region, 'pt-centro');
    } finally {
      await db.close();
    }
  });

  test('RegionNotifier precedence, clearValue, and fw v12 unscoped guard', () {
    SharedPreferences.setMockInitialValues({});
    final n = RegionNotifier();
    expect(
      n.effectiveScope('r1', 0, 'pt-norte', firmwareVersion: 12),
      (region: 'pt-norte', source: 'radio'),
    );
    n.setAppDefault('r1', 'pt');
    expect(
      n.effectiveScope('r1', 0, 'pt-norte', firmwareVersion: 12),
      (region: 'pt', source: 'default'),
    );
    n.setChannel('r1', 0, '');
    // fw 11 ignores unscoped channel override and falls back to app default ('pt').
    expect(n.keyFor('r1', 0, firmwareVersion: 11), regionKey('pt'));
    expect(n.keyFor('r1', 0, firmwareVersion: 12), Uint8List(0));
    expect(
      n.effectiveScope('r1', 0, 'pt-norte', firmwareVersion: 11),
      (region: 'pt', source: 'default'),
    );
    expect(
      n.effectiveScope('r1', 0, 'pt-norte', firmwareVersion: 12),
      (region: 'unscoped', source: 'channel'),
    );
    n.setChannel('r1', 0, 'pt-lisboa');
    expect(
      n.effectiveScope('r1', 0, 'pt-norte', firmwareVersion: 12),
      (region: 'pt-lisboa', source: 'channel'),
    );
    n.clearValue('r1', 'pt-lisboa');
    expect(
      n.effectiveScope('r1', 0, 'pt-norte', firmwareVersion: 12),
      (region: 'pt', source: 'default'),
    );
  });

  test('RegionNotifier keys channels by secret and scopes clearValue to radio', () {
    SharedPreferences.setMockInitialValues({});
    final secretA = Uint8List.fromList(List.filled(16, 0xAA));
    final secretB = Uint8List.fromList(List.filled(16, 0xBB));
    final zeroSecret = Uint8List(16);
    final n = RegionNotifier();

    n.setChannel('r1', 1, 'pt-lisboa', secret: secretA);
    n.setAppDefault('r1', 'pt-lisboa');
    n.setChannel('r2', 1, 'pt-lisboa', secret: secretA);
    n.setAppDefault('r2', 'pt-lisboa');

    // New secret in same slot does not inherit old channel's region.
    expect(
      n.effectiveScope('r1', 1, null, firmwareVersion: 12, secret: secretB),
      (region: 'pt-lisboa', source: 'default'),
    );
    expect(
      n.keyFor('r1', 1, firmwareVersion: 12, secret: secretB),
      regionKey('pt-lisboa'),
    );
    // Deleted slot (all-zero secret) does not match secretA override.
    expect(
      channelScopeKey('r1', 1, zeroSecret),
      isNot(equals(channelScopeKey('r1', 1, secretA))),
    );
    // Moving secretA to slot 2 preserves its channel override.
    expect(
      n.effectiveScope('r1', 2, null, firmwareVersion: 12, secret: secretA),
      (region: 'pt-lisboa', source: 'channel'),
    );

    // clearValue removes only r1 entries; r2 stays intact.
    n.clearValue('r1', 'pt-lisboa');
    expect(
      n.effectiveScope('r1', 1, null, firmwareVersion: 12, secret: secretA),
      (region: null, source: 'none'),
    );
    expect(
      n.effectiveScope('r1', 1, null, firmwareVersion: 12, secret: secretB),
      (region: null, source: 'none'),
    );
    expect(
      n.effectiveScope('r2', 1, null, firmwareVersion: 12, secret: secretA),
      (region: 'pt-lisboa', source: 'channel'),
    );
    expect(
      n.effectiveScope('r2', 1, null, firmwareVersion: 12, secret: secretB),
      (region: 'pt-lisboa', source: 'default'),
    );
  });

  test('RegionNotifier.ensureLoaded resolves persisted overrides once', () async {
    SharedPreferences.setMockInitialValues({
      'region_overrides_v1': jsonEncode({
        'channels': {'r1:deadbeef': 'pt-porto'},
        'appDefaults': {'r1': 'pt-norte'},
      }),
    });
    final n = RegionNotifier();
    final first = n.ensureLoaded();
    final second = n.ensureLoaded();
    expect(identical(first, second), isTrue);
    await first;
    expect(n.state.channels, {'r1:deadbeef': 'pt-porto'});
    expect(n.state.appDefaults, {'r1': 'pt-norte'});

    // Repeated ensureLoaded does not overwrite subsequent in-memory edits.
    n.setAppDefault('r1', 'pt-centro');
    await n.ensureLoaded();
    expect(n.state.appDefaults, {'r1': 'pt-centro'});
  });

  test('MessagesNotifier.queueIncomingHash deduplicates duplicate RF copies', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(messagesProvider.notifier);

    notifier.queueIncomingHash(1, 'aaa111', region: 'pt-lisboa');
    notifier.queueIncomingHash(1, 'aaa111', region: 'pt-lisboa');
    notifier.queueIncomingHash(1, 'bbb222', region: 'pt-porto');

    expect(
      notifier.consumeIncomingMeta(1),
      (hashHex: 'aaa111', region: 'pt-lisboa'),
    );
    expect(
      notifier.consumeIncomingMeta(1),
      (hashHex: 'bbb222', region: 'pt-porto'),
    );
    expect(notifier.consumeIncomingMeta(1), isNull);
  });

  test('RadioService blocks private msg and advert during scoped channel send', () async {
    final t = _MemTransport();
    final svc = RadioService(t);
    await svc.connect();
    t.sent.clear();
    svc.scopeResolver = (idx) => idx == 1 ? regionKey('pt-lisboa') : null;

    final gate = Completer<void>();
    final setKeySent = Completer<void>();
    t.onSend = (frame) async {
      if (frame[0] == cmdSetFloodScopeKey && frame.length > 2) {
        if (!setKeySent.isCompleted) setKeySent.complete();
        await gate.future;
      }
    };

    final chFuture = svc.sendChannelMessage(1, 'hello', timestamp: 1);
    await setKeySent.future;
    final privFuture = svc.sendPrivateMessage(
      Uint8List.fromList([1, 2, 3, 4, 5, 6]),
      'dm',
      timestamp: 2,
    );
    final advFuture = svc.sendAdvert(flood: true);
    await Future<void>.delayed(Duration.zero);
    expect(t.sent.map((f) => f[0]).toList(), [cmdSetFloodScopeKey]);

    gate.complete();
    await Future.wait([chFuture, privFuture, advFuture]);
    expect(
      t.sent.map((f) => f[0]).toList(),
      [
        cmdSetFloodScopeKey,
        cmdSendChanMsg,
        cmdSetFloodScopeKey,
        cmdSendMsg,
        cmdSendAdvert,
      ],
    );
    expect(t.sent[0].sublist(2), regionKey('pt-lisboa'));
    expect(t.sent[2].length, 2);

    // Error during sendChannelMessage still clears scope and keeps lock usable.
    t.sent.clear();
    t.onSend = (frame) async {
      if (frame[0] == cmdSendChanMsg) throw StateError('tx boom');
    };
    await expectLater(
      svc.sendChannelMessage(1, 'fail', timestamp: 3),
      throwsA(isA<StateError>()),
    );
    t.onSend = null;
    await svc.sendAdvert();
    expect(
      t.sent.map((f) => f[0]).toList(),
      [cmdSetFloodScopeKey, cmdSendChanMsg, cmdSetFloodScopeKey, cmdSendAdvert],
    );
    expect(t.sent[2].length, 2);
    await svc.dispose();
  });

  test('RadioService serializes scoped send as set -> send -> clear', () async {
    final t = _MemTransport();
    final svc = RadioService(t);
    await svc.connect();
    t.sent.clear();
    svc.scopeResolver = (idx) => idx == 1 ? regionKey('pt-lisboa') : null;
    await Future.wait([
      svc.sendChannelMessage(1, 'hello', timestamp: 1),
      svc.sendChannelMessage(0, 'world', timestamp: 2),
      svc.sendChannelMessage(
        1,
        'reply',
        timestamp: 3,
        scopeOverride: regionKey('pt'),
      ),
    ]);
    // cmds: [54,0,key(pt-lisboa)], [3,...], [54,0], [3,...], [54,0,key(pt)], [3,...], [54,0]
    expect(t.sent.map((f) => f[0]).toList(), [54, 3, 54, 3, 54, 3, 54]);
    expect(t.sent[0].sublist(2), regionKey('pt-lisboa'));
    expect(t.sent[2].length, 2);
    expect(t.sent[4].sublist(2), regionKey('pt'));
    expect(t.sent[6].length, 2);
    await svc.dispose();
  });

  test('setDefaultFloodScopeName re-syncs radio default when set fails', () async {
    final t = _MemTransport();
    final svc = RadioService(t);
    await svc.connect();
    t.sent.clear();
    t.onSend = (frame) async {
      if (frame[0] == cmdSetDefaultFloodScope) {
        t.emit(Uint8List.fromList([respErr, 0]));
      } else if (frame[0] == cmdGetDefaultFloodScope) {
        t.emit(Uint8List.fromList([respDefaultFloodScope]));
      }
    };

    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(radioServiceProvider.notifier).state = svc;
    container.read(defaultFloodScopeNameProvider.notifier).state =
        'TestCase_QA';

    final ok = await container
        .read(connectionProvider.notifier)
        .setDefaultFloodScopeName(null);
    expect(ok, isFalse);
    expect(
      t.sent.map((f) => f[0]).toList(),
      [cmdSetDefaultFloodScope, cmdGetDefaultFloodScope],
    );
    expect(container.read(defaultFloodScopeNameProvider), isNull);
    await svc.dispose();
  });
}
