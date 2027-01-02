---
name: ui-conventions
description: "UI conventions for the Solid frontend: tokens, mockups, API client, tests, accessibility and mobile."
disable-model-invocation: true
---

The frontend is `product/frontend-solid` (Solid 2, TypeScript, Vite,
`@solidjs/router`). Follow the approved mockups and the existing primitives;
do not invent a new visual language.

## 1. Theme tokens

- Canonical: `product/frontend-solid/src/theme.ts` and
  `product/frontend-solid/src/styles/tokens.css`
- Use tokens for color, spacing, radius and typography. No hard-coded hex
  values or magic pixel values in components.
- Shared primitives live in `product/frontend-solid/src/ui/` (for example
  `product/frontend-solid/src/ui/Button.tsx`). Reuse them before adding one.

## 2. Mockups

- Canonical: `projects/sauna/docs/mocks/sauna_booking_website_normal_user_mock_desktop.html`
  and `projects/sauna/docs/mocks/sauna_booking_website_normal_user_mock_mobile.html`
- Match layout, hierarchy and states from the mockups. If a mockup and the
  issue disagree, the issue body wins; note the difference in the PR.

## 3. API client

- Canonical: `product/frontend-solid/src/api/client.ts`
- Call the backend through the client, never with ad hoc `fetch` in a
  component. Typed errors are handled at the page boundary.
- Tests: `product/frontend-solid/src/api/client.test.ts`

## 4. Component tests

- Canonical: `product/frontend-solid/src/test-utils.tsx` and
  `product/frontend-solid/src/tests.setup.ts`
- One page example: `product/frontend-solid/src/pages/Calendar.test.tsx`
- Render through the test utils, assert by role or label, and cover empty,
  error and success states.

## 5. Accessibility and mobile

- Every control has an accessible name; use semantic elements first.
- Keyboard reachable, visible focus, and error text tied to the field.
- Layouts work at the mobile width in the mobile mockup; no fixed widths that
  overflow.
- `prefers-reduced-motion` disables non-essential animation.

## Verification checklist

- [ ] `npm --prefix product/frontend-solid run lint` passes.
- [ ] `npm --prefix product/frontend-solid run typecheck` passes.
- [ ] `npm --prefix product/frontend-solid test` passes.
- [ ] No hard-coded colors or spacing outside the token files.
- [ ] Keyboard and screen-reader names checked on new controls.
- [ ] Mobile width matches the mobile mockup.
