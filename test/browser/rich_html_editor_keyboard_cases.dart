import 'package:festapp_core/email_templates.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/email_templates/email_authoring_provider.dart';
import 'package:fstapp/components/email_templates/email_template_model.dart';
import 'package:fstapp/components/html/rich_html_editor.dart';
import 'package:fstapp/components/html/rich_html_editor_controller.dart';
import 'package:fstapp/widgets/app_text_selection.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:material_ui/material_ui.dart';
import 'package:super_editor/super_editor.dart';

import '../support/fixtures/localization_log_fixture.dart';

void main() {
  for (final field in [EmailTargetField.subject, EmailTargetField.body]) {
    testWidgets(
      'email ${field.name} moves the caret across an inline variable',
      (tester) async {
        final logs = LocalizationLogFixture.install(
          expectedMissingCatalog: true,
        );
        addTearDown(logs.dispose);
        const html = '<p>For {{occasionTitle}} only</p>';
        final controller = RichHtmlEditorController(
          initialHtml: html,
          owner: const HtmlMediaOwner.none(),
          authoring: EmailAuthoringProvider(
            EmailTemplateModel(code: 'TICKET_ORDER_CONFIRMATION'),
            field: field,
          ),
        );
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          MaterialApp(
            builder: DependencyMaterialBridge.wrapBuilder(
              (context, child) => AppTextSelection(child: child!),
            ),
            home: Scaffold(body: RichHtmlEditor(controller: controller)),
          ),
        );
        controller.focusNode.requestFocus();
        await tester.pumpAndSettle();
        expect(controller.focusNode.hasPrimaryFocus, isTrue);
        final node = controller.editor.document.first as TextNode;
        final tokenOffset = node.text.placeholders.keys.single;
        DocumentPosition position(int offset) => DocumentPosition(
          nodeId: node.id,
          nodePosition: TextNodePosition(offset: offset),
        );
        int offsetOf(DocumentPosition position) {
          expect(position.nodeId, node.id);
          return (position.nodePosition as TextNodePosition).offset;
        }

        controller.editor.execute([
          ChangeSelectionRequest(
            DocumentSelection.collapsed(position: position(tokenOffset - 1)),
            SelectionChangeType.placeCaret,
            SelectionReason.userInteraction,
          ),
        ]);
        await tester.pump();
        expect(
          offsetOf(controller.editor.composer.selection!.extent),
          tokenOffset - 1,
        );

        for (final offset in [tokenOffset, tokenOffset + 1, tokenOffset + 2]) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          await tester.pump();
          final selection = controller.editor.composer.selection!;
          expect(selection.isCollapsed, isTrue);
          expect(offsetOf(selection.extent), offset);
        }

        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pump();
        final selection = controller.editor.composer.selection!;
        expect(offsetOf(selection.base), tokenOffset + 2);
        expect(offsetOf(selection.extent), tokenOffset);
        expect(controller.hasUserChanges, isFalse);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );
  }
}
