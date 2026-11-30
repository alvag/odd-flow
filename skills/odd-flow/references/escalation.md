# Escalation

The main session settles operational matters itself, under this policy. The person decides what [Goes to the person](#goes-to-the-person) lists.

## The main session settles

- A worker's permission prompt for a command that fits the worker's spec and stays in the worker's worktree or its own temp scratch ([Worker permission prompts](#worker-permission-prompts)).
- Tooling hiccups and retries, within the [correction bounds](delegation.md#correction-bounds).
- Which checks run: the ones odd-flow's own rules call for ([delegation.md](delegation.md), [review.md](review.md)).
- A worker question that the spec or the user's instructions answer.
- An added surface path that serves the authorized objective ([Allowed edit surfaces](delegation.md#allowed-edit-surfaces)).

## Goes to the person

The main session never approves, does or decides these without the person. This list wins over the one above. Rules in other references that send a matter to the person still apply.

- Folder or workspace trust prompts and Codex's `Hooks need review` menu ([Launch one worker](orca-dispatch.md#launch-one-worker)).
- Settings edits.
- Any write to a file outside the workspace, other than temp scratch ([Files outside the workspace](delegation.md#files-outside-the-workspace)).
- Pushes and publishing ([commit.md](commit.md#scope-of-this-file)).
- Commits and amends that [commit.md](commit.md) says to confirm.
- Remote execution, file transfer and reusing credentials or authenticated sessions (the core block's “Remote operations” rule).
- New permissions or standing allow rules, including any "always allow" or other persist option.
- Destructive actions outside scratch.
- Anything outside the brief's scope.
- Decisions about the product or the flow's direction.

Waiting on the person stops only the work that needs the answer.

## Worker permission prompts

Answer a permission prompt only with Orca's `approve` or `deny`; never send keystrokes to the worker's pane.

1. **Detect.** Orca wakes the session with an escalation that carries `stopReason=needs-input`. `ORCA agent list --state waiting` and `ORCA agent list --state blocked` list waiting agents; check both, because the state depends on the agent.
2. **Read** the tool and the exact command from the escalation, and its `approval.approvalId`. Without an approval id, `approve` and `deny` do not apply: the escalation says that only a person can answer, in the worker's terminal (observed for Antigravity). Tell the person which worker waits, the command and why, and carry on with other work.
3. **Decide** by the two lists above:
   - A command the main session settles: approve it.
   - A command outside the worker's spec or the brief's scope: deny it and say what to do instead. If the work cannot finish without it, ask the person.
   - A command the brief calls for that is still on the person's list, or that reaches outside the worker's worktree and its own temp scratch: leave the prompt unanswered and tell the person which worker waits, the command and why.
4. **Answer**, keeping the reason within the inline-argument rule in [When Orca wakes you](orca-dispatch.md#when-orca-wakes-you):

   `ORCA orchestration approve --environment local --dispatch <dispatch_id> --prompt <approvalId> --reason "<why it is in scope>"`

   `ORCA orchestration deny --environment local --dispatch <dispatch_id> --prompt <approvalId> --reason "<what to do instead>"`

   According to the command help, Orca picks the prompt's allow-once or refuse-once option, never a standing rule. The person still sees Allow and Deny, and the first answer wins.
5. **A refused approve.** `approve` works only while the Orca setting "Let coordinators approve worker permission prompts" is on (Orca settings, on the machine running the worker). That setting is the person's switch for this; `deny` does not need it. When it is off, or the prompt is one only a person may approve, `approve` returns `approval_requires_person`. Then tell the person which worker waits, the command and why, and carry on with other work.
6. **After a deny**, read the worker's next message or screen before acting again. In the live checks the deny took effect but the command printed `approval_not_open`. Never retry it blindly.
7. **Record** each prompt you answer (worker, command, approve or deny, reason) for the close report.

Verification scope (Orca 1.4.284, 2026-11-30): `approve` and `deny` were verified with a Claude Code worker on macOS, including the refusal with the setting off; the refusal of a person-only prompt comes from the command help. Antigravity escalations (`agy` 1.5.20, macOS) carried no approval id. Codex prompts were not probed. Windows is unverified.
