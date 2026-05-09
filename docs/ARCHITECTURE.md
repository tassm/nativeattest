# Architecture

Three diagrams: the static layout, the one-time onboarding flow, and the runtime token request flow.

## System overview

```mermaid
flowchart TB
    subgraph Device["macOS device — user session"]
        Consumer["Local consumer process"]
        CLI["NativeAttestCLI"]

        subgraph Daemon["NativeAttestDaemon (LaunchAgent)"]
            direction TB
            XPC["XPC server"]
            Signer["Credential JWT signer"]
            STSClient["STS HTTP client"]
            XPC --> Signer
            Signer --> STSClient
        end

        subgraph Keychain["User data protection keychain"]
            PrivRef["Identity key ref<br/>(SE-backed)"]
            PubKey["Public key item"]
            ClientID["client_id<br/>(written after onboarding)"]
        end

        SE["Secure Enclave<br/>(P-256 private key material)"]

        Consumer -- "XPC: requestToken<br/>(resource, scope)" --> XPC
        Signer -- "lookup by app tag" --> PrivRef
        Signer -- "SecKeyCreateSignature" --> SE
        Signer -- "read for iss/sub" --> ClientID
        CLI -- "read pubkey by label" --> PubKey
        CLI -- "write after approval" --> ClientID
        PrivRef -. "key material resident in" .-> SE
    end

    subgraph Remote["Self-hosted infrastructure"]
        subgraph STSBox["Custom STS"]
            RegAPI["Registration API<br/>(RFC 7591 + approval)"]
            TokenEP["Token endpoint<br/>(RFC 7523)"]
            ClientDB[("Client registry<br/>(device pubkeys,<br/>approval state)<br/>internal only")]
            STSKey[("STS signing key")]
            JWKS["JWKS endpoint<br/>(STS signing key only)"]

            RegAPI --> ClientDB
            TokenEP --> ClientDB
            TokenEP --> STSKey
            STSKey --> JWKS
        end
        Resource["Downstream resource server"]
    end

    CLI -- "POST /register<br/>(jwks=[device pubkey])" --> RegAPI
    STSClient -- "POST /token<br/>(client_assertion JWT)" --> TokenEP
    TokenEP -. "access token<br/>signed by STSKey" .-> STSClient
    Resource -- "fetch + cache" --> JWKS
    Consumer -- "Authorization: Bearer<br/>access_token" --> Resource
```

Two trust separations matter here:

- The dotted line between the keychain key reference and the Secure Enclave reflects that the keychain item is a handle — the actual private key material never leaves the SE.
- The STS's **client registry** (device public keys + approval state) is internal. It is consulted by the token endpoint to verify incoming credential JWTs, but it is never published. The **JWKS endpoint** publishes only the STS's own signing key. Resource servers therefore have a uniform public-key story: they verify access tokens against one set of STS keys, regardless of how many devices are registered.

The credential JWT signed inside the daemon is never returned to the consumer or the CLI. Only the STS-issued access token crosses the XPC boundary back to the caller.

## Onboarding flow

A one-time setup per (user, device) pair, following the OAuth 2.0 Dynamic Client Registration Protocol (RFC 7591) with a custom approval gate. After approval, the daemon can request tokens on behalf of local processes.

```mermaid
sequenceDiagram
    actor User
    participant CLI as NativeAttestCLI
    participant Daemon as NativeAttestDaemon
    participant Keychain as User keychain
    participant SE as Secure Enclave
    participant STS as Custom STS
    actor Admin

    Note over Daemon: (started by launchd at login)
    Daemon->>Keychain: lookup identity key by tag
    alt key not found
        Daemon->>SE: generate P-256 key pair
        SE-->>Daemon: key reference
        Daemon->>Keychain: persist private + public items
    end

    User->>CLI: nativeattest onboard
    CLI->>Keychain: fetch public key by label
    Keychain-->>CLI: pubkey bytes
    CLI->>STS: POST /register (RFC 7591)<br/>jwks=[pubkey]<br/>token_endpoint_auth_method=private_key_jwt
    STS->>STS: store registration as pending
    STS-->>CLI: client_id, registration_access_token<br/>(state: pending)
    STS-->>Admin: queue for approval
    Admin->>STS: approve registration
    CLI->>STS: GET /register/{client_id}<br/>(poll, RFC 7592)
    STS-->>CLI: state: active
    CLI->>Keychain: store client_id
    CLI-->>User: ready
```

The `client_id` written back to the keychain after approval is what the daemon uses as the `iss` and `sub` of credential JWTs at runtime. Until the registration is approved, the daemon has no `client_id` and cannot mint useful credentials.

## Token request flow

The runtime path. Triggered by any local process calling the daemon's XPC interface.

```mermaid
sequenceDiagram
    participant Consumer as Local consumer
    participant Daemon as NativeAttestDaemon
    participant SE as Secure Enclave
    participant STS as Custom STS
    participant Resource as Resource server

    Consumer->>Daemon: requestToken(resource, scope, audience)
    Daemon->>Daemon: build credential JWT claims<br/>(iss=sub=client_id, aud=STS,<br/>jti, exp+60s)
    Daemon->>SE: sign(header.payload)
    SE-->>Daemon: ECDSA signature
    Daemon->>STS: POST /token<br/>grant_type=client_credentials<br/>client_assertion=<JWT><br/>resource, scope
    Note over STS: lookup client_id in registry<br/>verify JWT signature against<br/>registered device pubkey<br/>check approval state
    STS->>STS: sign access token with<br/>STS signing key
    STS-->>Daemon: access_token, expires_in
    Daemon-->>Consumer: TokenResponse<br/>(no credential JWT)

    Consumer->>Resource: GET /resource<br/>Authorization: Bearer access_token
    Resource->>Resource: verify access token<br/>against cached STS JWKS
    Resource-->>Consumer: response
```

The credential JWT is constructed, used, and discarded inside a single `requestToken` call. There is no caching: every call regenerates the credential. STS-issued tokens are not cached by the daemon either — see [the daemon spec](../specs/daemon.md#caching-of-sts-issued-tokens) for rationale.

The resource server's verification path is independent of the device — it consults the STS's JWKS just as it would for any other OAuth-issued token. Adding or removing devices does not affect resource server configuration.
