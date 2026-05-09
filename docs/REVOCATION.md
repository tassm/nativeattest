# Revocation

## Model

nativeattest uses per-(user, device) signing keys. Each pair has exactly one Secure Enclave key registered with the STS under its own `kid`. Revocation is therefore a property of a key, not of a user or device in isolation.

This means:
- Revoking Alice's MacBook does not affect Alice's iMac, or Bob's MacBook.
- Revoking a machine affects only the users whose keys are registered on that machine.
- No claim-based denylists are needed. The verifier's question reduces to: "do I currently trust this `kid`?"

## Layered mechanism

Revocation is enforced in two layers, each providing different guarantees.

### Layer 1 — Token TTL (fast path)

Every JWT has a short TTL (target: 60 seconds). A revoked key produces tokens that expire and cannot be refreshed into newly-valid ones. The worst-case window between a revocation action and universal rejection is the remaining lifetime of tokens already in flight.

This layer requires no coordination between verifiers and the STS beyond the initial trust establishment. Verifiers can operate fully offline within the TTL window.

### Layer 2 — STS pubkey allowlist (policy path)

The STS maintains the set of currently-trusted public keys. Verifiers validate the JWT's `kid` claim against this set, either via:

- **Cached JWKS endpoint** — verifiers periodically fetch the STS's JWKS document and check `kid` locally. Cache TTL determines revocation latency for this path.
- **Introspection endpoint** — verifiers call the STS per token for a live trust decision. Higher latency, stronger guarantees.

When the STS marks a `kid` inactive, verifiers that check it begin rejecting tokens immediately (introspection) or within their JWKS cache TTL (cached JWKS).

## What happens on the device after revocation

The daemon is intentionally ignorant of its revocation status. It continues to mint tokens using the SE key. Those tokens are structurally valid — they have correct signatures, well-formed claims, and pass format validation. They are rejected only at the point of verification.

This is by design:
- Revocation requires no cooperation from the endpoint. A compromised or unresponsive device cannot block its own revocation by refusing to cooperate.
- The daemon cannot be fooled into thinking it is still trusted, because the trust decision lives entirely with the verifier and STS.

### UX consideration (future work)

For user-facing applications, silent failure is poor UX. A future enhancement could add an optional STS healthcheck call that the daemon makes periodically (e.g., every few minutes), allowing it to surface a "this device is no longer registered" state to local callers via a structured XPC error — prompting re-onboarding rather than returning tokens that will be rejected downstream.

This is not a security requirement. The system is safe without it.

## Re-onboarding after revocation

Re-onboarding after revocation follows the same path as initial onboarding:

1. The user runs the CLI onboarding command.
2. The daemon generates a new SE key (the old key can be deleted from the keychain or retained for audit).
3. The CLI submits the new public key to the STS.
4. An administrator approves the new registration.
5. Tokens signed by the new key begin being accepted.

The STS may either purge the old `kid` record or retain it in a revoked state for audit purposes. Both are valid policies.

Note: the old Secure Enclave key cannot be recovered or re-enrolled. If the intent is to rotate rather than revoke (e.g., periodic key rotation), the STS can approve the new key before the old one is deactivated, allowing a zero-downtime transition.

## Granular revocation operations

Because trust is per-`kid`, the STS can express fine-grained revocation without any client changes:

| Operation | STS action |
|---|---|
| Revoke a specific user from a specific device | Deactivate that (user, device) `kid` |
| Revoke a user from all their devices | Deactivate all `kid`s associated with that user |
| Revoke all users from a specific machine | Deactivate all `kid`s registered for that machine's serial / hardware UUID |
| Rotate a key without revocation | Approve new `kid`, then deactivate old `kid` after grace period |
| Suspend temporarily | Mark `kid` as suspended (if STS supports it); reactivate without re-onboarding |

The daemon and CLI have no special logic for any of these cases. They are purely STS-side operations.

## Properties not provided

- **Instant revocation without verifier cooperation.** If a verifier caches JWKS and goes offline, it will continue trusting revoked keys until its cache expires or it reconnects. The TTL is the backstop.
- **Revocation of tokens already issued.** Tokens that have been handed to a third party and are within their TTL window cannot be individually invalidated. The short TTL bounds this exposure.
- **Key escrow or recovery.** SE keys are non-exportable and non-recoverable. Loss of the device means loss of that identity — the only resolution is re-onboarding on a new or wiped machine.
