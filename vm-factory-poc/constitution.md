# Constitution (project principles every factory agent must follow)

1. **Where code lives:** application code goes under `app/`. Do not touch `vm-factory-poc/`, `.github/` or other people's folders.
2. **Smallest thing that satisfies the spec.** No speculative features, no extra pages, no refactors outside the task.
3. **Tests are required.** Every acceptance criterion maps to at least one automated test. Name tests after the criterion they cover.
4. **One check command.** `app/` must be verifiable with a single command run from the repo root (default: `cd app && npm test`). Prefer Node's built-in test runner (`node --test`) and zero dependencies unless the spec needs more.
5. **No persistence yet.** State lives in memory, behind a single store/service module so persistence can be added later.
6. **Web app stack (until a spec decides otherwise):** plain HTML/CSS/JS ES modules served statically; logic in importable modules so it can be unit tested without a browser.
7. **Original content only.** All names, creatures, art and text are original.
8. **No secrets** in code, tests or logs.
