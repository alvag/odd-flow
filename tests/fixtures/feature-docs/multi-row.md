# Orca profile and mode panel plugin

Objective: control profiles. Branch: `feat/orca-profile-plugin`.

## Tasks

| ID | Specs | Work | Route | Status | Evidence |
|---|---|---|---|---|---|
| T1 | S7 | `profile.py list --json` and `show --json` (machine-readable output for the plugin), tests and `references/profiles.md` | orca:write (parallel with T2; disjoint surfaces) | done | commit 39bbb76 |
| T2 | S2, S6 | One-time mode-change notice: `session-start.py` records the injected mode, tests and mode docs | orca:write (parallel with T1; disjoint surfaces) | done | commit 03b1287 |
| T5 | S1, S2, S4, S8 | Panel switching: profile select, mode select, clear binding, refresh on agent and workspace events | orca:write (after T4) | in_progress | |
