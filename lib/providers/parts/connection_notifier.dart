part of '../radio_providers.dart';

String _sanitizeUtf16Ui(String s) {
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c >= 0xD800 && c <= 0xDFFF) {
      final buf = StringBuffer();
      for (var j = 0; j < s.length; j++) {
        final u = s.codeUnitAt(j);
        if (u >= 0xD800 && u <= 0xDBFF) {
          if (j + 1 < s.length) {
            final u2 = s.codeUnitAt(j + 1);
            if (u2 >= 0xDC00 && u2 <= 0xDFFF) {
              buf.write(s[j]);
              buf.write(s[j + 1]);
              j++;
              continue;
            }
          }
          buf.writeCharCode(0xFFFD);
        } else if (u >= 0xDC00 && u <= 0xDFFF) {
          buf.writeCharCode(0xFFFD);
        } else {
          buf.write(s[j]);
        }
      }
      return buf.toString();
    }
  }
  return s;
}

String _safeUiName(String? value, {required String fallback}) {
  final sanitized = _sanitizeUtf16Ui(value ?? '').trim();
  return sanitized.isEmpty ? fallback : sanitized;
}

// ---------------------------------------------------------------------------
// Connection manager
// ---------------------------------------------------------------------------

class ConnectionNotifier extends StateNotifier<TransportState> {
  ConnectionNotifier(this._ref) : super(TransportState.disconnected) {
    _lifecycleSub = AppLifecycleObserver.stateChanges.listen(
      _handleLifecycleState,
    );
  }
  final Ref _ref;

  StreamSubscription<void>? _connectionLostSub;
  StreamSubscription<CompanionResponse>? _responseSub;
  StreamSubscription<AppLifecycleState>? _lifecycleSub;
  Timer? _batteryPollTimer;
  Timer? _keepaliveTimer;
  Timer? _contactsRefreshDebounce;

  /// Set to true in [disconnect] to abort any in-progress reconnect loop.
  bool _reconnectCancelled = false;
  bool _manualDisconnect = false;
  Future<bool> Function()? _lastReconnector;

  static const _keepaliveFgInterval = Duration(seconds: 15);
  static const _keepaliveBgInterval = Duration(seconds: 7);

  void _scheduleContactsRefresh(
    RadioService service, {
    Duration delay = const Duration(seconds: 2),
  }) {
    _contactsRefreshDebounce?.cancel();
    _contactsRefreshDebounce = Timer(delay, () {
      if (state != TransportState.connected) return;
      service.requestContacts().catchError((_) {});
    });
  }

  void _setStep(int step, String label) {
    _ref.read(connectionProgressProvider.notifier).state = step;
    _ref.read(connectionStepProvider.notifier).state = label;
  }

  List<String> _normalizeRegions(Iterable<String> regions) {
    final out =
        regions
            .map(normalizeRegion)
            .where(isValidRegionName)
            .toSet()
            .toList()
          ..sort();
    return out;
  }

  Future<void> _setKnownRegions(List<String> regions) async {
    final normalized = _normalizeRegions(regions);
    _ref.read(knownRegionsProvider.notifier).state = normalized;
    final radioId = _ref.read(currentRadioIdProvider);
    if (radioId != null) {
      await StorageService.instance.saveKnownRegionsForRadio(
        radioId,
        normalized,
      );
    }
  }

  Future<void> _setDefaultFloodScopeName(String? scopeName) async {
    final trimmed = scopeName?.trim();
    final normalized = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    _ref.read(defaultFloodScopeNameProvider.notifier).state = normalized;
    final radioId = _ref.read(currentRadioIdProvider);
    if (radioId != null) {
      await StorageService.instance.saveDefaultFloodScopeForRadio(
        radioId,
        normalized,
      );
    }
  }

  /// Refresh default flood scope from the radio (firmware v11+).
  Future<void> refreshDefaultFloodScope() async {
    final service = _ref.read(radioServiceProvider);
    if (service == null) return;
    final resp = await service.requestDefaultFloodScope();
    if (resp == null) return;
    await _setDefaultFloodScopeName(resp.name);
    if (resp.name != null && resp.name!.trim().isNotEmpty) {
      final merged = [..._ref.read(knownRegionsProvider), resp.name!];
      await _setKnownRegions(merged);
    }
  }

