---
name: e2e
description: "Run and extend the Playwright end-to-end suite in dev-ops/testing."
disable-model-invocation: true
---

The e2e suite is TypeScript Playwright in `dev-ops/testing`.

## 1. Run the suite

- Config: `dev-ops/testing/playwright.config.ts`
- Commands: `npm --prefix dev-ops/testing ci`, then
  `npm --prefix dev-ops/testing run test`
- Point the suite at a running environment with its base URL; do not hard-code
  a host name in a spec.

## 2. Log in

- Canonical spec: `dev-ops/testing/tests/login.spec.ts`
- Obtain the login code with `dev-ops/scripts/get-login-code.sh` (see its
  `--help` for the environment and mailbox options). Never commit a code or a
  credential.
- A journey that needs a role logs in through the UI like a user would.

## 3. Extend the suite

- One spec per journey, named after the user goal.
- Use role and label locators, not CSS selectors tied to styling.
- Assert the outcome the user sees (text, URL, state), and let Playwright
  auto-wait instead of sleeping.
- Keep test data unique per run and clean up through the UI or the API.

## 4. Journeys

The canonical journeys are under "Initial test flows" in
`projects/sauna/README.md` (happy booking flow and the cancellation flow).
Cover a new journey end to end rather than duplicating a unit test.

## Verification checklist

- [ ] `npm --prefix dev-ops/testing run lint` and `typecheck` pass.
- [ ] The new spec passes against the target environment and fails for the
      right reason when the feature is broken.
- [ ] No credentials, codes or personal data are committed.
- [ ] Locators use roles or labels.
- [ ] The journey matches the flow documented in `projects/sauna/README.md`.
