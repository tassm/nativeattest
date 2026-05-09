# Daemon spec — `NativeAttestDaemon`

> Status: draft. Several details deferred to follow-up — see [Open questions](#open-questions).

## Purpose

A per-user macOS background service that acts as an OAuth client to a remote Security Token Service (STS) on behalf of local processes:

1. Manages a Secure Enclave-backed key pair representing the (user, device) identity.
2. Exposes the public half so the CLI can onboard the (user, device) pair to the STS via RFC 7591 dynamic registration.
3. On request from a local process, mints a short-lived **credential JWT** signed by the SE key, presents it to the STS as a `client_assertion` (RFC 7523) or `subject_token` (RFC 8693), and returns the **STS-issued access token** to the caller.

Local callers see only the STS-issued token. The credential JWT is internal to the daemon and never crosses the XPC boundary. Callers describe what kind of token they need (resource, scope, audience); they do not specify or observe the credential used to authenticate the request.

The device's public key is held in the STS's internal client registry — it is not published on a JWKS endpoint. Only the STS's own signing key is published. See [docs/ARCHITECTURE.md](../docs/ARCHITECTURE.md) for the trust model.

## Service model

- **Type:** `LaunchAgent` (per-user, runs in the user's session, not as root).
- **Plist location:** `~/Library/LaunchAgents/<bundle-id>.plist`
- **Keys:** `RunAtLoad = true`, `KeepAlive = true`, `MachServices = { <bundle-id>.daemon = true }`.
- **Lifetime:** loaded automatically on user login; restarted by `launchd` on crash.
- **Privileges:** runs as the logged-in user — no root, no admin escalation.

### Implications of per-user model

- Each user account on a Mac has its own identity key and onboards independently. There is no single "device identity" — it is a "(user, device)" identity.
- The SE key lives in that user's data protection keychain (the only place SE-backed keys can live).
- Callers requesting tokens must be processes running in the same user session.
- See [REVOCATION.md](../docs/REVOCATION.md) for how the per-pair model maps to revocation.

## Startup sequence

1. Load STS configuration (token endpoint URL, audience, supported grant types).
2. Connect to the user's data protection keychain.
3. Look up the identity key by a well-known application tag (`<bundle-id>.identity`).
4. If absent:
   - Generate a P-256 key pair with `kSecAttrTokenIDSecureEnclave`.
   - Persist with the well-known tag and an access control of `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (no biometric prompt — the daemon must sign without UI).
   - Store the corresponding public key in the keychain as a separate `kSecClassKey` item with a matching label, so the CLI can read it without holding a reference to the private key.
5. Look up the registered `client_id` in the keychain (written by the CLI after onboarding completes — see [Onboarding state](#onboarding-state)).
6. Register the Mach service and begin listening for XPC requests.
7. Log readiness via unified logging.

The daemon does not contact the STS at startup. STS calls happen only in response to local `requestToken` invocations.

## Onboarding state

The daemon's identity at the STS — the `client_id` issued via RFC 7591 dynamic registration — is opaque to the daemon at key-generation time. The CLI handles onboarding, receives the `client_id` from the STS once an admin approves the registration, and writes it into the user's keychain under a well-known label (e.g. `<bundle-id>.client_id`) as a generic password item.

The daemon reads this on startup and on each `requestToken` call. If absent, the daemon returns a structured `TokenError.notOnboarded` to callers — credentials cannot be minted because there is no `iss`/`sub` to populate.

After re-onboarding (e.g., post-revocation), the CLI overwrites the keychain item with the new `client_id`. The daemon picks it up on the next read.

## Identity key

| Property | Value |
|---|---|
| Algorithm | ECDSA P-256 |
| Storage | Secure Enclave (`kSecAttrTokenIDSecureEnclave`) |
| Keychain | User's data protection keychain |
| Application tag | `<bundle-id>.identity` |
| Accessibility | `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` |
| Extractable | No (SE-backed, cannot be exported) |
| Signature scheme | ECDSA over SHA-256 (`ecdsaSignatureMessageX962SHA256`) |

P-256 is the only key type the Secure Enclave supports, so `alg: ES256` is the only viable JWT algorithm.

## Public key access (for the CLI)

The CLI obtains the public key by querying the keychain directly — no IPC with the daemon is needed.

- Item class: `kSecClassKey`
- Key class: `kSecAttrKeyClassPublic`
- Application label: `<bundle-id>.identity`
- Format for STS submission: JWK (RFC 7517), embedded in the `jwks` field of the RFC 7591 registration request. The CLI converts the SE pubkey to a JWK with `"kty": "EC"`, `"crv": "P-256"`, and base64url-encoded `x` and `y` coordinates.

The shared `NativeAttestCore` library exposes helpers for both keychain lookup and JWK conversion so the CLI uses the same logic the daemon uses for its `kid` thumbprint computation.

## Token requests

The daemon's runtime job is to broker OAuth token requests to the STS for local callers.

### Flow

1. A local process invokes the daemon's `requestToken` XPC method with OAuth-style parameters (resource, scope, audience).
2. The daemon constructs and signs a fresh **credential JWT** using the SE key.
3. The daemon issues an HTTPS POST to the STS token endpoint, attaching the credential JWT as either `client_assertion` (for `client_credentials` grants) or `subject_token` (for token-exchange grants), along with the caller's parameters as form fields.
4. The daemon returns the STS's response — minus the credential — to the caller.

The credential JWT is single-use. Each `requestToken` invocation generates a new credential. The daemon does not cache or reuse credentials.

### Credential JWT format

- JWS compact serialization, `alg: ES256`, `typ: JWT`
- Signing: `SecKeyCreateSignature` with `.ecdsaSignatureMessageX962SHA256`. The DER-encoded ECDSA signature returned by the Security framework is converted to JOSE's fixed-length `R || S` form (64 bytes for P-256) before base64url encoding.
- Validity: 60 seconds (TTL TBD).

### Credential JWT claims

These are the claims of the **credential JWT** — the assertion sent to the STS to authenticate the device. The caller's resource/scope/audience parameters are NOT placed in this JWT; they are sent as separate form fields in the OAuth token request body.

| Claim | Value | Notes |
|---|---|---|
| `iss` | `client_id` | The STS-assigned identifier, written to the keychain by the CLI after onboarding. Per RFC 7523 §3, same as `sub` for client authentication. |
| `sub` | `client_id` | Same as `iss`. |
| `aud` | STS token endpoint URL | Per RFC 7523 §3 — prevents replay against a different STS or endpoint. |
| `iat` | now | |
| `nbf` | now | |
| `exp` | now + 60s | Short — credential is single-use. |
| `jti` | random UUIDv4 | STS uses for replay protection. |

The `kid` in the JWT header is the JWK SHA-256 thumbprint (RFC 7638) of the device's public key — a deterministic identifier the STS can use to disambiguate among registrations sharing a `client_id` (e.g., during key rotation). With the current design (one key per registration), `kid` is informational and the STS can equivalently look up by `client_id` alone.

### OAuth grant types

The daemon supports (TBD — at least one):

- **`client_credentials` with private key JWT client authentication** (RFC 7523).
  Sends: `grant_type=client_credentials`, `client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer`, `client_assertion=<JWT>`, plus caller's `resource`, `scope`, `audience`.

- **Token Exchange** (RFC 8693).
  Sends: `grant_type=urn:ietf:params:oauth:grant-type:token-exchange`, `subject_token=<JWT>`, `subject_token_type=urn:ietf:params:oauth:token-type:jwt`, plus caller's `resource`, `scope`, `audience`.

The choice of grant type is a daemon-side configuration concern, not a per-call parameter.

### Caching of STS-issued tokens

**Not in v1.** Each `requestToken` call results in a fresh STS request — pass-through. This is correct, simple, and lets the STS control all token lifecycle decisions. A caching layer keyed on (resource, scope, audience) is a future optimization with non-trivial invalidation concerns; deferred.

### STS configuration

The daemon needs to know:

- STS token endpoint URL
- Expected `aud` value for the credential JWT (typically the token endpoint URL itself)
- Grant type to use

These will live in a configuration file (location and format TBD). The daemon reads it at startup; restart is required after edits.

## XPC interface

### Mach service

Registered under the bundle ID, e.g. `<bundle-id>.daemon`, declared in the LaunchAgent plist's `MachServices` dictionary.

### Methods

```
protocol NativeAttestDaemonXPC {
    func requestToken(request: TokenRequest, reply: (TokenResponse?, TokenError?) -> Void)
    func identityInfo(reply: (IdentityInfo?, Error?) -> Void)
}
```

#### `TokenRequest`

| Field | Type | Notes |
|---|---|---|
| `resource` | `String?` | RFC 8707 resource indicator. Pass-through to STS. |
| `scope` | `[String]?` | Space-joined and sent as `scope` form param. |
| `audience` | `String?` | Sent as `audience` form param if the STS accepts it. |
| `additionalParameters` | `[String: String]?` | Pass-through for STS-specific extension params (TBD whether to expose). |

The caller does NOT specify the grant type, the credential JWT format, or the credential signing key. All credential-side concerns are owned by the daemon.

#### `TokenResponse`

| Field | Type | Notes |
|---|---|---|
| `accessToken` | `String` | The STS-issued access token. |
| `tokenType` | `String` | Typically `Bearer`. |
| `expiresAt` | `Date` | Computed from the STS's `expires_in`. |
| `scope` | `[String]?` | Scopes actually granted by the STS. |
| `issuedTokenType` | `String?` | Present if returned by the STS (RFC 8693). |

The credential JWT used in the request is never returned to the caller.

#### `TokenError`

A structured error type that distinguishes:

- Local failures (keychain locked, signing failed, network unreachable).
- STS protocol errors (`error`, `error_description` from RFC 6749 / 8693 responses) passed through to the caller.

#### `IdentityInfo`

For diagnostic / introspection use. Returns `{ publicKey: Data, kid: String }`. Does not expose the private key, the credential JWT, or any STS-issued token.

### Caller authorization

**TBD.** Open question — at minimum require code-signed callers; ideally restrict by entitlement or code requirement. Without this, any local user-session process can obtain STS tokens minted on behalf of this user.

## Logging

- Unified logging via `os.Logger`.
- Subsystem: `<bundle-id>`
- Categories: `daemon`, `keychain`, `xpc`, `signing`, `sts`.
- No PII, no credential JWT contents, no STS-issued token contents in logs. Public key fingerprints, credential `jti`, STS HTTP status codes, and OAuth `error` codes are OK.

## Failure modes

| Condition | Behavior |
|---|---|
| Secure Enclave unavailable (Intel Mac w/o T2) | Daemon logs and exits non-zero. `launchd` retry behavior TBD — likely a throttle so we don't loop. |
| Keychain locked (pre-first-unlock) | Daemon waits / retries on next request; token requests fail with a transient error until unlocked. |
| Keychain access denied | Log and exit; user intervention required. |
| `client_id` not in keychain (not yet onboarded, or wiped) | Return `TokenError.notOnboarded`. CLI re-onboarding required. |
| Signing failure | Return a `TokenError.local(.signing)` to caller. |
| STS unreachable / network error | Return a `TokenError.network(...)`. Caller decides retry policy. |
| STS rejects credential (`401 invalid_client`) | Return a `TokenError.sts(.invalidClient, ...)`. Likely indicates revocation or unapproved registration. |
| STS rejects request params (`400 invalid_request` / `invalid_scope`) | Return `TokenError.sts(...)` with the STS's `error_description` for actionable feedback. |
| STS rate-limited (`429`) | Return `TokenError.sts(.rateLimited, retryAfter)`. Caller backoff. |

## Out of scope for this spec

- STS protocol details — registration endpoint behavior, approval workflow, JWKS publication — see the STS spec (TBD) and CLI spec (TBD).
- STS-issued token verification by local consumers. The STS's tokens are the consumer-facing artifact; verification (against the STS's published JWKS) is the consumer's concern.
- Credential or token revocation — see [REVOCATION.md](../docs/REVOCATION.md).
- Multi-device or multi-account synchronization.
- Migration of an existing key to a new machine (impossible by design — SE key is non-exportable).

## Open questions

1. **Bundle identifier** — concrete reverse-DNS prefix to use in plists, Mach service names, and keychain tags.
2. **OAuth grant type support** — `client_credentials` only, token-exchange only, or both selectable per deployment?
3. **STS configuration mechanism** — config file path, format (plist, JSON, TOML), and ownership.
4. **XPC caller authorization** — code-signing requirement, entitlement check, or open to any local process?
5. **Credential JWT TTL** — confirm 60s or pick another value (RFC 7523 recommends short).
6. **`additionalParameters` exposure** — should the XPC interface allow arbitrary STS form params, or only well-known OAuth ones?
7. **STS rejection handling** — should persistent `invalid_client` responses cause the daemon to surface a "needs re-onboarding" state, or stay dumb and let callers / the CLI diagnose?
8. **`client_id` keychain item ACL** — should the keychain item be readable only by daemon + CLI binaries, or by any process in the user session? Affects whether other processes can spoof `iss`/`sub` of credential JWTs (they cannot sign without the SE key, so this is defense-in-depth, not the primary control).
