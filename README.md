# nativeattest

> **Status: pre-release / alpha** — not yet ready for production use.

nativeattest generates cryptographically verifiable device credentials for macOS without requiring MDM enrollment. It binds a device identity to a hardware-backed key in the Secure Enclave and issues signed JWTs that downstream services can verify.

## How it works

On first run, nativeattest generates an asymmetric key pair inside the device's Secure Enclave. The private key never leaves the chip. The public key is submitted to a self-hosted Security Token Service (STS) via the CLI, where an administrator approves the device. Once approved, the background service can request signed JWTs asserting the device's identity — backed by a signature only the Secure Enclave key can produce.

```
┌─────────────────────────────────┐        ┌─────────────────┐
│           macOS device          │        │   Remote STS    │
│                                 │        │  (self-hosted)  │
│  ┌──────────────┐  JWT request  │        │                 │
│  │  Background  │──────────────►│        │                 │
│  │   service    │◄──────────────│        │                 │
│  └──────────────┘  signed JWT   │        │                 │
│                                 │        │                 │
│  ┌──────────────┐  onboarding   │───────►│  admin review   │
│  │     CLI      │               │        │  + approval     │
│  └──────────────┘               │        │                 │
│                                 │        │                 │
│  ┌──────────────┐               │        │                 │
│  │    Secure    │  signs JWTs   │        │                 │
│  │   Enclave    │               │        │                 │
│  └──────────────┘               │        │                 │
└─────────────────────────────────┘        └─────────────────┘
```

## Components

**Background service** — a daemon that runs continuously on the device. It holds the Secure Enclave key reference and handles JWT issuance requests.

**CLI** — used for device onboarding. It submits the device's public key to the STS and waits for an administrator to approve the device before the service becomes operational.

## Onboarding

1. Install nativeattest on the target Mac.
2. Run the CLI to register the device with your STS — this submits the Secure Enclave public key and device metadata.
3. An administrator approves the device in the STS.
4. The background service starts issuing signed JWTs.

## STS compatibility

nativeattest is designed to work with any self-hosted STS that implements the expected registration and token exchange API. No hosted or proprietary STS is bundled.

## Non-goals

- **Not an MDM replacement.** nativeattest attests device identity only; it does not manage configuration, enforce policies, or distribute profiles.
- **No compliance enforcement.** The JWTs identify a device — what access is granted based on that identity is the responsibility of the verifying service.
- **macOS only.** iOS, Windows, and Linux are out of scope.
- **No key escrow.** The Secure Enclave private key cannot be exported, backed up, or recovered. This is by design.

## Requirements

- macOS (Apple Silicon or Intel Mac with T2 chip — Secure Enclave required)
- Swift 5.9+

## License

See [LICENSE](LICENSE).
