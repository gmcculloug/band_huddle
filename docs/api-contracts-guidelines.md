# API Contracts Guidelines — Band Huddle

## 1. Two API Surfaces

Band Huddle exposes two distinct API surfaces. Every new endpoint must belong to exactly one.

| Surface | Path prefix | Auth mechanism | Guard helper | Primary consumer |
|---------|-------------|----------------|--------------|------------------|
| **Session API** | `/api/*` and `/api/auth/*` | Cookie session (`session[:user_id]`) | `require_login` | Web front-end (AJAX calls from ERB pages) |
| **Mobile JWT API** | `/api/mobile/v1/*` (canonical); `/api/mobile/*` aliases to v1 | `Authorization: Bearer <access_token>` | `require_api_auth` | Native mobile clients |

**Rules:**

- Place session-based endpoints in `lib/routes/api.rb` (or `lib/routes/authentication.rb` for `/api/auth/*` session endpoints).
- Place JWT endpoints in `lib/routes/mobile_api.rb`.
- Prefer not mixing auth mechanisms within a single route file. All data routes in `mobile_api.rb` use `require_api_auth`: unauthenticated callers get a 401 JSON body, which is what a native client needs. Never use `require_login` in `mobile_api.rb` — it redirects to `/login` (HTML), which native HTTP clients cannot handle.
- `require_login` redirects unauthenticated users to `/login` (suitable for web). `require_api_auth` halts with a 401 JSON body (suitable for API clients). Choose the correct one based on the required behavior.

## 2. Authentication Headers (Mobile JWT)

Mobile clients authenticate via the `Authorization` header:

```
Authorization: Bearer <access_token>
```

- Obtain tokens via `POST /api/mobile/auth/token` with `username` and `password` params.
- `GET /api/mobile/auth/validate` returns `{ valid, user, bands, current_band }` — `bands` carries `[{ id, name, role }]` so JWT-only clients can restore band state after a cold start without touching session routes.
- Response includes `access_token`, `refresh_token`, `expires_in` (seconds), and `token_type: "Bearer"`.
- OAuth users obtain tokens via `POST /api/mobile/auth/oauth` with `provider` (`google` or `apple`) and the provider's `id_token` obtained through the native SDK (Sign in with Apple / Google — no webview cookie flows). Optional: `account_creation_code` (first-time registration), `device_id`, `device_type`. The server verifies the ID token against the provider's published JWKS — signature, issuer, audience, expiry — and returns the same response shape as `/auth/token`. Responses: existing linked identity → `200`; invalid/expired/forged provider token → `401`; new identity without a valid account creation code → `403`; verified email matching a password account (link it on the web first) or unverified email collision → `409`. GitHub has no native ID-token flow and is not accepted here.
- Refresh via `POST /api/mobile/auth/refresh` with `refresh_token` param. Refresh rotates: the response carries a new `refresh_token` and the presented one is revoked — clients must persist the new token on every refresh.
- Logout via `POST /api/mobile/auth/revoke` with `refresh_token` (this device; idempotent) or `revoke_all=true` plus a Bearer access token (all devices).
- Auth endpoints throttle brute force (see docs/security-guidelines.md section 8): repeated failures return `429` with a `Retry-After` header and a JSON `error`; the web `/login` renders the error page instead.
- Access tokens expire in 1 hour (configurable via `JWT_ACCESS_TOKEN_EXPIRY`). Refresh tokens expire in 30 days (`JWT_REFRESH_TOKEN_EXPIRY`).
- The `user_from_jwt_token` helper in `ApplicationHelpers` extracts the user transparently; `current_user` works for both session and JWT flows.

### Request bodies and band selection

- All `/api/mobile/*` POST/PUT endpoints accept both `application/json` and form-encoded request bodies. Route path params and query string values take precedence over JSON body values. Malformed JSON is rejected with `400 {"error": "Invalid JSON body"}`.
- Mobile clients hold band state client-side and send `band_id` (query string or JSON body) on data requests. A `band_id` outside the user's membership returns `403 {"error": "Access denied to this band"}`.
- Without `band_id`, the server resolves the band from the session (cookie-based clients), then the user's last selected band, then their first band — the same band `POST /api/mobile/auth/token` reports as `current_band`.

## 3. Session API Authentication

Session-based auth endpoints live under `/api/auth/*`:

- `POST /api/auth/login` — sets session cookie, returns user + bands JSON.
- `GET /api/auth/session` — validates current session.
- `POST /api/auth/logout` — clears session.
- `GET /api/auth/user` — returns current user with band details.
- `POST /api/auth/switch_band` — switches active band in session.

These depend on the cookie session, not JWT. `GET /api/auth/user` and `POST /api/auth/switch_band` are guarded with `require_login`; `POST /api/auth/login`, `GET /api/auth/session`, and `POST /api/auth/logout` are unguarded by design (they handle unauthenticated callers themselves).

