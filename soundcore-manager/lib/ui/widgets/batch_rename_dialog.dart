import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../state/export_catalog.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';

/// Batch rename dialog for local exports.
///
/// The file name always keeps the `<fileId>_` prefix and the original suffix;
/// only the display label between them changes. A template only fills the
/// per-item inputs — every item is still validated and previewed before the
/// controller writes anything.
class BatchRenameDialog extends StatefulWidget {
  const BatchRenameDialog({super.key, required this.paths});

  /// Local export paths in the order shown when the dialog opened.
  final List<String> paths;

  @override
  State<BatchRenameDialog> createState() => _BatchRenameDialogState();
}

enum _RowStatus { success, unchanged, failed }

class _ItemResult {
  const _ItemResult(this.status, {this.reason, this.newPath});

  final _RowStatus status;
  final String? reason;
  final String? newPath;
}

class _RenameRow {
  _RenameRow({
    required this.path,
    required this.initialLabel,
    required this.suffix,
  }) : text = TextEditingController(text: initialLabel),
       focus = FocusNode(debugLabel: 'batch-rename:$path');

  final String path;
  final String initialLabel;
  final String suffix;
  final TextEditingController text;
  final FocusNode focus;

  String get fileName => path.split('/').last;
}

class _BatchRenameDialogState extends State<BatchRenameDialog> {
  late final List<_RenameRow> _rows;
  final _template = TextEditingController();
  final _templateFocus = FocusNode(debugLabel: 'batch-rename-template');
  final Map<String, _ItemResult> _results = {};
  final Map<String, String> _diskConflicts = {};
  final List<String> _newPaths = [];
  List<BatchRenameFailure> _failed = const [];

  bool _submitting = false;
  bool _attempted = false;
  int _done = 0;
  int _total = 0;
  int _renamedTotal = 0;
  int _unchangedTotal = 0;

