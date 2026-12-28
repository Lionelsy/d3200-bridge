import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../../../l10n/app_l10n.dart';
import '../../../state/hotword_csv.dart';
import '../../../state/hotword_store.dart';
import '../../../theme/app_tokens.dart';
import '../../widgets/widgets.dart';

/// Custom hotword dictionary manager: inline CRUD, search, bulk paste, byte
/// budget feedback and CSV import/export.
///
/// Import/export pickers are injectable so widget tests never open a native
/// file dialog. Production defaults use `file_selector`.
class HotwordsDialog extends StatefulWidget {
  const HotwordsDialog({
    super.key,
    this.manualContext = '',
    this.pickImportFile,
    this.pickExportFile,
    this.readCsvForImport,
    this.writeCsvForExport,
    this.onChanged,
    this.initialEntries,
    this.persist = true,
  });

  /// Manual context option (persisted profile context) included in the
  /// byte-budget preview.
  final String manualContext;

  /// Test seam: returns the path of the CSV file to import.
  final Future<String?> Function()? pickImportFile;

  /// Test seam: returns the destination path for the exported CSV.
  final Future<String?> Function()? pickExportFile;

  /// Test seam alternative: return CSV content directly.
  final Future<String?> Function()? readCsvForImport;

  /// Test seam alternative: receive exported CSV content directly; true when
  /// written successfully.
  final Future<bool> Function(String csv)? writeCsvForExport;

  final VoidCallback? onChanged;

  /// Test seam: seed entries instead of loading from disk.
  final List<HotwordEntry>? initialEntries;

  /// Production always persists through [HotwordStore.save]; tests may turn
  /// this off when seeding [initialEntries].
  final bool persist;

  @override
  State<HotwordsDialog> createState() => _HotwordsDialogState();
}

class _HotwordsDialogState extends State<HotwordsDialog> {
  final TextEditingController _search = TextEditingController();
  final TextEditingController _term = TextEditingController();
  final TextEditingController _note = TextEditingController();
  final TextEditingController _bulk = TextEditingController();
  final TextEditingController _editTerm = TextEditingController();
  final TextEditingController _editNote = TextEditingController();

  List<HotwordEntry> _entries = <HotwordEntry>[];
  bool _loading = true;
  bool _loadInFlight = false;
  bool _busy = false;
  bool _saving = false;
  bool _corruptFile = false;
  int? _revision;
  String? _editingId;
  String? _addError;
  String? _editError;
  String? _message;

