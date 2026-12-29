import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lusoapp/protocol/protocol.dart';
import 'package:lusoapp/providers/radio_providers.dart';

import '../support/test_db.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(useInMemoryDatabase);

  test('upsertFromAdvert uses pathLen 0xFF for new contacts and keeps existing pathLen', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final notifier = container.read(contactsProvider.notifier);
    final pubKey = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));

    notifier.upsertFromAdvert(pubKey, advTypeChat, 'NodeA');
    final created = container.read(contactsProvider).single;
    expect(created.pathLen, 0xFF);

    notifier.refresh([
      Contact(
        publicKey: pubKey,
        type: advTypeChat,
        flags: 0,
        pathLen: 2,
        name: 'NodeA',
        lastAdvertTimestamp: created.lastAdvertTimestamp,
      ),
    ]);
    notifier.upsertFromAdvert(pubKey, advTypeChat, 'NodeA-Updated');
    final updated = container.read(contactsProvider).single;
    expect(updated.pathLen, 2);
    expect(updated.name, 'NodeA-Updated');
  });
}