## 4. Response Envelope Shapes

The codebase uses two response shapes depending on the surface. Follow the existing pattern exactly.

**Session API (`/api/*`) — read (GET) endpoints:** Simple read endpoints in `api.rb` return data directly at the top level with no wrapping envelope.

```json
[
  { "id": 1, "title": "Song Title", "artist": "Artist" }
]
```

**Session API (`/api/*`) — mutation (POST/PUT/DELETE) and auth (`/api/auth/*`) endpoints:** Use a `{ "success": true/false, "data": ... }` envelope, consistent with the mobile API mutation shape.

```json
{
  "success": true,
  "data": { "id": 1, "title": "..." }
}
```

**Mobile API (`/api/mobile/*`):** Wraps data in `{ "data": ..., "meta": ... }`.

```json
{
  "data": { ... },
  "meta": {
    "total_count": 42,
    "page": 1,
    "per_page": 20,
    "total_pages": 3,
    "last_modified": "2025-01-15T12:00:00Z"
  }
}
```

**Mutation success responses** (POST/PUT/DELETE on mobile API) use:

```json
{
  "success": true,
  "data": { "id": 1, "title": "...", "created_at": "..." }
}
```

**Rule:** Never add a `meta` block to session API endpoints. Never omit the `data`/`meta` wrapper from mobile API list endpoints.

## 5. Error Response Format

All API errors (both surfaces) use a consistent shape:

```json
{ "error": "Human-readable error message" }
```

For validation failures (422), add a `details` array:

```json
{ "error": "Validation failed", "details": ["Title can't be blank"] }
```

For auth failures from `require_api_auth`:

```json
{ "error": "Authentication required", "code": "UNAUTHORIZED" }
```

**HTTP status codes used in the codebase:**

| Code | Meaning | When to use |
|------|---------|-------------|
| 200 | OK | Successful GET, PUT, POST, DELETE |
| 400 | Bad Request | Missing required params, no band selected, invalid format |
| 401 | Unauthorized | Invalid credentials or expired token/session |
| 403 | Forbidden | Access denied (e.g., wrong band) |
| 404 | Not Found | `ActiveRecord::RecordNotFound` |
| 422 | Unprocessable | Model validation failure |
| 500 | Server Error | Unexpected exceptions (generic message, no stack trace) |

**Rule:** Never expose internal error messages or stack traces in 500 responses. Use generic messages like `"Failed to fetch gigs"`.

## 6. Pagination

Pagination is used only on mobile API list endpoints (`/api/mobile/gigs`, `/api/mobile/songs`).

**Query parameters:**

- `page` — 1-indexed page number (default: `1`; non-positive values clamp to `1`)
- `per_page` — items per page (default: `20`, clamped to 1–50)

**Meta block shape:**

```json
"meta": {
  "total_count": 100,
  "page": 2,
  "per_page": 20,
  "total_pages": 5,
  "last_modified": "2025-01-15T12:00:00Z"
}
```

**Rules:**

- Clamp `page` to a minimum of 1 and `per_page` to 1–50 before computing the offset: `[(params[:page] || 1).to_i, 1].max` and `[[value, 1].max, 50].min`. An unclamped `page` of 0 makes `(page - 1) * per_page` negative, which PostgreSQL rejects with a 500.
- Use `limit`/`offset` for pagination (not cursor-based).
- Include `last_modified` in meta from `maximum(:updated_at)`.
- Session API endpoints (`/api/*`) do not paginate; they return full collections.
- `GET /api/mobile/v1/songs/library` is deliberately unpaginated like the session collections: it exists so mobile clients can pull the entire library (lyrics included, which the paginated list omits) for offline caching in a single request. A band's library is a bounded collection; it carries `total_count` and `last_modified` in meta but no `page`/`per_page`/`total_pages`.

## 7. Delta-Sync Endpoints

The mobile sync system provides two endpoints:

- `GET /api/mobile/sync/manifest` — returns `last_modified` timestamps and `counts` per resource type for the current band (songs/venues count active records only) plus `pending_deletions` (undrained tombstones).
- `GET /api/mobile/sync/delta?since=<ISO8601>` — returns records updated after `since` (defaults to 24 hours ago). Hard-capped at 100 gigs, 100 songs, 100 practices, 50 venues per response; a response that hits any cap is flagged `truncated` (see below).

Records in `changes` include an `action` field (currently always `"update"`). Both endpoints wrap responses in `{ "data": ... }`.

### Deletion propagation (tombstones)

Hard-deleted gigs and practices and archived or destroyed songs/venues never appear in `changes` — clients learn about them from the `deletions` array, backed by the `sync_deletions` table:

