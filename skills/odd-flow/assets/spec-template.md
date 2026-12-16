# Worker spec body template

Fill every `<...>` and delete sections that do not apply to the role; `scripts/spec.py` adds the `# Role:` header and role prompt. Keep the headings exactly as written. Close every code fence with at most three spaces of indentation, or the rest of the spec, including `## Allowed edit surfaces`, becomes code.

```markdown
## Task

Spec: odd/tasks/<feature>.md, T<n>, S<a>-S<b>. Read the document until "## Log".
<or, without a feature document: the user's request, verbatim; redact secrets>

<one or two lines of task-specific instruction from the parent>

## Repository

Path: <absolute repo path>
Base commit: <sha>          # verify, review, refute
Candidate commit: <sha>     # verify, review, refute

## Allowed edit surfaces

<repo-relative path or narrow glob, one per line>

## Reuse and invariants

<existing helpers to reuse for shared state, and the invariants they keep>

## Skills to load before work

<exact SKILL.md paths that match this task, one per line>

## Done evidence

<filled before the writer starts; kept for verify: observable consumer-side effect (how the intended recipient uses the result) and the protected state or pre-existing behavior that must stay unchanged; name a concrete domain-matched artifact (a live UI screenshot or user-flow check for UI changes, a golden input/output fixture for parsers and pipelines, a real loopback response or CLI output for services and CLIs); passing unit tests alone are not proof when such an artifact applies>

## Verification

<exact commands to run, one per line>

## Known environmental failures

<exact test names or command lines already failing on the base>

## Language

Write every artifact (code, comments, tests, docs, reports) in English unless this spec says otherwise.
```
