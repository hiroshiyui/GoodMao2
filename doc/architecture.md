# GoodMao — Architecture

_Last updated: 2026-08-03_

GoodMao is a single **Phoenix/LiveView** application: effortless structured daily
logging that becomes a shareable clinical timeline, built as an idiomatic
Elixir/Phoenix monolith — one server-rendered, real-time tier over Ecto + PostgreSQL.

## Contexts (`lib/goodmao2/`)

- **Accounts** (`accounts.ex`) — authentication and user management from `phx.gen.auth`,
  extended with the editable public **`@handle`**, `display_name`, and the
  first-user-becomes-**administrator** rule (`is_admin`) ([ADR-0016](adr/0016-scope-based-auth-and-first-user-admin.md)).
  The administrator is the sole global role; it is orthogonal to per-pet access and grants
  no backdoor to pet data.
  Also the **second-factor** core ([ADR-0013](adr/0013-second-factor-authentication.md)):
  `Accounts.TwoFactor` (TOTP + single-use HMAC-hashed recovery codes + the `login_next_step/1`
  state machine), `Accounts.WebAuthn` (FIDO2 relying-party ceremonies via `wax_`, sign-count
  regression enforced), the supervised single-use `Accounts.WebAuthnChallenges` ETS store, and
  `Accounts.TotpVault` (AES-256-GCM secret-at-rest, keyed off `SECRET_KEY_BASE`). 2FA is
  **required for the admin**, opt-in for everyone else. Per-address ETS sliding-window abuse
  throttles: `Accounts.RegistrationRateLimiter` (registration + magic-link email, and the
  target address of an email change, which `EmailChangeWorker` mails off the request path) and
  `Accounts.LoginRateLimiter` (email+password attempts charged before bcrypt, refunded on
  success; the per-user second-factor budget). Every limiter serializes its check-and-record
  through its owning process, so a parallel burst cannot overshoot the cap.
- **Pets** (`pets.ex`) — pets, access grants, and the **resource-based authorization**
  core ([ADR-0014](adr/0014-resource-based-authorization.md)). Authorization is computed
  per request from an *effective* grant, never global. Grant lookups (by `@handle` or email)
  are metered per granter (`Pets.GrantRateLimiter`); hiding the history is the owner-only
  `set_history_hidden/3` transition, not an edit-form field.
- **Logs** (`logs.ex`) — structured log entries ([ADR-0015](adr/0015-structured-one-table-logging.md)),
  the timeline query (soft-delete-aware), and real-time broadcasts over PubSub.
