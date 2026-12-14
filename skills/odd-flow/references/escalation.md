# Escalation

The main session settles operational matters; the person decides what [Goes to the person](#goes-to-the-person) lists.

## The main session settles

- [Worker permission prompts](#worker-permission-prompts) for commands that fit the worker's spec and stay in the worker's worktree or its own temp scratch.
- Tooling hiccups and retries, within the [correction bounds](delegation.md#correction-bounds).
- Which checks run, as odd-flow's rules say ([delegation.md](delegation.md), [review.md](review.md)).
- A worker question the spec or the user's instructions answer.
- An added [surface path](delegation.md#allowed-edit-surfaces) that serves the authorized objective.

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

In Orca, answer a permission prompt only with `approve` or `deny`; never send keystrokes to the worker's pane. For `hc` workers, see [hc-dispatch.md](hc-dispatch.md#blocked-prompts-and-questions); for T3 Code, [t3-dispatch.md](t3-dispatch.md#questions-and-approvals).

Structured chat workers (`structworker_` handles) take no `orca terminal` verbs, so skip `terminal wait` (terminal step 3). Prompts with an approval id still use `approve` or `deny`; those without one, folder-trust and hooks prompts included, stay with the person in the worker's chat.

1. **Detect.** An escalation carries `stopReason=needs-input`. Check both `ORCA agent list --state waiting` and `--state blocked`: the state depends on the agent.
2. **Read** the tool, the exact command and `approval.approvalId` from the escalation. Without an approval id, only a person can answer, in the worker's terminal or chat: tell the person which worker waits, the command and why, and carry on with other work.
3. **Decide** by the two lists above:
   - A command the main session settles: approve it.
   - A command outside the worker's spec or the brief's scope: deny it and say what to do instead. If the work cannot finish without it, ask the person.
   - A command the brief calls for that is still on the person's list, or that reaches outside the worker's worktree and its own temp scratch: leave the prompt unanswered and tell the person which worker waits, the command and why.
4. **Answer**, keeping the reason within the inline-argument rule in [When Orca wakes you](orca-dispatch.md#when-orca-wakes-you):

   `ORCA orchestration approve --environment local --dispatch <dispatch_id> --prompt <approvalId> --reason "<why it is in scope>"`

   `ORCA orchestration deny --environment local --dispatch <dispatch_id> --prompt <approvalId> --reason "<what to do instead>"`

   Orca picks allow-once or refuse-once, never a standing rule; the person still sees it, and the first answer wins.
5. **Refused approve.** On `approval_requires_person` (a person-only prompt, or the coordinator-approve setting blocks it) or `approval_option_missing` (no allow-once option), tell the person (step 2). That setting never blocks `deny`.
6. **After a deny**, read the next message or screen before acting again: it may print `approval_not_open` even when `deny` succeeded. Never retry blindly.
7. **Record** each answered prompt (worker, command, approve/deny, reason) for the close report.
