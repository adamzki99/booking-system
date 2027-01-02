---
name: playwright-e2e
description: Write, lint and run this repository's end-to-end browser tests (TypeScript Playwright in dev-ops/testing, run against the QA environment). Use when a change alters a user flow in product/frontend-solid, when asked to verify the UI in a browser, or when a spec under dev-ops/testing/tests needs adding or fixing.
---

# Playwright end-to-end tests

The browser tests live in `dev-ops/testing/` and are TypeScript Playwright
(`@playwright/test`). They run against a deployed QA environment, not a local
dev server. Do not write Python Playwright scripts or start your own servers
for this repository.

## Layout

- `dev-ops/testing/tests/*.spec.ts`: one spec file per user flow
  (`login.spec.ts` is the reference).
- `dev-ops/testing/playwright.config.ts`: `baseURL` comes from `BASE_URL`;
  Chromium only; headless.
- `dev-ops/testing/oxlint.config.ts`: lint rules, including
  `eslint-plugin-playwright`.
- `dev-ops/scripts/run-playwright.sh`: builds the test image and runs the
  suite in Docker against an environment from `dev-ops/environments.yaml`.

## Writing a spec

- Name the test after the user-visible behaviour, in the domain language of
  `GLOSSARY.md` ("basic user cancels their booking", not "DELETE /bookings works").
- Locate elements the way a user finds them: `getByRole`, `getByLabel`,
  `getByText`. Avoid CSS selectors and test ids unless no accessible name
  exists, and if so, prefer adding an accessible name to the UI.
- Read the signed-in user from `process.env.TEST_USER_EMAIL`. QA mode needs no
  login code. Never hard-code credentials or real email addresses.
- Assert on what the user sees (headings, URL, toast text), not on network
  calls or internal state.
- Keep each test independent: create the data it needs and do not rely on the
  order tests run in (`fullyParallel` is on).

## Checking a spec (works everywhere, including factory runs)

```sh
npm --prefix dev-ops/testing ci
npm --prefix dev-ops/testing run lint
npm --prefix dev-ops/testing run typecheck
```

CI runs the same lint and typecheck for any change under `dev-ops/testing/**`.

## Running the suite (interactive sessions only)

```sh
TEST_USER_EMAIL=<qa user> dev-ops/scripts/run-playwright.sh --env qa [spec...]
```

The script needs Docker, and SSH to the dev server (`BOOKING_DEV_SSH`) when
run off the server. Both ask for approval in interactive sessions and are
denied in factory runs. In a factory run, write or update the spec, run the
checks above, and say in the PR Evidence section that the suite was not run
and why. The runner refuses any environment whose name contains `prod`.

## Reporting

Report the exact command, the spec files run, and pass or fail per test.
Quote only the failing assertion and the line that locates it.
