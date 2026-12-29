import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lusoapp/protocol/protocol.dart';
import 'package:lusoapp/services/db/app_database.dart';
import 'package:lusoapp/services/db/stores.dart';

Contact _contact({required int pathLen, Uint8List? outPath}) => Contact(
  publicKey: Uint8List.fromList(List<int>.generate(32, (i) => i + 1)),
  type: 0x01,
  flags: 0x00,
  pathLen: pathLen,
  name: 'A',
  lastAdvertTimestamp: 1000,
  outPath: outPath,
);

void main() {
  test('Contact.outPath round-trips through decode, JSON, copy, and encode', () {
    final raw = Uint8List(147);
    for (var i = 0; i < 32; i++) {
      raw[i] = i + 1;
    }
    raw[32] = 0x01; // type
    raw[33] = 0x00; // flags
    raw[34] = 2; // pathLen
    for (var i = 0; i < 64; i++) {
      raw[35 + i] = i + 10;
    }
    raw[99] = 'A'.codeUnitAt(0);

    final frame = Uint8List(148);
    frame[0] = respContact;
    frame.setRange(1, 148, raw);

    final decoded = CompanionDecoder.decode(frame);
    expect(decoded, isA<ContactResponse>());
    final contact = (decoded! as ContactResponse).contact;
    expect(contact.outPath, isNotNull);
    expect(contact.outPath!.length, 64);
    expect(contact.outPath!.first, 10);
    expect(contact.outPath!.last, 73);

    final jsonCopy = Contact.fromJson(contact.toJson());
    expect(jsonCopy.outPath, contact.outPath);

    final fav = contact.withFavorite(true);
    expect(fav.outPath, contact.outPath);
    final renamed = fav.withCustomName('Alias');
    expect(renamed.outPath, contact.outPath);
    final perms = renamed.withTelemetryPermissions(base: true, location: true);
    expect(perms.outPath, contact.outPath);

    final encoded = CompanionEncoder.addUpdateContact(perms);
    // [dir:1][len:2][cmd:1][payload:147]
    expect(encoded.length, 151);
    expect(encoded[4 + 34], 2);
    expect(encoded.sublist(4 + 35, 4 + 99), contact.outPath);
  });

  test('addUpdateContact sends 0xFF when outPath is null and hops > 0', () {
    for (final pathLen in [2, (1 << 6) | 2]) {
      final encoded = CompanionEncoder.addUpdateContact(
        _contact(pathLen: pathLen),
      );
      expect(encoded.length, 151);
      expect(encoded[4 + 34], 0xFF);
      expect(encoded.sublist(4 + 35, 4 + 99), everyElement(0));
    }
  });

  test('addUpdateContact keeps 0 and 0xFF when outPath is null', () {
    for (final pathLen in [0, 0xFF]) {
      final encoded = CompanionEncoder.addUpdateContact(
        _contact(pathLen: pathLen),
      );
      expect(encoded[4 + 34], pathLen);
      expect(encoded.sublist(4 + 35, 4 + 99), everyElement(0));
    }
  });

  test('ContactStore round-trip drops outPath and re-encodes pathLen as 0xFF', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final store = ContactStore(db);
    final outPath = Uint8List.fromList(List<int>.generate(64, (i) => i + 10));

    await store.replaceAll([_contact(pathLen: 2, outPath: outPath)]);
    final loaded = await store.loadAll();
    expect(loaded, hasLength(1));
    expect(loaded.single.pathLen, 2);
    expect(loaded.single.outPath, isNull);

    final encoded = CompanionEncoder.addUpdateContact(loaded.single);
    expect(encoded[4 + 34], 0xFF);
    expect(encoded.sublist(4 + 35, 4 + 99), everyElement(0));
  });
}
