# Post-quantum SSH transport

Status: active (goal #15496). Transport foundation shipped; onboarding and Settings UI await Open Design approval.

## What is built

- **Transport layer (`app/lib/ssh/`)**:
  - `app/lib/ssh/ssh_key.dart`: Ed25519 keypair generation (`generateSshKeyPair`), OpenSSH PEM parsing (`parseSshKeyPair`), `authorized_keys` formatting, and OpenSSH SHA-256 fingerprints (`SHA256:<base64-no-pad>`).
  - `app/lib/ssh/ssh_policy.dart`: Post-quantum algorithm policy (`SshKexPolicy.postQuantumOnly` default, `SshKexPolicy.preferPostQuantum` explicit opt-in), strict host-key pinning (`verifyPinnedHostKey` with constant-time comparison), and POSIX single-quote `shellQuoteArgv`.
  - `app/lib/ssh/ssh_link.dart`: `SshLink` implementing `OsewaLink` (`forward` via loopback `ServerSocket` → `SSHClient.forwardLocal`, `openSession` via SSH PTY exec → `WritableRawTerminal`, keepalives, reconnect backoff, `networkChanged()`), plus `probeSshHost` for onboarding/verification.
- **Native terminal hook (`packages/at_native/`)**:
  - `WritableRawTerminal` and `AtNative.createTerminal` expose `libghostty-vt` to non-osewa transports (`packages/at_native/lib/at_native.dart`, `packages/at_native/lib/src/ffi/at_native_ffi.dart`, `packages/at_native/lib/src/ffi/raw_terminal_impl.dart`).
- **Host storage & controller (`app/lib/pairing/saved_pairing.dart`, `app/lib/app_controller.dart`)**:
  - `SavedPairing` carries `HostTransport` (`osewa` or `ssh`) and `SshConfig` with full backward compatibility for existing osewa pairings.
  - `AppController.start()` opens either osewa or `SshLink` — one active transport per host, never both at once.
- **Verification (`app/test/ssh_transport_test.dart`)**:
  - Unit tests for keygen, policy, pinning, shell quoting, and `SavedPairing` JSON compatibility.
  - Real OpenSSH 10.2p1 integration tests verifying `mlkem768x25519-sha256` handshake, refusal of classical-only `curve25519-sha256` servers by default, explicit opt-in compatibility, TOFU host-key pinning, TCP forwarding, PTY exec into `WritableRawTerminal`, and `AppController` gateway boot without opening osewa.

## Post-quantum security model

- **Threat**: "Harvest now, decrypt later" — an adversary recording classical ECDH (`curve25519-sha256`) SSH traffic today can decrypt it retroactively once a cryptographically relevant quantum computer exists.
- **Mitigation**: `SshKexPolicy.postQuantumOnly` offers only `mlkem768x25519-sha256` (NIST FIPS 203 ML-KEM-768 + X25519 hybrid, OpenSSH 9.9+ supported, OpenSSH 10.0+ default). An attacker must break both ML-KEM-768 and X25519 to recover session keys, and cannot silently downgrade the connection to classical KEX.
- **Transport hardening**: Terrapin (CVE-2023-48795) strict KEX via `dartssh2` 4.3.0; AEAD ciphers only (`chacha20-poly1305@openssh.com`, `aes256-gcm@openssh.com`, `aes128-gcm@openssh.com`); Encrypt-then-MAC only (`hmac-sha2-256-etm@openssh.com`, `hmac-sha2-512-etm@openssh.com`); SHA-1 host keys (`ssh-rsa`) excluded; host-key change during rekey rejected.
- **Authentication & host keys**: Ed25519 today (authentication is online, not vulnerable to harvest-now-decrypt-later; once OpenSSH standardizes ML-DSA signatures, user and host keys can upgrade alongside it).

## Open Design handoff (required before UI)

No Flutter UI or user-facing copy for SSH ships until these are designed and approved in Open Design (`app/connect.html`, `app/settings.html`, `specs/flow.md`):

1. **Onboarding (`app/connect.html`)**:
   - How a user chooses between Osewa QR pairing (`redil pair`) and SSH connection setup (e.g. secondary action below QR / mode switch).
   - SSH setup form: host/IP, port (default `22`), username, session name (default `pi`), gateway port (default `7461`, collapsible/advanced), and copyable phone Ed25519 public key (`ssh-ed25519 ...`) with setup instruction for `~/.ssh/authorized_keys`.
   - **TOFU host-key confirmation sheet**: displays server host, key type (`ssh-ed25519`), and `SHA256:...` fingerprint from `SshProbeHostKeyUnknown`, with explicit Trust & Connect / Cancel actions.
   - **Error states & copy**:
     - `SshProbeHostKeyChanged`: high-contrast warning showing expected vs received fingerprint; refuses silent reconnect.
     - `SshProbePostQuantumUnsupported`: explains the server does not support post-quantum `mlkem768x25519-sha256` (requires OpenSSH 9.9+), with an explicit opt-in path if the user chooses `preferPostQuantum`.
     - `SshProbeAuthFailed`: key not yet authorized on host (link back to copy public key).
     - `SshProbeUnreachable`: host/port unreachable.
2. **Settings (`app/settings.html`)**:
   - `// machine`: show active transport (`SSH · mlkem768x25519` vs `osewa`), host key fingerprint, and `Edit SSH` / `Forget this machine`.
   - `// ssh key` (or under `// machine`): view phone's Ed25519 fingerprint, copy public key, rotate key (with confirmation).
   - Optional transport fallback toggle (only if a host is configured with both osewa and SSH later).
