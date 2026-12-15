// Mention pills in messages sit on the text's baseline, like the words
// around them, instead of floating above it.
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:protea/src/widgets/html_message.dart';

import 'fake_client.dart';

void main() {
  testWidgets('mention pills align with the surrounding text', (tester) async {
    late final Client client;
    await tester.runAsync(() async => client = await buildFakeClient());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 1200,
            child: HtmlMessage(
              html:
                  'hey <a href="https://matrix.to/#/@alice:example.org">@Alice</a> and @room, see <a href="https://matrix.to/#/#general:example.org">#general:example.org</a> ok',
              client: client,
              mentionsRoom: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final paragraphs = tester
        .renderObjectList<RenderParagraph>(find.byType(RichText))
        .toList();
    RenderParagraph paragraph(bool Function(String) test) =>
        paragraphs.firstWhere((p) => test(p.text.toPlainText()));
    // Baselines may only be read during layout; this reads the cached one.
    double baseline(RenderParagraph p) {
      RenderObject.debugCheckingIntrinsics = true;
      try {
        final distance = p.getDistanceToBaseline(TextBaseline.alphabetic)!;
        return p.localToGlobal(Offset(0, distance)).dy;
      } finally {
        RenderObject.debugCheckingIntrinsics = false;
      }
    }

    final text = baseline(paragraph((t) => t.startsWith('hey')));
    for (final label in ['@Alice', '@room', '#general:example.org']) {
      expect(
        baseline(paragraph((t) => t == label)),
        moreOrLessEquals(text, epsilon: 0.5),
        reason: label,
      );
    }

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => client.dispose(closeDatabase: false));
  });
}
