// The composer's mention model: mentions are entities with a target and a
// range of the text, kept in step with every edit of the text.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:protea/src/mentions.dart';

const _bob = ComposerMention(
  kind: MentionKind.user,
  id: '@bob:example.org',
  start: 3,
  end: 7,
);

TextEditingValue _at(String text, int caret) => TextEditingValue(
  text: text,
  selection: TextSelection.collapsed(offset: caret),
);

void main() {
  group('applyTextEdit', () {
    // "hi @Bob there", the mention covering "@Bob".
    final before = _at('hi @Bob there', 13);

    test('typing after a mention leaves it alone', () {
      final result = applyTextEdit(before, _at('hi @Bob there!', 14), [_bob]);
      expect(result.mentions, [_bob]);
      expect(result.value.text, 'hi @Bob there!');
    });

    test('typing before a mention shifts it', () {
      final result = applyTextEdit(before, _at('oh hi @Bob there', 3), [_bob]);
      expect(result.mentions.single.start, 6);
      expect(result.mentions.single.end, 10);
    });

    test('an "@" typed right in front of the mention is not inside it', () {
      final result = applyTextEdit(before, _at('hi @@Bob there', 4), [_bob]);
      expect(result.mentions.single.start, 4);
      expect(result.mentions.single.end, 8);
    });

    test('backspace at the end of a mention deletes all of it', () {
      final result = applyTextEdit(
        _at('hi @Bob there', 7),
        _at('hi @Bo there', 6),
        [_bob],
      );
      expect(result.value.text, 'hi  there');
      expect(result.value.selection, const TextSelection.collapsed(offset: 3));
      expect(result.mentions, isEmpty);
    });

    test('a selection reaching into a mention deletes all of it', () {
      final result = applyTextEdit(
        _at('hi @Bob there', 13),
        _at('hi @Bere', 5),
        [_bob],
      );
      expect(result.value.text, 'hi ere');
      expect(result.mentions, isEmpty);
    });

    test('typing inside a mention turns it into plain text', () {
      final result = applyTextEdit(
        _at('hi @Bob there', 5),
        _at('hi @Bxob there', 6),
        [_bob],
      );
      expect(result.value.text, 'hi @Bxob there');
      expect(result.mentions, isEmpty);
    });

    test('markdown markers wrapped around a mention keep it', () {
      final result = applyTextEdit(
        _at('hi @Bob there', 13),
        const TextEditingValue(
          text: 'hi **@Bob** there',
          selection: TextSelection(baseOffset: 5, extentOffset: 9),
        ),
        [_bob],
      );
      expect(result.mentions.single.start, 5);
      expect(result.mentions.single.end, 9);
    });
  });

  group('MentionTextEditingController', () {
    test('inserts a mention with a space and the caret after it', () {
      final controller = MentionTextEditingController()
        ..value = _at('hi @bo', 6);
      controller.insertMention(
        const TextRange(start: 3, end: 6),
        kind: MentionKind.user,
        id: '@bob:example.org',
        label: '@Bob',
      );
      expect(controller.text, 'hi @Bob ');
      expect(controller.selection, const TextSelection.collapsed(offset: 8));
      expect(controller.mentions, [_bob]);
    });

    test('undo brings a deleted mention back', () {
      final controller = MentionTextEditingController()
        ..content = ComposerContent('hi @Bob there', [_bob]);
      controller.value = _at('hi @Bo there', 6);
      expect(controller.text, 'hi  there');
      expect(controller.mentions, isEmpty);
      // Undo restores the previous text.
      controller.value = _at('hi @Bob there', 7);
      expect(controller.mentions, [_bob]);
    });

    test('clear drops the mentions', () {
      final controller = MentionTextEditingController()
        ..content = ComposerContent('hi @Bob there', [_bob]);
      controller.clear();
      expect(controller.mentions, isEmpty);
    });
  });

  group('mentionQueryOf', () {
    test('finds the word being typed after @ or #', () {
      expect(
        mentionQueryOf(_at('hey @al', 7), const []),
        const MentionQuery('@', 'al', TextRange(start: 4, end: 7)),
      );
      expect(mentionQueryOf(_at('see #gen', 8), const [])?.trigger, '#');
      expect(mentionQueryOf(_at('@', 1), const [])?.text, '');
    });

    test('ignores other words, e-mail addresses and mentions', () {
      expect(mentionQueryOf(_at('mail a@b.c', 10), const []), isNull);
      expect(mentionQueryOf(_at('hey @al ', 8), const []), isNull);
      expect(mentionQueryOf(_at('hi @Bob', 7), [_bob]), isNull);
    });
  });

  group('ComposerContent', () {
    test('trim and substring move the mentions along', () {
      final content = ComposerContent('  hi @Bob  ', [_bob.shift(2)]);
      expect(content.trim(), ComposerContent('hi @Bob', [_bob]));
      expect(
        ComposerContent('/me @Bob', [_bob.shift(1)]).substring(4).mentions,
        [_bob.shift(-3)],
      );
    });

    test('drafts round-trip, dropping mentions that no longer fit', () {
      final content = ComposerContent('hi @Bob', [_bob]);
      expect(
        ComposerContent.fromDraft(content.text, content.mentionsToJson()),
        content,
      );
      expect(
        ComposerContent.fromDraft('hi', content.mentionsToJson()).mentions,
        isEmpty,
      );
      expect(ComposerContent.fromDraft('hi', 'not json').text, 'hi');
    });
  });

  group('parseMatrixLink', () {
    test('users', () {
      for (final href in [
        'https://matrix.to/#/@alice:example.org',
        'https://matrix.to/#/%40alice%3Aexample.org',
        'matrix:u/alice:example.org',
      ]) {
        expect(mentionUserId(href), '@alice:example.org', reason: href);
      }
    });

    test('rooms and messages', () {
      final alias = parseMatrixLink('https://matrix.to/#/#general:example.org');
      expect((alias as MatrixRoomLink).roomIdOrAlias, '#general:example.org');
      expect(alias.eventId, isNull);

      final message = parseMatrixLink(
        'https://matrix.to/#/!abc:example.org/\$event?via=example.org&via=b.org',
      );
      expect((message as MatrixRoomLink).roomIdOrAlias, '!abc:example.org');
      expect(message.eventId, '\$event');
      expect(message.via, ['example.org', 'b.org']);

      final uri = parseMatrixLink('matrix:roomid/abc:example.org/e/event');
      expect((uri as MatrixRoomLink).roomIdOrAlias, '!abc:example.org');
      expect(uri.eventId, '\$event');
    });

    test('anything else', () {
      for (final href in [
        null,
        'https://example.org/#/@alice:example.org',
        'https://matrix.to/#/',
        'https://matrix.to/#/alice',
        'mailto:alice@example.org',
      ]) {
        expect(parseMatrixLink(href), isNull, reason: href);
      }
    });

    test('matrixToUrl links parse back', () {
      for (final id in ['@alice:example.org', '#general:example.org']) {
        final link = parseMatrixLink(matrixToUrl(id));
        expect(switch (link) {
          MatrixUserLink(:final userId) => userId,
          MatrixRoomLink(:final roomIdOrAlias) => roomIdOrAlias,
          null => null,
        }, id);
      }
      expect(
        matrixToUrl('!abc:example.org', via: ['example.org']),
        'https://matrix.to/#/!abc:example.org?via=example.org',
      );
    });
  });

  test('normalizeMentionLabel undoes the SDK markdown syntax', () {
    expect(normalizeMentionLabel('@[Sandro B]'), '@Sandro B');
    expect(normalizeMentionLabel('@[Alex]#1234'), '@Alex');
    expect(normalizeMentionLabel('@Alex#1234'), '@Alex');
    expect(normalizeMentionLabel('@Alex'), '@Alex');
    expect(normalizeMentionLabel('@alice:example.org'), '@alice:example.org');
    expect(normalizeMentionLabel('Alice'), 'Alice');
  });
}
