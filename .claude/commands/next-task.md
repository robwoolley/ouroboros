---
description: Pick up the next open task in the current milestone and delegate it
---

1. Read `docs/status.json` and the current milestone's README.
2. Choose the next task whose dependencies are done (or the one named in
   $ARGUMENTS). Show Rob which task, which subagent owns it, and the plan in
   a few lines.
3. Create the branch `m<n>/t<n>.<m>-<slug>`.
4. Delegate to the owning subagent with the spec and the task file.
5. When it finishes, run the `security-reviewer` subagent on the branch.
6. Update the milestone README task table and `docs/status.json`, then ask
   Rob before pushing or opening the PR.
