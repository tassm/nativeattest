# STS spec — Custom Security Token Service

> Status: draft. Several details deferred to follow-up — see [Open questions](#open-questions).

## Purpose

A self-hosted HTTP service that:

1. Accepts device public key registrations from the CLI via the OAuth 2.0 Dynamic Client Registration Protocol (RFC 7591), with a custom admin approval gate before registrations become active.
2. Issues short-lived OAuth 2.0 access tokens to approved (user, device) registrations that authenticate via private key JWT (RFC 7523).
3. Publishes its own signing public key on a JWKS endpoint so resource servers can verify access tokens.

Device public keys are stored internally in the client registry and never published. Only the STS's own token-signing key appears on the JWKS endpoint. See [docs/ARCHITECTURE.md](../docs/ARCHITECTURE.md) for the full trust model.

## Technology

Language, framework, and deployment model are TBD. The spec is implementation-agnostic.

## Endpoints

### Public endpoints

| Method | Path | RFC | Purpose |
|---|---|---|---|
| `POST` | `/register` | RFC 7591 | Submit a new registration |
| `GET` | `/register/{client_id}` | RFC 7592 | Poll registration status |
| `PUT` | `/register/{client_id}` | RFC 7592 | Update a registration (key rotation) |
| `DELETE` | `/register/{client_id}` | RFC 7592 | Deregister a client |
| `POST` | `/token` | RFC 6749, 7523 | Exchange credential JWT for access token |
| `GET` | `/jwks` | RFC 7517 | STS signing public key |
| `POST` | `/introspect` | RFC 7662 | Token introspection (optional — see Open questions) |
| `GET` | `/.well-known/oauth-authorization-server` | RFC 8414 | OAuth server metadata (optional) |

All `/register*` management operations (GET, PUT, DELETE) require the `registration_access_token` issued at registration time, as a `Bearer` token in the `Authorization` header (per RFC 7592).

### Admin endpoints (custom, authenticated)

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/admin/registrations` | List registrations, filterable by state, user, device |
| `GET` | `/admin/registrations/{client_id}` | Inspect a single registration |
| `POST` | `/admin/registrations/{client_id}/approve` | Approve a pending registration |
| `POST` | `/admin/registrations/{client_id}/revoke` | Revoke an active or suspended registration |
| `POST` | `/admin/registrations/{client_id}/suspend` | Suspend temporarily (reversible) |
| `POST` | `/admin/registrations/{client_id}/reactivate` | Lift a suspension |

Admin endpoint authentication is TBD — see Open questions.

## Data model

### Registration record

| Field | Type | Notes |
|---|---|---|
| `client_id` | string | STS-assigned opaque identifier (UUID). Written to the device keychain by the CLI. |
| `registration_access_token` | string (hashed) | Issued at registration, used for RFC 7592 management ops. Store hashed; treat as a secret. |
| `jwk` | JSON | The device's P-256 public key in JWK format, exactly as submitted. |
| `kid` | string | JWK thumbprint (RFC 7638, SHA-256) computed from `jwk` at registration time. |
| `state` | enum | `pending` \| `active` \| `suspended` \| `revoked` |
| `user_identity` | string | Submitted by the CLI at registration — TBD format (email, UPN, etc.). |
| `device_metadata` | JSON | Optional bag — hostname, OS version, hardware model, etc. TBD. |
| `registered_at` | timestamp | |
| `approved_at` | timestamp \| null | Set on approval. |
| `approved_by` | string \| null | Admin identity that approved. |
| `revoked_at` | timestamp \| null | |
| `revocation_reason` | string \| null | |
| `last_token_at` | timestamp \| null | Last successful token issuance. |

### JTI replay cache

Short-lived store of recently-seen credential JWT `jti` values. Used to prevent replay within a token's validity window. Entries can be expired after `max(credential_jwt_ttl)` — at 60s, the cache window is small.

| Field | Notes |
|---|---|
| `jti` | UUID from credential JWT |
| `expires_at` | Mirrored from credential JWT `exp` |

## Registration flow

### Step 1 — CLI submits registration (POST /register)

The CLI sends a standard RFC 7591 request body. The `jwks` field carries the device's SE public key. No `client_secret` or `client_secret_*` fields are used — auth is always private key JWT.

**Request:**
```
POST /register
Content-Type: application/json

{
  "client_name": "<human-readable label, e.g. 'Alice — MacBook Pro'>",
  "token_endpoint_auth_method": "private_key_jwt",
  "grant_types": ["client_credentials"],
  "jwks": {
    "keys": [{
      "kty": "EC",
      "crv": "P-256",
      "use": "sig",
      "x": "<base64url>",
      "y": "<base64url>",
      "kid": "<JWK thumbprint>"
    }]
  },
  "nativeattest_user_identity": "<TBD>",
  "nativeattest_device_metadata": { }
}
```

Custom `nativeattest_*` fields carry identity and device metadata. RFC 7591 permits additional metadata fields; compliant clients must ignore fields they don't understand.

**Response — HTTP 201:**
```json
{
  "client_id": "<uuid>",
  "registration_access_token": "<opaque token>",
  "registration_client_uri": "https://<host>/register/<uuid>",
  "token_endpoint_auth_method": "private_key_jwt",
  "grant_types": ["client_credentials"],
  "registration_state": "pending"
}
```

`registration_state` is a non-standard extension. The client is created but not yet usable. Token requests will be rejected with `unauthorized_client` until the state transitions to `active`.

### Step 2 — Admin approves (POST /admin/registrations/{client_id}/approve)

Admin reviews the pending registration and approves or denies it via the admin API or UI. On approval, the server sets `state = active` and records `approved_at`, `approved_by`.

### Step 3 — CLI polls for approval (GET /register/{client_id})

Per RFC 7592. The CLI polls until `registration_state` is `active` or the user cancels. Recommended interval: TBD (suggest 5–15s with backoff).

**Response on active:**
```json
{
  "client_id": "<uuid>",
  "registration_state": "active",
  ...
}
```

The CLI writes the `client_id` to the device keychain. The daemon reads it from there on each credential JWT mint.

## Token endpoint

### Request

```
POST /token
Content-Type: application/x-www-form-urlencoded

grant_type=client_credentials
&client_assertion_type=urn%3Aietf%3Aparams%3Aoauth%3Aclient-assertion-type%3Ajwt-bearer
&client_assertion=<signed credential JWT>
&scope=<space-separated>
&resource=<URI>         (RFC 8707, optional)
&audience=<string>      (optional)
```

### Validation sequence

1. Parse the `client_assertion` JWT header. Extract `kid` and decode without verification to get `iss`/`sub`.
2. Look up the registration by `iss` (= `client_id`). If not found → `invalid_client`.
3. Check `state == active`. If `pending` → `unauthorized_client`. If `suspended` or `revoked` → `invalid_client`.
4. Retrieve the registered JWK. Verify the JWT signature using it. If invalid → `invalid_client`.
5. Validate standard JWT claims (RFC 7523 §3):
   - `iss == sub` and matches `client_id`.
   - `aud` matches this server's token endpoint URL.
   - `exp` is in the future (with a small clock skew tolerance, e.g. ±30s).
   - `nbf` is not in the future (beyond skew tolerance).
   - `jti` has not been seen before (replay check against JTI cache). If duplicate → `invalid_grant`.
6. Record `jti` in the replay cache with TTL = credential JWT `exp`.
7. Evaluate the requested `scope` and `resource` against the registration's entitlements. Reduce scope if necessary. If no overlap → `invalid_scope`.
8. Issue access token (see below).
9. Update `last_token_at` on the registration record.

### Error responses

Standard RFC 6749 JSON error body:

```json
{ "error": "invalid_client", "error_description": "..." }
```

| Condition | `error` |
|---|---|
| Unknown `client_id` | `invalid_client` |
| Pending registration | `unauthorized_client` |
| Suspended or revoked | `invalid_client` |
| Bad signature | `invalid_client` |
| JWT claim violation | `invalid_client` |
| JTI replay | `invalid_grant` |
| No scope overlap | `invalid_scope` |

## Access token

The STS issues access tokens as JWTs signed by the STS's own signing key (not the device key).

### Claims

| Claim | Value | Notes |
|---|---|---|
| `iss` | STS issuer URL | Must match the `iss` in the OAuth metadata document. |
| `sub` | `client_id` | The registered identity. |
| `aud` | Requested resource / audience | From the token request. |
| `scope` | Granted scope (space-separated) | May be narrower than requested. |
| `iat` | now | |
| `nbf` | now | |
| `exp` | now + TTL | TTL TBD — suggested 60–300s, shorter = tighter revocation window. |
| `jti` | random UUIDv4 | For introspection and audit. |
| `client_id` | `client_id` | Convenience claim — same as `sub`. |

Custom claims (e.g. device metadata forwarded into the token for resource server use) are TBD.

### `kid` in access token header

Identifies the STS signing key used. Resource servers look up this `kid` in the STS's JWKS to verify the signature. The STS should publish both the current key and recent prior keys on the JWKS endpoint to allow tokens signed just before a key rotation to remain verifiable.

## JWKS endpoint (GET /jwks)

Publishes the STS's own token-signing public key(s). Device public keys are **never** included.

```json
{
  "keys": [
    {
      "kty": "EC",
      "crv": "P-256",
      "use": "sig",
      "alg": "ES256",
      "kid": "<current key id>",
      "x": "<base64url>",
      "y": "<base64url>"
    }
  ]
}
```

Cache headers: `Cache-Control: public, max-age=3600` (or similar). Resource servers should cache aggressively; this key changes only on scheduled rotation.

## STS signing key

The STS's own signing key is separate from all device keys. It should be:

- An ECDSA P-256 key (ES256) or RSA 2048/4096 key (RS256). ES256 is preferred for smaller tokens and faster verification.
- Stored in a secrets manager or HSM — not in the application database.
- Rotated on a schedule (TBD — quarterly suggested). During rotation, publish both old and new key on the JWKS endpoint for at least `max(access_token_ttl)` before removing the old key.

## Security considerations

### Registration endpoint

- Rate-limit by IP to prevent registration spam.
- Do not reject unknown `nativeattest_*` fields — log and store for audit.
- The `registration_access_token` is issued once and should be treated as a secret. Store only a hash server-side (e.g. SHA-256). The raw token is shown to the CLI once and used for RFC 7592 management calls.

### Token endpoint

- The `aud` check (step 5 above) is mandatory — it prevents credential JWTs minted for this STS from being replayed against a different token endpoint.
- JTI replay prevention is mandatory. A credential JWT is single-use.
- Clock skew tolerance should be narrow (suggested ±30s) since devices are expected to have reliable NTP.
- All validation steps must run in constant time with respect to the client_id to avoid timing-based client enumeration.

### Admin endpoints

- Must be authenticated. Access should be restricted to internal networks or require a separately-issued admin credential (TBD).
- All admin actions should be audit-logged with actor identity, timestamp, and the affected `client_id`.

### Access token contents

- Do not include raw device pubkey material or private metadata in access token claims — tokens may be logged by resource servers.

## Open questions

1. **Entitlement model** — how are allowed scopes and resources assigned to a registration? Options: all approved registrations share a base scope; admin assigns per-registration; a policy engine evaluates registration metadata.
2. **Admin authentication** — how do admins authenticate to the `/admin/*` endpoints? mTLS? A separately-issued admin token? Username + password + MFA?
3. **User identity format** — what does `nativeattest_user_identity` contain? Email address? UPN? An opaque ID from a corporate directory?
4. **Token TTL** — access token lifetime (separate from the 60s credential JWT TTL). Shorter = faster revocation convergence; longer = fewer STS round trips.
5. **Introspection endpoint** — implement RFC 7662 introspection for resource servers that need per-request revocation checks, or rely on TTL + JWKS only?
6. **OAuth metadata endpoint** — implement RFC 8414 `/.well-known/oauth-authorization-server` for discovery, or configure resource servers manually?
7. **Device metadata in access token** — should the STS forward any registration metadata (e.g. hostname, OS version) as custom claims in the access token for resource server policy decisions?
8. **Polling vs. push for approval** — the current design has the CLI poll for approval. An alternative is a push notification (webhook, push notification to the CLI) when the admin approves. Polling is simpler but adds latency.
9. **Multi-tenancy** — single deployment serving one organisation, or multi-tenant with realm/tenant isolation?
10. **STS signing key algorithm** — ES256 (P-256) or RS256 (RSA 2048)? ES256 is preferred; confirm with resource server library support.
11. **Storage backend** — PostgreSQL, SQLite, or other. JTI cache: in-process (viable at low scale), Redis, or DB table with cleanup job.
