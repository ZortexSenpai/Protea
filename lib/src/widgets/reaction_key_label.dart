import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

import '../reactions.dart';
import 'html_message.dart';

/// A reaction key as shown on its chip and in the reactions dialog: an
/// emoji as text, a custom emoji (an `mxc://` key, MSC4027) as its image.
/// A bare shortcode key (`:name:`) shows as text until the image it stands
/// for is found, then as that image (see [resolveShortcodeReaction]).
class ReactionKeyLabel extends StatefulWidget {
  const ReactionKeyLabel({
    super.key,
    required this.room,
    required this.reactionKey,
    required this.reactions,
    required this.size,
    this.style,
  });

  final Room room;
  final String reactionKey;

  /// The reactions with this key.
  final List<Event> reactions;

  /// The image height.
  final double size;

  /// The text style of a key shown as text.
  final TextStyle? style;

  @override
  State<ReactionKeyLabel> createState() => _ReactionKeyLabelState();
}

class _ReactionKeyLabelState extends State<ReactionKeyLabel> {
  /// The image a shortcode key resolved to.
  Uri? _resolved;

  Set<String> get _reactors => {
    for (final reaction in widget.reactions) reaction.senderId.toString(),
  };

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(ReactionKeyLabel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A new reactor may have used the emote before when the others had not.
    if (oldWidget.reactionKey != widget.reactionKey ||
        oldWidget.reactions.length != widget.reactions.length) {
      if (oldWidget.reactionKey != widget.reactionKey) _resolved = null;
      _resolve();
    }
  }

  Future<void> _resolve() async {
    final key = widget.reactionKey;
    if (!isShortcodeReactionKey(key)) return;
    final url = await resolveShortcodeReaction(widget.room, key, _reactors);
    // The label may show another key by now.
    if (url != null && mounted && widget.reactionKey == key) {
      setState(() => _resolved = url);
    }
  }

  @override
  Widget build(BuildContext context) {
    final key = widget.reactionKey;
    final mxc = Uri.tryParse(key);
    if (mxc != null && mxc.isScheme('mxc')) {
      return InlineEmote(
        client: widget.room.client,
        uri: mxc,
        name: reactionShortcode(widget.reactions),
        size: widget.size,
      );
    }
    final resolved = _resolved;
    if (resolved != null) {
      return InlineEmote(
        client: widget.room.client,
        uri: resolved,
        name: key,
        size: widget.size,
      );
    }
    return Text(key, style: widget.style);
  }
}
