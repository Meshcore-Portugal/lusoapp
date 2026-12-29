part of '../repeater_screen.dart';

// Repeater regions (flood scopes) management card — fw v1.12+.
// LusoFW note: AutoRegions sets #europe, #pt, district/macro, #pt-433/868.
class _RepeaterRegionsCard extends StatefulWidget {
  const _RepeaterRegionsCard({
    required this.busy,
    required this.runCmd,
  });

  final bool busy;
  final Future<String> Function(String command, String label) runCmd;

  @override
  State<_RepeaterRegionsCard> createState() => _RepeaterRegionsCardState();
}

class _RepeaterRegionsCardState extends State<_RepeaterRegionsCard> {
  final _addCtrl = TextEditingController();
  List<RepeaterRegionEntry> _entries = const [];
  String? _home;
  String? _def;
  bool _loading = false;
  String? _msg;

  @override
  void dispose() {
    _addCtrl.dispose();
    super.dispose();
  }

  bool _isCliFailure(String raw) {
    final s = raw.replaceFirst(RegExp(r'^>\s*'), '').trim();
    return s.isEmpty ||
        s.startsWith('Err') ||
        s.startsWith('(') ||
        s.toLowerCase().contains('(sem resposta');
  }

  Future<void> _load({bool clearMsg = true}) async {
    final l10n = context.l10n;
    setState(() {
      _loading = true;
      if (clearMsg) _msg = null;
    });
    final rawList = await widget.runCmd('region', l10n.regionsLabel);
    if (!mounted) return;
    final parsed = parseRepeaterRegions(rawList);
    final listTrimmed = rawList.trim();
    final listFailed =
        _isCliFailure(rawList) || (listTrimmed.isNotEmpty && parsed.isEmpty);
    final rawHome = await widget.runCmd('region home', l10n.regionsHome);
    if (!mounted) return;
    final rawDef = await widget.runCmd('region default', l10n.regionsDefault);
    if (!mounted) return;
    setState(() {
      _loading = false;
      _entries = parsed;
      _home = _clean(rawHome, 'home is ');
      _def = _clean(rawDef, 'default scope is ');
      if (listFailed && clearMsg && listTrimmed.isNotEmpty) {
        _msg = listTrimmed;
      }
    });
  }

  String? _clean(String raw, String prefix) {
    final s = raw.replaceFirst(RegExp(r'^>\s*'), '').trim();
    if (_isCliFailure(raw)) return null;
    return s.startsWith(prefix) ? s.substring(prefix.length).trim() : s;
  }

  Future<void> _execAndRefresh(String cmd, String label, {bool save = true}) async {
    final res = await widget.runCmd(cmd, label);
    if (!mounted) return;
    var msg = res;
    if (save && !_isCliFailure(res)) {
      final saveRes = await widget.runCmd(
        'region save',
        context.l10n.commonSave,
      );
      if (!mounted) return;
      if (_isCliFailure(saveRes)) msg = saveRes;
    }
    setState(() => _msg = msg);
    await _load(clearMsg: false);
  }

  Future<void> _add() async {
    final l10n = context.l10n;
    final raw = _addCtrl.text;
    if (!isValidRegionName(raw)) {
      setState(() => _msg = l10n.regionsInvalidName);
      return;
    }
    final name = normalizeRegion(raw);
    _addCtrl.clear();
    await _execAndRefresh('region put #$name', l10n.regionsLabel);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final disabled = widget.busy || _loading;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.public, size: 18, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Text(
                  l10n.regionsRepeaterTitle,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const Spacer(),
                IconButton(
                  tooltip: l10n.regionsLoad,
                  icon:
                      _loading
                          ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                          : const Icon(Icons.refresh, size: 20),
                  onPressed: disabled ? null : _load,
                ),
              ],
            ),
            if (_home != null || _def != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  '${l10n.regionsHome}: ${_home ?? '-'} • ${l10n.regionsDefault}: ${_def ?? '-'}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            for (final e in _entries)
              Padding(
                padding: EdgeInsets.only(left: e.depth * 8.0, bottom: 2),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${e.name}${e.isHome ? ' (${l10n.regionsHome.toLowerCase()})' : ''}',
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                    TextButton(
                      onPressed:
                          disabled
                              ? null
                              : () => _execAndRefresh(
                                e.allowFlood
                                    ? 'region denyf ${e.name}'
                                    : 'region allowf ${e.name}',
                                l10n.regionsLabel,
                              ),
                      child: Text(
                        e.allowFlood ? l10n.regionsFloodOn : l10n.regionsFloodOff,
                      ),
                    ),
                    if (e.name != '*') ...[
                      IconButton(
                        tooltip: l10n.regionsSetHome,
                        icon: Icon(
                          e.isHome ? Icons.home : Icons.home_outlined,
                          size: 18,
                        ),
                        onPressed:
                            disabled
                                ? null
                                : () => _execAndRefresh(
                                  'region home ${e.name}',
                                  l10n.regionsSetHome,
                                ),
                      ),
                      IconButton(
                        tooltip: l10n.regionsSetDefault,
                        icon: const Icon(Icons.star_outline, size: 18),
                        onPressed:
                            disabled
                                ? null
                                : () => _execAndRefresh(
                                  'region default ${e.name}',
                                  l10n.regionsSetDefault,
                                  save: false,
                                ),
                      ),
                      IconButton(
                        tooltip: l10n.regionsRemove,
                        icon: const Icon(Icons.delete_outline, size: 18),
                        onPressed:
                            disabled
                                ? null
                                : () => _execAndRefresh(
                                  'region remove ${e.name}',
                                  l10n.regionsRemove,
                                ),
                      ),
                    ],
                  ],
                ),
              ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _addCtrl,
                    decoration: InputDecoration(
                      hintText: l10n.regionsAddHint,
                      isDense: true,
                    ),
                    onSubmitted: (_) => _add(),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.add),
                  onPressed: disabled ? null : _add,
                ),
              ],
            ),
            if (_def != null && _def != '<null>')
              TextButton(
                onPressed:
                    disabled
                        ? null
                        : () => _execAndRefresh(
                          'region default <null>',
                          l10n.regionsClearDefaultScope,
                          save: false,
                        ),
                child: Text(l10n.regionsClearDefaultScope),
              ),
            if (_msg != null)
              Text(
                _msg!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