  @override
  void initState() {
    super.initState();
    _rows = [
      for (final path in widget.paths)
        _RenameRow(
          path: path,
          initialLabel: ExportCatalog.editableLabelFromPath(path),
          suffix: _suffixOf(path),
        ),
    ];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refreshDiskConflicts();
    });
  }

  @override
  void dispose() {
    _template.dispose();
    _templateFocus.dispose();
    for (final row in _rows) {
      row.text.dispose();
      row.focus.dispose();
    }
    super.dispose();
  }

  static const _suffixes = ['.opus.bin', '.opus', '.wav'];

  static String _suffixOf(String path) {
    final name = path.split('/').last;
    for (final suffix in _suffixes) {
      if (name.endsWith(suffix)) return suffix;
    }
    return '';
  }

  static String _basename(String path) => path.split('/').last;

  static String _dirOf(String path) {
    final index = path.lastIndexOf('/');
    return index < 0 ? '' : path.substring(0, index + 1);
  }

  bool _isFinished(_RenameRow row) {
    final status = _results[row.path]?.status;
    return status == _RowStatus.success || status == _RowStatus.unchanged;
  }

  List<_RenameRow> _activeRows() {
    if (!_attempted) return List<_RenameRow>.of(_rows);
    return [
      for (final row in _rows)
        if (_results[row.path]?.status != _RowStatus.success &&
            _results[row.path]?.status != _RowStatus.unchanged)
          row,
    ];
  }

  String? _validationError(_RenameRow row) {
    final error = ExportCatalog.validateLabel(row.text.text);
    if (error != null) return error;
    try {
      ExportCatalog.renamedFileName(row.path, row.text.text);
    } on ArgumentError catch (error) {
      return '${error.message}';
    }
    return null;
  }

  String? _targetName(_RenameRow row) {
    try {
      return ExportCatalog.renamedFileName(row.path, row.text.text);
    } on ArgumentError {
      return null;
    }
  }

  String? _targetPath(_RenameRow row) {
    final name = _targetName(row);
    return name == null ? null : '${_dirOf(row.path)}$name';
  }

  /// 1-based index of another row sharing the same lowercased target name.
  Map<String, int> _duplicateRefs(List<_RenameRow> active) {
    final groups = <String, List<int>>{};
    for (final row in active) {
      if (_validationError(row) != null) continue;
      final name = _targetName(row);
      if (name == null) continue;
      groups.putIfAbsent(name.toLowerCase(), () => []).add(_rows.indexOf(row));
    }
    final refs = <String, int>{};
    for (final group in groups.values) {
      if (group.length < 2) continue;
      for (final index in group) {
        final other = group.firstWhere((candidate) => candidate != index);
        refs[_rows[index].path] = other + 1;
      }
    }
    return refs;
  }

  String? _errorFor(_RenameRow row, Map<String, int> duplicates) {
    final validation = _validationError(row);
    if (validation != null) return validation;
    final duplicate = duplicates[row.path];
    if (duplicate != null) return '与第 $duplicate 项重名';
    return _diskConflicts[row.path];
  }

  bool get _canSubmit {
    if (_submitting) return false;
    final active = _activeRows();
    if (active.isEmpty) return false;
    final duplicates = _duplicateRefs(active);
    return active.every((row) => _errorFor(row, duplicates) == null);
  }

  TextEditingController? get _focusedEditingController {
    if (_templateFocus.hasFocus) return _template;
    for (final row in _rows) {
      if (row.focus.hasFocus) return row.text;
    }
    return null;
  }

  /// A Return that confirms an IME composition belongs to the IME, not to the
  /// dialog: submitting there would rename with a half-composed label.
  bool get _hasComposingText {
    final controller = _focusedEditingController;
    return controller != null && controller.value.composing.isValid;
  }

  void _onLabelChanged() {
    setState(_recomputeDiskConflicts);
  }

  /// True when [a] and [b] sit in the same directory and their base names
  /// differ only by case. Mirrors the controller's case-only exception; a hard
  /// link to the same inode under another name fails this test.
  bool _isSameNameIgnoringCase(String a, String b) {
    if (p.dirname(a) != p.dirname(b)) return false;
    final nameA = p.basename(a);
    final nameB = p.basename(b);
    return nameA != nameB && nameA.toLowerCase() == nameB.toLowerCase();
  }

  /// Re-runs the exists/inode pre-check for the rows that would be submitted.
  ///
  /// A stat is cheap for the handful of selected rows, and doing it
  /// synchronously keeps the live validation consistent with what the submit
  /// button shows. The controller still performs the authoritative no-replace
  /// check when each item is renamed.
  void _recomputeDiskConflicts() {
    final active = _activeRows();
    final targets = <_RenameRow, String>{};
    for (final row in active) {
      if (_validationError(row) != null) continue;
      final target = _targetPath(row);
      if (target != null && target != row.path) targets[row] = target;
    }
    final conflicts = <String, String>{};
    for (final entry in targets.entries) {
      try {
        if (!File(entry.value).existsSync()) continue;
        // Same inode is only a case-only rename of this very file when the
        // base names differ solely by case. A hard link under another name is
        // the same inode too, but renaming onto it is a no-op; it stays a
        // conflict.
        if (FileSystemEntity.identicalSync(entry.key.path, entry.value) &&
            _isSameNameIgnoringCase(entry.key.path, entry.value)) {
          continue;
        }
        conflicts[entry.key.path] = '同名文件已存在';
      } on FileSystemException {
        conflicts[entry.key.path] = '同名文件已存在';
      }
    }
    _diskConflicts
      ..clear()
      ..addAll(conflicts);
  }

  void _refreshDiskConflicts() {
    if (!mounted) return;
    setState(_recomputeDiskConflicts);
  }

  DateTime _timestampFor(String path) {
    final id = ExportCatalog.fileIdFromPath(path);
    if (id != null) {
      try {
        return DateTime.fromMillisecondsSinceEpoch(id * 1000);
      } catch (_) {
        // Fall through to the file mtime.
      }
    }
    try {
      return File(path).lastModifiedSync();
    } on FileSystemException {
      return DateTime.now();
    }
  }

  static String _two(int value) => value.toString().padLeft(2, '0');

  static String _formatDate(DateTime value) =>
      '${value.year.toString().padLeft(4, '0')}-${_two(value.month)}-${_two(value.day)}';

  static String _formatTime(DateTime value) =>
      '${_two(value.hour)}${_two(value.minute)}';

  static final RegExp _templateToken = RegExp(r'\{(原名称|序号(?::\d+)?|日期|时间)\}');

  String _renderTemplate(String template, _RenameRow row, int sequence) {
    final when = _timestampFor(row.path);
    return template.replaceAllMapped(_templateToken, (match) {
      final token = match.group(1)!;
      if (token == '原名称') return row.text.text;
      if (token == '日期') return _formatDate(when);
      if (token == '时间') return _formatTime(when);
      if (token == '序号') return '$sequence';
      final width = int.tryParse(token.substring('序号:'.length)) ?? 0;
      return '$sequence'.padLeft(width, '0');
    });
  }

  void _applyTemplate() {
    final template = _template.text;
    setState(() {
      for (var index = 0; index < _rows.length; index++) {
        final row = _rows[index];
        if (_isFinished(row)) continue;
        row.text.text = _renderTemplate(template, row, index + 1);
      }
      _recomputeDiskConflicts();
    });
  }

  BatchRenameOutcome _aggregateOutcome() => BatchRenameOutcome(
    renamed: _renamedTotal,
    unchanged: _unchangedTotal,
    failed: List<BatchRenameFailure>.unmodifiable(_failed),
    newPaths: List<String>.unmodifiable(_newPaths),
  );

  void _cancel() {
    if (_submitting) return;
    Navigator.of(context).pop(_attempted ? _aggregateOutcome() : null);
  }

  void _submitFromKeyboard() {
    // §8.4: Return triggers the primary button (rename is non-destructive),
    // including while a single-line label/template field has focus. Only an
    // active IME composition keeps Return for itself.
    if (_hasComposingText) return;
    unawaited(_submit());
  }

  Future<void> _submit() async {
    if (!_canSubmit) return;
    final active = _activeRows();
    final items = [
      for (final row in active) (path: row.path, label: row.text.text.trim()),
    ];
    setState(() {
      _submitting = true;
      _done = 0;
      _total = items.length;
    });

    final controller = context.read<RecorderController>();
    BatchRenameOutcome outcome;
    try {
      outcome = await controller.renameLocalExports(
        items,
        onProgress: (done, total) {
          if (!mounted) return;
          setState(() {
            _done = done;
            _total = total;
          });
        },
      );
    } catch (_) {
      outcome = BatchRenameOutcome(
        renamed: 0,
        unchanged: 0,
        failed: [
          for (final item in items)
            BatchRenameFailure(
              path: item.path,
              label: item.label,
              reason: '无法重命名，请稍后重试',
            ),
        ],
        newPaths: const [],
      );
    }
    if (!mounted) return;

    final failedByPath = {
      for (final failure in outcome.failed) failure.path: failure,
    };
    final results = <String, _ItemResult>{};
    for (final item in items) {
      final failure = failedByPath[item.path];
      if (failure != null) {
        results[item.path] = _ItemResult(
          _RowStatus.failed,
          reason: failure.reason,
        );
        continue;
      }
      final oldName = _basename(item.path);
      try {
        final newName = ExportCatalog.renamedFileName(item.path, item.label);
        results[item.path] = newName == oldName
            ? const _ItemResult(_RowStatus.unchanged)
            : _ItemResult(
                _RowStatus.success,
                newPath: '${_dirOf(item.path)}$newName',
              );
      } on ArgumentError catch (error) {
        results[item.path] = _ItemResult(
          _RowStatus.failed,
          reason: '${error.message}',
        );
      }
    }

    setState(() {
      _attempted = true;
      _submitting = false;
      _renamedTotal += outcome.renamed;
      _unchangedTotal += outcome.unchanged;
      _newPaths.addAll(outcome.newPaths);
      _failed = outcome.failed;
      _results.addAll(results);
      _recomputeDiskConflicts();
    });

    if (outcome.failed.isEmpty) {
      Navigator.of(context).pop(_aggregateOutcome());
    }
  }

  InputDecoration _inputDecoration({String? hint, required bool error}) {
    OutlineInputBorder border(Color color) => OutlineInputBorder(
      borderRadius: AppRadius.controlBorder,
      borderSide: BorderSide(color: color),
    );
    return InputDecoration(
      isDense: true,
      filled: true,
      fillColor: AppColors.bgList,
      hintText: hint,
      hintStyle: const TextStyle(fontSize: 12, color: AppColors.textMuted),
      contentPadding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: 7,
      ),
      border: border(error ? AppColors.danger : AppColors.border),
      enabledBorder: border(error ? AppColors.danger : AppColors.borderInput),
      focusedBorder: border(error ? AppColors.danger : AppColors.accent),
      disabledBorder: border(AppColors.border),
    );
  }

  TextStyle get _buttonTextStyle =>
      AppType.button.copyWith(fontSize: 12, color: AppColors.textPrimary);

  ButtonStyle get _smallButtonStyle => TextButton.styleFrom(
    // Height comes from the global 32 pt control theme.
    padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    textStyle: _buttonTextStyle,
    foregroundColor: AppColors.textSecondary,
  );

  Widget _header() => Row(
    children: [
      Expanded(
        child: Text('重命名 ${_rows.length} 段录音', style: AppType.sectionTitle),
      ),
      IconButton(
        tooltip: '关闭',
        visualDensity: VisualDensity.compact,
        onPressed: _submitting ? null : _cancel,
        icon: const Icon(
          Icons.close_rounded,
          size: 18,
          color: AppColors.textMuted,
        ),
      ),
    ],
  );

  Widget _templateSection() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Row(
        children: [
          // The visible label and the field's accessible name would otherwise
          // be read twice; the semantics wrapper below owns the name.
          const ExcludeSemantics(child: Text('模板', style: AppType.secondary)),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Semantics(
              container: true,
              label: '模板',
              child: TextField(
                key: const ValueKey('batch-rename-template'),
                controller: _template,
                focusNode: _templateFocus,
                style: const TextStyle(
                  fontSize: 13,
                  color: AppColors.textPrimary,
                ),
                decoration: _inputDecoration(
                  hint: '{日期} 会议 {序号:02}',
                  error: false,
                ),
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          TextButton(
            key: const ValueKey('batch-rename-apply-template'),
            onPressed: _submitting ? null : _applyTemplate,
            style: _smallButtonStyle,
            child: const Text('应用到全部'),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.xs),
      const Text('{原名称}  {序号}  {序号:02}  {日期}  {时间}', style: AppType.meta),
    ],
  );

  Widget _rowField(_RenameRow row, String? error) {
    final target = error == null ? _targetName(row) : null;
    final index = _rows.indexOf(row) + 1;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                // The suffix is part of the field's name for a screen reader;
                // the visible suffix text below is excluded so it is not read
                // as a separate node.
                child: Semantics(
                  container: true,
                  label: '第 $index 项，后缀 ${row.suffix}',
                  child: TextField(
                    key: ValueKey('batch-rename-field-${row.path}'),
                    controller: row.text,
                    focusNode: row.focus,
                    readOnly: _isFinished(row) || _submitting,
                    style: const TextStyle(
                      fontSize: 13,
                      color: AppColors.textPrimary,
                    ),
                    decoration: _inputDecoration(error: error != null),
                    onChanged: (_) => _onLabelChanged(),
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: ExcludeSemantics(
                  child: Text(row.suffix, style: AppType.meta),
                ),
              ),
            ],
          ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.only(top: 2, left: 2),
              child: Text(
                error,
                style: const TextStyle(
                  color: AppColors.danger,
                  fontSize: 11,
                  height: 14 / 11,
                ),
              ),
            )
          else if (target != null)
            Padding(
              padding: const EdgeInsets.only(top: 2, left: 2),
              child: Text(
                '→ $target',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppType.meta,
              ),
            ),
        ],
      ),
    );
  }

  Widget _resultRow(_RenameRow row, _ItemResult result) {
    final failed = result.status == _RowStatus.failed;
    final color = switch (result.status) {
      _RowStatus.success => AppColors.success,
      _RowStatus.failed => AppColors.danger,
      _RowStatus.unchanged => AppColors.textMuted,
    };
    final icon = switch (result.status) {
      _RowStatus.success => Icons.check_circle_outline_rounded,
      _RowStatus.failed => Icons.error_outline_rounded,
      _RowStatus.unchanged => Icons.remove_circle_outline_rounded,
    };
    final text = switch (result.status) {
      _RowStatus.success =>
        '${row.initialLabel}：已重命名为 '
            '${_basename(result.newPath ?? row.path)}',
      _RowStatus.failed => '${row.initialLabel}：失败 · ${result.reason}',
      _RowStatus.unchanged => '${row.initialLabel}：未修改',
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xxs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 14, color: color),
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 11,
                height: 14 / 11,
                color: failed ? AppColors.danger : AppColors.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _resultList() => Container(
    key: const ValueKey('batch-rename-result'),
    margin: const EdgeInsets.only(top: AppSpacing.xs),
    padding: const EdgeInsets.all(AppSpacing.sm),
    decoration: BoxDecoration(
      color: AppColors.surfaceAlt,
      borderRadius: AppRadius.controlBorder,
      border: Border.all(color: AppColors.border),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final row in _rows)
          if (_results[row.path] case final result?) _resultRow(row, result),
      ],
    ),
  );

  Widget _progress() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SizedBox(height: AppSpacing.md),
      LinearProgressIndicator(
        value: _total == 0 ? null : _done / _total,
        minHeight: 2,
        color: AppColors.accent,
        backgroundColor: AppColors.surfaceAlt,
      ),
      const SizedBox(height: AppSpacing.xs),
      Text('正在重命名 $_done/$_total…', style: AppType.meta),
    ],
  );

  Widget _actions(bool retry, bool canSubmit) {
    final buttonStyle = FilledButton.styleFrom(
      // Height comes from the global 32 pt control theme.
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      backgroundColor: AppColors.accent,
      foregroundColor: Colors.white,
      disabledBackgroundColor: AppColors.surfaceAlt,
      disabledForegroundColor: AppColors.textMuted,
      textStyle: _buttonTextStyle.copyWith(color: Colors.white),
    );
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        TextButton(
          key: const ValueKey('batch-rename-cancel'),
          onPressed: _submitting ? null : _cancel,
          style: _smallButtonStyle,
          child: const Text('取消'),
        ),
        const SizedBox(width: AppSpacing.sm),
        FilledButton(
          key: ValueKey(retry ? 'batch-rename-retry' : 'batch-rename-submit'),
          autofocus: canSubmit,
          onPressed: canSubmit ? () => unawaited(_submit()) : null,
          style: buttonStyle,
          child: Text(retry ? '重试失败项' : '重命名 ${_rows.length} 个'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final active = _activeRows();
    final duplicates = _duplicateRefs(active);
    final errors = <String, String>{
      for (final row in active) row.path: ?_errorFor(row, duplicates),
    };
    final canSubmit = _canSubmit;
    final retry = _attempted && _failed.isNotEmpty;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.8;

    return PopScope(
      canPop: !_submitting,
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): _cancel,
          const SingleActivator(LogicalKeyboardKey.enter): _submitFromKeyboard,
          const SingleActivator(LogicalKeyboardKey.numpadEnter):
              _submitFromKeyboard,
        },
        child: Focus(
          autofocus: true,
          child: Dialog(
            insetPadding: const EdgeInsets.all(AppSpacing.xl),
            backgroundColor: AppColors.surface,
            surfaceTintColor: Colors.transparent,
            shape: const RoundedRectangleBorder(
              borderRadius: AppRadius.panelBorder,
            ),
            child: ConstrainedBox(
              key: const ValueKey('batch-rename-dialog'),
              constraints: BoxConstraints(maxWidth: 440, maxHeight: maxHeight),
              child: SizedBox(
                width: double.infinity,
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.xl),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _header(),
                      const SizedBox(height: AppSpacing.xs),
                      const Text(
                        '名称只改变显示标签；文件名保留录音 ID 前缀，以维持与设备录音的关联。',
                        style: AppType.secondary,
                      ),
                      const SizedBox(height: AppSpacing.lg),
                      Flexible(
                        child: SingleChildScrollView(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _templateSection(),
                              // Results belong above the per-item fields: after
                              // a partial failure the user must see what
                              // happened without scrolling past N read-only
                              // rows. The rows themselves stay rendered.
                              if (_attempted) _resultList(),
                              const SizedBox(height: AppSpacing.lg),
                              const Text('逐项预览', style: AppType.overline),
                              const SizedBox(height: AppSpacing.xs),
                              for (final row in _rows)
                                _rowField(row, errors[row.path]),
                            ],
                          ),
                        ),
                      ),
                      if (_submitting) _progress(),
                      const SizedBox(height: AppSpacing.lg),
                      _actions(retry, canSubmit),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
