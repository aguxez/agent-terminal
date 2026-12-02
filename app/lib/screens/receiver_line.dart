/// The receiver line (decision CH): every message box has one mono line above
/// it that names who receives what is typed.
library;

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';

/// A run of the line; the receiver's own name is set in ink.
typedef ReceiverRun = ({String text, bool name});

ReceiverRun _plain(String text) => (text: text, name: false);
ReceiverRun _name(String text) => (text: text, name: true);

sealed class Receiver {
  const Receiver();

  List<ReceiverRun> get runs;

  String get words => runs.map((run) => run.text).join();
}

/// The workspace's box. With no lead there yet, the goal starts one (CN).
final class NewGoalReceiver extends Receiver {
  const NewGoalReceiver(this.workspace, {required this.hasLead});

  final String workspace;
  final bool hasLead;

  @override
  List<ReceiverRun> get runs => [
        _plain('new goal for '),
        _name(workspace),
        _plain(hasLead ? ' · a lead plans it and starts the agents' : ' · starts a lead to plan it'),
      ];
}

/// A goal's box.
final class GoalReplyReceiver extends Receiver {
  const GoalReplyReceiver({required this.goal, required this.lead});

  /// The goal's number, without `#`.
  final String goal;

  /// Null for a goal no lead holds: it waits for one, or has ended.
  final String? lead;

  @override
  List<ReceiverRun> get runs => [_plain('reply to '), _name('#$goal'), if (lead case final lead?) _plain(' · $lead leads it')];
}

/// A correction for one task, posted into its goal (the canvas's steer sheet).
final class CorrectionReceiver extends Receiver {
  const CorrectionReceiver({required this.task, required this.goal, required this.lead});

  /// Numbers without `#`.
  final String task;
  final String goal;
  final String? lead;

  @override
  List<ReceiverRun> get runs => [
        _plain('a correction for '),
        _name('#$task'),
        if (lead case final lead?) _plain(" · $lead, #$goal's lead, reads it") else _plain(' · it goes into #$goal'),
      ];
}

/// The goal's lead who hears of a message typed to one of its workers.
typedef ToldLead = ({String lead, String goal});

/// An agent's own box. [told] is null for a lead, and for an agent on no goal.
final class AgentReceiver extends Receiver {
  const AgentReceiver(this.agent, {this.told});

  final String agent;
  final ToldLead? told;

  @override
  List<ReceiverRun> get runs => [
        _plain('to '),
        _name(agent),
        if (told case final told?) _plain(" · ${told.lead}, #${told.goal}'s lead, is told"),
      ];
}

class ReceiverLine extends StatelessWidget {
  const ReceiverLine(this.receiver, {super.key});

  final Receiver receiver;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(left: AtSpace.space1),
        child: Text.rich(
          TextSpan(
            children: [
              for (final run in receiver.runs)
                TextSpan(
                  text: run.text,
                  style: run.name ? TextStyle(color: AtColors.ink, fontWeight: FontWeight.w500) : null,
                ),
            ],
          ),
          style: AtText.label,
        ),
      );
}
