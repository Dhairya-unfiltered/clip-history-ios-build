# Cloud voice (sandbox, disabled)
This branch contains a candidate streaming transport, not a service or an enabled release.
The default local voice method remains unchanged. Do not ship until real free account access, accuracy, iPhone capture, security and quota enforcement are verified.

## Protocol and pricing
Official Vercel [speech-to-text docs](https://vercel.com/docs/ai-gateway/modalities/speech-to-text) and [model page](https://vercel.com/ai-gateway/models/microsoft/mai-transcribe-2-streaming) specify short-lived, single-use streaming tokens and 24 kHz mono PCM16. The model has a published price of $0.54/audio hour and is eligible for free credits, not inherently free. As documented, $5 credits per 30-day period is around 9.26 audio hours if none is used elsewhere. Verify actual team eligibility before enabling.
The wire envelope is implemented from `@ai-sdk/gateway@4.0.180`, `@ai-sdk/provider-utils@5.0.99` original package source: transcription subprotocol, token auth subprotocol, start/PCM/audio-done, terminal finish. Partial and final segment events are not a terminal whole transcript.

## Required relay (not deployed)
A configured authenticated HTTPS token endpoint receives POST JSON:
```json
{"model":"microsoft/mai-transcribe-2-streaming","maximumAudioSeconds":30,"freeOnly":true}
```
The caller must prove an authenticated installation (for a private personal app, a secure owner-mediated enrollment can avoid a new user account). Never mint publicly accessible anonymous tokens, put a permanent gateway key into an IPA, or use a shared secret in source. Store server auth on server; device enrollment credentials must be revocable and protected by platform storage. Never send clipboard content, document text, or voice data to the token endpoint.
Server must independently:
* verify caller, fail closed on expired/revoked proof;
* pin the exact model and verified free-credit eligible provider; no automatic paid fallback;
* verify team is free-only with no payment path or auto top-up, and confirm free remaining balance; if unable to verify, return 403/429 without minting;
* enforce rate, concurrency and hard usage limits using a transactional reservation; a client-provided duration is not a security boundary, account-level no-paid protection is essential;
* mint a single-use model-bound token with short expiry using `gateway.experimental_transcription.getToken` (prefer 60s), return `Cache-Control: no-store`, no token/body logging;
* expose no provider key or permanent AI Gateway key.
Expected response (illustrative shape, not credentials):
```json
{"token":"single-use-short-lived","url":"wss://ai-gateway.vercel.sh/v4/ai/transcription-model?ai-model-id=microsoft%2Fmai-transcribe-2-streaming","expiresAt":0,"freeOnly":true,"maximumAudioSeconds":30}
```
The real expiry must be valid Unix seconds; client rejects stale/nonmatching grants, unsafe token strings and non-allowlisted hosts. Gateway connection is direct TLS. Gateway and Microsoft receive the spoken audio. No claim of ZDR until actual team/provider policy verified.

## App and keyboard integration
`CloudVoiceRelayClient(endpoint:credential:)` obtains the grant from authenticated HTTPS relay, with no default endpoint or credential. The installer must provide secure authenticated enrollment independently.
Before calling `KeyboardVoiceSession.startCloud(in:explicitConsent:grantProvider:onState:onResult:)`, show a clear separate **Cloud voice** choice and consent text (see `CloudVoiceGrant.consentText`), distinct from the **Offline voice** action. Consent must be an explicit user choice, not inferred from Full Access alone. Do not open the microphone while obtaining a grant; show connection stage and allow cancel. If user hasn't granted microphone permission, use the existing main-app setup before recording.

Pass the existing voice panel and unchanged cursor snapshot safety callbacks, with `grantProvider: { try await relay.grant() }` after confirmed opt-in. The WebKit mic page remains local and CSP blocks networking; only the native transport sends PCM. The local path remains 16k; explicit cloud path requests 24k and sends bounded live binary frames without storing audio. Stop must be a user action. Cancel, focus change, background, interruption, timeout, hard limit, queue overflow, quota or incomplete response discard the transcript; do not retry or fall back automatically. Never insert partial text. Cloud result is always review-first, then the user presses Insert at a verified destination.
Do not label this as unlimited or guaranteed accurate. A model may misrecognize Roman Hindi/Gujarati; review remains required until physical-device and natural-language benchmarks pass.
