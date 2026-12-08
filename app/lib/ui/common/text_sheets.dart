// Two small dialogs the phone pages share: edit one line of text in a sheet,
// and a red-confirm delete. They used to live in the Bot pages' sheet file,
// which went away with the Bot feature.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../theme/theme.dart';

/// Edits one text in a sheet; the new text, or null when closed.
Future<String?> showTextEditSheet(
  BuildContext context, {
  required String title,
  String initial = '',
  String? hint,
  int? maxLength,
  bool multiline = false,
  String? action,
  bool allowEmpty = false,
}) {
  return showAppSheet<String>(
    context,
    dismissal: SheetDismissal.button,
    isScrollControlled: true,
    builder: (sheet) => _TextEditSheet(
      title: title,
      initial: initial,
      hint: hint,
      maxLength: maxLength,
      multiline: multiline,
      action: action ?? context.l10n.commonSave,
      allowEmpty: allowEmpty,
    ),
  );
}

class _TextEditSheet extends StatefulWidget {
  const _TextEditSheet({
    required this.title,
    required this.initial,
    required this.hint,
    required this.maxLength,
    required this.multiline,
    required this.action,
    required this.allowEmpty,
  });

  final String title;
  final String initial;
  final String? hint;
  final int? maxLength;
  final bool multiline;
  final String action;
  final bool allowEmpty;

  @override
  State<_TextEditSheet> createState() => _TextEditSheetState();
}

class _TextEditSheetState extends State<_TextEditSheet> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ok = widget.allowEmpty || _controller.text.trim().isNotEmpty;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(widget.title),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: SheetTitleBar.inset),
              child: TextField(
                controller: _controller,
                autofocus: true,
                maxLength: widget.maxLength,
                minLines: widget.multiline ? 3 : 1,
                maxLines: widget.multiline ? 8 : 1,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(hintText: widget.hint),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 12, SheetTitleBar.inset, 16),
              child: FilledButton(
                onPressed: ok ? () => Navigator.of(context).pop(_controller.text.trim()) : null,
                child: Text(widget.action),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 「删除…？」 with a red confirm; true when confirmed.
Future<bool> confirmDelete(BuildContext context, {required String title, required String body}) async {
  final ok = await showAppDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(context.l10n.commonCancel)),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: DshColors.of(dialog).danger,
            foregroundColor: DshColors.of(dialog).onDanger,
          ),
          onPressed: () => Navigator.pop(dialog, true),
          child: Text(context.l10n.commonDelete),
        ),
      ],
    ),
  );
  return ok ?? false;
}
