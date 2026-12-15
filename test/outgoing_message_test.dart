// Outgoing text messages are built from the composer's mentions, the way
// the spec describes and Cinny does it.
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:protea/src/mentions.dart';
import 'package:protea/src/outgoing_message.dart';

import 'fake_client.dart';

const _alice = '@alice:example.org';

ComposerMention _user(String id, int start, int end) =>
    ComposerMention(kind: MentionKind.user, id: id, start: start, end: end);

void main() {
  late Client client;
  late Room room;

  setUpAll(() async {
    client = await buildFakeClient();
    room = Room(id: RoomId('!room:example.org'), client: client);
  });

  tearDownAll(() => client.dispose(closeDatabase: true));

  Event event(Map<String, Object?> content, {String sender = _alice}) =>
      Event.fromJson({
        'type': EventTypes.Message,
        'event_id': '\$event',
        'sender': sender,
        'origin_server_ts': 0,
        'content': content,
      }, room);

  group('buildMessageContent', () {
    test('a mention links the user and lists them in m.mentions', () {
      final content = buildMessageContent(
        room,
        ComposerContent('hi @Alice!', [_user(_alice, 3, 9)]),
      );
      expect(content['body'], 'hi @Alice!');
      expect(content['format'], 'org.matrix.custom.html');
      expect(
        content['formatted_body'],
        'hi <a href="https://matrix.to/#/@alice:example.org">@Alice</a>!',
      );
      expect(content['m.mentions'], {
        'user_ids': [_alice],
      });
    });

    test('a message without mentions still says so', () {
      final content = buildMessageContent(room, ComposerContent('hello'));
      expect(content, {
        'msgtype': MessageTypes.Text,
        'body': 'hello',
        'm.mentions': <String, Object?>{},
      });
    });

    test('labels are not markdown, markdown around them still is', () {
      final content = buildMessageContent(
        room,
        ComposerContent('**@*Al* <3**', [_user(_alice, 2, 7)]),
      );
      expect(
        content['formatted_body'],
        '<strong><a href="https://matrix.to/#/@alice:example.org">@*Al*</a> &lt;3</strong>',
      );
      expect(content['body'], '**@*Al* <3**');
    });

    test('mentions in code stay text and notify nobody', () {
      final content = buildMessageContent(
        room,
        ComposerContent('`@Alice`', [_user(_alice, 1, 7)]),
      );
      expect(content['formatted_body'], '<code>@Alice</code>');
      expect(content['m.mentions'], <String, Object?>{});
    });

    test('typed-out user IDs are mentions; the own user never is', () {
      final content = buildMessageContent(
        room,
        ComposerContent('@carol:example.org and @Me', [
          _user(client.userID!, 23, 26),
        ]),
      );
      expect(content['m.mentions'], {
        'user_ids': ['@carol:example.org'],
      });
    });

    test('a reply mentions its author unless pinging is off', () {
      final reply = event({'msgtype': 'm.text', 'body': 'hi'});
      Object? mentionsFor({required bool ping, Event? replyTo}) =>
          buildMessageContent(
            room,
            ComposerContent('yes'),
            replyTo: replyTo ?? reply,
            pingReplySender: ping,
          )['m.mentions'];
      expect(mentionsFor(ping: true), {
        'user_ids': [_alice],
      });
      expect(mentionsFor(ping: false), <String, Object?>{});
      final own = event({
        'msgtype': 'm.text',
        'body': 'hi',
      }, sender: client.userID!);
      expect(mentionsFor(ping: true, replyTo: own), <String, Object?>{});
    });

    test('@room sets the room flag and stays plain text', () {
      final content = buildMessageContent(
        room,
        ComposerContent('@room hi', [
          const ComposerMention(
            kind: MentionKind.everyone,
            id: everyoneMentionId,
            start: 0,
            end: 5,
          ),
        ]),
      );
      expect(content['m.mentions'], {'room': true});
      expect(content['formatted_body'], '@room hi');
    });

    test('room mentions link the alias', () {
      final content = buildMessageContent(
        room,
        ComposerContent('#general:example.org', [
          const ComposerMention(
            kind: MentionKind.room,
            id: '#general:example.org',
            start: 0,
            end: 20,
          ),
        ]),
      );
      expect(
        content['formatted_body'],
        '<a href="https://matrix.to/#/#general:example.org">#general:example.org</a>',
      );
    });

    test('suffixes and /plain bodies are taken literally', () {
      final shrug = buildMessageContent(
        room,
        ComposerContent('ok'),
        suffix: r'¯\_(ツ)_/¯',
      );
      expect(shrug['body'], r'ok ¯\_(ツ)_/¯');
      expect(shrug.containsKey('formatted_body'), isFalse);

      final plain = buildMessageContent(
        room,
        ComposerContent('*hi* @Alice', [_user(_alice, 5, 11)]),
        markdown: false,
      );
      expect(
        plain['formatted_body'],
        '*hi* <a href="https://matrix.to/#/@alice:example.org">@Alice</a>',
      );
    });
  });

  group('edits', () {
    test('only new mentions notify; m.new_content has them all', () {
      final current = event({
        'msgtype': 'm.text',
        'body': 'hi @Alice',
        'format': 'org.matrix.custom.html',
        'formatted_body':
            'hi <a href="https://matrix.to/#/@alice:example.org">@Alice</a>',
        'm.mentions': {
          'user_ids': [_alice],
        },
      });
      final newContent = buildMessageContent(
        room,
        ComposerContent('hi @Alice and @Bob', [
          _user(_alice, 3, 9),
          _user('@bob:example.org', 14, 18),
        ]),
      );
      final edit = buildEditContent(
        original: current,
        current: current,
        newContent: newContent,
      );
      expect(edit['m.mentions'], {
        'user_ids': ['@bob:example.org'],
      });
      expect((edit['m.new_content'] as Map)['m.mentions'], {
        'user_ids': [_alice, '@bob:example.org'],
      });
      expect(edit['body'], '* hi @Alice and @Bob');
      expect(edit['m.relates_to'], {
        'rel_type': RelationshipTypes.edit,
        'event_id': '\$event',
      });
    });

    test("a reply's mention of its author survives edits", () {
      final reply = event({
        'msgtype': 'm.text',
        'body': '> <@bob:example.org> hi\n\nyes',
        'format': 'org.matrix.custom.html',
        'formatted_body':
            '<mx-reply><blockquote><a href="https://matrix.to/#/!room:example.org/\$x">In reply to</a> <a href="https://matrix.to/#/@bob:example.org">@bob:example.org</a><br>hi</blockquote></mx-reply>yes',
        'm.mentions': {
          'user_ids': ['@bob:example.org'],
        },
      });
      expect(silentMentions(reply), ['@bob:example.org']);
      expect(composerContentOf(reply, isReply: true).text, 'yes');
    });
  });

  group('composerContentOf', () {
    test('Protea and Element messages: the label is in the body', () {
      final content = composerContentOf(
        event({
          'body': 'Alice: look',
          'format': 'org.matrix.custom.html',
          'formatted_body':
              '<a href="https://matrix.to/#/@alice:example.org">Alice</a>: look',
        }),
      );
      expect(content.text, 'Alice: look');
      expect(content.mentions, [_user(_alice, 0, 5)]);
    });

    test('Cinny messages: the user ID is in the body', () {
      final content = composerContentOf(
        event({
          'body': 'hi @alice:example.org!',
          'format': 'org.matrix.custom.html',
          'formatted_body':
              'hi <a href="https://matrix.to/#/@alice:example.org">@Alice</a>!',
        }),
      );
      expect(content.text, 'hi @Alice!');
      expect(content.mentions, [_user(_alice, 3, 9)]);
    });

    test('old Protea messages lose the bracket syntax', () {
      final content = composerContentOf(
        event({
          'body': 'hi @[Alice A]',
          'format': 'org.matrix.custom.html',
          'formatted_body':
              'hi <a href="https://matrix.to/#/@alice:example.org">@[Alice A]</a>',
        }),
      );
      expect(content.text, 'hi @Alice A');
      expect(content.mentions, [_user(_alice, 3, 11)]);
    });

    test('@room comes back when m.mentions has it', () {
      Map<String, Object?> content(bool room) => {
        'body': '@room hi',
        'm.mentions': {'room': room},
      };
      expect(composerContentOf(event(content(true))).mentions, [
        const ComposerMention(
          kind: MentionKind.everyone,
          id: everyoneMentionId,
          start: 0,
          end: 5,
        ),
      ]);
      expect(composerContentOf(event(content(false))).mentions, isEmpty);
    });
  });
}
