# Booking system

A generic product for booking a shared resource, deployed per customer with a
deployment-specific sidecar. This glossary is the domain language for code,
tests, commits, issues and PRs; the `domain-modeling` skill keeps it current.

Draft: every term below was taken from the code in `product/backend/internal/`
and `product/frontend-solid/src/` on 4 December 2026. Review the open
questions at the end before treating it as settled.

## Language

### People and access

**User**:
A person with an account, identified by a verified email address and a
postal address, holding exactly one role.
_Avoid_: Account, customer

**Role**:
A user's authorization level: basic, super or admin, in increasing order of
privilege. Each role can do everything the roles below it can.
_Avoid_: Permission level, user type

**Basic user**:
A user with the default role, who books for themselves.

**Super user**:
A user who can block time periods, send broadcasts and manage basic users.

**Admin**:
A user with the highest role.

**Deactivated user**:
A user who was removed and can no longer sign in. The record stays, marked
inactive with the time of deactivation; recorded as `user.removed`.
_Avoid_: Deleted user

**Email change**:
A request to move a user to a new email address. It stays pending until the
new address is verified, and can be cancelled before then.

**Login code**:
A six-character code sent by email that a user enters to sign in. QA
deployments sign in without one.
_Avoid_: OTP, password

**Session**:
A signed-in browser, created from a verified login code.

### Booking

**Booking**:
A user's claim on the shared resource for one interval. It is active until
cancelled.
_Avoid_: Reservation, appointment

**Interval**:
The time a booking or blocked period covers, from its start (included) to
its end (excluded).
_Avoid_: Slot, time range

**Cancellation**:
Ending an active booking before it happens. Records who cancelled it and
when.

**Blocked period**:
An interval in which basic users cannot create bookings, set by a super user.
Blocked periods are append-only: there is no unblock.
_Avoid_: Closure, maintenance window

**Calendar feed**:
A user's private iCal URL that lists bookings, authenticated by a calendar
token.
_Avoid_: iCal subscription

**Calendar token**:
The secret in a calendar feed URL. Only its hash is stored; generating a new
one replaces the old.

### Communication

**Broadcast**:
A plain-text message (subject and body) a super user sends by email to all
basic users.
_Avoid_: Announcement, newsletter

**Notification**:
An email the system sends because something happened: a booking created, a
booking cancelled, or a broadcast. Delivered through the outbox.

**Outbox**:
The durable queue of intended notifications, retried until sent or failed,
kept separate from the event stream.

### Architecture

**Event**:
An append-only record of something that happened, such as
`booking.created`. Events are the source of truth.

**Command**:
A request to change state, such as `BlockTimePeriod`. A command records
events or is rejected; it never writes state directly.

**Projection**:
A read model rebuilt from events, such as the bookings or blocked-periods
table. It can always be rebuilt from the event stream.
_Avoid_: View, cache

**Product**:
The generic, reusable code under `product/`, shared by every deployment.

**Deployment**:
One installation of the product for one customer, configured and documented
under `projects/<name>/`.
_Avoid_: Tenant, instance

**Sidecar**:
A deployment's stateless REST service, under `projects/<name>/sidecar/`,
holding deployment-specific rules the product calls out to.
_Avoid_: Plugin, extension

## Open questions

- **User or member?** The code says "user" throughout. The frontend shows
  "Member" and "Members" for basic users in some places ("Search members")
  and "User" in others ("Add user", "User directory"). Pick one word for the
  user-facing text and record the other under _Avoid_.
- **"Time slot" and "Quick book"** appear in the frontend. Decide whether a
  slot is a fixed unit of booking time (and define it) or just another word
  for an interval.
- **Removed or deactivated?** The event is `user.removed` but the record is
  deactivated, not deleted. The glossary uses "deactivated"; consider whether
  the event name should be documented as a known inconsistency in an ADR.
