# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Read these first

- **`AGENTS.md`** — the authoritative Elixir/Phoenix/LiveView/Ecto coding rules for this
  repo, plus a **GoodMao section** stating the invariants to preserve (authorization
  boundary, one-table logs, soft-delete, a11y, Gettext). Follow it.
- **`doc/architecture.md`** — contexts, data model (incl. per-`type` log payload fields),
  authorization table, and deferred entities.
- **`doc/roadmap.md`** — the product vision, the structured-logging core principle, and
  what's shipped vs. intentionally deferred.
- **`doc/glossary.md`** — the shared product/domain vocabulary (and its Phoenix tech terms).
- **`doc/adr/`** — Architecture Decision Records: the *why* behind the invariants
  (resource-based authorization, structured one-table logging, scope-based/first-user-admin
  auth, pet-lifecycle, log-visibility, error-reporting, soft-delete, second-factor auth,
  localization, timezone display, medication schedules, the Rust native boundary, deferred
  media/revisions/notifications).
- **`doc/web-application-development-common-practices.md`** — product-agnostic engineering
  lessons (security/data-modeling/testing/ops/PWA), each with the failure mode behind it.

## Commands

```bash
mix setup                      # deps + create/migrate DB + seed demo data + build assets
mix phx.gen.cert               # ONE-TIME: self-signed dev TLS cert in priv/cert/ (git-ignored)
mix phx.server                 # dev server: http://localhost:4000 + https://localhost:4001 (mailbox: /dev/mailbox)
iex -S mix phx.server          # same, with a REPL

mix precommit                  # THE gate: compile --warnings-as-errors + deps.unlock --unused
                               # + format + credo --strict + gettext.extract --check-up-to-date
                               # + deps.audit + hex.audit + sobelow
                               # + test --warnings-as-errors (type-checker warnings fail in test/ too)
mix test                       # full suite (auto-creates/migrates the test DB)
mix test test/goodmao2/pets_test.exs           # one file
mix test test/goodmao2/pets_test.exs:42        # one test by line
mix test --failed                              # re-run last failures
mix dialyzer                   # Dialyzer vs the reviewed .dialyzer_ignore.exs baseline (CI `static`
                               # job; not in precommit). First run builds the PLT in priv/plts.

mix selenium.setup             # ONE-TIME: Selenium Server + GeckoDriver into tmp/ (git-ignored)
mix test.feature               # browser tests (Wallaby + Selenium/Firefox); excluded from `mix test`

mix ecto.gen.migration <name>  # ALWAYS generate migrations this way (correct timestamp)
mix ecto.migrate               # apply
mix ecto.reset                 # drop + recreate + migrate + seed
mix run priv/repo/seeds.exs    # re-seed (idempotent)

# i18n — after adding/changing any gettext() string:
mix gettext.extract && mix gettext.merge priv/gettext
```

**Two advisory databases, deliberately.** `deps.audit` (mix_audit) reads the
elixir-security-advisories repo; `hex.audit` reads hex.pm's own retirement + advisory data.
They do not agree — a HIGH bandit advisory was in hex.pm's and absent from mix_audit's, and
the gate passed on the vulnerable build. Keep both.

**`.tool-versions` is the only Erlang/Elixir pin.** Dev reads it through asdf, CI through
setup-beam's `version-file` (strict), and production through a `group_vars/all.yml` lookup
(provisioning) and the release commit's own copy (the `asdf exec` build, with a deploy
preflight that refuses a runtime the server lacks). Never restate a version anywhere else.
`Goodmao2.RuntimeVersionsTest` fails on drift, including the docs that name the versions, and
fails when the *running* runtime isn't the pinned one, so install the pin (`asdf install`)
before running tests.

**Dependabot** covers Hex, Cargo, `rust-toolchain.toml`, GitHub Actions, and the frontend
toolchain via **`assets/package.json` — a version manifest that is never installed**.
Moving esbuild/Tailwind (`config/config.exs`) or re-vendoring daisyUI means updating that
manifest too; `Goodmao2.AssetVersionsTest` fails on drift, which is also what keeps a
Dependabot PR red until the real pin moves. `rustler` is ignored (checked by hand alongside the crate).

**`priv/gettext/errors.pot` is maintained by hand.** `mix gettext.extract` only sees
`gettext()` calls, so it cannot find a changeset's `message:` option or an `add_error/3`
string — but `translate_error/1` routes every changeset error through the `errors` domain at
render time. Adding a custom validation message to a schema therefore means **adding its
msgid to `errors.pot` yourself**, then merging and translating; skip it and that message
silently renders in English in every locale. `test/goodmao2/locale_parity_test.exs` catches
the missing translation, not the missing msgid.

