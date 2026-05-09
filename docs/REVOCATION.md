# Revocation

## Trust model

The trust chain has the STS as a single choke point:

1. Device signs a credential JWT with its Secure Enclave key.
2. STS verifies the credential against the device's registered public key, which is held **internally** in the STS's client registry. Device public keys are never published.
3. If the registration is in good standing, the STS issues an access token signed by its **own** signing key.
4. Resource servers verify the access token against the STS's published JWKS — which contains the STS signing key only.

Resource servers do not know about devices or device keys. They trust whatever the STS signs. This means the STS is the single point at which revocation decisions take effect.

## Per-registration revocation granularity

Each (user, device) pair has its own client registration in the STS, with its own public key and its own approval state. Revocation is therefore a property of a registration, not of a user or device in isolation.

- Revoking Alice's MacBook does not affect Alice's iMac, or Bob's MacBook.
- Revoking a machine affects only the user registrations that exist for that machine.
- Revoking a user's access affects only the registrations that user owns.

## Layered mechanism

### Layer 1 — Token TTL (always-on)

Every access token has a short TTL. A revoked registration cannot be exchanged for new tokens, and existing tokens expire on their own. The maximum window between a revocation action and universal rejection is the remaining lifetime of any access tokens already in flight.

This layer requires no coordination between resource servers and the STS beyond the cached JWKS. It works even if other systems are offline.

### Layer 2 — STS-side rejection (immediate for new tokens)

When the STS marks a registration as revoked:

- The next credential JWT presented by that device is rejected at the token endpoint with `invalid_client`.
- No new access tokens for that registration can be issued.
- Existing access tokens remain valid until their TTL expires (Layer 1).

The decision lives in one place — the STS's registry — and applies the moment it is recorded there. There is no allowlist to propagate, no JWKS to update, no client cache to invalidate.

## What happens on the device after revocation

The daemon is intentionally ignorant of its revocation status. It continues to mint credential JWTs and present them to the STS. Those credentials are structurally valid, but the STS rejects them with `invalid_client` and the daemon surfaces that to the caller as a structured XPC error.

This is by design:

- Revocation requires no cooperation from the endpoint. A compromised device cannot block its own revocation by ignoring instructions.
- The decision is centralized in the STS rather than distributed to potentially-compromised endpoints.

### UX consideration (future work)

Local callers receiving repeated `invalid_client` errors is poor UX. The daemon could surface a "this device is no longer registered" state and prompt re-onboarding rather than silently passing the error through. This is a UX nicety, not a security requirement — the system is safe without it.

## Re-onboarding after revocation

Re-onboarding follows the same path as initial onboarding:

1. The user runs the CLI onboarding command.
2. The daemon generates a new SE key (the old one can be deleted from the keychain or retained for audit).
3. The CLI submits the new public key to the STS via dynamic registration.
4. An administrator approves the new registration.
5. The new registration is marked active; tokens flow again.

The STS may either purge the old registration record or retain it in a revoked state for audit. Both are valid policies.

The old SE key cannot be recovered or re-enrolled. If the goal is rotation rather than revocation, the STS can approve the new registration before deactivating the old one, allowing a zero-downtime cutover.

## Granular revocation operations

Because each registration is independent, the STS expresses fine-grained revocation natively:

| Operation | STS action |
|---|---|
| Revoke a specific user from a specific device | Mark that (user, device) registration revoked |
| Revoke a user from all their devices | Mark all registrations for that user revoked |
| Revoke all users from a specific machine | Mark all registrations for that machine revoked |
| Rotate without revocation | Approve new registration, then deactivate old after grace period |
| Suspend temporarily | Mark registration suspended; reactivate later without re-onboarding |

The daemon and CLI have no special logic for any of these. They are purely STS-side operations.

## Properties not provided

- **Instant revocation of issued tokens.** Access tokens already in the wild remain valid until their TTL expires. The short TTL bounds this exposure. If you need stronger guarantees, see "Optional: introspection-based revocation" below.
- **Revocation propagation to offline verifiers.** Resource servers that have cached the STS's JWKS and lost connectivity will continue accepting STS-signed access tokens within their TTL. The TTL is the bound — there is no out-of-band revocation channel to a disconnected verifier.
- **Key escrow or recovery.** SE keys are non-exportable. Loss of the device means loss of that registration; the only resolution is re-onboarding on a new or wiped machine.

## Optional: introspection-based revocation

If TTL-bounded exposure is unacceptable for some classes of resource, the STS can expose an OAuth 2.0 token introspection endpoint (RFC 7662). Resource servers consult it per request — or per cache window — and obtain a real-time `active: true|false` decision. This shifts revocation latency from "TTL" to "introspection cache TTL," at the cost of an extra round trip per (cached) request.

This is an optional layer. The default model (Layers 1 + 2) is sufficient for most use cases.
