# TelegramSigner — private, self-hosted IPA signing

For a public bot, use the [public Mini App](Public/README.md) instead. Do not share this worker’s identity or run both with the same bot.

A standalone SwiftPM executable using the existing [SignKit](../Packages/SignKit) library. Keep the two directories in the same relative layout. No iPhone app changes, public listener, webhook, installation service, accounts or payments. Run **one instance per dedicated bot**, for one trusted owner only.

**Privacy:** Telegram bot chats are not end-to-end encrypted. Telegram receives and may retain both IPAs. The returned file contains the *full provisioning profile* (possibly registered device IDs), public certificates and signed entitlements. It can be saved and shared; keep it private. The service never exports the private key, sends a standalone certificate or accepts signing material through chat. Never upload secrets, including inside an IPA. Use local signing instead if this disclosure isn't acceptable.

## Host setup

Use a private Linux worker with a current Swift 6 toolchain, zlib development headers, trusted system CA certificates, an accurate clock and outbound HTTPS to `api.telegram.org`. No port needs to be exposed. With the repository root as the build context, the host's build and test commands are:

```sh
swift test --package-path TelegramSigner
swift build --package-path TelegramSigner -c release
swift build --package-path TelegramSigner -c release --show-bin-path
```

Run the resulting `TelegramSigner` executable as the worker's only long-lived process, with no arguments. Use a dedicated Telegram bot created through [BotFather](https://core.telegram.org/bots/features#botfather), disable joining groups and ensure it has no webhook or other poller. Use a verified numeric Telegram **user** ID, not a username. The worker never discovers or enrolls the first person who contacts it.

Configure the following **runtime environment names only** through the host's private secret facility, separate from builds, tests and source control:

| Name | Meaning |
| --- | --- |
| `TELEGRAM_BOT_TOKEN` | Dedicated bot's Bot API token |
| `TELEGRAM_OWNER_ID` | Sole owner's positive decimal user ID |
| `SIGNER_P12_BASE64` | Single-line standard Base64 of the password-protected RSA PKCS#12 identity |
| `SIGNER_P12_PASSWORD` | Nonempty password for that identity |
| `SIGNER_PROFILE_BASE64` | Single-line standard Base64 of the matching original Apple-issued iOS provisioning profile |

Base64 is not encryption. Never put secrets in arguments, command history, build logs, images or chats. Keep environment access restricted. Host environment size limits apply. Restart after rotation. Invalid local configuration stops startup before polling. Token format and owner ID syntax are checked locally; only Telegram knows whether a token works. A wrong owner ID can authorize the wrong person. Protect the owner's Telegram account with two-step verification.

Use a dedicated unprivileged account and isolated ephemeral temporary storage with at least 1 GiB free, plus host CPU, memory and disk limits. Disable request/debug logging, crash dumps and proxy tracing: Telegram API URLs contain the bot token. Do not share this signing worker with other workloads. Temporary inputs, extracted data and output are removed on ordinary success and failure, not securely erased; discard the worker's temporary storage after a crash. Runtime failures use generic messages; polling backs off silently. Check host health and bot configuration privately if it doesn't respond.

## Use from Telegram

1. After startup, send `/start` in the bot's private chat. Startup discards pending updates; resend if necessary. Both chat ID and sending user ID must match the owner.
2. **My Certificate** shows the loaded identity's earliest expiry. **Check P12** runs a local RSA sign/verify check against the loaded certificate. **Settings** is read-only.
3. Tap **Sign IPA**, read the privacy notice and wait for the reply. Within two minutes send a single trusted `.ipa` document you own, with the exact caption `I own this IPA`. This is a self-attestation, not a technical ownership check. Do not forward files or use albums. Telegram may omit forwarding metadata when content is copied.
4. The next owner message consumes the prompt; `/cancel` clears it. A running job cannot be cancelled from chat. Success returns `signed.ipa` only to the configured private chat. Nothing is hosted for installation. No automatic job retries; check the chat before starting again after a delivery failure.

## Compatibility and limits

- Hosted Bot API: [getFile](https://core.telegram.org/bots/api#getfile) up to 20 MB, [sendDocument](https://core.telegram.org/bots/api#senddocument) up to 50 MB. Conservative byte limits: 20,000,000 in and 50,000,000 out. [getUpdates](https://core.telegram.org/bots/api#getupdates) uses 30-second long polling, a batch of one and an in-memory offset. Only new messages are processed. No URL imports, arbitrary commands or redirects.
- For small, trusted developer builds only. Single `Payload/*.app` tree, ZIP32 stored/deflated entries, no symlinks, archive comments, nested apps or extensions. Up to 4,096 entries, 48 MiB per file, 96 MiB expanded, 32 thin unencrypted arm64 Mach-O files. Strict parsing may reject otherwise valid exports. Input is rebuilt from bounded reads with CRC checks. **Not a sandbox**: do not process third-party or hostile archives. There is no independent signing process timeout.
- Requires a current RSA key/certificate pair with an RSA chain SignKit can check to a known Apple root, and a current matching iOS device or enterprise profile with a compatible team prefix and bundle ID. Use trusted Apple-issued material only: profile structure and metadata are checked, **not** its CMS signature or online revocation status. The bot does not register devices or check a particular device ID. No ad-hoc fallback in the service, bundle ID rewriting or removal of device restrictions. SignKit applies profile entitlements; warnings block delivery. A successful signature does not guarantee installation or feature compatibility.
- Offline tests use mocked messaging and a synthetic ad-hoc SignKit fixture. They do not contact Telegram, use production signing material, or test device installation.