**Rust NIFs** ([ADR-0017](doc/adr/0017-rust-nif-native-boundary.md))**:** `Goodmao2.Native`
loads the `native/goodmao2_native` crate (Rustler), built automatically by `mix compile` — the
toolchain is pinned by `rust-toolchain.toml`, so a build host needs that Rust version (`rustup`
auto-installs it). Currently only a placeholder `add/2` — proven scaffolding for future
CPU-bound work. Each `#[rustler::nif]` is a thin wrapper over a plain function that the crate's
own `cargo test` covers; CI's `static` job runs that and `cargo clippy -D warnings`. `Cargo.lock` is committed; the built `priv/native/*.so` and `native/*/target/`
are git-ignored. Check the `rustler` crate and the `:rustler` dep in `mix.exs` together, but their
numbers need not match: crate 0.39 shipped with no Hex 0.39, the Elixir side being unchanged
(rusterlium/rustler#773). Since 0.39 the crate links `enif_*` directly on Linux, so a NIF wrapper
and `rustler::init!` are `#[cfg(not(test))]` — a `cargo test` executable cannot resolve them.

Postgres: dev and test both use a **`goodmao2`** role (password `goodmao2`) needing
`CREATEDB` — see `config/dev.exs` / `config/test.exs`. Demo logins after seeding:
`owner@example.com` / `vet@example.com`, both password `password1234!`.

## Architecture in one screen

GoodMao is a **single Phoenix/LiveView monolith** (no separate API/frontend). Domain
logic lives in ten contexts under `lib/goodmao2/` — `Accounts`, `Pets`, `Logs`,
`Medications`, `Media`, `Reports`, `Notifications`, `Settings`, `Timezone`, `Messaging`,
each described below; the web layer is thin LiveViews that call them.

- **`Accounts`** (`accounts.ex`) — `phx.gen.auth` scope-based auth (the caller is
  `socket.assigns.current_scope.user`), extended with a public `@handle`, `display_name`,
  and `is_admin` (the **first registered user** becomes the sole administrator —
  [ADR-0016](doc/adr/0016-scope-based-auth-and-first-user-admin.md)). Admin is a
  global role only; it grants **no access to pet data**. Also the **second-factor** core
  ([ADR-0013](doc/adr/0013-second-factor-authentication.md)): `Accounts.TwoFactor` (TOTP via
  `nimble_totp` + `eqrcode`, single-use HMAC-hashed recovery codes, single-window replay
  rejection at login via `totp_last_used_at` → `since:`, and `login_next_step/1`),
  `Accounts.WebAuthn` (FIDO2 security keys via `wax_`/`cbor`, sign-count regression enforced),
  the supervised single-use `Accounts.WebAuthnChallenges` ETS store, and `Accounts.TotpVault`
  (AES-256-GCM, keyed off `SECRET_KEY_BASE`). 2FA is **required for the admin**, opt-in for
  everyone else; secrets are encrypted/hashed at rest; security keys are **hard-deleted** (the
  soft-delete exception). The `:wax_` config (RP id/origin) lives in `config/{dev,test,runtime}.exs`.
  Abuse throttles are per-address ETS sliding windows: `Accounts.RegistrationRateLimiter`
  (registration + magic-link emails) and `Accounts.LoginRateLimiter` (email+password attempts,
  charged before bcrypt — a success refunds the counter, and the generic error adds no
  enumeration/lockout oracle — plus the **per-user second-factor budget**, charged before each
  factor is evaluated). **Every limiter's check-and-record is serialized through its owning
  process** (`GenServer.call`): an inline ETS read-then-insert let a parallel burst all pass at
  "limit − 1" and lost concurrent writes, so the cap was really "limit + concurrency". The pending
  session's own second-factor counter is cookie-held and resets on replay, so it bounds nothing
  alone. An
  email change is mailed off the request path too (`Accounts.request_email_change/2` →
  `EmailChangeWorker`), metered per *target* address by the registration limiter.
- **`Pets`** (`pets.ex`) — pets, `pet_accesses` grants, and the **resource-based
  authorization core** ([ADR-0014](doc/adr/0014-resource-based-authorization.md)). This is
  the security-critical module:
  - Authorization is *computed per request* from an **effective grant** (`status=active`
    AND not expired AND, for `vet`, a profile verified *now*), never global — stated once, in
    `PetAccess.effective/0`, which every effective-grant query (Pets, the fan-outs, the
    Messaging gate) composes on. Roles: `owner` / `co_caretaker` / `viewer` / `vet`;
    capability levels: `:read` / `:write` / `:manage`.
  - `Pets.can?(pet, user, level)` and `Pets.fetch_pet(user, id, require: level)` — the
    latter returns `{:error, :not_found}` for inaccessible pets (**IDOR-hidden**, never
    "forbidden").
  - Creating a pet inserts the creator's `owner` grant in the **same transaction**; the
    **≥1-owner invariant** is enforced on revoke, demote and time-box (`{:error, :last_owner}`),
    and only a **permanent** owner counts as the one left behind — a time-boxed co-owner lapses
    on its own, and counting it let a pet go ownerless the day it expired. For that to hold, a
    **time-boxed granter cannot grant beyond its own term** (`{:error, :beyond_granter_term}`):
    no permanent grant, no later expiry — or it could re-grant itself permanently, or make a
    second account a permanent owner.
  - `grant_access/3` resolves the grantee by `@handle` *or email* and must say whether it found
    one, which is an email-membership oracle; it is metered per granter by
    `Pets.GrantRateLimiter` (`grant_attempts_per_hour`), charged before the lookup.
  - Hiding a pet's history (ADR-0003) is its own `:manage`-only transition,
    `Pets.set_history_hidden/3` — `Pet.changeset/2` casts neither `history_hidden` nor the
    dormant `photo_url`, so the edit form cannot carry either.
- **`Logs`** (`logs.ex`) — structured entries + the timeline + **PubSub**
  ([ADR-0015](doc/adr/0015-structured-one-table-logging.md)). All entry types
  share **one `log_entries` table** with a `type` discriminator and a `jsonb` `data`
  payload; per-type field validation is in `LogEntry.changeset/2`. Entries are
  **soft-deleted** (`deleted_at`); every read filters `deleted_at IS NULL`. Writes re-check
  `Pets` capability at the context boundary (`vet_note` is vet-only; changing `visibility`
  is owner-only). **Editing and deleting both need `:write` *plus* being the recorder**
  (owner short-circuits, so an owner may delete a `vet_note` they cannot author) — recorder
  alone is not enough, because a caretaker demoted to `viewer` keeps `recorded_by_user_id`
  on everything they logged. Each edit/delete/share-expiry check runs on the entry **re-read
  `FOR UPDATE`** (live rows only), never the caller's struct; schedules, reports and media
  writes do the same. Setting an entry **`public`** (owner-only, on create *and* edit, timeline
  *and* media paths) mints an unguessable share token via `Logs.put_share_token/1`, stored
  **never in the clear** — `share_token_hash` (the lookup) + `share_token_encrypted`
  (`Logs.ShareTokenVault`, decrypted only for the owner's copy button via `Logs.share_token/1`);
  narrowing clears both. `fetch_entry_by_share_token/1` is the **sole anonymous read path** (still-public +
  unexpired `share_expires_at` + non-deleted + history not hidden, else existence-hidden) —
  [ADR-0004](doc/adr/0004-log-visibility.md). Each real edit snapshots the prior state into `log_entry_revisions`
  (append-only, edit-count-capped). `create/update/delete_entry` broadcast on the pet's
  topic so `PetLive.Show` streams live updates.
- **`Medications`** (`medications.ex`) — recurring medication **schedules** + materialized
  **dose** slots + reminders ([ADR-0019](doc/adr/0019-medication-schedules-and-reminders.md)).
  Each schedule stores its own IANA `timezone`; `materialize_doses/1` pre-creates one durable
  `medication_doses` row per upcoming slot (wall-clock → UTC, idempotent via a unique
  `(schedule_id, due_at)` index). A schedule holds at most 24 dose times a day and a pet at most
  50 live schedules (`max_schedules/0`); the sweep logs and skips a schedule that raises, since
  the reminders for every pet run after it in the same job. Marking a dose given is an **atomic `pending → given` claim**
  (TOCTOU-safe; second caller → `{:error, :already_recorded}`) that reuses the `medication`
  `log_entry` via `Logs.create_entry` — one timeline, no parallel history. Create/edit a schedule
  and give/skip a dose need **`:write`**; delete needs **`:manage`**. `Medications.ReminderWorker`
  (Oban cron, `*/15`) fills the horizon, ages overdue slots to `missed`, and fans out a
  **`medication_due`** bell + Web Push to effective `:write` caretakers, de-duped via `reminded_at`.
  **Hidden history hides medications too** — reads empty, writes refused, no reminders. A pet
  whose **care has ended** gets no new dose slots and no reminders (the schedules survive, as
  end-of-care is not a deletion).
  Web UI: `PetLive.Medications` (`/pets/:pet_id/medications`), linked from the pet page.
- **`Media`** (`media.ex`) — purified LifeLog photos/videos attached to `life` logs
  ([ADR-0005](doc/adr/0005-media-storage.md)). Purification runs **off the request path**:
  `create_life_log/4` **stages** the raw upload (`Media.Storage.stage/1`, a never-served
  `_staging` tree) and creates the entry immediately, enqueuing a **`Media.PurifyWorker`** (Oban)
  per file **transactionally**. The worker runs `Media.Purifier` (ffmpeg: magic-byte typing,
  EXIF/GPS stripped, images re-encoded with **alpha flattened onto opaque white**, codec
  allow-list + duration cap — the cap also enforced on output with `-t`, since a container's
  declared duration can lie — and every ffmpeg/ffprobe call pinned by `-format_whitelist` to
  the demuxers its magic bytes imply), then `attach_purified_asset/2` inserts the ready row + writes bytes
  and **re-broadcasts** so the media appears live; a classified failure sends the uploader a
  **`media_failed`** bell. So **a `life` entry with no media yet is a normal state**, not a bug.
  Purify jobs run on their own **`:media` Oban queue** and ffmpeg/ffprobe run under a hard
  wall-clock deadline (`System.cmd` has none) — one slow or hostile file must never occupy a
  `:default` slot, which is what carries medication reminders and login mail. Byte-size caps and min/max pixel dimensions (images *and* videos) are
  **admin-configurable** via `Media.Limits` (Settings-backed, `0` = unbounded; image floor ships
  640×480) and enforced in the purifier; the same size cap gates the LiveView upload. Two bounds
  are **not** configurable: a 50-megapixel frame ceiling (`Purifier.max_pixels/0` — a
  decompression bomb is tiny on disk, so the byte cap cannot catch it) and a 600-frame cap that
  truncates animated gif/webp. `Media.Storage`
  writes id-keyed opaque objects under a configured `storage_dir` (physical path never stored —
  traversal-proof), served IDOR-hidden per request. `Media.OrphanJanitor` (daily Oban cron →
  `delete_orphans/0`) reclaims stray objects + stale staged uploads. `Media.RateLimiter` throttles uploads.
  The per-entry media cap counts files **still queued** for purification too (re-checked under the
  entry's row lock), since a `life` entry's rows land asynchronously.
  - **`Media.Avatars`** — optional **profile images** for users and pets ([ADR-0020](doc/adr/0020-profile-images.md)),
    reusing the same `Purifier`/`Storage`/`Limits` primitives. One polymorphic `avatars` row per
    owner (`owner_type` ∈ {`user`,`pet`}, unique on `(owner_type, owner_id)`); `set_avatar/5` stages
    the upload and enqueues an **`AvatarPurifyWorker`** transactionally (images only — video
    rejected), which stores the clean bytes under a **separate owner-keyed keyspace**
    (`storage_dir/avatars/<owner-key>`, disjoint from media ids) and broadcasts. Setting a user
    avatar is **self-only**; a pet avatar needs **`:manage`**. Served by `AvatarController`
    (`/avatars/user/:id`, `/avatars/pet/:id`) with MediaController hardening — a user avatar is
    visible to any authenticated user, a pet avatar is **`:read`-gated & IDOR-hidden**. A failed
    purify sends an **`avatar_failed`** bell. Rendered round-masked by the shared `<.avatar>`
    component (initials fallback); the nav avatar stays live via the `UnreadBadges` on_mount hook.
    Uploads offer a **square crop**: the `AvatarCropper` JS hook reports a normalized
    `crop[x|y|w|h]` selection, which `set_avatar/5` sanitizes and the **purifier applies as an
    ffmpeg `crop` filter** in the same re-encode (advisory client-side, authoritative server-side).
- **`Reports`** (`reports.ex`) — generated **health summary reports**
  ([ADR-0012](doc/adr/0012-vet-access-model.md)). `generate_report/3` (`:manage`) freezes a
  `jsonb` `content` snapshot over a date range built from `Logs.shareable_entries/3`, which
  **excludes every `private` entry** so the snapshot is safe to share. The range is the
  generator's **local** days (`Timezone.resolve/1`), and that zone is frozen into the snapshot
  (`"timezone"`) so the period renders as entered to every reader (`period_timezone/1`); a period
  over `max_entries/0` (5 000) is refused with `:too_many_entries` rather than cut short.
  Reading needs `:read`;
  an optional **expiring** share link stores only the token's SHA-256 hash. Also:
  **`Accounts.VetProfile`** — the `vet` role is grantable only to a user with a **verified**
  profile (`Accounts.verified_vet?/1`), gated in `Pets.grant_access/3` on grant *and* re-grant,
  and **re-checked on every use**: a re-submission (back to `pending`) or a rejection leaves the
  grant in place but **dormant** — it confers nothing until the profile is verified again.
- **`Notifications`** (`notifications.ex`) — the in-site **bell feed** ([ADR-0011](doc/adr/0011-notifications-and-messaging.md)).
  Per-recipient rows keyed by `type` + a `jsonb` payload; **copy is rendered at read time**
  (`Goodmao2Web.Helpers.notification_summary/1`), never stored. Grant/revoke notify **inline**
  from `Pets`; `log_added` (respecting per-entry `visibility`) and admin `announcement`s fan out
  via **Oban** (`LogFanoutWorker` / `AnnouncementFanoutWorker`). Every change broadcasts the
  recomputed unread count over PubSub. **Web Push** (ADR-0011 Stage 2) rides the same rows:
  every bell row funnels through `create/3`, which enqueues a **`PushDispatchWorker`** when
  `WebPush.vapid_configured?/0`. The push goes out later than the row (a queue, retries), so a
  pet-scoped one **re-checks the recipient's access at send time** (`log_added` also the entry's
  visibility; `medication_due` `:write`) — only `access_revoked` and announcements skip it. `WebPush` hand-rolls RFC 8291/8188/8292 on `:crypto` (no
  external lib); `WebPush.SafeClient` is an **SSRF-safe, DNS-pinned** outbound client
  (private-range denylist incl. IPv4-mapped/NAT64) validating the browser-supplied `endpoint`
  at storage *and* send time, and **unpooled** — one connection per send through
  `WebPush.PinnedAdapter`, since Req keys a never-stopped pool (and atom) per hostname and the
  hostname is browser-supplied. The adapter states its whole TLS rule (`verify_peer`, the OS
  store, OTP's `partial_chain`, the HTTPS hostname match) rather than inherit Mint's, whose
  default handler skipped the hostname check before 1.12; `WebPush.VapidVault` AES-256-GCM-encrypts the VAPID private key
  (keyed off `SECRET_KEY_BASE`). Browsers subscribe via `PushSubscriptionController`
  (`/api/push-subscriptions`, CSRF + rate-limited, **at most 10 live per user** — registering past
  that retires the least-recently refreshed). Push jobs run on their own **`:push` Oban queue**
  and send to a user's subscriptions concurrently, each under its own deadline and isolated (a
  bad browser-supplied key fails that one send only): every endpoint is a host the browser
  named, and on `:default` a few slow ones could stall reminders and login mail site-wide.
  `service_worker.js` + `push_manager_hook.js`
  drive display and opt-in (on `/users/settings`). An endpoint belongs to the **device**, so each
  row records the hash of the session token that registered it: **revoking that session** (log-out,
  `UserAuth.disconnect_sessions/1`) releases it, a token change that keeps the device signed in
  rebinds it, and the settings page asks `POST /api/push-subscriptions/status` rather than trust
  the browser's own `getSubscription()`, which outlives a log-out.
- **`Settings`** (`settings.ex`) — a tiny admin-managed key/value system-settings store
  (ETS-cached via `Settings.Cache`), used for the **VAPID keypair**, the **system default
  timezone** (`default_timezone`), and the **media upload limits** (`media_*`, resolved through
  `Media.Limits`). An admin manages these on **`AdminLive.Settings`** (`/admin/settings`). Reads
  are unauthenticated; writes are admin-gated at the LiveView boundary.
- **`Timezone`** (`timezone.ex`) — timezone policy ([ADR-0018](doc/adr/0018-timezone-display-policy.md)).
  Times are stored **UTC** but resolved to an **active zone per viewer** — `resolve/1`:
  **user `timezone` preference → `Settings` `default_timezone` → `Etc/UTC`**. The active zone is
  process-scoped like Gettext locale (`put_current/1` / `current/0`), established by
  `Plugs.Timezone` (`:browser`, after scope fetch) and the `UserTimezone` `on_mount` (after the
  scope hook, in each authed live_session). `format_datetime/1`/`format_date/1` shift UTC → local;
  every `datetime-local` input (log `occurred_at`, end-of-care `ended_at`, grant `expires_at`)
  parses its wall-clock → UTC through **`Timezone.local_naive_to_utc/2`** — the single
  conversion every such input must go through — **before** the changeset, and prefills back to
  local via `Helpers.to_datetime_local/2`. Grants and end-of-care reach it via the shared
  `Helpers.put_local_datetime/4`; the QuickLog, single-entry, and report-expiry forms each
  still wrap it in their own local copy (a known duplication, not a behavioural difference). The
  calendar buckets by **local** day (`grid_range/1` over-fetches ±1 day). Backed by
  the pure-Elixir **`tz`** dep (no runtime HTTP; `config :elixir, :time_zone_database`). A user
  picks their zone on `/users/settings` (browser-prefilled via the `TimezoneDetect` hook).
- **`Messaging`** (`messaging.ex`) — private **1:1 mailbox** ([ADR-0011](doc/adr/0011-notifications-and-messaging.md)).
  One conversation per unordered user pair (canonical `user_lo_id < user_hi_id`, DB `CHECK` +
  unique index). **Shared-pet gate:** `start_conversation/2` is allowed only between users with
  an effective grant on a common pet, returning a uniform non-leaking `{:error, :cannot_message}`
  whether the recipient is unknown, self, or unshared — and **re-checked on every send**, so a
  thread goes read-only once the two stop sharing a pet; sends are also capped per user per hour
  (`Messaging.SendRateLimiter`). Thread reads require participation
  (existence-hidden `nil`/`:not_participant`); each participant has a **read cursor**
  (`last_read_message_id` — an id, since a second-resolution timestamp lost same-second replies); messages
  are capped at 2 000 codepoints and soft-deleted. A new message also **Web Push**es to the other
  participant (`send_message/3` → `MessagePushWorker` → `Notifications.push_to_user/2`), gated on
  `WebPush.vapid_configured?/0` — messages write no bell row, so this is their only push path.
  The push **names the sender and never carries the message text** (it shows on a locked
  screen), is tagged per conversation, and is sent only if the two still share a pet.

Web LiveViews (`lib/goodmao2_web/live/pet_live/`): `Index`, `Form` (new/edit), `Show`
(QuickLog + live filterable, page-sized timeline/calendar + weight trend), `LogEntry` (single entry:
edit + revision history + add/remove `life` media), `Access` (grant/revoke), `EndOfCare` (owner-only lifecycle),
`Reports` (generate/list/view health summaries). `UserLive.VetProfile` (`/users/vet-profile`)
submits vet credentials. **Two-factor** ([ADR-0013](doc/adr/0013-second-factor-authentication.md)):
`UserLive.TwoFactorSettings` (`/users/settings/two-factor`, sudo-gated) manages TOTP + security
keys + recovery codes; the login challenge/setup pages (`UserLive.TwoFactor`,
`TwoFactorSetup`, `TwoFactorRecovery`) live in the `:two_factor` live_session gated by the
`:require_pending_2fa` on_mount (the user has passed primary auth but holds **no session token
yet**); `UserTwoFactorController` authoritatively re-verifies each factor and only then issues the
token (`POST /users/two-factor/{totp,recovery,webauthn,complete}`). `NotificationLive.Index` (`/notifications`) is the bell feed;
`MessageLive.Index`/`Show` (`/messages`, `/messages/:id`) are the mailbox. Live nav **unread
badges** come from the global `Goodmao2Web.UnreadBadges` `on_mount` hook (`attach_hook`) on the
authenticated live_session — no per-LiveView code. `AdminLive` (`live/admin_live.ex`) is the
admin-only read-only `/admin` site overview **and** the vet-credential review queue;
`AdminLive.Announcements` (`/admin/announcements`) composes announcement broadcasts, and
`AdminLive.Settings` (`/admin/settings`) generates/manages the Web Push VAPID keys, the system
default timezone, and the media upload limits (`Media.Limits`). Every admin page also needs a
**recent sign-in** (`on_mount :require_admin_sudo`, after `:require_admin` so a non-admin is
still just sent home), re-checked on each event — the admin is the one account whose second
factor is mandatory, and a stolen remember-me session must not bypass it.
Upload channels exist only for a caller with the capability (`Helpers.allow_upload_if/4`), and
each save re-checks capability and the upload limiter (`Media.upload_precheck/2`) **before**
staging, so a refused upload is never copied.
They authorize in `mount` via `Pets.fetch_pet/3` and `push_navigate` on failure. Purified
media is served by `MediaController` at `GET /media/:id` (re-applies the parent log's read
authorization, IDOR-hidden, hardened headers, `Range` support), and anonymously for a `public`
entry by `MediaController.shared` at `GET /entries/shared/:token/media/:id` (token-gated, same
hardening); anonymous shared reports by `ReportController` at `GET /reports/shared/:token` and a
single anonymous **shared entry** by `SharedEntryController` at `GET /entries/shared/:token`
(both unexpired-token-gated, existence-hidden — [ADR-0004](doc/adr/0004-log-visibility.md)); Web
Push subscriptions by `PushSubscriptionController` (`POST`/`DELETE /api/push-subscriptions`,
through the `:browser` pipeline for CSRF, rate-limited). The owner manages an entry's share link
(copy URL, set/clear expiry) on `PetLive.LogEntry`; the `Clipboard` JS hook backs the copy button.
Routes are in the `:require_authenticated_user` `live_session` in `router.ex`. Shared view
helpers (enum-label translations, log summaries, clinical flags) are in
`lib/goodmao2_web/helpers.ex`; the health-report body + shared weight chart are in
`lib/goodmao2_web/components/report_components.ex` — all imported app-wide via `goodmao2_web.ex`.
The weight chart aggregates readings into one **daily-average** point per *local* day and
partitions its x-axis strictly by calendar day (faint x/y scale lines; per-day dots dropped past
~45 days; the sr-only data table evenly sampled for long histories), and reveals a point's
date/weight on click via the `WeightChart` JS hook (a native `<title>` gives the hover fallback in
the hook-less static report).

**Installable app (PWA).** `priv/static/manifest.json` + committed `any`/`maskable` icons, linked
from `root.html.heex` alongside the iOS-only `apple-touch-icon` / `apple-mobile-web-app-*` tags
(Safari ignores the manifest). The service worker is a **separate `service_worker` esbuild
profile** built to `priv/static/service_worker.js` — the **site root**, so its scope can be `/` —
registered app-wide from `app.js`, not from the push hook. It displays/routes Web Push and
precaches **only** `priv/static/offline.html`; **no application page is ever cached** (all
authenticated and per-viewer, and the cache is shared across the browser profile), and the fetch
handler is scoped to navigations. Anything new served from the site root must be added to **both**
`static_paths/0` and the nginx static `location` regex. Installability is pinned by
`test/goodmao2_web/pwa_test.exs` because a browser reports nothing when it judges a site
uninstallable — the prompt just never appears. Two JS hooks exist for the installed-app case:
`DisclosureState` keeps `<details>` panels open across LiveView patches (DOM-only state is
otherwise stripped by morphdom — it was collapsing the QuickLog panel mid-IME-composition), and
`reconnect_flash.js` holds the reconnect banners behind a 2s grace period so waking a phone
doesn't flash a connection error.

**Backups** ([ADR-0022](doc/adr/0022-backups-are-complete-folders.md)): `Goodmao2.Backup.Snapshots`,
called through `Goodmao2.Release` by a systemd timer and by the deploy before it migrates (Ansible
role `backup`); `scripts/pull-backups.sh` makes the off-host copies and trusts nothing the server names or writes (`test/scripts/pull_backups_test.exs`). A new kind of stored file
belongs under `MEDIA_STORAGE_DIR`, or it is not backed up; anything that must **not** be kept goes in
`_staging`. The tests need `pg_dump` and `psql` at least as new as the server, and `rsync`.

## Non-obvious conventions

- **End-of-care is a lifecycle status transition, not a deletion** — the pet record and
  its timeline are always preserved. `Index` separates active vs. past pets.
- **Do not hard-delete log entries**; stamp `deleted_at`. The only two hard-delete
  exceptions are security-key credentials and avatars, both recorded in
  [ADR-0008](doc/adr/0008-soft-delete.md); a third would need the same treatment.
- **Normalize an externally-supplied id through `Goodmao2.ID.normalize/1`** before it
  reaches a query. Route and socket params are strings, and handing Ecto a non-numeric one
  raises `Ecto.Query.CastError` — a 400 on the dead render, a crashed LiveView over the
  socket — instead of the existence-hiding "not found" every id lookup here promises. An
  oversized value parses fine and then overflows Postgres `bigint`, so the range is bounded
  too. `Pets.fetch_pet/3`, `Logs.get_entry/3`, and `Messaging.fetch_conversation/2` all do
  this at the context boundary, which covers their LiveView and controller callers.
- **Never render another user's email.** Where one user sees another (a conversation partner,
  an editor in an entry's history), label them with `Layouts.public_label/1` — handle, display
  name, or a generic "A GoodMao user". `Layouts.account_label/1` falls back to the email and is
  only for the account's own owner, the administrator, or an owner's grant list.
- **A LiveView must not crash on an expected condition** — a lapsed sudo window, a missing
  assign, a bad token. The crash report logs the client message being handled, i.e. the
  submitted form. Gate sudo with `{:require_sudo_mode, events}` (never `true = sudo_mode?`);
  `Goodmao2Web.CrashReportRedaction` (a primary logger filter installed ahead of Elixir's
  translator) strips event values and call arguments from what still crashes, as a backstop.
- **Security events are logged as `auth.*` / `accounts.*` lines** (failed/throttled logins,
  second-factor failures and lockouts, factor/credential/password/email changes), carrying ids
  and `UserAuth.client_ip/1` — never the password, code, token, or an attacker-supplied address.
  Token-bearing request paths (magic links, share links) log below production's `:info`
  (`Endpoint.request_log_level/1`) and nginx redacts them from its access log; send account
  email through `Accounts.request_login_link/1` (an Oban job), never inline on a request — and a
  public form's magic link through `request_login_link_for_email/2`, which does the same work
  (limiter + job) for an unknown address as for a registered one. Each password, email or
  second-factor change also mails the account a **security notice** (`notify_security_event/3`
  → `SecurityNoticeWorker`; an email change tells the address it *replaced*); no link, no token.
- Audit-only user references (`recorded_by_user_id`, `granted_by_user_id`,
  `created_by_user_id`) are plain id columns **without FK navigations** (deliberate — avoids
  multiple cascade paths).
- Every user-visible string goes through `gettext()`; keep `en` / `zh_TW` / `ja_JP` in
  sync. Every meaningful template element carries a stable semantic `id`/`class` (loop items
  derive an id from the record) — this is used by the LiveView tests.
- **Every route assigns a `page_title`** (localized, bare). The root layout's `<.live_title>`
  appends the ` · GoodMao` suffix *unconditionally*, so a page without a title renders
  `GoodMao · GoodMao`. Set it in `mount` (LiveView) or before `render/2` (controller), usually
  matching the page's `<.header>` text; never assign the bare brand as the title.
- **Browser tests are the only ones that run the client.** `test/goodmao2_web/features/`
  (`use Goodmao2Web.FeatureCase`, every test tagged `@moduletag :feature`) drives a real
  Firefox through Wallaby + Selenium. Everything else — including every LiveView test — talks
  to the LiveView process and never loads a page, so a `phx-hook` that throws, a hook name
  that was never registered, or a `<select>` whose default differs from the server's fallback
  all pass the whole suite while the page is wrong in a browser. `js_errors_test.exs` crawls
  every signed-in page and fails on any `window` error, unhandled rejection, `console.error`
  or `phx-error`; add new routes to its path list. They are **excluded from `mix test` and
  from `precommit`** (the gate has to run without a browser) — run `mix test.feature`, after
  `mix selenium.setup` once. That task pins both downloads by SHA-256 and builds GeckoDriver
  from its source crate, because the 0.37.x release binaries are signed by a Mozilla subkey
  revoked as compromised. Selenium listens on **4445**, not its default 4444, so a server
  another checkout started cannot be mistakenly reused (a health check cannot tell whether it
  has *this* project's GeckoDriver on its PATH).
- **A revoked session's pages leave through a LiveView redirect, not the socket close.** Since
  Phoenix 1.8.16 (PR 6880) the `"disconnect"` broadcast closes the socket with code 1000, which
  LiveView's client (still, as of 1.2.18) answers with a reload after a 5–10 s random delay, so a
  browser whose session was revoked (logout, password change, magic-link login) would linger on a
  dead page. `UserAuth.revoke_live_session/1` therefore broadcasts `:session_revoked` on
  `<live_socket_id>:revoked` first; the hook `on_mount :require_authenticated` attaches re-checks
  the token and redirects to the log-in page; the `"disconnect"` follows **1 s later** as the
  backstop (sent together, it reaches the socket process first and the redirect is lost). Only
  revocations may call `disconnect_sessions/1`. Gates: `features/session_revocation_test.exs`
  and `features/reconnect_test.exs` (which drops the socket by killing its process, the way a
  deploy or lost network does).
- Tests mirror `lib/` under `test/`: `use Goodmao2.DataCase` for contexts, `use
  Goodmao2Web.ConnCase` (+ `setup :register_and_log_in_user`) for LiveViews. Pet/log test
  data comes from `Goodmao2.PetsFixtures`.

### Gates

Acceptance tests that guard a rule for the whole codebase rather than one feature. A new
surface of the kind a gate covers goes **into** the gate (its path list, its fixture), so the
gate's coverage never rots. Each is named where its rule is stated above.

| Rule | Gate |
|---|---|
| Every string translated; no fuzzy; `en` blank; bindings match; `errors.pot` merged | `test/goodmao2/locale_parity_test.exs` |
| No duplicate `id` on a rendered page; no literal `id` on a `:for`; `app.css` targets semantic selectors | `test/goodmao2_web/semantic_anchors_test.exs` |
| The ADR index agrees with every record's Status line and every ADR link resolves | `test/doc/adr_index_test.exs` |
| Every route sets a `page_title`; the manifest, icons and service worker stay installable | `test/goodmao2_web/pwa_test.exs`, `page_controller_test.exs` |
| nginx serves exactly the static paths the app exposes | `test/goodmao2/nginx_static_paths_test.exs` |
| The app sets every security header but HSTS, once; responses outside any pipeline get `Plugs.BaselineSecurityHeaders` | `test/goodmao2_web/security_headers_test.exs` |
| Root tasks trust no path another account can swap; downloads have checksums; the database role cannot create databases | `test/goodmao2/ansible_privilege_test.exs` |
| No JavaScript error, unknown hook or `phx-error` on any page (browser) | `features/js_errors_test.exs` |
| No page scrolls sideways; every menu opens inside the viewport, both themes, phone and desktop (browser) | `features/layout_test.exs` |
| A dropped socket reconnects and resubscribes; a revoked session's page leaves at once (browser) | `features/reconnect_test.exs`, `features/session_revocation_test.exs` |

The browser gates run under `mix test.feature`, not `precommit`; the release checklist
runs both.
