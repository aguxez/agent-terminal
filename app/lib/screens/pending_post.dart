/// A reply posted into a goal that the board does not show yet: zen's
/// block, ink from the tap while it is on its way (decision 75); a failed or
/// unconfirmed one is outlined and says so, and the whole block sends it again
/// (decision BH). A goal's replies (decision BI) and a peek's; a new goal is
/// drawn on the canvas as its region instead.
library;

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import '../state/goal_terms.dart';
import 'conversation.dart';
import 'send_options.dart';

class PendingPostBlock extends StatelessWidget {
  const PendingPostBlock({
    required this.state,
    required this.post,
    required this.slow,
    required this.arriving,
    required this.onRetry,
    required this.onDelete,
    this.onArrived,
    super.key,
  });

  final AppState state;
  final PendingPost post;
  final SlowSends slow;

  /// Just sent from this screen: it fades in once.
  final bool arriving;
  final void Function(PendingPost) onRetry;

  /// Takes a post that will not finish sending off this phone (decision CF).
  final void Function(PendingPost) onDelete;
  final VoidCallback? onArrived;

  @override
  Widget build(BuildContext context) {
    final failed = post.delivery == Delivery.failed;
    final retry = failed || post.delivery == Delivery.unconfirmed;
    if (post.delivery == Delivery.sending) {
      return ListenableBuilder(listenable: slow, builder: (context, _) => _captioned(context));
    }
    final block = _captioned(context);
    if (!retry) return block;
    return Semantics(button: true, label: failed ? 'Not sent, send again' : null, child: block);
  }

  Widget _captioned(BuildContext context) {
    final block = _block(context);
    final terms = post.terms;
    if (terms == null) return block;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [block, TermsCaption(terms: terms)],
    );
  }

  Widget _block(BuildContext context) {
    final retry = post.delivery == Delivery.failed || post.delivery == Delivery.unconfirmed;
    final sending = post.delivery == Delivery.sending;
    final uploading = post.media.isNotEmpty && post.uploaded < 1;
    final stuck = sending && slow.stuck(post.request, post.at) && !uploading;
    final actions = retry || stuck ? SendActions(again: () => onRetry(post), delete: () => onDelete(post)) : null;
    void options() {
      if (actions != null) unawaited(openSendOptions(context, actions));
    }

    final label = switch (post.delivery) {
      Delivery.failed => switch (post.reason) {
          final reason? => 'you · not sent · $reason · tap to resend',
          null => 'you · not sent · tap to resend',
        },
      Delivery.sending => sendingLabel(
          context,
          at: post.at,
          slow: slow.slow(post.request, post.at),
          stuck: stuck,
          uploading: uploading,
          uploaded: post.uploaded,
        ),
      Delivery.unconfirmed => 'you · not confirmed · tap to resend',
      Delivery.checking => 'you · sending …',
    };
    return YouBlock(
      label: label,
      text: channelMarkup(state, post.text),
      media: [for (final item in post.media) item.media],
      outlined: !sending,
      onTap: retry ? () => onRetry(post) : (stuck ? options : null),
      onLongPress: retry ? options : null,
      actions: actions,
      inkFrom: sending && arriving ? label : null,
      onArrived: arriving ? onArrived : null,
    );
  }
}

/// The terms a goal was sent with, short, under your message: mono, muted,
/// right-aligned as your message is.
class TermsCaption extends StatelessWidget {
  const TermsCaption({super.key, required this.terms});

  final GoalTerms terms;

  @override
  Widget build(BuildContext context) {
    final words = termsCaption(terms);
    return Semantics(
      label: 'Terms: $words',
      excludeSemantics: true,
      child: Align(
        alignment: Alignment.centerRight,
        child: Padding(
          padding: const EdgeInsets.only(top: AtSpace.space1),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: (MediaQuery.sizeOf(context).width * 0.78).clamp(0.0, AtSizes.msgYouMax)),
            child: Text(words, textAlign: TextAlign.right, style: AtText.label),
          ),
        ),
      ),
    );
  }
}