- **Medications** (`medications.ex`) — recurring medication **schedules** + materialized **dose**
  slots + reminders ([ADR-0019](adr/0019-medication-schedules-and-reminders.md)). Dose slots are
  pre-created per schedule (in the schedule's own timezone → UTC); marking a dose given is an
  **atomic `pending → given` claim** that reuses the `medication` `log_entry` (`Logs.create_entry`).
  `Medications.ReminderWorker` (Oban cron) fills the horizon, ages overdue slots to `missed`, and
  fans out a `medication_due` bell + Web Push to effective `:write` caretakers, de-duped. A pet whose
  history is hidden has its medications hidden too: reads empty, writes refused, no reminders. A pet
  whose care has ended keeps its schedules but gets no new slots and no reminders.
- **Media** (`media.ex`) — purified photos/videos attached to `life` logs (ADR-0005):
  ffmpeg-based purification (`Media.Purifier`), an id-keyed storage seam (`Media.Storage`),
  atomic create with the log, add/remove on an existing entry from its page
  (`add_media_to_life_log/4` / soft-deleting `delete_media_asset/4` — same right as editing
  the entry, per-entry cap — counting files still queued for purification, re-checked under the
  entry's row lock — not an edit), an upload rate limiter (`Media.RateLimiter`, shared with
  avatar uploads), and
  the authorization for the serving endpoint.
- **Reports** (`reports.ex`) — generated, point-in-time **health summary reports** for a pet
  ([ADR-0012](adr/0012-vet-access-model.md)): a frozen `content` snapshot over a date range
  (built from `Logs.shareable_entries/3`, which **excludes every private entry**), read by any
  effective grant, and optionally shared through an **expiring** anonymous token. A pet whose
  history is hidden (ADR-0003) hides its reports too: list/fetch empty, generation refused, and
  every live share link dead until the owner shows the history again.
- **Notifications** (`notifications.ex`) — the in-site **bell feed** ([ADR-0011](adr/0011-notifications-and-messaging.md)):
  per-recipient rows with a `type` + `jsonb` payload (copy rendered at read time, never
  stored). Single-recipient grant/revoke events are created **inline** by `Pets`;
  `log_added` (visibility-aware) and admin `announcement`s fan out via **Oban**
  (`LogFanoutWorker` / `AnnouncementFanoutWorker`). Every change broadcasts the recomputed
  unread count over PubSub. **Web Push** (Stage 2) rides the same rows: `create/3` enqueues a
  `PushDispatchWorker` (on its own `:push` Oban queue) when VAPID is configured. `WebPush` hand-rolls RFC 8291/8188/8292 on
  `:crypto`; `WebPush.SafeClient` is the SSRF-safe, DNS-pinned outbound client (one connection per
  send through `WebPush.PinnedAdapter` — Req's pools are keyed per hostname and never stopped); `WebPush.VapidVault`
  encrypts the private key. Browsers subscribe via `PushSubscriptionController`; a root-scope
  `service_worker.js` shows the notification. An endpoint belongs to the *device*, so each row records the
  SHA-256 of the session token that registered it: revoking that session (log-out, or the
  revocations behind `UserAuth.disconnect_sessions/1`) soft-deletes it, and a token change that
  keeps the device signed in (reissue, sudo, password change) rebinds it. The settings
  page asks the server (`POST /api/push-subscriptions/status`) whether the browser's subscription
  is the current user's rather than trusting `pushManager.getSubscription()`.
- **Settings** (`settings.ex`) — a tiny admin-managed key/value system-settings store (ETS-cached),
  holding the Web Push VAPID keypair and the **system default timezone**; managed on
  `AdminLive.Settings` (`/admin/settings`).
- **Timezone** (`timezone.ex`) — timezone policy ([ADR-0018](adr/0018-timezone-display-policy.md)):
  resolves the active zone per viewer (**user preference → system default → `Etc/UTC`**),
  process-scoped like locale via a `:browser` plug (`Plugs.Timezone`) and a LiveView `on_mount`
  (`UserTimezone`). Times are stored UTC and shifted to the active zone for display / parsed from
  it on input; backed by the pure-Elixir `tz` database (no runtime HTTP).
- **Messaging** (`messaging.ex`) — private **1:1 mailbox** ([ADR-0011](adr/0011-notifications-and-messaging.md)):
  one conversation per unordered user pair, gated by the **shared-pet rule** (`can_message?/2`,
  the effective-grant self-join) with a uniform non-leaking `:cannot_message`, re-checked on every
  send (a thread goes read-only once the pet is no longer shared) and capped per sender per hour
  (`SendRateLimiter`); thread reads
  require participation (existence-hidden), each participant carries a **read cursor**, and
  messages (2 000-codepoint cap) broadcast live per conversation.

Each context owns its schemas under `lib/goodmao2/<context>/`.

**Native boundary** — `Goodmao2.Native` ([ADR-0017](adr/0017-rust-nif-native-boundary.md))
loads the `native/goodmao2_native` Rustler crate, built automatically by `mix compile` with the
toolchain pinned by `rust-toolchain.toml`. It currently exposes only a placeholder `add/2`:
this is **proven scaffolding**, deliberately landed empty so the first genuinely CPU-bound need
(image/video work, large-timeline aggregation) does not also have to litigate the build system.
`Cargo.lock` is committed; the built `priv/native/*.so` is a platform-specific, git-ignored
artifact, so a release built on one OS/arch will not run on another.

## Data model

### `users` (Accounts.User — extends the phx.gen.auth table)
`handle` (citext, unique), `display_name`, `is_admin`, plus the generated auth columns.
Two-factor columns (ADR-0013): `totp_secret` (AES-256-GCM ciphertext, never plaintext),
`totp_confirmed_at` (nil ⇒ TOTP disabled), and `totp_last_used_at` (last-consumed TOTP window,
passed as `since:` to reject same-window replay; nil until first use). `timezone` (nullable IANA zone; nil ⇒ fall back to
the admin system default, then `Etc/UTC` — [ADR-0018](adr/0018-timezone-display-policy.md)).

### `webauthn_credentials` (Accounts.WebAuthnCredential) — FIDO2 security keys
One row per enrolled key: `credential_id` (unique — the lookup key), `public_key_cbor` (COSE
key), `sign_count` (clone detection, must not regress), `aaguid`, `label`, `last_used_at`.
**Hard-deleted** on removal (the soft-delete exception — a revoked credential must never
authenticate). See [ADR-0013](adr/0013-second-factor-authentication.md).

### `recovery_codes` (Accounts.RecoveryCode) — 2FA backup codes
Ten single-use codes backing up TOTP. Stored only as an **HMAC-SHA256** `code_hash` (keyed off
`SECRET_KEY_BASE`); `used_at` stamps consumption. Regenerating deletes the prior set.

### `pets` (Pets.Pet)
Descriptive attributes (`name`, `species`, `breed`, `color`, `sex`, `birth_date`,
`neutered`, `weight_unit`). Ownership is **not** a column — it is a `pet_accesses` row
with role `owner`. `created_by_user_id` is an audit reference (no FK navigation).
`lifecycle_status` (`active` / `passed_away` / `rehomed` / `lost` / `other`) with
`ended_at`; end-of-care is a **status transition, not a deletion**. `history_hidden`
exists-hides the timeline, set only through `Pets.set_history_hidden/3` (`Pet.privacy_changeset/2`);
`photo_url` is a dormant column that is never cast ([ADR-0020](adr/0020-profile-images.md)).

### `pet_accesses` (Pets.PetAccess) — the authorization core
([ADR-0014](adr/0014-resource-based-authorization.md).) One row per `(pet, user)`. `role` ∈ {`owner`, `co_caretaker`, `viewer`, `vet`},
`status` ∈ {`active`, `revoked`}, optional `expires_at` (time-boxed grants, typical for
vets). Unique index on `(pet_id, user_id)`.

**Effective access** = `status == "active"` AND (`expires_at` is null OR in the future) AND, for a
`vet` grant, the grantee's `VetProfile` is `verified` now. `PetAccess.effective/0` is the one
query that states it; every effective-grant read composes on it.

### `log_entries` (Logs.LogEntry) — one table, typed
([ADR-0015](adr/0015-structured-one-table-logging.md).)
Common columns (`pet_id`, `recorded_by_user_id` audit ref, `type`, `occurred_at`,
`note`, `visibility` ∈ `private` / `limited` / `public`, defaulting to **`limited`**
— `private` is the recorder and owners only, `limited` is every effective grant, `public`
additionally mints a share link; `deleted_at`; and — for a `public` entry — the share token,
never stored in the clear (`share_token_hash`, SHA-256, the lookup; `share_token_encrypted`,
AES-256-GCM under `SECRET_KEY_BASE`, for the owner's copy) + optional `share_expires_at`,
[ADR-0004](adr/0004-log-visibility.md)) plus a `jsonb`
**`data`** payload holding the subtype's structured fields. `type` is the discriminator; per-type payload validation
lives in `LogEntry.changeset/2`. Soft-deleted via `deleted_at` (reads filter
`deleted_at IS NULL`). `occurred_at` (when the event happened) is distinct from the
row's insert time and is **backdatable**; future timestamps are rejected.

The `data` payload per `type` (validated in `LogEntry.changeset/2`):

| `type` | `data` fields |
|---|---|
| `food` | `amount` (`full` / `partial` / `refused`), `food_type?`, `portion_grams?` |
| `water` | `amount` (`normal` / `low` / `high`), `volume_ml?` |
| `bathroom` | `kind` (`urine` / `stool`), `consistency?`, `has_blood`, `straining` (⚠ cat urinary-emergency signal) |
| `vomit` | `count`, `contents?` |
| `weight` | `weight_grams` (rendered in the pet's `weight_unit`) |
| `energy` | `level` (1–5), `mood?` |
| `medication` | `medication_name`, `dose`. Written by hand or by `Medications.mark_dose_given/4`, which links the slot back through `medication_doses.log_entry_id` ([ADR-0019](adr/0019-medication-schedules-and-reminders.md)) — the entry itself holds no schedule reference |
| `symptom` | `symptom`, `severity` (1–5) |
| `vet_note` | `assessment`, `recommendation` — vet-authored, authoritative timeline note |
| `life` | daily-life note — the required caption is the base `note`, optionally carrying attached `media_assets` ([ADR-0005](adr/0005-media-storage.md)). Backdatable like any log |

The `(1–5)` scales above are the **product** range, not an enforced one: `LogEntry.changeset/2`
validates each payload field's *type* (enum membership, number, boolean, string) and presence,
plus one range shared by every numeric field, 0–1,000,000. That range is a safety bound (a number
too large for a float would crash every page that renders it), not a clinical one: a `level` of
`99` is still accepted — tracked as hardening, not claimed as done. See [`glossary.md`](glossary.md) for the domain terms.

An entry also carries a denormalized `edit_count` (0–9). Each **real** edit refuses to
exceed nine (`{:error, :edit_limit}`), snapshots the entry's prior state, and increments the
count — see revisions below.

### `log_entry_revisions` (Logs.LogEntryRevision) — the edit audit trail

An immutable, append-only snapshot written on each real edit ([ADR-0009](adr/0009-log-edit-revisions.md)):
a `jsonb` `snapshot` of the entry as it stood *before* the edit (`type` + `data` + `note` +
`occurred_at` + `visibility`, never the share token), `edited_by_user_id` (audit ref) and its
insert time, plus a denormalized `pet_id` for scoping. Rows are never edited or deleted and
ride the parent entry's soft-delete. History uses the **same read authorization as the entry**
(any effective grant, private-entry and hidden-history rules apply).

### `media_assets` (Media.MediaAsset) — purified life-log media

Metadata for a purified photo/video attached to a `life` log ([ADR-0005](adr/0005-media-storage.md)):
`log_entry_id` (FK, cascade), a **denormalized `pet_id`** (the authorization anchor — there
is no `pet_id` in the serving URL to forge), `kind` (image/video), the magic-byte-validated
`content_type`, `byte_size`, uploader, optional caption. **The physical path is derived from
the id and never stored** (path-traversal-proof). Bytes are re-encoded/remuxed by ffmpeg to
strip EXIF/GPS/metadata and written under a configured `storage_dir` outside any served path.
Soft-deleted via `deleted_at`.

Purification runs **off the request path**, so the media row does *not* appear with the log:
`create_life_log/4` stages the raw upload and commits the entry together with one
`Media.PurifyWorker` job per file in a single transaction (an entry always gets its jobs; a
rolled-back entry leaves none). The worker inserts the `media_assets` row once the clean bytes
exist and re-broadcasts so the media appears live. **A `life` entry with no media yet is a
normal intermediate state** — a classified failure sends the uploader a `media_failed` bell
instead. Purify jobs run on their own `:media` Oban queue, so a slow encode cannot occupy the
shared `:default` slots that carry reminders and login mail (Web Push has its own `:push` queue).

### `avatars` (Media.Avatar) — profile images for users and pets

One row per owner ([ADR-0020](adr/0020-profile-images.md)), keyed by a **polymorphic**
`(owner_type, owner_id)` — `owner_type` is constrained to `user` / `pet` and carries a unique
index, so `Media.Avatars.set_avatar/5` upserts rather than accumulating. There is **no FK
navigation**: the pair spans two tables and is only ever resolved by the owning context,
matching the repo's audit-only id-column convention. `status` tracks the async purify
(`processing` → `ready` / `failed`), mirroring the media pipeline: the upload is staged, an
`AvatarPurifyWorker` is enqueued transactionally, and only a clean re-encode is stored — images
only, video rejected. Bytes live under a **separate owner-keyed keyspace**
(`storage_dir/avatars/<owner-key>`, disjoint from media ids) so the two can never collide.
Authorization differs by owner: setting a **user** avatar is self-only and reading it needs only
authentication; a **pet** avatar needs `:manage` to set and `:read` to view, IDOR-hidden like
any other pet resource.

### `medication_schedules` / `medication_doses` (Medications.*) — schedules + dose slots

A recurring medication plan and its materialized dose slots ([ADR-0019](adr/0019-medication-schedules-and-reminders.md)).
A **schedule** carries `medication_name`, `dose`, `times_of_day` (`time[]`), `interval_days`,
`start_date`/`end_date`, its own IANA `timezone`, `active`, `notes`, and an audit
`created_by_user_id`; soft-deleted via `deleted_at`. A **dose** is one durable slot per expected
time: `schedule_id` (FK), a **denormalized `pet_id`** (authorization anchor), `due_at` (UTC, from
the schedule's wall-clock time + `timezone`), `status` (`pending | given | skipped | missed`),
`given_at`, audit `recorded_by_user_id`, a `log_entry_id` link (the `medication` entry written on
give), and `reminded_at` (nudge de-dupe). A **unique `(schedule_id, due_at)`** index makes
materialization idempotent; a partial index over pending slots backs the reminder sweep. Marking a
dose given is an atomic `pending → given` claim (no double-dose).

### `vet_profiles` (Accounts.VetProfile) — veterinarian credential

At most **one** per user: `license_number`, `licensing_body`, `region`, `clinic_name`,
`specialty?`, `verification_status` (`pending` / `verified` / `rejected`), `verified_at?`,
`verified_by_admin_id?` (audit ref, no FK navigation). A (re)submission returns the profile to
`pending`. The per-pet `vet` role is granted only to a user with a **verified** profile —
enforced in `Pets.grant_access/3` on grant *and* re-grant — and a `vet` grant confers anything
only while the profile stays verified: a re-submission or rejection leaves it dormant, and a
re-verification restores it ([ADR-0012](adr/0012-vet-access-model.md)).

### `health_summary_reports` (Reports.HealthSummaryReport) — generated summary

Per pet: `period_start` / `period_end`, `generated_by_user_id` (audit ref), a `jsonb`
**`content`** snapshot (frozen at generation — pet descriptor + shareable entries, private
entries omitted, and the generator's `timezone`: the period is that zone's local days, rendered in
it for every reader; more than 5 000 entries is refused, not truncated), an optional `share_token_hash` (SHA-256 of the raw token, shown once) always
paired with `share_expires_at`, and `deleted_at` (soft-delete). Generation/sharing/deletion
require `:manage`; reading requires `:read`; the anonymous token path is gated only by an
unexpired, matching token. See [ADR-0012](adr/0012-vet-access-model.md).

### `notifications` (Notifications.Notification) — the bell feed

Per recipient: `user_id`, a `type` discriminator (`access_granted` / `access_revoked` /
`log_added` / `announcement` / `medication_due` / `media_failed` / `avatar_failed`), a `jsonb`
**`payload`** (denormalized snapshot — pet id/name,
actor label, role, log type + entry id, announcement title/body; the copy is *rendered* from
this at read time, never stored), `read_at?` (null = unread), and `deleted_at`. A partial index
on unread rows backs the badge count. See [ADR-0011](adr/0011-notifications-and-messaging.md).

### `conversations` / `conversation_participants` / `messages` (Messaging.*) — the mailbox

One `conversations` row per **unordered user pair** — stored as ordered `user_lo_id` <
`user_hi_id` columns (DB `CHECK` + unique index; the canonical pair key), plus a denormalized
`last_message_at`. Each `conversation_participants` row is one user's membership and carries the
per-participant **read cursor** `last_read_message_id` (a message is unread when its id is past it —
an id, because a second-resolution timestamp lost replies landing in the cursor's own second).
`messages` hold `conversation_id`, `sender_id` (audit ref, nilified on user deletion), and a
`body` capped at **2 000** characters (column + changeset). All three soft-delete via
`deleted_at`. Starting a conversation is gated by the **shared-pet rule**; thread access
requires participation. See [ADR-0011](adr/0011-notifications-and-messaging.md).

### `push_subscriptions` (Notifications.PushSubscription) — Web Push endpoints

Per browser/device: `user_id`, the push-service `endpoint` (browser-supplied — **SSRF-validated**
to a public HTTPS host before storage; globally unique), the subscriber's `p256dh` (65 B) + `auth`
(16 B) keys (raw binary, for RFC 8291 encryption), `user_agent?` (truncated to 255),
`session_token_hash?` (SHA-256 of the registering session's token — revoking that session releases
the row; every live row has one — those registered before the column were retired by a data
migration, and `upsert_push_subscription/3` requires the token), and `deleted_at` (a 410-gone endpoint is soft-deleted
on the next send). A soft-deleted row may be re-claimed by whoever next presents its endpoint.
At most 10 rows per user are live: registering past that retires the least-recently refreshed. See [ADR-0011](adr/0011-notifications-and-messaging.md) §Web Push.

### `settings` (Settings.Setting) — admin-managed system settings

A tiny global key/value store (`key` unique, `value` text) an administrator manages from
`/admin/settings`; ETS-cached for reads. Occupants: the Web Push VAPID keypair —
`vapid_public_key` (plain), `vapid_private_key_encrypted` (AES-256-GCM via `WebPush.VapidVault`,
keyed off `SECRET_KEY_BASE`), `vapid_subject`; `default_timezone`, the system default zone
([ADR-0018](adr/0018-timezone-display-policy.md)); and the ten **media upload limits**
resolved through `Media.Limits` — `media_max_image_bytes`, `media_max_video_bytes`, and the
min/max width/height pairs for images and videos ([ADR-0005](adr/0005-media-storage.md)).
A limit of `0` means *unbounded*; absent keys fall back to the built-in defaults, so the table
holds only what an admin has actually overridden. Independent of these, the purifier enforces a
fixed 50-megapixel frame ceiling and truncates animated gif/webp at 600 frames.

## Authorization logic

`Goodmao2.Pets.can?(pet, user, level)` where `level` ∈ `:read | :write | :manage`:

| Role | `:read` | `:write` | `:manage` |
|---|:---:|:---:|:---:|
| `owner` | ✅ | ✅ | ✅ |
| `co_caretaker` | ✅ | ✅ | — |
| `vet` | ✅ | ✅ (authors `vet_note`) | — |
| `viewer` | ✅ | — | — |

- **Pet CRUD, lifecycle, and grant management require `:manage`** (owner).
- **Log authoring requires `:write`**; `vet_note` additionally requires the `vet` role
  (enforced in `Logs`, the context boundary).
- **Editing or deleting an entry requires `:write` *and* being its recorder** — an owner
  short-circuits both (and so may delete a `vet_note` they cannot author). Recorder alone is
  not enough: a caretaker demoted to `viewer` keeps `recorded_by_user_id` on everything they
  logged, and capability is what withdraws their ability to change it.
- **The `vet` role is granted only to a verified `VetProfile`** (`Accounts.verified_vet?/1`),
  on grant *and* re-grant, and **counts only while it stays verified** (`PetAccess.effective/0`)
  ([ADR-0012](adr/0012-vet-access-model.md)).
- **Changing a log's `visibility` requires `owner`** (and creating a `public` entry does too);
  setting `public` mints a revocable share token (stored hashed + encrypted) — the sole anonymous read path
  (`Logs.fetch_entry_by_share_token/1`, `GET /entries/shared/:token`), [ADR-0004](adr/0004-log-visibility.md).
- `Pets.fetch_pet/3` returns `{:error, :not_found}` (never "forbidden") for pets the
  caller cannot access — **IDOR-hidden**.
- **Owner invariant:** creating a pet inserts the creator's `owner` grant in the same
  transaction; revoking/demoting/time-boxing the last *permanent* owner is refused (`{:error, :last_owner}`) —
  a time-boxed co-owner doesn't count, since it lapses on its own. A time-boxed granter cannot
  grant beyond its own term — no permanent grant, no later expiry (`{:error, :beyond_granter_term}`).

## Deferred / future entities

**Nothing is deferred at the schema level.** Every entity this section once held —
medication schedules & doses, log-edit revisions, `VetProfile`, `HealthSummaryReport`,
notifications, the mailbox, Web Push (ADR-0011 Stage 2), and profile images / media — has
shipped and is documented in the data model above
([ADR-0009](adr/0009-log-edit-revisions.md) /
[ADR-0011](adr/0011-notifications-and-messaging.md) /
[ADR-0012](adr/0012-vet-access-model.md) /
[ADR-0019](adr/0019-medication-schedules-and-reminders.md) /
[ADR-0005](adr/0005-media-storage.md) / [ADR-0020](adr/0020-profile-images.md)).

What remains open is **behaviour on the existing schema**, not new tables — per-pet display
timezones, medication snooze/escalation, notification digests, dose-history retention, and
media in shared reports. Those live in [`roadmap.md`](roadmap.md#open-deferred-from-v100)
§1–3, which (with the Baudrate backlog after it) is the list to read for what is not yet built.

## Web layer (`lib/goodmao2_web/`)

LiveViews under `live/pet_live/`: `Index` (active / past pets), `Form` (new & edit),
`Show` (QuickLog + live timeline + weight trend), `LogEntry` (a single entry: edit + revision
history, ADR-0009), `Access` (sharing/grants), `EndOfCare` (owner-only lifecycle), `Reports`
(generate/list/view health summaries, ADR-0012). `UserLive.VetProfile` (`/users/vet-profile`)
is the applicant's credential-submission page. `NotificationLive.Index` (`/notifications`) is
the bell feed, and `MessageLive.Index` / `MessageLive.Show` (`/messages`, `/messages/:id`) are
the mailbox inbox and thread (ADR-0011). Routes live in the `:require_authenticated_user`
live_session in `router.ex`.
The `Show` LiveView subscribes to the pet's PubSub topic and streams entries.

**Two-factor** ([ADR-0013](adr/0013-second-factor-authentication.md)):
`UserLive.TwoFactorSettings` (`/users/settings/two-factor`, sudo-gated) manages the
authenticator app, security keys, and recovery codes. The login-time challenge/setup pages
(`UserLive.TwoFactor`, `TwoFactorSetup`, `TwoFactorRecovery`) live in a **separate
`:two_factor` live_session** gated by the `:require_pending_2fa` on_mount — the user has passed
primary auth but holds **no session token yet**. `UserTwoFactorController`
(`POST /users/two-factor/{totp,recovery,webauthn,complete}`, `:browser` pipeline for CSRF)
re-verifies each factor authoritatively, throttles/locks out attempts, and only then issues the
token via `UserAuth.complete_2fa_login/2`. The `WebAuthn` JS hook (`assets/js/webauthn_hook.js`)
drives `navigator.credentials.create`/`get`, sharing base64url helpers with the Web Push hook.

Live **unread badges** in the nav come from a global `Goodmao2Web.UnreadBadges` `on_mount`
hook on that live_session: it assigns the counts and `attach_hook(:handle_info, …)` updates
them from PubSub in **every** authenticated LiveView without per-view code
([ADR-0011](adr/0011-notifications-and-messaging.md)).

**Session revocation.** Logging out, changing the password, or logging in by magic link
revokes session tokens, and every page open on a revoked session must leave at once.
`UserAuth.disconnect_sessions/1` (and `log_out_user/1`) first broadcasts `:session_revoked` on
`<live_socket_id>:revoked`; the `:require_authenticated` on_mount attaches a hook that re-checks
the token and redirects the page to the log-in page. The socket's `"disconnect"` broadcast
follows **1 s later** as the backstop. It cannot be the signal itself: since Phoenix 1.8.16 it
closes with code 1000, which LiveView's client answers with a 5–10 s delayed reload, and sent
together it would close the socket before any redirect got through.

`AdminLive` (`live/admin_live.ex`, `GET /admin`) is a separate `:require_admin`-gated
(plus `:require_admin_sudo`: a recent sign-in, re-checked on every event),
read-only site-overview surface for the sole administrator (user count, admin identity,
first-registration gate status), plus the **veterinarian-credential review queue** (verify /
reject pending `VetProfile`s). `AdminLive.Announcements` (`/admin/announcements`, same
`:require_admin` gate) composes an admin **announcement** broadcast to every user. Admin is a
global role only — it grants **no** access to pet data, so these pages read none.

Avatars are served by `AvatarController` at `GET /avatars/user/:id` and `/avatars/pet/:id`,
with the same hardening as media and authorization split by owner: a user avatar is visible to
any authenticated user, a pet avatar is `:read`-gated and IDOR-hidden. They render round-masked
through the shared `<.avatar>` component (initials fallback), and the nav avatar stays live via
the `UnreadBadges` on_mount hook. The upload offers a square crop — the `AvatarCropper` JS hook
reports a normalized selection which the purifier applies as an ffmpeg `crop` filter in the
same re-encode: advisory on the client, authoritative on the server.

Purified life-log media is served by `MediaController` at `GET /media/:id` (a dedicated
`:serve_media` pipeline — session + scope, no HTML negotiation), which re-applies the parent
log's read authorization, hides existence with `not_found`, sets hardened headers, and
supports `Range`. Uploads flow through LiveView `allow_upload` — `PetLive.Show` (QuickLog media
and the pet avatar), `PetLive.LogEntry` (media added to an existing entry), and
`UserLive.Settings` (the user avatar) — and never hand the browser a direct storage URL.

### Installable app (PWA)

GoodMao is installable to a phone's home screen. There is no ADR for this — it changes how the
app is delivered, not how it is built, and the one architectural question it raised (what may
be cached) was answered by *nothing*, below.
`priv/static/manifest.json` and its `any` + `maskable` icons are committed static files; the
root layout links the manifest and the iOS-only `apple-touch-icon` / `apple-mobile-web-app-*`
tags that Safari needs because it ignores the manifest entirely.

The service worker (`assets/js/service_worker.js`) is bundled by a **separate `service_worker`
esbuild profile** to `priv/static/service_worker.js` — the site root, so its scope can be `/` —
and is registered app-wide from `app.js`, not from the push hook, so a first-time visitor meets
the installability criteria on any page. It does two things: displays and routes Web Push
notifications (ADR-0011 Stage 2), and precaches `priv/static/offline.html` to answer a
navigation that fails with no connection. **No application page is ever cached** — every
GoodMao page is authenticated, per-viewer and live, and the worker's cache is shared across the
whole browser profile — and the fetch handler is scoped to navigations only, leaving assets,
the LiveView socket, and API calls untouched.

Installability is enforced by `test/goodmao2_web/pwa_test.exs` rather than by inspection,
because a browser that judges a site uninstallable reports nothing: the prompt simply never
appears. The suite fetches every icon path the manifest names, so a rename or a wrong path
fails the build instead of silently disabling installation.

`ReportController` serves an anonymous, print-friendly health summary at
`GET /reports/shared/:token` (the `:browser` pipeline, no authentication). It renders a report's
frozen snapshot only for an unexpired, matching share token — a bad, expired, or revoked token
is `not_found` (existence-hidden). The snapshot never contains private entries, so no per-pet
authorization is needed to render it.

### Conventions carried from `baudrate`

- **Accessibility-first:** every meaningful element carries a stable, semantic `id`/`class`
  (loop items derive an id from the record), for tooling, testing, and styling.
- **All user-visible copy through Gettext**, including flash messages and `aria-*`. Enum
  label translations and log summaries live in `Goodmao2Web.Helpers`.
- **`mix precommit`** (compile-warnings-as-errors + unused-deps + format + `credo --strict` +
  gettext check + dependency audits + Sobelow + test) is the gate.
- Tests mirror `lib/` under `test/`; contexts use `DataCase`, LiveViews use `ConnCase`.
