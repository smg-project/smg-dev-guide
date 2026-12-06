---
description: Verify local changes before pushing and the live PR before reporting readiness
---
1. Follow `skills/contribute/SKILL.md`: `bash <smg-dev-guide>/scripts/gate.sh` inside the SMG checkout (or its table of commands by hand); fix every FAIL.
2. Paste the table under the PR's Test Plan; the SKIP rows name the lanes CI will run.
3. After opening the PR and after every push, address review comments and run the open-PR gate in `skills/contribute/SKILL.md`. Select a relevant CI job, functional build or local test. Report the tested head and outstanding reviewer decisions.
