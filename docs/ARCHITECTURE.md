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
        end

        SE["Secure Enclave<br/>(P-256 private key material)"]

        Consumer -- "XPC: requestToken<br/>(resource, scope)" --> XPC
        Signer -- "lookup by app tag" --> PrivRef
        Signer -- "SecKeyCreateSignature" --> SE
        CLI -- "read pubkey by label" --> PubKey
        PrivRef -. "key material resident in" .-> SE
    end

    subgraph Remote["Self-hosted infrastructure"]
        STS["Security Token Service"]
        Resource["Downstream resource server"]
    end

    CLI -- "register pubkey" --> STS
    STSClient -- "POST /token<br/>(credential JWT)" --> STS
    STS -. "access token" .-> STSClient
    Consumer -- "Authorization: Bearer<br/>access_token" --> Resource
```

The dotted line between the keychain key reference and the Secure Enclave reflects that the keychain item is a handle — the actual private key material never leaves the SE.

The credential JWT signed inside the daemon is never returned to the consumer or the CLI. Only the STS-issued access token crosses the XPC boundary back to the caller.

## Onboarding flow

A one-time setup per (user, device) pair. After approval, the daemon can request tokens on behalf of local processes.

```mermaid
sequenceDiagram
    actor User
    participant CLI as NativeAttestCLI
    participant Daemon as NativeAttestDaemon
    participant Keychain as User keychain
    participant SE as Secure Enclave
    participant STS as Remote STS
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
    CLI->>STS: POST /register<br/>(pubkey, user identity)
    STS-->>Admin: queue for approval
    Admin->>STS: approve
    CLI->>STS: poll registration status
    STS-->>CLI: approved
    CLI-->>User: ready
```

## Token request flow

The runtime path. Triggered by any local process calling the daemon's XPC interface.

```mermaid
sequenceDiagram
    participant Consumer as Local consumer
    participant Daemon as NativeAttestDaemon
    participant SE as Secure Enclave
    participant STS as Remote STS
    participant Resource as Resource server

    Consumer->>Daemon: requestToken(resource, scope, audience)
    Daemon->>Daemon: build credential JWT claims<br/>(iss=sub=identity, aud=STS, jti, exp+60s)
    Daemon->>SE: sign(header.payload)
    SE-->>Daemon: ECDSA signature
    Daemon->>STS: POST /token<br/>grant_type=client_credentials<br/>client_assertion=<JWT><br/>resource, scope
    Note over STS: verify JWT signature<br/>against registered pubkey<br/>for the kid
    STS-->>Daemon: access_token, expires_in
    Daemon-->>Consumer: TokenResponse<br/>(no credential JWT)

    Consumer->>Resource: GET /resource<br/>Authorization: Bearer access_token
    Resource-->>Consumer: response
```

The credential JWT is constructed, used, and discarded inside a single `requestToken` call. There is no caching: every call regenerates the credential. STS-issued tokens are not cached by the daemon either — see [the daemon spec](../specs/daemon.md#caching-of-sts-issued-tokens) for rationale.