  bool get _controlsDisabled => _busy || _saving || _loading;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialEntries;
    if (initial != null) {
      _entries = List<HotwordEntry>.from(initial);
      _loading = false;
    } else {
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _search.dispose();
    _term.dispose();
    _note.dispose();
    _bulk.dispose();
    _editTerm.dispose();
    _editNote.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loadInFlight) return;
    _loadInFlight = true;
    try {
      if (!_loading) {
        setState(() => _loading = true);
      }
      ({List<HotwordEntry> entries, bool ok, int revision})? result;
      try {
        result = await HotwordStore.loadResult();
      } catch (_) {
        result = null;
      }
      if (!mounted) return;
      setState(() {
        _entries = List<HotwordEntry>.from(
          result?.entries ?? const <HotwordEntry>[],
        );
        _corruptFile = result == null || !result.ok;
        if (result != null) _revision = result.revision;
        _loading = false;
      });
    } finally {
      _loadInFlight = false;
    }
  }

  Future<void> _retryLoad() async {
    if (_controlsDisabled) return;
    await _load();
  }

  /// Reloads after a revisioned write was refused because the dictionary
  /// changed elsewhere. Typed text and any in-progress edit are kept; nothing
  /// is written and onChanged is not called.
  Future<void> _reloadAfterConflict() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _saving = false;
    });
    await _load();
    if (!mounted) return;
    setState(() {
      _message = context.l10n.hotwordsReloadedAfterConflict;
    });
  }

  Future<bool> _confirmOverwriteCorrupt() async {
    final l = context.l10n;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('hotwords-corrupt-confirm-dialog'),
        title: Text(l.hotwordsCorruptConfirmTitle),
        content: Text(l.hotwordsCorruptConfirmBody),
        actions: [
          TextButton(
            key: const ValueKey('hotwords-corrupt-confirm-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l.commonCancel),
          ),
          FilledButton(
            key: const ValueKey('hotwords-corrupt-confirm-ok'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l.hotwordsCorruptConfirmAction),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<void> _resetCorruptFile() async {
    if (_controlsDisabled ||
        !widget.persist ||
        _revision == null ||
        _revision == 0) {
      return;
    }
    final l = context.l10n;
    final expectedRevision = _revision!;
    setState(() {
      _saving = true;
      _message = null;
    });
    int savedRevision;
    try {
      savedRevision = await HotwordStore.save(
        const <HotwordEntry>[],
        allowOverwriteCorrupt: true,
        expectedRevision: expectedRevision,
      );
    } on HotwordStoreConflictException {
      await _reloadAfterConflict();
      return;
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _message = l.hotwordsSaveFailed;
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _entries = const <HotwordEntry>[];
      _corruptFile = false;
      _revision = savedRevision;
      _editingId = null;
      _editError = null;
      _saving = false;
      _message = l.hotwordsCorruptResetDone;
    });
    widget.onChanged?.call();
  }

  Future<bool> _commit(
    List<HotwordEntry> next, {
    String? message,
    bool clearEditing = false,
  }) async {
    if (_loading || _saving) return false;
    final copy = List<HotwordEntry>.unmodifiable(next);
    if (!widget.persist) {
      setState(() {
        _entries = copy;
        _message = message;
        if (clearEditing) {
          _editingId = null;
          _editError = null;
        }
      });
      widget.onChanged?.call();
      return true;
    }
    final expectedRevision = _revision;
    if (expectedRevision == null || expectedRevision == 0) return false;
    var allowOverwriteCorrupt = false;
    if (_corruptFile) {
      final confirmed = await _confirmOverwriteCorrupt();
      if (!confirmed || !mounted) return false;
      allowOverwriteCorrupt = true;
    }
    setState(() {
      _saving = true;
    });
    int savedRevision;
    try {
      savedRevision = await HotwordStore.save(
        copy,
        allowOverwriteCorrupt: allowOverwriteCorrupt,
        expectedRevision: expectedRevision,
      );
    } on HotwordStoreConflictException {
      await _reloadAfterConflict();
      return false;
    } catch (_) {
      if (!mounted) return false;
      setState(() {
        _saving = false;
        _message = context.l10n.hotwordsSaveFailed;
      });
      return false;
    }
    if (!mounted) return false;
    setState(() {
      _entries = copy;
      _corruptFile = false;
      _revision = savedRevision;
      _saving = false;
      _message = message;
      if (clearEditing) {
        _editingId = null;
        _editError = null;
      }
    });
    widget.onChanged?.call();
    return true;
  }

  List<HotwordEntry> get _filtered {
    final query = _search.text.trim().toLowerCase();
    if (query.isEmpty) return _entries;
    return <HotwordEntry>[
      for (final entry in _entries)
        if (entry.term.toLowerCase().contains(query) ||
            entry.note.toLowerCase().contains(query))
          entry,
    ];
  }

  static String _keyOf(String term) => term.trim().toLowerCase();

  Future<void> _add() async {
    if (_controlsDisabled) return;
    final l = context.l10n;
    final term = _term.text.trim();
    if (term.isEmpty) {
      setState(() => _addError = l.hotwordsTermRequired);
      return;
    }
    if (_entries.any((entry) => _keyOf(entry.term) == _keyOf(term))) {
      setState(() => _addError = l.hotwordsDuplicate);
      return;
    }
    final entry = HotwordEntry(
      id: newHotwordId(),
      term: term,
      note: _note.text.trim(),
    );
    setState(() => _addError = null);
    final saved = await _commit(<HotwordEntry>[..._entries, entry]);
    if (!mounted || !saved) return;
    _term.clear();
    _note.clear();
  }

  Future<void> _addBulk() async {
    if (_controlsDisabled) return;
    final l = context.l10n;
    final lines = _bulk.text.split(RegExp(r'\r?\n'));
    final next = List<HotwordEntry>.from(_entries);
    final keys = <String>{for (final entry in next) _keyOf(entry.term)};
    var added = 0;
    for (final line in lines) {
      final term = line.trim();
      if (term.isEmpty) continue;
      if (!keys.add(_keyOf(term))) continue;
      next.add(HotwordEntry(id: newHotwordId(), term: term));
      added++;
    }
    if (added == 0) {
      setState(() {
        _message = lines.every((line) => line.trim().isEmpty)
            ? l.hotwordsBulkEmpty
            : l.hotwordsDuplicate;
      });
      return;
    }
    final saved = await _commit(next, message: l.hotwordsBulkAdded(added));
    if (!mounted || !saved) return;
    _bulk.clear();
  }

  void _startEdit(HotwordEntry entry) {
    if (_controlsDisabled) return;
    setState(() {
      _editingId = entry.id;
      _editTerm.text = entry.term;
      _editNote.text = entry.note;
      _editError = null;
      _message = null;
    });
  }

  void _saveEdit(HotwordEntry entry) {
    if (_controlsDisabled) return;
    final l = context.l10n;
    final term = _editTerm.text.trim();
    if (term.isEmpty) {
      setState(() => _editError = l.hotwordsTermRequired);
      return;
    }
    final duplicate = _entries.any(
      (item) => item.id != entry.id && _keyOf(item.term) == _keyOf(term),
    );
    if (duplicate) {
      setState(() => _editError = l.hotwordsDuplicate);
      return;
    }
    setState(() => _editError = null);
    final next = <HotwordEntry>[
      for (final item in _entries)
        if (item.id == entry.id)
          item.copyWith(term: term, note: _editNote.text.trim())
        else
          item,
    ];
    unawaited(_commit(next, clearEditing: true));
  }

  void _toggle(HotwordEntry entry, bool enabled) {
    if (_controlsDisabled) return;
    final next = <HotwordEntry>[
      for (final item in _entries)
        if (item.id == entry.id) item.copyWith(enabled: enabled) else item,
    ];
    unawaited(_commit(next));
  }

  void _delete(HotwordEntry entry) {
    if (_controlsDisabled) return;
    final next = <HotwordEntry>[
      for (final item in _entries)
        if (item.id != entry.id) item,
    ];
    unawaited(_commit(next, clearEditing: _editingId == entry.id));
  }

  Future<String?> _defaultPickImportFile() async {
    const group = XTypeGroup(label: 'CSV', extensions: <String>['csv']);
    final file = await openFile(acceptedTypeGroups: const <XTypeGroup>[group]);
    return file?.path;
  }

  Future<String?> _defaultPickExportFile() async {
    const group = XTypeGroup(label: 'CSV', extensions: <String>['csv']);
    final location = await getSaveLocation(
      suggestedName: 'hotwords.csv',
      acceptedTypeGroups: const <XTypeGroup>[group],
    );
    return location?.path;
  }

  Future<String?> _defaultPickTemplateFile() async {
    const group = XTypeGroup(label: 'CSV', extensions: <String>['csv']);
    final location = await getSaveLocation(
      suggestedName: 'hotwords-template.csv',
      acceptedTypeGroups: const <XTypeGroup>[group],
    );
    return location?.path;
  }

  Future<void> _importCsv() async {
    if (_controlsDisabled) return;
    final l = context.l10n;
    setState(() => _busy = true);
    try {
      String? csv;
      final reader = widget.readCsvForImport;
      if (reader != null) {
        csv = await reader();
      } else {
        final path = await (widget.pickImportFile ?? _defaultPickImportFile)();
        if (path == null || path.trim().isEmpty) return;
        csv = await File(path).readAsString();
      }
      if (csv == null || !mounted) return;
      final result = HotwordCsv.importCsv(csv, existing: _entries);
      await _commit(
        result.entries,
        message: l.hotwordsImported(
          result.added,
          result.updated,
          result.skipped,
          result.invalid,
        ),
        clearEditing: true,
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _message = l.hotwordsImportFailed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _exportCsv() async {
    if (_controlsDisabled || _corruptFile) return;
    final l = context.l10n;
    setState(() => _busy = true);
    try {
      final csv = HotwordCsv.exportCsv(_entries);
      final writer = widget.writeCsvForExport;
      if (writer != null) {
        final ok = await writer(csv);
        if (!mounted) return;
        setState(
          () => _message = ok ? l.hotwordsExported : l.hotwordsExportFailed,
        );
        return;
      }
      final path = await (widget.pickExportFile ?? _defaultPickExportFile)();
      if (path == null || path.trim().isEmpty) return;
      await File(path).writeAsString(csv, flush: true);
      if (!mounted) return;
      setState(() => _message = l.hotwordsExported);
    } catch (_) {
      if (!mounted) return;
      setState(() => _message = l.hotwordsExportFailed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _exportTemplateCsv() async {
    if (_controlsDisabled) return;
    final l = context.l10n;
    setState(() => _busy = true);
    try {
      final csv = HotwordCsv.sampleTemplate();
      final writer = widget.writeCsvForExport;
      if (writer != null) {
        final ok = await writer(csv);
        if (!mounted) return;
        setState(
          () => _message = ok
              ? l.hotwordsTemplateExported
              : l.hotwordsExportFailed,
        );
        return;
      }
      final path = await (widget.pickExportFile ?? _defaultPickTemplateFile)();
      if (path == null || path.trim().isEmpty) return;
      await File(path).writeAsString(csv, flush: true);
      if (!mounted) return;
      setState(() => _message = l.hotwordsTemplateExported);
    } catch (_) {
      if (!mounted) return;
      setState(() => _message = l.hotwordsExportFailed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _budgetHeader(AppLocalizations l, HotwordContextBudget budget) {
    final warning = budget.droppedCount > 0 || budget.usageFraction > 0.85;
    final barColor = warning
        ? context.appColors.warning
        : context.appColors.accent;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: AppRadius.controlBorder,
          child: LinearProgressIndicator(
            key: const ValueKey('hotwords-budget-bar'),
            value: budget.usageFraction,
            minHeight: 6,
            color: barColor,
            backgroundColor: context.appColors.border,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          l.hotwordsBudgetLabel(budget.usedBytes, budget.maxBytes),
          key: const ValueKey('hotwords-budget-label'),
          style: TextStyle(
            fontSize: 12,
            height: 1.3,
            color: warning
                ? context.appColors.warning
                : context.appColors.textSecondary,
            fontWeight: warning ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
        if (budget.droppedCount > 0) ...[
          const SizedBox(height: AppSpacing.xxs),
          Text(
            l.hotwordsOverLimitNotice(budget.droppedCount),
            key: const ValueKey('hotwords-over-limit-notice'),
            style: TextStyle(
              fontSize: 12,
              height: 1.3,
              color: context.appColors.warning,
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.xs),
        Text(
          l.hotwordsModelNote,
          key: const ValueKey('hotwords-model-note'),
          style: TextStyle(
            color: context.appColors.textMuted,
            fontSize: 11,
            height: 1.3,
          ),
        ),
      ],
    );
  }

  Widget _entryRow(HotwordEntry entry, AppLocalizations l) {
    final editing = _editingId == entry.id;
    return Container(
      key: ValueKey('hotwords-entry-${entry.id}'),
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: context.appColors.border)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: editing
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        key: const ValueKey('hotwords-edit-term'),
                        controller: _editTerm,
                        onChanged: (_) {
                          if (_editError != null) {
                            setState(() => _editError = null);
                          }
                        },
                        onSubmitted: _controlsDisabled
                            ? null
                            : (_) => _saveEdit(entry),
                        decoration: InputDecoration(
                          labelText: l.hotwordsAddTermLabel,
                          errorText: _editError,
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      TextField(
                        key: const ValueKey('hotwords-edit-note'),
                        controller: _editNote,
                        onSubmitted: _controlsDisabled
                            ? null
                            : (_) => _saveEdit(entry),
                        decoration: InputDecoration(
                          labelText: l.hotwordsAddNoteLabel,
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          TextButton(
                            key: const ValueKey('hotwords-edit-cancel'),
                            onPressed: () => setState(() {
                              _editingId = null;
                              _editError = null;
                            }),
                            child: Text(l.commonCancel),
                          ),
                          const SizedBox(width: AppSpacing.xs),
                          FilledButton(
                            key: const ValueKey('hotwords-edit-save'),
                            onPressed: _controlsDisabled
                                ? null
                                : () => _saveEdit(entry),
                            child: Text(l.hotwordsSaveAction),
                          ),
                        ],
                      ),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.term,
                        style: AppType.rowTitle.copyWith(
                          color: context.appColors.textPrimary,
                        ),
                      ),
                      if (entry.note.isNotEmpty)
                        Text(
                          entry.note,
                          style: AppType.secondary.copyWith(
                            color: context.appColors.textSecondary,
                          ),
                        ),
                    ],
                  ),
          ),
          if (!editing) ...[
            AppSwitch(
              key: ValueKey('hotwords-toggle-${entry.id}'),
              value: entry.enabled,
              onChanged: _controlsDisabled
                  ? null
                  : (value) => _toggle(entry, value),
            ),
            IconButton(
              key: ValueKey('hotwords-edit-${entry.id}'),
              tooltip: l.hotwordsEditAction,
              onPressed: _controlsDisabled ? null : () => _startEdit(entry),
              icon: const Icon(Icons.edit_outlined, size: 18),
            ),
            IconButton(
              key: ValueKey('hotwords-delete-${entry.id}'),
              tooltip: l.hotwordsDeleteAction,
              onPressed: _controlsDisabled ? null : () => _delete(entry),
              icon: const Icon(Icons.delete_outline, size: 18),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final budget = composeHotwordContext(
      _entries,
      manualContext: widget.manualContext,
    );
    final filtered = _filtered;
    return AlertDialog(
      key: const ValueKey('hotwords-dialog'),
      constraints: const BoxConstraints(minWidth: 280, maxWidth: 600),
      scrollable: true,
      title: Text(l.hotwordsDialogTitle),
      content: SizedBox(
        width: 560,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_corruptFile) ...[
              Container(
                key: const ValueKey('hotwords-corrupt-banner'),
                padding: const EdgeInsets.all(AppSpacing.sm),
                decoration: BoxDecoration(
                  color: context.appColors.warningFill,
                  borderRadius: AppRadius.controlBorder,
                  border: Border.all(
                    color: context.appColors.warning.withValues(alpha: 0.35),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l.hotwordsCorruptBanner,
                      style: AppType.secondary.copyWith(
                        color: context.appColors.warning,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Wrap(
                      spacing: AppSpacing.sm,
                      runSpacing: AppSpacing.xs,
                      children: [
                        OutlinedButton(
                          key: const ValueKey('hotwords-corrupt-overwrite'),
                          style: const ButtonStyle(
                            minimumSize: WidgetStatePropertyAll(
                              Size(0, AppLayout.controlMd),
                            ),
                          ),
                          onPressed: _controlsDisabled
                              ? null
                              : _resetCorruptFile,
                          child: Text(l.hotwordsCorruptResetAction),
                        ),
                        OutlinedButton(
                          key: const ValueKey('hotwords-retry-load'),
                          style: const ButtonStyle(
                            minimumSize: WidgetStatePropertyAll(
                              Size(0, AppLayout.controlMd),
                            ),
                          ),
                          onPressed: _controlsDisabled ? null : _retryLoad,
                          child: Text(l.hotwordsRetryLoadAction),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: AppSpacing.md),
            ],
            _budgetHeader(l, budget),
            const SizedBox(height: AppSpacing.md),
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xs,
              children: [
                OutlinedButton.icon(
                  key: const ValueKey('hotwords-import-csv'),
                  onPressed: _controlsDisabled ? null : _importCsv,
                  icon: const Icon(Icons.file_upload_outlined, size: 16),
                  label: Text(l.hotwordsImportCsv),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('hotwords-export-csv'),
                  onPressed: _controlsDisabled || _corruptFile
                      ? null
                      : _exportCsv,
                  icon: const Icon(Icons.file_download_outlined, size: 16),
                  label: Text(l.hotwordsExportCsv),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('hotwords-export-template-csv'),
                  onPressed: _controlsDisabled ? null : _exportTemplateCsv,
                  icon: const Icon(Icons.description_outlined, size: 16),
                  label: Text(l.hotwordsExportTemplateCsv),
                ),
              ],
            ),
            if (_message != null) ...[
              const SizedBox(height: AppSpacing.xs),
              Text(
                _message!,
                key: const ValueKey('hotwords-message'),
                style: TextStyle(
                  color: context.appColors.textSecondary,
                  fontSize: 12,
                  height: 1.3,
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.md),
            TextField(
              key: const ValueKey('hotwords-search-field'),
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: l.hotwordsSearchHint,
                prefixIcon: const Icon(Icons.search, size: 18),
                isDense: true,
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  flex: 3,
                  child: TextField(
                    key: const ValueKey('hotwords-add-term'),
                    controller: _term,
                    onChanged: (_) {
                      if (_addError != null) setState(() => _addError = null);
                    },
                    onSubmitted: _controlsDisabled ? null : (_) => _add(),
                    decoration: InputDecoration(
                      labelText: l.hotwordsAddTermLabel,
                      hintText: l.hotwordsAddTermHint,
                      errorText: _addError,
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  flex: 2,
                  child: TextField(
                    key: const ValueKey('hotwords-add-note'),
                    controller: _note,
                    onSubmitted: _controlsDisabled ? null : (_) => _add(),
                    decoration: InputDecoration(
                      labelText: l.hotwordsAddNoteLabel,
                      hintText: l.hotwordsAddNoteHint,
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.xs),
                  child: FilledButton(
                    key: const ValueKey('hotwords-add-button'),
                    onPressed: _controlsDisabled ? null : _add,
                    child: Text(l.hotwordsAddAction),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
            Text(
              l.hotwordsBulkLabel,
              style: AppType.secondary.copyWith(
                color: context.appColors.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('hotwords-bulk-input'),
                    controller: _bulk,
                    minLines: 2,
                    maxLines: 4,
                    decoration: InputDecoration(
                      hintText: l.hotwordsBulkHint,
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.xs),
                  child: OutlinedButton(
                    key: const ValueKey('hotwords-bulk-button'),
                    onPressed: _controlsDisabled ? null : _addBulk,
                    child: Text(l.hotwordsBulkAction),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_corruptFile)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: Text(
                  l.hotwordsLoadFailedState,
                  key: const ValueKey('hotwords-load-failed'),
                  style: AppType.secondary.copyWith(
                    color: context.appColors.textSecondary,
                  ),
                ),
              )
            else if (_entries.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: Text(
                  l.hotwordsEmpty,
                  key: const ValueKey('hotwords-empty'),
                  style: AppType.secondary.copyWith(
                    color: context.appColors.textSecondary,
                  ),
                ),
              )
            else if (filtered.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: Text(
                  l.hotwordsNoResults,
                  key: const ValueKey('hotwords-no-results'),
                  style: AppType.secondary.copyWith(
                    color: context.appColors.textSecondary,
                  ),
                ),
              )
            else
              for (final entry in filtered) _entryRow(entry, l),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('hotwords-dialog-close'),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l.commonClose),
        ),
      ],
    );
  }
}