  /// Persist the radio's default flood scope (firmware v11+).
  /// Returns true on success.
  Future<bool> setDefaultFloodScopeName(String? scopeName) async {
    final service = _ref.read(radioServiceProvider);
    if (service == null) return false;
    final ok = await service.setDefaultFloodScope(scopeName);
    if (!ok) {
      // Radio may have applied the write despite timeout/error; re-sync state.
      await refreshDefaultFloodScope().catchError((_) {});
      return false;
    }
    await _setDefaultFloodScopeName(scopeName);
    final trimmed = scopeName?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      final merged = [..._ref.read(knownRegionsProvider), trimmed];
      await _setKnownRegions(merged);
    }
    return true;
  }

  /// Query connected repeaters for their region lists and merge into known regions.
  /// Returns the merged known-regions list, or null if no service is connected.
  Future<List<String>?> discoverRegionsFromRepeaters() async {
    final service = _ref.read(radioServiceProvider);
    if (service == null) return null;

    final repeaterContacts =
        _ref
            .read(contactsProvider)
            .where((c) => c.type == advTypeRepeater)
            .toList();
    if (repeaterContacts.isEmpty) {
      return _ref.read(knownRegionsProvider);
    }

    final discovered = <String>{..._ref.read(knownRegionsProvider)};
    for (final repeater in repeaterContacts) {
      try {
        final regions = await service.requestRegions(repeater.publicKey);
        if (regions != null) {
          discovered.addAll(regions);
        }
      } catch (_) {
        // Continue with other repeaters.
      }
    }

    final merged = _normalizeRegions(discovered);
    await _setKnownRegions(merged);
    return merged;
  }

  Future<bool> connectBle(String deviceId, String deviceName) async {
    _manualDisconnect = false;
    // Clear stale snapshot and sync flag so the contacts screen falls back
    // to the cached list while the new radio's sync is in progress.
    _ref.read(radioContactsSnapshotProvider.notifier).state = {};
    _ref.read(radioChannelsSnapshotProvider.notifier).state = {};
    _ref.read(contactsSyncedProvider.notifier).state = false;
    state = TransportState.connecting;
    _setStep(0, 'A ligar via Bluetooth...');
    try {
      final transport = BleTransport.fromDeviceId(deviceId);
      final service = RadioService(transport);
      _ref.read(radioServiceProvider.notifier).state = service;
      _setupListeners(service);
      final ok = await service.connect();
      if (ok) {
        // Scope channel data to this radio device.  If we're switching to a
        // different radio, clear stale channel messages and channels from
        // memory so data from the previous radio never bleeds through.
        final prevDeviceId = _ref.read(currentRadioIdProvider);
        if (prevDeviceId != deviceId) {
          _ref.read(messagesProvider.notifier).clearChannelMessages();
          _ref.read(channelsProvider.notifier).clearChannels();
          _ref.read(unreadCountsProvider.notifier).resetChannels();
        }
        _ref.read(currentRadioIdProvider.notifier).state = deviceId;
        // Pre-load cached channels and mute state for this radio before the
        // live fetch so the UI shows something while waiting for responses.
        await _ref
            .read(channelsProvider.notifier)
            .loadFromStorageForRadio(deviceId);
        await _ref.read(mutedChannelsProvider.notifier).loadForRadio(deviceId);
        await _ref.read(blockedSendersProvider.notifier).loadForRadio(deviceId);
        await _ref.read(advertAutoAddProvider.notifier).loadForRadio(deviceId);
        await _ref
            .read(priorityContactsProvider.notifier)
            .loadForRadio(deviceId);
        _ref.read(knownRegionsProvider.notifier).state = await StorageService
            .instance
            .loadKnownRegionsForRadio(deviceId);
        _ref
            .read(defaultFloodScopeNameProvider.notifier)
            .state = await StorageService.instance
            .loadDefaultFloodScopeForRadio(deviceId);

        await _fetchInitialData(service);
        state = TransportState.connected;
        // Start foreground service to prevent Doze mode from killing the connection
        final radioNodeName = _ref.read(selfInfoProvider)?.name;
        final displayName = _safeUiName(
          radioNodeName,
          fallback: _safeUiName(deviceName, fallback: deviceId),
        );
        // Fire-and-forget: starting the Android foreground service is a
        // platform-channel round trip that has nothing to do with the radio
        // data being ready. Awaiting it kept the connect screen up (and the
        // navigation to /channels waiting) after the sync had already finished.
        unawaited(
          NotificationService.instance.startRadioForeground(displayName),
        );
        // Prefer the radio's configured node name; fall back to the BLE
        // advertisement name so the reconnect button always shows something.
        final recentList = await StorageService.instance.upsertRecentDevice(
          id: deviceId,
          type: 'ble',
          name: displayName,
        );
        _ref.read(recentDevicesProvider.notifier).state = recentList;
        _ref.read(lastDeviceProvider.notifier).state = recentList.first;
        _setupAutoReconnect(service, () => connectBle(deviceId, deviceName));
        _startBatteryPolling(service);
        _startKeepalive(
          service,
          interval:
              AppLifecycleObserver.isInForeground
                  ? _keepaliveFgInterval
                  : _keepaliveBgInterval,
        );
        _pushWidget();
        return true;
      }
      // Dispose rather than just dropping the reference: a half-open BLE
      // transport keeps its Android GATT client allocated, and the reconnect
      // loop retries forever. Leaked clients hit the per-process cap and then
      // every subsequent connect fails with status 133.
      await _disposeFailedService();
      state = TransportState.error;
      _setStep(0, '');
      return false;
    } catch (e) {
      await _disposeFailedService();
      state = TransportState.error;
      _setStep(0, '');
      return false;
    }
  }

  /// Tear down the in-flight [RadioService] after a failed connect attempt and
  /// clear the provider. Safe to call when there is nothing to dispose.
  Future<void> _disposeFailedService() async {
    final svc = _ref.read(radioServiceProvider);
    _ref.read(radioServiceProvider.notifier).state = null;
    if (svc == null) return;
    try {
      await svc.dispose();
    } catch (_) {
      // Already torn down / transport never opened — nothing to salvage.
    }
  }

  Future<bool> connectSerial(
    String deviceId,
    String deviceName, {
    ConnectionMode mode = ConnectionMode.companion,
  }) async {
    _manualDisconnect = false;
    // Clear stale snapshot and sync flag so the contacts screen falls back
    // to the cached list while the new radio's sync is in progress.
    _ref.read(radioContactsSnapshotProvider.notifier).state = {};
    _ref.read(radioChannelsSnapshotProvider.notifier).state = {};
    _ref.read(contactsSyncedProvider.notifier).state = false;
    state = TransportState.connecting;
    _setStep(0, 'A ligar via USB série...');
    try {
      final baseTransport = await SerialTransport.fromDeviceId(deviceId);
      if (baseTransport == null) {
        state = TransportState.error;
        _setStep(0, '');
        return false;
      }
      final RadioTransport transport =
          mode == ConnectionMode.kiss
              ? KissTransport(baseTransport)
              : baseTransport;
      final service = RadioService(transport);
      _ref.read(radioServiceProvider.notifier).state = service;
      _setupListeners(service);
      final ok = await service.connect();
      if (ok) {
        // Scope channel data to this radio device.
        final prevDeviceId = _ref.read(currentRadioIdProvider);
        if (prevDeviceId != deviceId) {
          _ref.read(messagesProvider.notifier).clearChannelMessages();
          _ref.read(channelsProvider.notifier).clearChannels();
          _ref.read(unreadCountsProvider.notifier).resetChannels();
        }
        _ref.read(currentRadioIdProvider.notifier).state = deviceId;
        await _ref
            .read(channelsProvider.notifier)
            .loadFromStorageForRadio(deviceId);
        await _ref.read(mutedChannelsProvider.notifier).loadForRadio(deviceId);
        await _ref.read(blockedSendersProvider.notifier).loadForRadio(deviceId);
        await _ref.read(advertAutoAddProvider.notifier).loadForRadio(deviceId);
        await _ref
            .read(priorityContactsProvider.notifier)
            .loadForRadio(deviceId);
        _ref.read(knownRegionsProvider.notifier).state = await StorageService
            .instance
            .loadKnownRegionsForRadio(deviceId);
        _ref
            .read(defaultFloodScopeNameProvider.notifier)
            .state = await StorageService.instance
            .loadDefaultFloodScopeForRadio(deviceId);

        await _fetchInitialData(service);
        state = TransportState.connected;
        // Start foreground service to prevent Doze mode from killing the connection
        final radioNodeName = _ref.read(selfInfoProvider)?.name;
        final displayName = _safeUiName(
          radioNodeName,
          fallback: _safeUiName(deviceName, fallback: deviceId),
        );
        // Fire-and-forget: starting the Android foreground service is a
        // platform-channel round trip that has nothing to do with the radio
        // data being ready. Awaiting it kept the connect screen up (and the
        // navigation to /channels waiting) after the sync had already finished.
        unawaited(
          NotificationService.instance.startRadioForeground(displayName),
        );
        final typeStr =
            mode == ConnectionMode.kiss ? 'serialKiss' : 'serialCompanion';
        final recentList = await StorageService.instance.upsertRecentDevice(
          id: deviceId,
          type: typeStr,
          name: displayName,
        );
        _ref.read(recentDevicesProvider.notifier).state = recentList;
        _ref.read(lastDeviceProvider.notifier).state = recentList.first;
        _startBatteryPolling(service);
        _startKeepalive(
          service,
          interval:
              AppLifecycleObserver.isInForeground
                  ? _keepaliveFgInterval
                  : _keepaliveBgInterval,
        );
        // Wire the connection-lost signal so that an unexpected USB disconnect
        // (e.g. cable pulled, OTG power loss, OS driver reset) triggers the
        // same exponential back-off retry loop used by BLE connections.
        // The closure captures [deviceId], [deviceName], and [mode] so that
        // every retry attempt reuses the exact same transport configuration
        // that produced the original successful connection.
        _setupAutoReconnect(
          service,
          () => connectSerial(deviceId, deviceName, mode: mode),
        );
        _pushWidget();
        return true;
      }
      _ref.read(radioServiceProvider.notifier).state = null;
      state = TransportState.error;
      _setStep(0, '');
      return false;
    } catch (e) {
      state = TransportState.error;
      _setStep(0, '');
      return false;
    }
  }

  /// Connect to a radio over USB using the browser's Web Serial API.
  ///
  /// [deviceId] must be a key previously registered by [SerialTransport.listDevices]
  /// (format: `"webserial:<n>"`). The browser port object is looked up from the
  /// static registry inside the web transport — no new browser picker is shown.
  ///
  /// [mode] controls framing:
  ///   - [ConnectionMode.companion] — raw MeshCore Companion Radio Protocol v3
  ///   - [ConnectionMode.kiss]      — Companion frames wrapped in KISS TNC framing
  ///
  /// Auto-reconnect is enabled: when the cable is pulled the same backoff loop
  /// used by BLE and native serial will retry until the port opens again or the
  /// user calls [disconnect]. Retries are fast because [SerialTransport.connect]
  /// fails immediately when the port is gone, so the only cost is the backoff
  /// delay between attempts.
  Future<bool> connectWebSerial(
    String deviceId,
    String deviceName, {
    ConnectionMode mode = ConnectionMode.companion,
  }) async {
    _manualDisconnect = false;
    // Clear stale snapshot and sync flag so the contacts screen falls back
    // to the cached list while the new radio's sync is in progress.
    _ref.read(radioContactsSnapshotProvider.notifier).state = {};
    _ref.read(radioChannelsSnapshotProvider.notifier).state = {};
    _ref.read(contactsSyncedProvider.notifier).state = false;
    state = TransportState.connecting;
    _setStep(0, 'A ligar via USB Web Serial...');
    try {
      // Look up the JS SerialPort object registered when the user selected the
      // port from the browser picker. Returns null if the app was restarted
      // (registry is in-memory only) — in that case the user must re-scan.
      final baseTransport = await SerialTransport.fromDeviceId(deviceId);
      if (baseTransport == null) {
        state = TransportState.error;
        _setStep(0, '');
        return false;
      }

      // Optionally wrap with KISS TNC framing. Companion mode sends raw
      // protocol frames; KISS mode adds FEND/FESC byte-stuffing around them.
      final RadioTransport transport =
          mode == ConnectionMode.kiss
              ? KissTransport(baseTransport)
              : baseTransport;

      final service = RadioService(transport);
      _ref.read(radioServiceProvider.notifier).state = service;
      _setupListeners(service);

      final ok = await service.connect();
      if (ok) {
        // Scope channel data to this radio device. If we are switching radios,
        // clear stale channel messages so data from the previous radio does not
        // bleed into the new session.
        final prevDeviceId = _ref.read(currentRadioIdProvider);
        if (prevDeviceId != deviceId) {
          _ref.read(messagesProvider.notifier).clearChannelMessages();
          _ref.read(channelsProvider.notifier).clearChannels();
          _ref.read(unreadCountsProvider.notifier).resetChannels();
        }
        _ref.read(currentRadioIdProvider.notifier).state = deviceId;

        // Pre-load cached channels and mute state before the live fetch so
        // the UI shows something while waiting for radio responses.
        await _ref
            .read(channelsProvider.notifier)
            .loadFromStorageForRadio(deviceId);
        await _ref.read(mutedChannelsProvider.notifier).loadForRadio(deviceId);
        await _ref.read(blockedSendersProvider.notifier).loadForRadio(deviceId);
        await _ref.read(advertAutoAddProvider.notifier).loadForRadio(deviceId);
        await _ref
            .read(priorityContactsProvider.notifier)
            .loadForRadio(deviceId);
        _ref.read(knownRegionsProvider.notifier).state = await StorageService
            .instance
            .loadKnownRegionsForRadio(deviceId);
        _ref
            .read(defaultFloodScopeNameProvider.notifier)
            .state = await StorageService.instance
            .loadDefaultFloodScopeForRadio(deviceId);

        await _fetchInitialData(service);
        state = TransportState.connected;

        // Start foreground service to prevent Doze mode from killing the connection
        final radioNodeName = _ref.read(selfInfoProvider)?.name;
        final displayName = _safeUiName(
          radioNodeName,
          fallback: _safeUiName(deviceName, fallback: deviceId),
        );
        // Fire-and-forget: starting the Android foreground service is a
        // platform-channel round trip that has nothing to do with the radio
        // data being ready. Awaiting it kept the connect screen up (and the
        // navigation to /channels waiting) after the sync had already finished.
        unawaited(
          NotificationService.instance.startRadioForeground(displayName),
        );

        // Type strings distinguish Web Serial from native serial in the recent
        // devices list so the reconnect button calls the correct entry point.
        final typeStr =
            mode == ConnectionMode.kiss ? 'webSerialKiss' : 'webSerial';

        final recentList = await StorageService.instance.upsertRecentDevice(
          id: deviceId,
          type: typeStr,
          name: displayName,
        );
        _ref.read(recentDevicesProvider.notifier).state = recentList;
        _ref.read(lastDeviceProvider.notifier).state = recentList.first;

        _startBatteryPolling(service);
        _startKeepalive(
          service,
          interval:
              AppLifecycleObserver.isInForeground
                  ? _keepaliveFgInterval
                  : _keepaliveBgInterval,
        );

        // Wire the connection-lost signal so that an unexpected USB disconnect
        // (cable pulled, browser killing the port) triggers the same exponential
        // back-off retry loop used by BLE and native serial connections.
        // The closure captures [deviceId], [deviceName], and [mode] so every
        // retry attempt reuses the exact configuration that succeeded originally.
        _setupAutoReconnect(
          service,
          () => connectWebSerial(deviceId, deviceName, mode: mode),
        );

        _pushWidget();
        return true;
      }

      // connect() returned false — transport failed to open the port.
      _ref.read(radioServiceProvider.notifier).state = null;
      state = TransportState.error;
      _setStep(0, '');
      return false;
    } catch (e) {
      // An exception thrown after transport.connect() succeeded (e.g. during
      // _fetchInitialData) means the Web Serial port is open but unused.
      // Dispose the service so the port is closed and can be reopened on the
      // next attempt — without this the next open() call would fail with
      // "InvalidStateError: Cannot call 'open' on a port that is already open."
      final svc = _ref.read(radioServiceProvider);
      if (svc != null) {
        unawaited(svc.dispose());
        _ref.read(radioServiceProvider.notifier).state = null;
      }
      state = TransportState.error;
      _setStep(0, '');
      return false;
    }
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    _reconnectCancelled = true;
    // Stop the foreground service immediately
    await NotificationService.instance.stopRadioForeground();
    _batteryPollTimer?.cancel();
    _batteryPollTimer = null;
    _keepaliveTimer?.cancel();
    _keepaliveTimer = null;
    _contactsRefreshDebounce?.cancel();
    _contactsRefreshDebounce = null;
    await _connectionLostSub?.cancel();
    _connectionLostSub = null;
    await _responseSub?.cancel();
    _responseSub = null;
    _ref.read(packetHeardProvider.notifier).reset();
    final service = _ref.read(radioServiceProvider);
    if (service != null) {
      await service.dispose();
      _ref.read(radioServiceProvider.notifier).state = null;
    }
    _ref.read(unreadCountsProvider.notifier).reset();
    // Clear snapshot and sync flag so the contacts screen no longer filters
    // by the disconnected radio's keys on the next connection.
    _ref.read(radioContactsSnapshotProvider.notifier).state = {};
    _ref.read(radioChannelsSnapshotProvider.notifier).state = {};
    _ref.read(contactsSyncedProvider.notifier).state = false;
    _ref.read(traceHistoryProvider.notifier).clear();
    _ref.read(traceRequestContextProvider.notifier).state = {};
    _ref.read(knownRegionsProvider.notifier).state = const [];
    _ref.read(defaultFloodScopeNameProvider.notifier).state = null;
    // Clear the current radio ID so channel storage is not accidentally
    // written to the disconnected radio's scope.
    _ref.read(currentRadioIdProvider.notifier).state = null;
    _setStep(0, '');
    state = TransportState.disconnected;
    _pushWidget();
  }

  /// Push current radio state to the Android home screen widget.
  void _pushWidget() {
    final selfInfo = _ref.read(selfInfoProvider);
    final batteryMv = _ref.read(batteryProvider);
    final contacts = _ref.read(contactsProvider);
    final channels = _ref.read(channelsProvider);

    final batteryPct = batteryPercentFromMv(batteryMv);

    WidgetService.update(
      radioName: _safeUiName(selfInfo?.name, fallback: '—'),
      connected: state == TransportState.connected,
      batteryPct: batteryPct,
      contactCount: contacts.length,
      channelCount: channels.where((c) => !c.isEmpty).length,
    );
  }

  /// Poll battery every 5 min while connected.
  /// Also silently re-requests any channel slots that are still empty —
  /// a zero-cost safety net for slots that were missed at startup.
  void _startBatteryPolling(RadioService service) {
    _batteryPollTimer?.cancel();
    _batteryPollTimer = Timer.periodic(const Duration(seconds: 300), (_) {
      if (state != TransportState.connected) return;
      service.requestBattAndStorage().catchError((_) {});
      unawaited(service.requestStats(statsTypeCore).catchError((_) {}));
      unawaited(service.requestStats(statsTypeRadio).catchError((_) {}));
      unawaited(service.requestStats(statsTypePackets).catchError((_) {}));

      // Re-request any channel slots that were never populated.
      final maxCh = service.deviceInfo?.maxChannels ?? 8;
      final currentChannels = _ref.read(channelsProvider);
      final receivedIndices = currentChannels.map((c) => c.index).toSet();
      for (var i = 0; i < maxCh; i++) {
        if (!receivedIndices.contains(i)) {
          service.requestChannel(i).catchError((_) {});
        }
      }
    });
  }

  /// Send a lightweight ping every 15 s to keep the BLE link alive.
  ///
  /// Android (and some iOS) BLE stacks drop idle connections after ~20–30 s of
  /// no ATT traffic. A periodic requestBattAndStorage() is cheap (1-byte write)
  /// and its response is already handled by the normal response stream, so it
  /// produces no extra UI rebuilds. Errors are silently swallowed — if the
  /// radio is gone the connectionState listener will fire connectionLost.
  void _startKeepalive(
    RadioService service, {
    Duration interval = _keepaliveFgInterval,
  }) {
    _keepaliveTimer?.cancel();
    _keepaliveTimer = Timer.periodic(interval, (_) {
      if (state != TransportState.connected) return;
      service.requestBattAndStorage().catchError((_) {});
    });
  }

  void _handleLifecycleState(AppLifecycleState lifecycle) {
    final service = _ref.read(radioServiceProvider);

    final isBackground =
        lifecycle == AppLifecycleState.inactive ||
        lifecycle == AppLifecycleState.hidden ||
        lifecycle == AppLifecycleState.paused;

    if (isBackground) {
      if (service != null && state == TransportState.connected) {
        _startKeepalive(service, interval: _keepaliveBgInterval);
      }
      return;
    }

    if (lifecycle == AppLifecycleState.resumed) {
      if (service != null && state == TransportState.connected) {
        _startKeepalive(service, interval: _keepaliveFgInterval);
        service.requestBattAndStorage().catchError((_) {});
        // Pull an updated contact snapshot after resume so contacts heard
        // while backgrounded appear without app restart.
        _scheduleContactsRefresh(
          service,
          delay: const Duration(milliseconds: 800),
        );
        return;
      }
      if (!_manualDisconnect) {
        unawaited(_recoverOnResume());
      }
    }
  }

  Future<void> _recoverOnResume() async {
    if (state == TransportState.connected ||
        state == TransportState.connecting) {
      return;
    }
    if (!_ref.read(autoReconnectProvider)) return;

    final reconnector = _lastReconnector;
    if (reconnector == null) return;

    _setStep(0, 'App retomada. A verificar ligação...');
    state = TransportState.connecting;
    final ok = await reconnector();
    if (!ok && state != TransportState.connected) {
      state = TransportState.error;
      _setStep(0, 'Reconexão ao retomar falhou.');
      _pushWidget();
    }
  }

  /// Subscribe to unexpected connection loss and attempt auto-reconnect with
  /// exponential back-off (2 s → 4 s → 8 s → 16 s → 30 s, then 30 s forever)
  /// until the connection is restored or the user calls [disconnect].
  ///
  /// When the [autoReconnectProvider] setting is off the connection simply
  /// transitions to [TransportState.disconnected] with no retry attempt.
  void _setupAutoReconnect(
    RadioService service,
    Future<bool> Function() reconnector,
  ) {
    _lastReconnector = reconnector;
    _connectionLostSub?.cancel();
    _connectionLostSub = service.connectionLost.listen((_) async {
      if (state != TransportState.connected) return;

      _batteryPollTimer?.cancel();
      _batteryPollTimer = null;
      _keepaliveTimer?.cancel();
      _keepaliveTimer = null;
      // Release the dead transport's resources. Without this the underlying
      // GATT client stays open on Android and every retry below leaks another
      // one, until the per-process client limit is hit and *all* connects fail
      // with status 133 until the app is force-stopped.
      final deadService = _ref.read(radioServiceProvider);
      if (deadService != null) {
        unawaited(deadService.dispose());
      }
      _ref.read(radioServiceProvider.notifier).state = null;
      _reconnectCancelled = false;

      // If the user has disabled auto-reconnect, just go to disconnected.
      if (!_ref.read(autoReconnectProvider)) {
        await NotificationService.instance.stopRadioForeground();
        state = TransportState.disconnected;
        _setStep(0, '');
        _pushWidget();
        return;
      }

      // Keep the Android foreground service RUNNING for the whole retry loop
      // and only re-label its notification. Stopping it here (as this code used
      // to) demotes the process to a cached one at exactly the moment the
      // Future.delayed backoff below needs to keep firing, so Doze throttles
      // the retries and the link never comes back while the app is minimised.
      unawaited(
        NotificationService.instance.setRadioForegroundReconnecting(attempt: 1),
      );

      const backoffSeconds = [2, 4, 8, 16, 30];
      var attempt = 0;

      while (!_reconnectCancelled) {
        final delaySec =
            attempt < backoffSeconds.length
                ? backoffSeconds[attempt]
                : backoffSeconds.last;
        _setStep(
          0,
          'Ligação perdida. A reconectar em ${delaySec}s... (tentativa ${attempt + 1})',
        );
        state = TransportState.connecting;
        _pushWidget();

        await Future.delayed(Duration(seconds: delaySec));
        if (_reconnectCancelled) break;

        // User may have toggled the setting off while we were waiting.
        if (!_ref.read(autoReconnectProvider)) break;

        attempt++;
        _setStep(0, 'A reconectar... (tentativa $attempt)');
        unawaited(
          NotificationService.instance.setRadioForegroundReconnecting(
            attempt: attempt,
          ),
        );

        final ok = await reconnector();
        // reconnector sets state = connected and installs a fresh listener,
        // and its startRadioForeground() call clears the reconnecting label.
        if (ok) return;
        if (_reconnectCancelled) break;
      }

      // Reconnect loop ended without success. `_reconnectCancelled` means
      // disconnect() ran, and that already stopped the foreground service.
      if (!_reconnectCancelled) {
        await NotificationService.instance.stopRadioForeground();
        state = TransportState.error;
        _setStep(0, 'Reconexão falhou.');
        _pushWidget();
      }
    });
  }

  @override
  void dispose() {
    _lifecycleSub?.cancel();
    _keepaliveTimer?.cancel();
    _batteryPollTimer?.cancel();
    _contactsRefreshDebounce?.cancel();
    _connectionLostSub?.cancel();
    _responseSub?.cancel();
    super.dispose();
  }

  void _setupListeners(RadioService service) {
    service.scopeResolver = (channelIndex) {
      final pk = _ref.read(selfInfoProvider)?.publicKey;
      if (pk == null) return null;
      final fw = _ref.read(deviceInfoProvider)?.firmwareVersion ?? 0;
      if (fw < 8) return null;
      final secret =
          service.channels
              .where((c) => c.index == channelIndex)
              .firstOrNull
              ?.secret ??
          _ref
              .read(channelsProvider)
              .where((c) => c.index == channelIndex)
              .firstOrNull
              ?.secret;
      return _ref
          .read(regionProvider.notifier)
          .keyFor(
            radioId(pk),
            channelIndex,
            firmwareVersion: fw,
            secret: secret,
          );
    };
    _responseSub?.cancel();
    _responseSub = service.responses.listen((response) {
      switch (response) {
        case ContactResponse():
          // Do NOT refresh here — service.contacts is still partial (the radio
          // sends contacts one-by-one after clearing its list on ContactsStart).
          // Refreshing on each individual response would drop all locally-cached
          // contacts and make the provider count drop to 1, 2, 3... during sync,
          // breaking the connect-screen "+N new" badge.  Wait for EndContacts.
          break;
        case EndContactsResponse():
          // Full list has arrived — replace provider state with final radio list.
          _ref.read(contactsProvider.notifier).refresh(service.contacts);
          // Always update the snapshot: it is the authoritative set of keys
          // stored on the radio, used by the contacts screen to filter out
          // advert-only (not-on-radio) entries.  The discover screen no longer
          // uses this snapshot, so updating it on every sync is safe.
          _ref.read(radioContactsSnapshotProvider.notifier).state =
              service.contacts.map((c) => _keyHex(c.publicKey)).toSet();
          // Mark that a full sync has completed for this connection — the
          // contacts screen uses this (not snapshot size) to know it should
          // show only radio contacts, even when the radio has zero contacts.
          _ref.read(contactsSyncedProvider.notifier).state = true;
          _pushWidget();
        case ContactDeletedPush():
          // Radio confirmed deletion — request a fresh contact list so
          // service.contacts is rebuilt without the deleted entry before
          // refreshing contactsProvider.
          unawaited(service.requestContacts().catchError((_) {}));
        case ChannelInfoResponse():
          _ref
              .read(radioChannelsSnapshotProvider.notifier)
              .update(
                (state) => {
                  ...state,
                  ...service.channels
                      .where((c) => !c.isEmpty)
                      .map((c) => c.index),
                },
              );
          _ref.read(channelsProvider.notifier).refresh(service.channels);
          _pushWidget();
        case PrivateMessageResponse(:final message):
          _ref.read(messagesProvider.notifier).addMessage(message);
          if (!message.isOutgoing && !message.isCliResponse) {
            _ref.read(networkStatsProvider.notifier).incrementRx();
          }
          // Update last-heard timestamp on the matching contact for any
          // incoming private message (chat or CLI response).
          if (!message.isOutgoing && message.senderKey != null) {
            _ref
                .read(contactsProvider.notifier)
                .touchLastHeard(message.senderKey!);
          }
          // Unread badge + notification only for real chat messages.
          if (!message.isOutgoing && !message.isCliResponse) {
            final senderHex6 =
                message.senderKey != null ? _hex6(message.senderKey!) : null;
            // Snapshot the unread state *before* incrementing, so MeshRing
            // can tell whether this is the first unread message from this
            // contact (see the ring-decision logic below).
            final hadUnreadBefore =
                senderHex6 != null &&
                _ref.read(unreadCountsProvider).forContact(senderHex6) > 0;
            if (senderHex6 != null) {
              _ref
                  .read(unreadCountsProvider.notifier)
                  .incrementContact(senderHex6);
            }
            // O(1) lookup via the internal index instead of O(n) list scan.
            final contact =
                senderHex6 != null
                    ? _ref
                        .read(contactsProvider.notifier)
                        .lookupByHex6(senderHex6)
                    : null;
            final senderName = contact?.name ?? senderHex6 ?? 'Desconhecido';

            // MeshRing (issue #58): for contacts marked "priority", escalate
            // to a louder/longer alert instead of the normal notification,
            // when: this is the first unread message from them, the cooldown
            // (minIntervalMinutes) since the last ring has elapsed, or the
            // sender explicitly sent the "call" magic string (still subject
            // to the same cooldown, to prevent abuse).
            var meshRingHandled = false;
            if (senderHex6 != null && !AppLifecycleObserver.isInForeground) {
              final meshRingSettings = _ref.read(meshRingSettingsProvider);
              final isPriority = _ref
                  .read(priorityContactsProvider)
                  .contains(senderHex6);
              if (meshRingSettings.enabled && isPriority) {
                final lastRung = _ref
                    .read(meshRingCooldownProvider.notifier)
                    .lastRingEpochFor(senderHex6);
                final shouldRing = meshRingShouldRing(
                  isCallMessage: message.text.trim() == kMeshRingCallMagic,
                  hadUnreadBefore: hadUnreadBefore,
                  lastRingEpoch: lastRung,
                  nowEpoch: DateTime.now().millisecondsSinceEpoch ~/ 1000,
                  minIntervalMinutes: meshRingSettings.minIntervalMinutes,
                );
                if (shouldRing) {
                  NotificationService.instance.showMeshRingAlert(
                    senderName: senderName,
                    text: message.text,
                    senderKeyHex: senderHex6,
                    isAppInForeground: AppLifecycleObserver.isInForeground,
                  );
                  _ref
                      .read(meshRingCooldownProvider.notifier)
                      .markRung(senderHex6);
                  meshRingHandled = true;
                }
              }
            }
            if (!meshRingHandled) {
              NotificationService.instance.showPrivateMessage(
                senderName: senderName,
                text: message.text,
                senderKeyHex: senderHex6,
                isAppInForeground: AppLifecycleObserver.isInForeground,
              );
            }
          }
        case ChannelMessageResponse(:final message):
          // Channel messages arrive via CMD_SYNC_NEXT_MESSAGE.
          // Heard-by-repeater counting is driven by PUSH_CODE_LOG_RX_DATA
          // (0x88) packet-hash deduplication — not loopback text matching.
          //
          // Skip if this is a loopback echo of our own sent message.
          // The firmware may pass the first repeater echo through dedup and
          // queue it.  We already have the outgoing copy from addOutgoing().
          final isLoopback =
              message.channelIndex != null &&
              _ref
                  .read(messagesProvider)
                  .any(
                    (m) =>
                        m.isOutgoing &&
                        m.channelIndex == message.channelIndex &&
                        m.timestamp == message.timestamp,
                  );
          if (isLoopback) break;
          // For incoming channel messages, try to link the packet hash from
          // the most recent unmatched 0x88 GRP_TXT frame for this channel.
          // The 0x88 frame always arrives before the ChannelMessageResponse.
          ChatMessage finalMessage = message;
          if (!message.isOutgoing && message.channelIndex != null) {
            final pending = _ref
                .read(messagesProvider.notifier)
                .consumeIncomingMeta(message.channelIndex!);
            if (pending != null) {
              finalMessage = message.copyWith(
                packetHashHex: pending.hashHex,
                region: pending.region,
              );
            }
          }
          // Discard messages from blocked senders before touching state or
          // unread counts (parity with MeshCoreOne SyncCoordinator gate).
          if (!finalMessage.isOutgoing) {
            final senderName = finalMessage.senderName;
            if (senderName != null && senderName.isNotEmpty) {
              if (_ref.read(blockedSendersProvider).contains(senderName)) {
                break;
              }
            }
          }
          _ref.read(messagesProvider.notifier).addMessage(finalMessage);
          // Auto-log incoming CQ Plano 333 messages on the #plano333 channel
          // as stations heard.
          if (!finalMessage.isOutgoing && finalMessage.channelIndex != null) {
            final channels = _ref.read(channelsProvider);
            final plan333Ch =
                channels
                    .where((c) => c.name.trim().toLowerCase() == '#plano333')
                    .firstOrNull;
            if (plan333Ch != null &&
                finalMessage.channelIndex == plan333Ch.index) {
              final cq = Plan333Service.tryParseCq(
                finalMessage.text,
                pathLen: finalMessage.pathLen,
              );
              if (cq != null) {
                // Skip own CQ (echo from the radio).
                final myStation =
                    _ref.read(plan333ConfigProvider).stationName.trim();
                if (myStation.isEmpty ||
                    cq.stationName.toLowerCase() != myStation.toLowerCase()) {
                  _ref
                      .read(qslLogProvider.notifier)
                      .add(cq, incrementCount: true);
                }
              }
            }
          }
          if (!finalMessage.isOutgoing) {
            _ref.read(networkStatsProvider.notifier).incrementRx();
            final isMuted =
                message.channelIndex != null &&
                _ref
                    .read(mutedChannelsProvider)
                    .contains(message.channelIndex!);
            // Do not increment unread or fire an OS notification when the
            // user is currently viewing this channel (parity with MeshCoreOne
            // activeChannelIndex / activeChannelDeviceID guard).
            final isViewingChannel =
                message.channelIndex != null &&
                _ref.read(activeChannelIndexProvider) == message.channelIndex;
            if (message.channelIndex != null && !isViewingChannel) {
              _ref
                  .read(unreadCountsProvider.notifier)
                  .incrementChannel(message.channelIndex!);
            }
            // Notifications (OS alert + app-icon badge) are suppressed for
            // muted channels; the in-app unread badge is still shown above.
            if (!isMuted && !isViewingChannel) {
              final channels = _ref.read(channelsProvider);
              final idx = message.channelIndex ?? 0;
              final channel = channels.where((c) => c.index == idx).firstOrNull;
              final channelName =
                  (channel != null && channel.name.isNotEmpty)
                      ? channel.name
                      : 'Canal $idx';
              // Channel messages embed sender as "Name: body" when senderName
              // is not set separately.  Parse both parts so the notification
              // shows "Name: body" rather than "Desconhecido: Name: body".
              final String notifSender;
              final String notifBody;
              if (message.senderName != null &&
                  message.senderName!.isNotEmpty) {
                notifSender = message.senderName!;
                notifBody = message.text;
              } else {
                final colonIdx = message.text.indexOf(': ');
                if (colonIdx > 0) {
                  notifSender = message.text.substring(0, colonIdx).trim();
                  notifBody = message.text.substring(colonIdx + 2);
                } else {
                  notifSender = 'Desconhecido';
                  notifBody = message.text;
                }
              }
              final selfName = _ref.read(selfInfoProvider)?.name ?? '';
              final isMentioned =
                  selfName.isNotEmpty &&
                  message.text.toLowerCase().contains(
                    '@[${selfName.toLowerCase()}]',
                  );
              NotificationService.instance.showChannelMessage(
                channelName: channelName,
                senderName: notifSender,
                text: notifBody,
                channelIndex: idx,
                isAppInForeground: AppLifecycleObserver.isInForeground,
                isMentioned: isMentioned,
              );
            }
          }
        case SelfInfoResponse(:final info):
          final safeName = _safeUiName(info.name, fallback: 'Rádio');
          final safeInfo =
              safeName == info.name ? info : info.copyWith(name: safeName);
          _ref.read(selfInfoProvider.notifier).state = safeInfo;
          _ref.read(radioConfigProvider.notifier).state = safeInfo.radioConfig;
          _pushWidget();
          // Keep the reconnect-button name in sync with the radio's node
          // name. This fires both at initial connect and whenever the user
          // renames the radio while connected.
          if (safeInfo.name.isNotEmpty && state == TransportState.connected) {
            final last = _ref.read(lastDeviceProvider);
            if (last != null && last.name != safeInfo.name) {
              final updated = LastDevice(
                id: last.id,
                type: last.type,
                name: safeInfo.name,
              );
              _ref.read(lastDeviceProvider.notifier).state = updated;
              // Also update the name in the recent devices list.
              final recent = _ref.read(recentDevicesProvider);
              _ref.read(recentDevicesProvider.notifier).state = [
                for (final d in recent) d.id == last.id ? updated : d,
              ];
              unawaited(
                StorageService.instance.upsertRecentDevice(
                  id: last.id,
                  type: last.type,
                  name: safeInfo.name,
                ),
              );
            }
          }
        case BattAndStorageResponse(
          :final batteryMv,
          :final storageUsed,
          :final storageTotal,
        ):
          _ref.read(batteryProvider.notifier).state = batteryMv;
          _ref.read(batteryHistoryProvider.notifier).add(batteryMv);
          if (storageUsed != null || storageTotal != null) {
            _ref.read(storageProvider.notifier).state = (
              storageUsed,
              storageTotal,
            );
          }
          _pushWidget();
        case DeviceInfoResponse(:final info):
          _ref.read(deviceInfoProvider.notifier).state = info;
        case SendConfirmedPush():
          _ref.read(messagesProvider.notifier).confirmLastOutgoing();
        case SentResponse(
          :final routeFlag,
          :final expectedAck,
          :final suggestedTimeoutMs,
        ):
          _ref
              .read(messagesProvider.notifier)
              .markLastOutgoingRoute(
                routeFlag,
                expectedAck: expectedAck,
                suggestedTimeoutMs: suggestedTimeoutMs,
              );
        case ErrorResponse():
          _ref.read(networkStatsProvider.notifier).incrementError();
        case AdvertPush(
          :final publicKey,
          :final type,
          :final name,
          :final isNew,
        ):
          _ref.read(networkStatsProvider.notifier).incrementHeard();
          _ref
              .read(contactsProvider.notifier)
              .upsertFromAdvert(publicKey, type, name);
          if (isNew && name.trim().isNotEmpty) {
            final service = _ref.read(radioServiceProvider);
            if (service != null) {
              // Keep the radio-contacts snapshot in sync after new advert
              // events so the Contacts screen updates without relaunch.
              _scheduleContactsRefresh(service);
            }
          }
          // When pushNewAdvert (isNew=true) the radio may NOT have added the
          // contact to its own table (manual-contact mode). Write it back
          // explicitly — but only if the user's auto-add setting allows this
          // node type AND the advert carries a real name. Nameless adverts
          // are path-update pings; pushing them would create unnamed
          // contacts in the radio's table (shown as bare hex IDs).
          if (isNew && name.trim().isNotEmpty) {
            final autoAdd = _ref.read(advertAutoAddProvider);
            if (type != 0 && autoAdd.allowsType(type)) {
              final service = _ref.read(radioServiceProvider);
              if (service != null) {
                final contact =
                    _ref
                        .read(contactsProvider)
                        .where(
                          (c) => ContactsNotifier._keysEqual(
                            c.publicKey,
                            publicKey,
                          ),
                        )
                        .firstOrNull;
                if (contact != null && contact.name.trim().isNotEmpty) {
                  // After pushing the contact to the radio, refresh contacts
                  // and update the snapshot so the discover screen removes
                  // the now-saved contact from its list.
                  service
                      .addUpdateContact(contact)
                      .then((_) {
                        return service.requestContacts().catchError((_) {});
                      })
                      .catchError((_) {});
                }
              }
            }
          }
        case TelemetryPush(:final pubKeyPrefix, :final data):
          final readings = CayenneLPP.decode(data);
          if (readings.isNotEmpty) {
            final gps = readings.firstWhere(
              (r) =>
                  r.type == CayenneType.gpsLocation &&
                  r.gpsLatitude != null &&
                  r.gpsLongitude != null,
              orElse:
                  () => const CayenneReading(
                    channel: 0,
                    type: CayenneType.unknown,
                    displayValue: '',
                    unit: '',
                    rawValue: 0,
                  ),
            );
            if (gps.gpsLatitude != null && gps.gpsLongitude != null) {
              _ref
                  .read(contactsProvider.notifier)
                  .updateGpsByPrefix(
                    pubKeyPrefix,
                    gps.gpsLatitude!,
                    gps.gpsLongitude!,
                  );
              _ref.read(contactsProvider.notifier).touchLastHeard(pubKeyPrefix);
            }
            _ref.read(telemetryProvider.notifier).add(readings);
          }
        case PathDiscoveryPush(
          :final pubKeyPrefix,
          :final outPath,
          :final outHashSize,
        ):
          if (pubKeyPrefix.length >= 6 && outPath.isNotEmpty) {
            final prefixHex =
                pubKeyPrefix
                    .sublist(0, 6)
                    .map((b) => b.toRadixString(16).padLeft(2, '0'))
                    .join();
            final current = Map<String, PathCacheEntry>.from(
              _ref.read(pathCacheProvider),
            );
            current[prefixHex] = (hops: outPath, hashSize: outHashSize);
            _ref.read(pathCacheProvider.notifier).state = current;
          }
        case TraceDataPush(:final data):
          final contacts = _ref.read(contactsProvider);
          final parsed = parseTraceDataPush(data, contacts);
          TraceResult? result = parsed;
          if (parsed != null) {
            final pending = Map<int, TraceRequestContext>.from(
              _ref.read(traceRequestContextProvider),
            );
            final ctx = pending.remove(parsed.tag);
            if (ctx != null) {
              _ref.read(traceRequestContextProvider.notifier).state = pending;
              result = TraceResult(
                tag: parsed.tag,
                hops: parsed.hops,
                finalSnrDb: parsed.finalSnrDb,
                timestamp: parsed.timestamp,
                targetName: ctx.contactName,
                targetLatitude: ctx.latitude,
                targetLongitude: ctx.longitude,
              );
            }
          }
          if (result != null) {
            _ref.read(traceResultProvider.notifier).state = result;
            _ref.read(traceHistoryProvider.notifier).add(result);
          }
        case StatusResponsePush(:final data):
          final stats = RepeaterStats.fromPushData(data);
          if (stats != null) {
            final current = Map<String, RepeaterStats>.from(
              _ref.read(repeaterStatusProvider),
            );
            current[stats.pubKeyPrefixHex] = stats;
            _ref.read(repeaterStatusProvider.notifier).state = current;
          }
        case LoginSuccessPush():
          _ref.read(loginResultProvider.notifier).state = true;
        case LoginFailPush():
          _ref.read(loginResultProvider.notifier).state = false;
        case PathUpdatedPush():
          // Radio has updated a contact's cached route — re-sync the contact
          // list so the UI shows the new hop count.
          service.requestContacts().catchError((_) {});
        case StatsCoreResponse():
          _ref.read(radioStatsCoreProvider.notifier).state = response;
        case StatsRadioResponse():
          _ref.read(radioStatsRadioProvider.notifier).state = response;
          _ref
              .read(noiseFloorHistoryProvider.notifier)
              .add(response.noiseFloor);
          _ref.read(rssiHistoryProvider.notifier).add(response.lastRssi);
          final nodeName = _ref.read(selfInfoProvider)?.name;
          final fallbackName = _ref.read(lastDeviceProvider)?.name ?? 'Radio';
          final displayName = _safeUiName(nodeName, fallback: fallbackName);
          unawaited(
            NotificationService.instance.updateRadioForeground(
              radioName: displayName,
              noiseFloor: response.noiseFloor,
              lastRssi: response.lastRssi,
              lastSnrDb: response.lastSnrDb,
            ),
          );
        case StatsPacketsResponse():
          _ref.read(radioStatsPacketsProvider.notifier).state = response;
        case AutoAddConfigResponse(:final bitmask, :final maxHops):
          _ref
              .read(advertAutoAddProvider.notifier)
              .loadFromRadio(bitmask, maxHops);
        case DefaultFloodScopeResponse(:final name):
          unawaited(_setDefaultFloodScopeName(name));
          if (name != null && name.trim().isNotEmpty) {
            final merged = [..._ref.read(knownRegionsProvider), name];
            unawaited(_setKnownRegions(merged));
          }
        case LogRxDataPush(:final data):
          _processLogRxData(data);
        default:
          break;
      }
    });
  }

  /// Process a PUSH_CODE_LOG_RX_DATA (0x88) frame.
  ///
  /// Parses the raw RF packet, computes its SHA-256 packet hash, and checks
  /// for duplicate hashes.  Each duplicate = another repeater heard the
  /// packet.  For outgoing channel messages the heard count on the matching
  /// [ChatMessage] is incremented.
  void _processLogRxData(Uint8List data) {
    _ref.read(rxLogProvider.notifier).recordFromLogRxFrame(data);

    final parsed = parseLogRxData(data);
    if (parsed == null || parsed.packet == null) return;

    final pkt = parsed.packet!;
    final hashHex = pkt.packetHashHex;
    final log = Logger(printer: SimplePrinter(printTime: false));
    log.d(
      '0x88: type=0x${pkt.payloadType.toRadixString(16)} '
      'hash=$hashHex chHash=${pkt.channelHashByte} '
      'path=${pkt.pathHashCount}hops snr=${parsed.snr} rssi=${parsed.rssi}',
    );

    // Update the global packet-heard tracker.
    final tracker = _ref.read(packetHeardProvider.notifier);
    final count = tracker.record(
      hashHex,
      snr: parsed.snr,
      rssi: parsed.rssi,
      pathBytes: pkt.pathBytes,
      pathHashCount: pkt.pathHashCount,
      pathHashSize: pkt.pathHashSize,
    );

    // For advert packets, update last-heard on the matching contact.
    // The radio doesn't push 0x80 for already-known contacts, so the 0x88
    // log frame is the only signal we get.
    // Advert payload starts with 32-byte public key — first 6 bytes = prefix.
    if (pkt.payloadType == payloadTypeAdvert && pkt.payload.length >= 6) {
      _ref
          .read(contactsProvider.notifier)
          .touchLastHeard(Uint8List.fromList(pkt.payload.sublist(0, 6)));
    }

    // Only GRP_TXT packets can match outgoing channel messages.
    if (pkt.payloadType != payloadTypeGrpTxt) return;
    // For our outgoing messages the radio never receives its own TX via 0x88,
    // so every 0x88 occurrence with a GRP_TXT hash IS a repeater echo.

    // Determine which channel index this RF packet belongs to by comparing
    // the 1-byte channel hash from the raw payload against our known channels.
    final rxChHash = pkt.channelHashByte;
    if (rxChHash == null) return;

    final channels = _ref.read(channelsProvider);
    int? matchedChannelIdx;
    for (final ch in channels) {
      if (ch.secret != null && !ch.isEmpty) {
        if (computeChannelHash(ch.secret!) == rxChHash) {
          matchedChannelIdx = ch.index;
          break;
        }
      }
    }
    if (matchedChannelIdx == null) {
      log.d(
        '0x88: no channel matched for chHash=0x${rxChHash.toRadixString(16)}',
      );
      return;
    }
    log.i('0x88: GRP_TXT ch=$matchedChannelIdx hash=$hashHex count=$count');

    // Try to match against an outgoing message first.
    // If not matched (i.e. this is an incoming packet from another station),
    // buffer the hash so the ChannelMessageResponse can claim it.
    final matchedOutgoing = _ref
        .read(messagesProvider.notifier)
        .incrementHeardByHash(matchedChannelIdx, hashHex, count);
    if (!matchedOutgoing) {
      final candidates = _ref
          .read(regionProvider.notifier)
          .candidates(
            _ref.read(knownRegionsProvider),
            radioDefault: _ref.read(defaultFloodScopeNameProvider),
          );
      final region = inferRegion(pkt, candidates);
      _ref
          .read(messagesProvider.notifier)
          .queueIncomingHash(matchedChannelIdx, hashHex, region: region);
    }
  }

  /// Wait for a specific response type from the radio after sending a command.
  /// Returns the matching response, or null on timeout.
  Future<CompanionResponse?> _sendAndWait(
    RadioService service,
    Future<void> Function() sendFn,
    bool Function(CompanionResponse) matcher, {
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final completer = Completer<CompanionResponse>();
    late StreamSubscription<CompanionResponse> sub;
    sub = service.responses.listen((response) {
      if (!completer.isCompleted && matcher(response)) {
        completer.complete(response);
        sub.cancel();
      }
    });

    await sendFn();

    try {
      return await completer.future.timeout(timeout);
    } on TimeoutException {
      await sub.cancel();
      return null;
    }
  }

  /// Request all initial data from the radio after connection.
  ///
  /// DeviceInfo is fetched first to discover maxChannels.
  /// Contacts are fetched with response-aware sequencing (EndContactsResponse
  /// marks completion).  Channels are sent one-at-a-time with a 150 ms gap
  /// to avoid overflowing the firmware's BLE send queue.
  ///
  /// MsgWaitingPush triggers syncNextMessage() immediately at all times
  /// so incoming messages are never missed.
  Future<void> _fetchInitialData(RadioService service) async {
    final log = Logger(printer: SimplePrinter(printTime: false));
    await _ref.read(regionProvider.notifier).ensureLoaded();

    // 0. Wait for SelfInfo — the radio sends it automatically after APP_START.
    //    Rather than a fixed 300 ms delay, we watch for the response and
    //    proceed as soon as it arrives (typically 50–100 ms over BLE).
    //    500 ms fallback ensures we still continue even if it never comes.
    _setStep(1, 'A aguardar resposta do rádio...');
    await _sendAndWait(
      service,
      () async {}, // no command needed — just listen
      (r) => r is SelfInfoResponse,
      timeout: const Duration(milliseconds: 500),
    );

    // 1. Device info — we need maxChannels before requesting channels.
    _setStep(2, 'A obter informação do dispositivo...');
    final devResp = await _sendAndWait(
      service,
      () => service.requestDeviceInfo(),
      (r) => r is DeviceInfoResponse || r is ErrorResponse,
    );
    log.d('DeviceInfo: ${devResp?.runtimeType ?? "TIMEOUT"}');

    // 2. Battery + radio stats — fire and forget, let them arrive whenever.
    await service.requestBattAndStorage();
    unawaited(service.requestStats(statsTypeCore).catchError((_) {}));
    unawaited(service.requestStats(statsTypeRadio).catchError((_) {}));
    unawaited(service.requestStats(statsTypePackets).catchError((_) {}));

    // 3. Contacts — wait for the end-of-contacts marker.
    _setStep(3, 'A sincronizar contactos...');
    final contactsResp = await _sendAndWait(
      service,
      () => service.requestContacts(),
      (r) => r is EndContactsResponse,
      timeout: const Duration(seconds: 10),
    );
    log.d('Contacts: ${contactsResp?.runtimeType ?? "TIMEOUT"}');

    // 3a. One-shot migration of any pre-fix app-local favourites to the
    // radio's `flags` byte. Idempotent: clears SharedPreferences on success.
    unawaited(_migrateLegacyFavorites(_ref, service).catchError((_) {}));

    // 4. Channels — send all requests with a short stagger and collect
    //    responses in parallel rather than round-tripping one at a time.
    //    Strategy:
    //      a) Start a listener that collects every ChannelInfoResponse index.
    //      b) Fire all requests 30 ms apart (lets the firmware TX queue drain).
    //      c) Wait up to 2 s for all slots to arrive.
    //      d) Retry any missing slots once (BLE packet loss / radio busy after
    //         contacts sync), waiting 500 ms per missing slot.
    //      e) Final explicit refresh so storage always reflects the authoritative
    //         complete set — not whatever the last intermediate save had.
    _setStep(4, 'A sincronizar canais...');
    final maxChannels = service.deviceInfo?.maxChannels ?? 8;
    final receivedChannels = <int>{};

    Future<void> waitForChannels({
      required Duration timeout,
      required Set<int> alreadyReceived,
    }) async {
      final done = Completer<void>();
      final sub = service.responses.listen((r) {
        if (r is ChannelInfoResponse) {
          alreadyReceived.add(r.channel.index);
          if (alreadyReceived.length >= maxChannels && !done.isCompleted) {
            done.complete();
          }
        }
      });
      try {
        await done.future.timeout(timeout);
      } on TimeoutException {
        // Continue with whatever arrived.
      }
      await sub.cancel();
    }

    // First sweep — request all slots.
    final sweepDone = Completer<void>();
    final sweepSub = service.responses.listen((r) {
      if (r is ChannelInfoResponse) {
        receivedChannels.add(r.channel.index);
        if (receivedChannels.length >= maxChannels && !sweepDone.isCompleted) {
          sweepDone.complete();
        }
      }
    });
    for (var i = 0; i < maxChannels; i++) {
      await service.requestChannel(i);
      if (i < maxChannels - 1) {
        await Future.delayed(const Duration(milliseconds: 30));
      }
    }
    try {
      await sweepDone.future.timeout(const Duration(milliseconds: 2000));
    } on TimeoutException {
      // Fall through to retry.
    }
    await sweepSub.cancel();
    log.d('Channels sweep: ${receivedChannels.length}/$maxChannels received');

    // Retry any slots that were missed (BLE loss, radio busy, etc.).
    final missing =
        List.generate(
          maxChannels,
          (i) => i,
        ).where((i) => !receivedChannels.contains(i)).toList();

    if (missing.isNotEmpty) {
      log.w('Channels: ${missing.length} missing slots, retrying: $missing');
      for (final slot in missing) {
        await service.requestChannel(slot);
        await Future.delayed(const Duration(milliseconds: 50));
      }
      await waitForChannels(
        timeout: Duration(milliseconds: missing.length * 500),
        alreadyReceived: receivedChannels,
      );
      log.d(
        'Channels after retry: ${receivedChannels.length}/$maxChannels received',
      );
    }

    // Persist the final authoritative channel set.  This overwrites any
    // intermediate partial saves that _setupListeners may have written during
    // the sweep, ensuring storage is always consistent.
    _ref.read(channelsProvider.notifier).refresh(service.channels);
    log.d('Channels done: ${receivedChannels.length}/$maxChannels received');

    // 5. Read the radio's auto-add config and seed the UI from the radio's
    //    persisted values (radio is source of truth for these settings).
    unawaited(service.requestAutoAddConfig().catchError((_) {}));

    // 5a. Firmware v11+ exposes a persisted default flood scope.
    // Keep this non-blocking so older firmware still completes connect fast.
    unawaited(refreshDefaultFloodScope().catchError((_) {}));

    // 5b. Region discovery is NOT run automatically on connect.  It sends one
    //     CMD_SEND_ANON_REQ per repeater contact, which puts a burst of packets
    //     on the mesh at every app launch (and repeats forever on firmware that
    //     never answers, since the cached list stays empty).  The user triggers
    //     it on demand from Radio Settings -> Discover regions instead.

    // 6. Drain any messages queued while the app was disconnected.
    //    The spec says to send CMD_SYNC_NEXT_MESSAGE during initialisation.
    //    RadioService._processResponse() continues the chain automatically
    //    (each received message triggers the next sync until the queue is empty).
    await service.syncNextMessage();

    _setStep(5, 'Ligado!');
  }

  // ---------------------------------------------------------------------------
  // Private key backup / restore
  // ---------------------------------------------------------------------------

  /// Request the radio to export its 64-byte private key via the companion
  /// protocol (requires firmware built with ENABLE_PRIVATE_KEY_EXPORT=1).
  ///
  /// Returns the key as a 128-char hex string on success, or null if the radio
  /// timed out, replied with an error, or has the feature disabled.
  Future<String?> exportPrivateKey() async {
    final service = _ref.read(radioServiceProvider);
    if (service == null) return null;
    final resp = await _sendAndWait(
      service,
      () => service.requestPrivateKeyExport(),
      (r) => r is PrivateKeyResponse || r is ErrorResponse,
      timeout: const Duration(seconds: 5),
    );
    if (resp is PrivateKeyResponse) {
      return resp.privateKey
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
    }
    return null;
  }

  /// Send a 64-byte private key to the radio (requires firmware built with
  /// ENABLE_PRIVATE_KEY_IMPORT=1).
  ///
  /// [prvKeyHex] must be exactly 128 hex characters (64 bytes).
  /// Returns true on success (radio replied OK), false otherwise.
  Future<bool> importPrivateKey(String prvKeyHex) async {
    final service = _ref.read(radioServiceProvider);
    if (service == null) return false;
    if (prvKeyHex.length != 128) return false;
    final bytes = Uint8List(64);
    for (var i = 0; i < 64; i++) {
      bytes[i] = int.parse(prvKeyHex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    final resp = await _sendAndWait(
      service,
      () => service.importPrivateKey(bytes),
      (r) => r is OkResponse || r is ErrorResponse,
      timeout: const Duration(seconds: 5),
    );
    if (resp is! OkResponse) return false;

    // The firmware applied the new identity in-memory immediately (no reboot).
    // Re-send APP_START so the radio replies with a fresh SelfInfoResponse
    // carrying the new public key, then re-sync contacts (the firmware called
    // resetContacts() + loadContacts() internally after the key swap).
    final selfResp = await _sendAndWait(
      service,
      () => service.requestSelfInfo(),
      (r) => r is SelfInfoResponse,
      timeout: const Duration(seconds: 5),
    );
    if (selfResp is SelfInfoResponse) {
      _ref.read(selfInfoProvider.notifier).state = selfResp.info;
      _ref.read(radioConfigProvider.notifier).state = selfResp.info.radioConfig;
    }
    // Re-sync contacts because the firmware invalidated its ECDH cache.
    unawaited(service.requestContacts().catchError((_) {}));
    return true;
  }
}

final connectionProvider =
    StateNotifierProvider<ConnectionNotifier, TransportState>((ref) {
      return ConnectionNotifier(ref);
    });