- Gig destroy → one tombstone for the gig's band.
- Song archive or destroy → one tombstone per band sharing the song (songs are many-to-many via `songs_bands`; archive is global, and the tombstones mirror that quirk).
- Venue archive or destroy → one tombstone for the venue's band.
- Practice destroy → one tombstone for the practice's band.
- Unarchive removes the tombstone — the record re-enters via `changes` on its next update.

```json
{
  "data": {
    "since": "2026-12-22T10:00:00Z",
    "generated_at": "2026-12-22T10:05:00Z",
    "full_sync_required": false,
    "truncated": false,
    "changes": {
      "gigs": [{ "id": 1, "name": "...", "action": "update" }],
      "songs": [{ "id": 2, "title": "...", "action": "update" }],
      "venues": [{ "id": 3, "name": "...", "action": "update" }],
      "practices": [{ "id": 4, "title": "...", "status": "active", "action": "update" }]
    },
    "deletions": [
      { "resource_type": "practice", "resource_id": 42, "deleted_at": "2026-12-21T09:00:00Z" }
    ]
  }
}
```

**Rules:**

- Always include `generated_at` (ISO 8601) in sync responses.
- Parse `since` with `Time.parse` and rescue `ArgumentError` with a 400.
- Guard both endpoints with `require_api_auth` (they are mobile JWT endpoints) and check `current_band` presence.
- Apply updates before deletions: if a resource appears in both `changes` and `deletions` in one response, the deletion wins — the client purges it.
- `changes` for songs and venues include active records only (`.active` scope); archived records surface exclusively as deletions. Practices have no archived state — they are hard-deleted and surface as `practice` tombstones.
- Tombstones are retained for 30 days, then pruned. When `since` predates the retention window the response sets `full_sync_required: true` — discard local state and resync from scratch instead of applying the delta.
- **Truncation (#38):** when any `changes` section hits its cap the response sets `truncated: true` **and** `full_sync_required: true`. The capped section still carries its first N records (legacy clients see no shape change), but a truncated delta must **not** be applied and must **not** advance the client's anchor to `generated_at` — records past the cap have `updated_at` older than that anchor and would strand forever. Purge local state and resync from scratch instead; the response's `truncated` flag distinguishes this from the tombstone-floor cause (which reports `truncated: false`). Realistic triggers: bulk song imports, season-setup gig sprees, venue archive/unarchive cleanups, RSVP storms.

## 8. Gig Mode Endpoints (Live Updates / Polling)

Gig Mode — the live-performance view — is mobile-surface only. It moved from the session surface (issue #21); the old `/api/gigs/:id/...` session routes no longer exist.

| Endpoint | Purpose |
|---|---|
| `GET /api/mobile/v1/gigs/:id/gig_mode` | Full gig data: sets, songs with per-band `practice_state`, transitions, `display_key`/`tempo_display`/`duration_seconds` helpers |
| `POST /api/mobile/v1/gigs/:gig_id/songs/:song_id/practice_state` | Toggle a song's practice state for the current band (`practice_state` boolean in the body) |
| `GET /api/mobile/v1/gigs/:id/live_updates?since=<ISO8601>` | Poll for practice-state changes since a timestamp (defaults to 5 minutes ago) |
| `GET /api/mobile/v1/gigs/:id/navigation` | Set/song positions for navigation |

All four require `require_api_auth` and an explicit `band_id` (or the mobile band fallback chain). The `practice_state` values are per-band, stored on the `songs_bands` join record.

`live_updates` response shape:

```json
{
  "data": {
    "gig_id": 1,
    "since": "...",
    "updates": [...],
    "generated_at": "..."
  }
}
```

## 9. Date and Time Formatting

- Dates: `strftime('%Y-%m-%d')` — always `YYYY-MM-DD`.
- Times: `strftime('%H:%M')` — always `HH:MM` (24-hour).
- Mobile gig payloads additionally expose `start_time_utc` / `end_time_utc` (`.utc.iso8601`) so native clients can convert to device timezone client-side; the legacy `%H:%M` fields are UTC wall time and stay for backward compatibility.
- Timestamps: `.iso8601` — always ISO 8601 with timezone.
- Duration strings: `"M:SS"` format (e.g., `"4:54"`).

**Rule:** Never return raw ActiveRecord datetime objects. Always format before serialization.

## 10. Band Scoping

All data access must be scoped to the current band using `filter_by_current_band(ModelClass)`. This helper handles the join logic per model type:

- `Song` — joins through `bands` (many-to-many).
- `Gig`, `Venue`, `Practice` — filters by `band: current_band` (belongs_to).

**Rules:**

- Never query models without band scoping in API routes.
- Always check `current_band` presence before querying; return 400 with `"No band selected"` if nil.
- For mobile create endpoints, use `current_band.gigs.build(...)` to auto-associate.
- On mobile endpoints, the current band resolves from an explicit `band_id` request param first (see Section 2); a non-member `band_id` must return 403, not an empty 200.

## 11. API Versioning and Backward Compatibility

### Versioning decision (issue #18, recorded 2026-12-21)

The mobile API is versioned by **path prefix**: `/api/mobile/v1/*` is the
canonical base path. This was chosen over `Accept: application/vnd.bandhuddle.v1+json`
header negotiation — simpler to implement in Sinatra, explicit in logs and
cache keys, and obvious in client code.

- **New native clients must target `/api/mobile/v1/*`.** The iOS client work (#20, #22, #23) wires against v1 paths.
- The unversioned `/api/mobile/*` paths **alias to v1** during the transition and serve identical responses. The alias is a before-filter path rewrite in `lib/routes/mobile_api.rb`: routes are defined once, unversioned, and both paths serve them. New routes inherit the versioned prefix automatically — define them unversioned, do not duplicate route definitions.
- The unversioned alias is temporary. It may be removed once every shipped client targets v1; removal is a breaking change, so announce it on the v1 surface first (e.g. a deprecation field in `meta`), then remove.
- Unknown versions (e.g. `/api/mobile/v2/*`) and unknown paths under `/api/mobile/` return a JSON 404 (`{"error": "...", "code": "NOT_FOUND"}`) — never the web app's HTML 404.
- Breaking changes are only made by introducing `/api/mobile/v2/*`; v1 then freezes at its compatibility level. Within a version, follow the additive rules below.
- The session API (`/api/*`, `/api/auth/*`) is not versioned: it is consumed by in-app JavaScript that ships with the server, so compatibility is implicit.

### Backward compatibility rules

- Session API endpoints are consumed by in-app JavaScript. Changing their shape breaks the web UI immediately.
- Mobile API endpoints are consumed by native apps that may not update promptly.
- Never remove or rename existing response fields. Add new fields alongside existing ones.
- The `display_key` and `tempo_display` fields on `GET /api/mobile/v1/gigs/:id/gig_mode` demonstrate the pattern: add computed convenience fields rather than changing raw field names.
- When deprecating a field, keep it in responses for at least two release cycles.

## 12. Adding a New API Endpoint Checklist

1. Choose the correct surface (session vs. mobile JWT).
2. Place the route in the correct file (`api.rb` vs. `mobile_api.rb`). Define mobile routes at the unversioned `/api/mobile/*` path — the v1 rewrite serves them at `/api/mobile/v1/*` automatically; never duplicate the route definition.
3. Use the correct auth guard (`require_login` vs. `require_api_auth`).
4. Set `content_type :json` at the top of the route block.
5. Scope all queries through `filter_by_current_band`.
6. Use the correct response envelope (bare vs. `data`/`meta` wrapper).
7. Rescue `ActiveRecord::RecordNotFound` with 404 and generic errors with 500.
8. Format all dates/times consistently per Section 9.
9. Add pagination if it is a mobile list endpoint.
10. Include `updated_at` (ISO 8601) on resource objects to support delta sync.
11. Write request specs in `spec/requests/`.

## 13. Route File Organization

Each route file is a `Sinatra::Base` subclass mounted via `use` in `app.rb`:

```ruby
class Routes::MobileAPI < Sinatra::Base
  helpers ApplicationHelpers
  # routes...
end
```

Group routes by section with comment banners:

```ruby
# ============================================================================
# MOBILE SONGS API
# ============================================================================
```

Keep private helper methods at the bottom of the class. If a helper is shared across surfaces, place it in `lib/helpers/application_helpers.rb`.

## 14. Mobile v1 Endpoint Catalog (Parity Plan)

Decision (#19): the iOS app is a **full-featured client**, not a read-only companion. Every web feature gets a mobile JWT equivalent unless explicitly deferred. This catalog is the single source of truth for the target `/api/mobile/v1` surface — each feature ticket below updates its rows from **planned** to **shipped** as it lands.

All endpoints follow the rules in this document: `require_api_auth`, client-supplied `band_id` (session fallback), `{ data:, meta: }` envelope, `filter_by_current_band` scoping, paginated lists (§6), `updated_at` on payloads. New endpoints are **additive to v1** (§11) — breaking changes go to `/api/mobile/v2/*`.

### Shipped

| Area | Endpoints |
|---|---|
| Auth (#14–#16) | `POST /auth/token`, `POST /auth/oauth`, `POST /auth/refresh`, `POST /auth/revoke`, `GET /auth/validate` |
| Signup (#34) | `POST /auth/signup` |
| Gigs | `GET /gigs`, `GET /gigs/:id`, `POST /gigs`, `PUT /gigs/:id`, `DELETE /gigs/:id` |
| Setlists (#27) | `POST /gigs/:id/songs`, `DELETE /gigs/:id/songs/:gig_song_id`, `POST /gigs/:id/songs/reorder`, `PATCH /gigs/:id/songs/:gig_song_id/transition`, `POST /gigs/:id/setlist/copy_from` |
| Gig Mode (#21) | `GET /gigs/:id/gig_mode`, `GET /gigs/:id/live_updates`, `GET /gigs/:id/navigation`, `POST /gigs/:gig_id/songs/:song_id/practice_state` |
| Songs | `GET /songs`, `GET /songs/library`, `GET /songs/:id`, `POST /songs`, `PUT /songs/:id` |
| Recommendations (#35) | `GET /song_recommendations`, `POST /song_recommendations/:id/approve`, `POST /song_recommendations/:id/reject` |
| Venues | `GET /venues`, `GET /venues/:id`, `POST /venues`, `PUT /venues/:id`, `POST /venues/:id/archive`, `POST /venues/:id/unarchive`, `DELETE /venues/:id` |
| Practices (#29) | `GET /practices?scope=upcoming\|past`, `POST /practices`, `GET /practices/:id`, `PUT /practices/:id`, `DELETE /practices/:id`, `POST /practices/:id/availability`, `POST /practices/:id/finalize`, `POST /practices/:id/reopen` |
| Calendar (#30) | `GET /calendar?start=&end=`, `GET /blackout_dates?start=&end=`, `POST /blackout_dates`, `POST /blackout_dates/bulk`, `DELETE /blackout_dates/bulk`, `DELETE /blackout_dates/:date` |
| Bands (#31) | `GET /bands`, `POST /bands`, `GET /bands/:id`, `PUT /bands/:id`, `DELETE /bands/:id`, `POST /bands/:id/members`, `DELETE /bands/:id/members/:user_id`, `PATCH /bands/:id/members/:user_id`, `POST /bands/:id/transfer_ownership`, `POST /bands/:id/copy_songs` |
| Band settings (#32) | `PUT /bands/:id/settings/google_calendar`, `POST /bands/:id/google_calendar/test`, `POST /bands/:id/google_calendar/sync`, `PUT /bands/:id/settings/public_schedule`, `PUT /bands/:id/settings/public_songs`, `PUT /bands/:id/settings/social_media` |
| Profile / account (#33) | `GET /profile`, `PUT /profile`, `POST /profile/change_password`, `PUT /profile/settings/public`, `GET /profile/slug_availability`, `DELETE /account` |
| Sync (#17) | `GET /sync/manifest`, `GET /sync/delta` (tombstone `deletions`, `full_sync_required`, `truncated` → purge + resync) |

#### Setlist write semantics (#27)

Every setlist write returns the full updated setlist in `data` (same `sets` shape as `GET /gigs/:id`, with `gig_song_id` per row) and bumps the gig's `updated_at` so `/sync/delta` picks the gig up.

- `POST /gigs/:id/songs` — `set_number` defaults to 1, `position` defaults to the end of that set; an explicit position inserts and shifts later rows down.
- `POST /gigs/:id/songs/reorder` — full replacement (web `update_songs` semantics): `items` **is** the setlist. Rows are addressed by `gig_song_id` and recreated with new ids; the response carries the new ones. Transition flags carry over; positions run 1..n in item order within each set. All-or-nothing.
- `PATCH /gigs/:id/songs/:gig_song_id/transition` — `has_transition` required; `transition_type` / `transition_notes` / `transition_timing` are written when their keys are present (blank clears) and left untouched when absent. The last song in a set cannot carry a transition — forced off, mirroring web `toggle_transition`.
- `POST /gigs/:id/setlist/copy_from` — both gigs must be in the current band (a cross-band source is a 404); the target must have no songs; transitions are not copied (web `copy_to_gig` parity).

#### Venue write semantics (#28)

Mirrors the web venue form: `name`, `location`, `contact_name`, `phone_number` required; `website`, `map_url`, `notes` optional. Every write returns the full venue payload in `data` (same shape as `GET /venues/:id` plus `archived` / `archived_at`) so the client updates its cache without a refetch.

- `POST /venues` — creates in the band from `band_id`; 422 with `details` on validation failures (including the http/https URL check on `website`/`map_url`).
- `PUT /venues/:id` — partial update: fields whose keys are present are written (blank clears an optional field, 422s a required one); absent fields are left untouched.
- `POST /venues/:id/archive` / `POST /venues/:id/unarchive` — soft-delete toggle; tombstones are recorded/cleared by the #17 model hooks, and `updated_at` bumps so `/sync/delta` reports the change. Archived venues drop out of the delta's active feed as deletions.
- `DELETE /venues/:id` — hard delete; tombstone recorded. Returns **422** (not 500) when gigs still reference the venue — archive it instead.

#### Practice write semantics (#29)

Mirrors the web routes (`lib/routes/practices.rb`). Dates are `YYYY-MM-DD`; `start_time` is parsed to UTC the same way the web form does it. `PUT`, `DELETE`, `finalize`, and `reopen` are restricted to the practice creator or a band owner (403 otherwise); reads and RSVPs are open to every band member. Every write response carries the full detail payload (dates list, all members' RSVP rows, per-date summary counts, `best_practice_date`).

- `GET /practices?scope=upcoming|past` — paginated (§6), ascending by `start_date`. `upcoming` (default) is `end_date >= today`; `past` is ended practices. Unknown scope → 400.
- `POST /practices` — `start_date`/`end_date` required (400 when missing or malformed, including `start_time`); model validations (end ≥ start, no overlapping practice, duration > 0) surface as 422 `details`.
- `PUT /practices/:id` — full replace like the web form: absent optional fields are cleared. Moving the date range destroys all RSVPs (web parity).
- `DELETE /practices/:id` — hard delete; `practice` tombstone recorded by the model hook.
- `POST /practices/:id/availability` — self-report RSVP: `dates` is an array of `{ date, availability, notes? }` entries that **replaces the current user's** RSVPs for the practice (empty array clears them; other members' rows are never touched). The whole batch is validated before any write — invalid entries (bad date, date outside the practice period, unknown `availability` value, duplicate date) return 422 `details` and leave stored RSVPs intact.
- `POST /practices/:id/finalize` / `POST /practices/:id/reopen` — idempotent status flips; `finalize` responses carry `best_practice_date` computed from collected RSVPs.
- RSVP writes bump the practice's `updated_at` (`PracticeAvailability` touches its practice), so `/sync/delta` reports availability changes as practice updates.

#### Calendar and blackout-date semantics (#30)

Mirrors the web calendar (`lib/routes/calendar.rb`). `GET /calendar?start=&end=` merges five sections for a `YYYY-MM-DD` window (default: the current month; capped at 62 days; `end` must be ≥ `start`; both bounds required if either is given): `current_band_gigs` (band-scoped gig entries with `performance_date`, UTC times, and venue), `other_band_gigs` and `band_huddle_conflicts` (compact `id`/`name`/`performance_date`/`band` entries — a conflict band whose gigs already appear under `other_band_gigs` is excluded, web parity), `blackout_dates` (every current-band member's blackouts in the window, tagged with the owning user), and `best_practice_dates` (active/finalized practices across the user's bands whose `best_practice_date` falls in the window). `meta` carries `band_id` and `generated_at`.

Blackout dates are **user-scoped**, not band-scoped: the CRUD endpoints never filter by `band_id`, and they do not ride `/sync/*` (band-scoped surface). `DELETE /blackout_dates/:date` is a 404 for a date another user owns. `GET /blackout_dates?start=&end=` lists the caller's own dates unpaginated (user-scoped and naturally bounded — the model forbids past dates; `meta` carries `total_count`/`last_modified`); `start`/`end` are optional filters. `POST /blackout_dates` is a single `{ date, reason? }` create — duplicates and past dates are 422 `details` (validation semantics, like the practice endpoints). `POST /blackout_dates/bulk` creates an inclusive `{ start_date, end_date, reason? }` range: existing and past dates are skipped and counted (`created_count`/`skipped_existing`/`skipped_past`) so the call is idempotent; capped at 366 days per call. `DELETE /blackout_dates/bulk` deletes the caller's dates in an inclusive range and reports `deleted_count`.

#### Band management semantics (#31)

Mirrors `lib/routes/bands.rb`. Every band lookup is membership-scoped (`user_bands` — never `Band.find`), so a band the caller does not belong to is a **404**. Band payloads always carry `updated_at` (the sync manifest tracks band records) plus per-band `counts` that mirror the manifest's semantics (active songs/venues, all gigs/practices); the detail shape (create/show/update/member responses) adds the `members` roster (`id`/`username`/`display_name`/`email`/`role`/`joined_at`).

- `GET /bands` — the caller's bands, unpaginated (naturally bounded); `meta.total_count`/`last_modified`.
- `POST /bands` — `{ name, notes? }`; creates the band + owner membership. Web parity: the user's **first** band becomes `last_selected_band_id` (the client then sends its id as `band_id`). 201 on success; band validations (name presence, global name uniqueness) surface as 422 `details`.
- `GET /bands/:id` / `PUT /bands/:id` — show/update. Any member can edit (web parity). `PUT` is a full replace of the basic fields like the practice `PUT`: an absent `notes` is cleared, and likewise for `tip_url`/`tip_text` (they ride the web's basic edit form, so they live here, not in the settings endpoints below). Band payloads carry a `settings` object and the tip fields on every endpoint (see #32).
- `DELETE /bands/:id` — owner only (403 otherwise); destroys the band and its memberships.
- `POST /bands/:id/members` — `{ email, role? }` (role defaults to `member`). Web `add_user` parity with email lookup (case-insensitive) instead of username: owner only (403), blank email 422 `details`, unknown email 404, already-a-member 422.
- `DELETE /bands/:id/members/:user_id` — web `remove_user` rules: members can always remove themselves, only owners remove others (403); owners cannot be removed by others (422); last member and last owner protected (422).
- `PATCH /bands/:id/members/:user_id` — `{ role }`, web `change_membership` parity: owners only (403), invalid role 422, demoting the last owner 422. `owner_id` is repointed to the first remaining owner (join age order) on every role change, like the web route.
- `POST /bands/:id/transfer_ownership` — `{ user_id }`: **adds** an owner (the caller keeps theirs — web parity; there is no swap). Owners only (403); target must be a member (404); already-owner 422.
- `POST /bands/:id/copy_songs` — `{ source_band_id }`: copies the source band's active songs into this band. Songs are shared records joined per band, so the copy creates `songs_bands` rows rather than duplicating `Song` records (edits propagate to every band sharing the song — same model the song archive/tombstone behavior uses). Already-shared songs are skipped and counted (`copied_count`/`skipped_existing`, idempotent); archived source songs are not copied. The caller must belong to **both** bands (404 otherwise; same-band 422). Each newly shared song is touched so `/sync/delta` reports it to this band's clients — a bare join row does not bump `songs.updated_at`.

#### Band settings semantics (#32)

Mirrors the settings routes in `lib/routes/bands.rb`. Permission gate mirrors the web: **any band member** can configure settings, so the membership-scoped lookup is the whole gate (a non-member band is a 404). Every band payload (list and detail) carries a `settings` object — grouped by area (`google_calendar` / `public_schedule` / `public_songs` / `social_media`), each mirroring its PUT — plus `tip_text`/`tip_url` at the top level; that is the read side, so there is no separate settings GET. `logo_url` is relative to the server root (resolve against the client's base URL); `social_media.links` carries only platforms with a stored link. Every settings PUT returns the updated band detail in `data`.

- `PUT /bands/:id/settings/google_calendar` — `{ google_calendar_enabled, google_calendar_id }`, full replace (checkbox parity: absent/false disables). Calendar ID is required when enabling (422 `details`, web message). External calls go through the Band model methods, which wrap `GoogleCalendarService` — routes never touch the API directly.
- `POST /bands/:id/google_calendar/test` — `{ calendar_id }`. Tests a candidate ID without saving it: the candidate is temporarily written to the band, tested, and **kept with sync enabled on success** (web parity); restored on failure. The outcome is a 200 `{ success, calendar_name? | error }` payload — blank ID, a failed test, and a service error are all outcomes, not 4xx/5xx. Unlike the web route, a failed test restores `enabled` too (the web leaks `enabled=true` when it restores only the ID).
- `POST /bands/:id/google_calendar/sync` — no body. Synchronous full-gig sync (no background jobs in this app). 200 outcome payload `{ success, synced_count, total_count, errors }`; "not enabled" and partial syncs are outcomes (`success: false`), not error statuses.
- `PUT /bands/:id/settings/public_schedule` — `{ enabled, show_band_name, logo_shape?, remove_logo?, logo_data_uri? }`. Booleans are checkbox parity (absent = false); an absent `logo_shape` keeps the current value (web form fallback), an invalid one is 422. The web form uploads multipart; JSON clients send `logo_data_uri` (`data:image/png;base64,...`) — validated image types (JPG/PNG/GIF/WebP) and the 5 MB cap match the web route, with the web's error messages. `remove_logo` deletes the stored file; `logo_data_uri` replaces it (and wins if both are sent, web order).
- `PUT /bands/:id/settings/public_songs` — `{ enabled }`, checkbox parity.
- `PUT /bands/:id/settings/social_media` — `{ links: { platform: url } }`, **full replace**: only known platforms (`Band::SOCIAL_MEDIA_PLATFORMS`) are read, absent/blank platforms are removed, and an empty `links` clears everything. Provided URLs must be valid http(s) URLs (web message parity: "Enter a valid http:// or https:// URL for Facebook"); unknown platform keys are ignored.

Settings writes bump `band.updated_at`, which the sync manifest's `last_modified` tracks (band records do not ride `/sync/delta`'s changes sections — clients refresh band state through `GET /bands`).

#### Profile and account semantics (#33)

User-scoped — no `band_id` anywhere in this group (band context is never consulted). Web parity: `lib/routes/authentication.rb`. The profile payload carries `username` (read-only — `PUT` only assigns `display_name`/`email`, like the web form; unlike the web route's `params[:user]` mass assignment), `oauth_provider`, `has_password` (OAuth-only clients hide the password-change UI), and the `public_profile` group (`enabled`/`slug`).

- `GET /profile` — the caller's profile; `{ data:, meta: {} }`.
- `PUT /profile` — `{ display_name, email }`, full replace (absent fields are cleared, like the band PUT). Web-form validations (display name presence/length, email format/uniqueness) surface as 422 `details`.
- `POST /profile/change_password` — `{ current_password, password, password_confirmation }` (400 when `current_password`/`password` are missing; 422 on wrong current password, mismatched confirmation, or a policy failure). On success **every refresh token is revoked** — all devices, including the calling one, go back through login; short-lived access tokens simply age out. Same rule as the web route, and deliberate: a credential change invalidates stored credentials everywhere (see docs/security-guidelines.md §1.2).
- `PUT /profile/settings/public` — `{ public_profile_enabled, slug? }`. Checkbox parity (`true`/`'true'`/`'1'`); a blank or absent `slug` keeps the current one (web parity — there is no way to clear a slug). Taken slugs are de-duplicated like the web (`ensure_slug_uniqueness`); a slug with no letters or digits is 422.
- `GET /profile/slug_availability?slug=` — mirrors the web's `/api/check_slug_availability`: parameterizes the request exactly like the save path and reports availability against other users (the caller's own slug counts as available). Every outcome is a 200 with `{ available, message, slug? }` in `data`.
- `DELETE /account` — `{ password }` for password users (422 on a wrong one); OAuth-only users skip the check (web parity). Mirrors the web ownership handoff: owned bands with other members are handed to a surviving owner (the first member is promoted when no other owner remains), empty owned bands are destroyed, and memberships are removed. Two fixes over the web route: `owner_id` is repointed to a surviving owner in **every** hand-off case (the web only repoints on promotion, so its `bands.owner_id` foreign key makes `user.destroy` raise whenever a co-owner remains — co-owned bands block web account deletion entirely), and the user's refresh tokens are deleted on the way out (revocation alone leaves rows whose `user_id` FK blocks `user.destroy`, so web users with mobile logins cannot delete their account at all).

#### Signup semantics (#34)

`POST /auth/signup` — `{ name, email?, password, password_confirmation, account_creation_code }`. The credential twin of the OAuth exchange: same account rules (wrong/missing code → 403 with the web's message; existing email → 409, case-insensitive — same lookup the OAuth flow uses), and the same token-pair response as `POST /auth/token` (a brand-new user lands in an empty band list without touching the web). The creation code is **user-entered** — `BAND_HUDDLE_ACCT_CREATION_SECRET` never ships inside the app binary. There is no username field: the username is derived from `name` exactly the way the OAuth flow derives it from the provider name (`OauthService.generate_unique_username` — normalized to `[a-z0-9_]`, `_N` suffix on collision). Password policy mirrors web signup (6+ characters, confirmation must match); a blank email is allowed (web `/signup` parity). Throttled like login but keyed to the fixed `signup` username — there is no account to key on pre-registration, and the shared key makes failed creation-code attempts count globally, blunting distributed guessing of the shared secret. Validation failures are 422 `details` and do **not** count toward the throttle.

#### Song recommendation review semantics (#35)

Band-side review queue for fan-submitted recommendations — **submission stays on the public web** (audience-facing, `device_id`/`ip` rate-limited by the model); the mobile app reviews. Web parity: `lib/routes/song_recommendations.rb`. Any band member can review (web parity); scoping is the client-held band context like every other band-scoped endpoint (`band_id` in query/body; a non-member band is 403; no band at all is 400).

- `GET /song_recommendations?status=pending|approved|rejected` — band-scoped, newest first, paginated (§6); `pending` is the default filter like the web review page, an unknown status is 400. `meta` adds `status` to the standard pagination keys.
- `POST /song_recommendations/:id/approve` — web approve parity: creates a `Song` (provenance notes "Recommended via public song list[: fan notes]", key `'C'`, duration `'0:00'`) linked through `SongBand`, so the new song enters `/sync/delta` automatically via its fresh `updated_at` — no sync changes needed. The response carries `data.recommendation` plus the created `data.song_id` for deep-linking into the song editor.
- `POST /song_recommendations/:id/reject` — status update only; no song is created. The response carries `data.recommendation`.

Deliberate divergence from the web routes: only **pending** recommendations can be approved or rejected (422 "Recommendation has already been reviewed"). The web approve would happily create a second duplicate song for an already-reviewed rec, which a double-tapped or retried mobile request would trigger.

The mobile v1 parity plan is fully shipped — every endpoint in this catalog is live on both `/api/mobile` and `/api/mobile/v1`.

### Explicitly deferred (web-only)

- Organizer bulk-editing of other members' practice availability (`POST /practices/:id/responses`) — members self-report on mobile.
- Cross-band venue copy utility (`copy_venues`).
- Gig print view (`/gigs/:id/print`).
- Fan-facing recommendation submission — lives on the public web pages by design.
