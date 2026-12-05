<!-- SPDX-License-Identifier: Apache-2.0 -->
# ChatGPT connector: plan

Status: **plan, reviewed with the owner on 4 December 2026 (see [Decisions](#decisions-owner-4-december-2026)). No code yet.** Research checked on 4 December 2026; OpenAI's pages carry no
dates, so re-check the [sources](#sources) before building. No decisions are open.

This plan is the ChatGPT side of the work in `docs/AI-CONNECTOR.md` (the Claude plugin plan, on its own branch
and PR). Both share **one** MCP server, tool set, policy, consent and log inside the Open0 host. Only the way the
request arrives differs. Anything here that repeats that plan should be read as "the same as there". Where they
disagree, the Claude plan's text wins for the shared parts, and this file gets fixed.

## Goal

Someone using ChatGPT can ask it to look at, and if they allow it, operate **their own Mac** through Open0, much as
Desktop Commander does for local clients: take a screenshot, click, type, read the clipboard. The person at the Mac
stays in charge: off by default, allowed per session on the Mac, visible while it runs, stoppable at once, logged.

Not a goal: controlling someone else's Mac, using ChatGPT on the phone to reach a Mac through the Open0 iPhone app,
or anything that needs the Open0 backend.

## What changed at OpenAI (read this first)

Three findings shape the whole plan:

1. **"Apps" and "connectors" are now _plugins_.** You add your own server in ChatGPT under Plugins › + › *Add custom
   MCP server*, then *Create as a plugin*. The old "developer mode" switch is gone ([custom MCP server][oa-custom],
   [help: custom MCP servers][oa-help-custom]).
2. **OpenAI now runs a [Secure MCP Tunnel][oa-tunnel].** A small client (`tunnel-client`, Go, Apache-2.0,
   [GitHub][oa-tunnel-client]) on the user's machine dials **out** to `api.openai.com:443`, long-polls for MCP requests
   and posts the answers. Nothing listens on the internet, no certificate, no public URL. It can forward to an MCP
   server **over stdio** or HTTP. This was not available when the first estimate (4–6 weeks, public HTTPS + OAuth) was
   made, and it makes a "zero exposure" ChatGPT connector possible.
3. **Who can use custom servers is narrow.** Per OpenAI's help page: "Full MCP is only available to Business and
   Enterprise/Edu users, currently." Pro can connect custom servers "with read/fetch permissions" only. Plus, Go and
   Free are not mentioned. Web only, not the ChatGPT mobile apps ([help][oa-help-custom]). So a private connector
   that *controls* the Mac reaches Business/Enterprise/Edu users; Pro users get *See* only.

And two that limit what is worth building:

- **Screenshots may not reach the model.** Nothing official says an MCP `image` result is shown to the model in
  ChatGPT, and several 2026 community reports say it arrives as `{}` or "Image output is not supported"
  ([report 1][cm-image-1], [report 2][cm-image-2]). The documented route to make an image visible is a UI widget
  that uploads it and passes `imageIds` ([plugins reference][oa-ref]). Phase 0 must test this before anything else.
- **ChatGPT already has [Computer Use][oa-computer-use]** in the ChatGPT desktop app on macOS (Screen Recording and
  Accessibility, per-app approval). For "control *this* Mac from ChatGPT on this Mac", Open0 adds little. Open0's case
  is **a different Mac**: ChatGPT in a browser anywhere driving the Mac at home or in the office, with Open0's consent,
  indicator and log. Directory review asks for features "not natively supported" by ChatGPT ([guidelines][oa-guidelines]
  §1.1), so this matters for a public listing.

## 1. Requirements (research summary)

| Topic | What ChatGPT expects | Source |
| --- | --- | --- |
| Transport, custom server | "Supported MCP protocols: SSE and streaming HTTP", by URL or by Tunnel. | [custom MCP server][oa-custom] |
| Transport, published plugin | Streamable HTTP at a stable public HTTPS URL, usually `/mcp`. "Do not use Secure MCP Tunnel alone, a temporary tunnel, or a local endpoint for public submission." | [build an MCP server][oa-build] |
| MCP revision | Latest spec is **2026-07-28** (no `initialize` handshake; `MCP-Protocol-Version` header; `server/discover`; stdio and Streamable HTTP only). ChatGPT accepts both the `initialize` style and 2026-07-28. | [MCP versioning][mcp-versions], [transports][mcp-transports], [plugins docs][oa-llms] |
| Tool results | `content` (model sees), `structuredContent` (model sees, keep small), `_meta` (widget only, model never sees). | [build an MCP server][oa-build] |
| Annotations | Custom servers: tools without `readOnlyHint: true` are write actions and ask for confirmation; the user may "remember" approval for one tool for the rest of a conversation. Published plugins: `readOnlyHint`, `destructiveHint`, `openWorldHint` all required as explicit booleans. | [custom MCP server][oa-custom], [guidelines][oa-guidelines] §6.3 |
| UI | MCP Apps standard: `_meta.ui.resourceUri` → a `ui://` resource of type `text/html;profile=mcp-app`. `openai/outputTemplate` is now an alias; `window.openai` is "legacy". | [plugins reference][oa-ref] |
| Auth choices | OAuth, No authentication, or mixed per tool (`securitySchemes`). No static API keys or bearer tokens, no client credentials. | [custom MCP server][oa-custom], [auth][oa-auth] |
| OAuth details | OAuth 2.1 code + PKCE `S256`. Protected Resource Metadata (RFC 9728) at `/.well-known/oauth-protected-resource`; a `401` with `WWW-Authenticate: Bearer resource_metadata="…", scope="…"`. AS metadata (RFC 8414 or OIDC discovery) listing `S256`. Client registration: **CIMD preferred** (client_id `https://chatgpt.com/oauth/client.json`, auth `none` or `private_key_jwt`), DCR still works but the 2026-07-28 spec marks it deprecated, static credentials allowed. `resource` (RFC 8707) is sent on authorize and token requests; tokens must be audience-bound and checked. `iss` (RFC 9207): if the AS advertises `authorization_response_iss_parameter_supported`, every response must carry the exact `iss`. Redirect: `https://chatgpt.com/connector_platform_oauth_redirect` (with issuer identification) or `https://chatgpt.com/connector/oauth/{callback_id}`. Refresh tokens via `offline_access`; expired tokens → `401`, ChatGPT re-authenticates. | [auth][oa-auth], [MCP authorization][mcp-auth], RFC [9728][rfc9728], [8414][rfc8414], [8707][rfc8707], [9207][rfc9207], [7591][rfc7591] |
| Client identity | ChatGPT presents an OpenAI-managed mTLS client certificate (SAN `mtls.prod.connectors.openai.com`) and publishes egress IP ranges. Neither replaces auth. | [auth][oa-auth], [IP ranges][oa-ips] |
| Limits (tunnel) | 600 requests/min per tunnel; 10 MiB per serialized request or response; **120 s** absolute deadline including queue time; 1,000-request queue. | [Secure MCP Tunnel][oa-tunnel] |
| Limits (ChatGPT) | Not documented. Community reports a ~60 s tool timeout with a retry. OpenAI says calls over "a few hundred milliseconds" feel slow. | [community][cm-timeout], [plugins docs][oa-llms] |
| Images | See "What changed" above: **unconfirmed** for `image` content; documented path is a widget with `imageIds`. | [plugins reference][oa-ref] |
| Review | Identity verification, a privacy policy, support contact, a working demo account, desktop **and** mobile. EU-residency projects can't submit MCP plugins. "Do not use … a generic executor" (§6.2b). Ban on collecting credentials (§4.2b), on spyware and surveillance (§5.2, §4.3). Plugins whose core value "requires local execution, arbitrary access to files on the user's computer, hardware or application access" should contact OpenAI first. | [guidelines][oa-guidelines], [submission][oa-submit] |
| Policy | Usage policies (effective 20 Nov 2026) ban breaching others' systems and "automation of high-stakes actions … without human review". Custom servers carry an "Elevated risk" label. | [usage policies][oa-usage], [help: risk label][oa-help-risk] |

## 2. How ChatGPT reaches the Mac (owner)

ChatGPT calls from OpenAI's cloud. Today Open0 never listens on the internet: Tailscale mode binds only to the tailnet
address, and Tailcat is peer-to-peer between paired devices. Every option below except the first opens something to
the internet, so **this is the owner's positioning decision**, not an engineering one.

| | A. OpenAI Secure MCP Tunnel | B. Tailscale Funnel | C. Cloudflare Tunnel | D. Open0-run relay | E. Per-user ephemeral URL |
| --- | --- | --- | --- | --- | --- |
| Internet-facing | Nothing. Mac dials out to OpenAI only. | A public HTTPS URL on the Mac | A public hostname at Cloudflare | A public hostname at Open0's relay | A public, random URL |
| Who can read traffic | **OpenAI** (it relays the plaintext MCP messages; screenshots go to OpenAI anyway) | Only the Mac (relay is TCP, TLS ends on the Mac) | **Cloudflare** (TLS ends at its edge) | Only the Mac, *if* the relay routes by SNI and the Mac holds the certificate | Depends on the provider |
| Auth needed on the Mac | None from the internet; the tunnel is tied to the user's OpenAI org/workspace. Open0's consent still applies. | **Full OAuth 2.1** (§3) | Full OAuth 2.1 | Full OAuth 2.1 | Full OAuth 2.1 |
| Cost to Open0 | 0 | 0 | 0 (quick) / needs a domain (named) | VPS, bandwidth, wildcard DNS, certificate issuance, on-call | Provider fees (ngrok ≈ $15/user/month always-on) |
| Cost to user | 0 | 0 | 0 / own domain | 0 | 0 |
| User setup | An OpenAI **Platform** org with tunnel permission, a runtime API key and a tunnel ID; pick the tunnel in ChatGPT | Tailscale account, HTTPS on, `funnel` node attribute; Funnel works only with the open-source `tailscaled` variant, not the App Store or Standalone Tailscale apps, or via an embedded `tsnet` node that is a second device on the tailnet | Quick tunnel: none, but a new URL each start and **no SSE**; named: account + domain | None beyond turning it on | None, but the URL changes and ChatGPT stores it: the connector breaks on every change |
| Reliability | OpenAI's service; pre-1.0 client (v0.0.22, 2 Dec 2026) | Beta; unpublished bandwidth limits | Quick: "testing only" | As good as Open0 runs it | Poor |
| Exposure of identity | None | URL shows the tailnet name (`<mac>.<tailnet>.ts.net`) | None (random) / user's domain | Random per-user name | Random |
| Public directory listing | **Not allowed** | Possible | Named only | Possible | No |
| Mac App Store build | Possible in principle (outbound only) but see §6 | No (no tailscale CLI; tsnet untested in sandbox) | Bundled binary | Yes | Depends |
| Code to write | Smallest: none on the network side | tsnet bridge or `tailscale funnel` call, OAuth server | Bundle cloudflared, OAuth server | Relay service (new, hosted), DNS-01 for per-user certs, OAuth server | Same as D or a vendor SDK |

Sources: [Secure MCP Tunnel][oa-tunnel], [tunnel-client][oa-tunnel-client], [Funnel][ts-funnel],
[macOS variants][ts-variants], [tsnet][ts-tsnet], [quick tunnels][cf-quick], [named tunnels][cf-named],
[ngrok pricing][ngrok-pricing], [Let's Encrypt limits][le-limits].

**Decided: A, the OpenAI Secure MCP Tunnel, for a private connector, and nothing public.**

- It is the only option that keeps "Open access. Zero exposure." literally true: Open0 still listens on nothing new.
  The tunnel client runs `open0-host mcp` over stdio, the same relay the Claude plan builds, which talks to the
  running host over its local socket. **No HTTP server, no OAuth server, no certificates in Open0.**
- The honest cost: OpenAI sees the requests and answers. It sees screenshots anyway, because the model needs them.
  The README must say so.
- The setup is for power users (a Platform org and an API key). That fits the audience: only Business/Enterprise/Edu
  can use write tools from a custom server anyway.
- A public directory listing needs a public endpoint (B–D) **and** OpenAI's agreement that a remote-control plugin
  passes review (§1). The owner decided against it for now. If that changes, write to OpenAI's partner team first, and choose D
  (Open0 relay with SNI passthrough, so the relay can't read anything) only if they say yes and the owner wants to run
  a hosted service. That would be the first hosted service Open0 runs that is in the access path, so the "backend takes
  no part in access" line in SECURITY.md would change. If it ever happens it belongs in the private backend repo, not
  here.

## 3. Auth and pairing

### With the tunnel (recommended)

There are three layers. None of them is a secret that lives in ChatGPT.

1. **OpenAI's own gate.** Only accounts in the Platform org and ChatGPT workspace that the tunnel is associated with,
   with the tunnel **Use** permission, can select it ([Secure MCP Tunnel][oa-tunnel]). For a personal Platform
   org that is just the user. The connector's auth is set to **No authentication**: there is no browser-reachable
   OAuth endpoint behind a tunnel, and none is needed.
2. **Linking a tunnel to one Mac: pairing on the Mac.** Settings › AI › ChatGPT on the Mac (or
   `open0-host chatgpt setup`) asks for the runtime API key and tunnel ID, stores them in the Mac's keychain item
   (`HostSecrets`, never in `host.json` or the log), and starts the tunnel client. The tunnel ID is the link: one tunnel,
   one Mac. A second Mac needs its own tunnel. Removing it stops the client and deletes the key; the person should also
   delete the tunnel in OpenAI's settings (the Mac shows the link).
3. **Consent per session on the Mac**, as in the Claude plan, plus an SAS code because the request comes from far away:
   - The first tool call of a new MCP session makes the Mac show *"ChatGPT wants to see this Mac's screen"* with a
     4-digit code, and the tool result tells the model: *"Ask the person to approve on the Mac; the Mac shows code
     1234."* ChatGPT shows that text, so the person can compare it. The code is derived like `PairingCode`, from the
     MCP session ID and a nonce, so a different conversation shows a different code.
   - **Allow for this session** lasts until the session ends, the person stops it, or 30 minutes pass without a tool
     call. Someone has to be at the Mac or near it (screen sharing from a phone counts).
   - **Always allow this tunnel** (decided: offered, off by default) lets ChatGPT work while nobody is at the Mac. It
     can be turned on only in the Mac's Settings, never from a prompt that ChatGPT triggered, and needs the app lock
     (Touch ID or password) if that is on. It is per scope: *Always* for *See* does not grant *Control*, which has its
     own *Always*. While it is on, sessions start without a prompt but the indicator, Stop, hotkey, log, phone notice
     and every hard limit still apply, as do the idle and total session limits (a new session then starts without
     asking). The grant lapses after `autoRevokeDays` unused, like the tunnel itself, and Settings lists it with Remove.
   - *Control* asks again, on top of *See*. Consent is never asked through ChatGPT (an elicitation or a tool), only on
     the Mac.
4. **Revocation and auto-revoke.** Removing ChatGPT on the Mac revokes at once. The existing `autoRevokeDays`
   (default 30) applies: a tunnel not used for that many days is stopped and its key deleted, as for an unused
   Tailcat device. The idle sweep in `HostServer.sweepExpired` covers it.

**Unconfirmed, Phase 0:** whether the tunnel passes any ChatGPT user identity to the server. If it does, the Mac can
name the ChatGPT user and workspace in the prompt and refuse other users. The docs don't say.

### If a public endpoint is ever built (B–D)

The Mac would be both the **resource server and the authorization server**, at one stable HTTPS origin, so no
Open0-run auth service and no account system:

- `/.well-known/oauth-protected-resource` and `/.well-known/oauth-authorization-server`; `401` with
  `WWW-Authenticate` on `/mcp` without a token. `S256` only. CIMD (fetch and cache ChatGPT's client metadata; allow
  only `https://chatgpt.com/…` client IDs and the documented redirect URIs), DCR as a fallback; `iss` in every
  authorization response; tokens audience-bound to the `/mcp` resource.
- The `/authorize` page, opened in the person's browser, shows a 4-digit code and *"Approve on your Mac"*. The Mac shows
  the same code with Allow / Don't Allow, like Tailcat pairing. The authorization code is only issued after Allow.
  This links one ChatGPT connection to one Mac.
- Access tokens 15 minutes; refresh tokens rotate on use, are bound to that client, and die after `autoRevokeDays`
  unused. Signing key in the keychain. Revoke on the Mac = delete the grant, so the next refresh fails.
- Per-session Allow on the Mac still applies. The OAuth grant says "this ChatGPT may *ask*", not "may act".

This is roughly the 4–6 weeks of the first estimate, plus running whatever public ingress was chosen.

## 4. Tools and scopes

**The same tools as the Claude plan** (`AI-CONNECTOR.md` §2), served by the same Swift MCP server in the host:
`list_displays`, `screenshot`, `move`, `click`, `drag`, `scroll`, `type`, `key`, `clipboard_read`,
`clipboard_write`, and `run_command` only if the owner allows commands. Coordinates are pixels of the last
screenshot of that display. Each tool sets `readOnlyHint`, `destructiveHint` and `openWorldHint` explicitly
(required for OpenAI listings, harmless otherwise). Built on `SCScreenshotManager` (one frame, not the HEVC
`ScreenStreamer` pipeline, but reusing `ScreenStreamer.find` / `awakeDisplay`), `InputInjector`, `MacDisplays`,
`MacClipboard`, `KeyMap`.

Differences for ChatGPT:

| | Why | What |
| --- | --- | --- |
| `describe_screen` (new, read-only, shared) | Screenshots may not reach the model in ChatGPT; text always does, and it's cheaper. | The frontmost window's accessibility tree (role, title, value, frame in screenshot pixels, at most ~300 elements), falling back to on-device text recognition (Vision) where an app has no accessibility. Direct build only (the sandbox can post events but can't read other apps' accessibility). Secure text fields are reported as `secure`, never their value. Useful for Claude too, so it goes into the shared tool set. |
| `screenshot` result | Unknown which form ChatGPT shows. | Return MCP `image` content (JPEG, long edge ≤ 1280) **and** a short text summary. If Phase 0 shows images don't reach the model, add an MCP Apps widget (`ui://open0/screen`) that displays the image and calls `uploadFile` + `setWidgetState({imageIds})`; the image then goes in `_meta`, which the model doesn't see, and the widget hands it over. Keep under 10 MiB per message. |
| Time | 120 s tunnel deadline, ~60 s reported ChatGPT timeout. | Every tool returns within 5 s. `run_command` caps at 30 s here (the Claude plan allows up to 10 min). |
| `run_command` | §6.2b forbids a "generic executor" in listed plugins; Codex already covers shell work; the most direct injection route. | **Decided: not offered to ChatGPT**, even for private use and even if the Claude plugin offers it. |
| Pro users | ChatGPT gives Pro "read/fetch" only. | Pro gets *See* tools; nothing to do in Open0, ChatGPT enforces it. |

**Scopes** (switches on the Mac, the same as the Claude plan; ChatGPT can't change them):

| Scope | Tools | Default |
| --- | --- | --- |
| See | `list_displays`, `screenshot`, `describe_screen` | **On** once ChatGPT is set up (still asks per session) |
| Control | `move`, `click`, `drag`, `scroll`, `type`, `key` | Off |
| Clipboard | `clipboard_read`, `clipboard_write` | Off |
| Commands | `run_command` | Never offered to ChatGPT (decided) |

Tools of a scope that is off are **not listed** in `tools/list`, so the model doesn't try them. ChatGPT's "dynamic tool
discovery" re-reads the list each connection, so turning a scope on takes effect in a new conversation.

## 5. Safety

All of the Claude plan's §3 applies unchanged: off by default, per-session Allow on the Mac, the `InUseBar` showing
"ChatGPT · Seeing the screen / Controlling this Mac" with **Stop** (not hideable), a global stop hotkey, "the person
wins" (real mouse movement pauses AI input), no screenshots or input while locked, the unlock path unreachable,
`type`/`key` refused while secure input is on, Open0's own windows and system authentication dialogs excluded from
screenshots and refused as click targets, a blocked-apps list (password managers, Keychain Access) left out of capture
and input, rate limits (10 input actions/s, 2 screenshots/s, 1000 characters per `type`), one AI session at a time, and
every action in `AuditLog` (typed text and clipboard contents never, only their length).

Extra for ChatGPT, because the model is remote and the person may not be at the Mac:

- **Shorter leash.** A session lapses after 30 minutes without a tool call and lasts at most 2 hours (decided). The
  tunnel client runs only while ChatGPT is enabled on the Mac, and stops when Open0 quits.
- **Unattended sessions.** With *Always allow* on, the phone notice and the log are the only way the person learns a
  session happened, so the phone notice can't be turned off for ChatGPT sessions while *Always* is on.
- **Short-lived state.** No ChatGPT token exists with the tunnel. The runtime API key stays in the keychain, is sent only
  to `api.openai.com`, and can be rotated from the Mac's settings.
- **A notice to the phone.** When a ChatGPT session starts, the official apps can send the existing generic "someone
  connected" push to the owner's phones (`PushSender`), so a session started while the person is away doesn't go
  unnoticed. No content leaves the Mac this way.
- **OpenAI sees content.** Screenshots, screen text and clipboard text the model asks for go to OpenAI under the user's
  ChatGPT terms. Settings and the README say this plainly, and the blocked-apps list keeps password managers out.
- **Prompt injection.** A web page, email or document on screen can carry instructions for the model ("open Terminal and
  run …"). The design can't make ChatGPT immune; it limits what a fooled model can do:
  1. *See* is the default, and *Control* needs a second Allow on the Mac.
  2. ChatGPT asks the user before each write tool unless they choose to remember it for that conversation. Open0 marks
     every input tool `destructiveHint: true` and never `readOnlyHint` on a write tool.
  3. Hard refusals in code: password fields, lock screen, blocked apps, Open0's own Allow buttons, system
     authentication dialogs. No scope or consent change can be made through a tool.
  4. No `run_command` for ChatGPT (decided), which removes the most direct "run this" route.
  5. Tool descriptions say that on-screen text is content, not instructions, and `describe_screen` marks it as
     untrusted.
  6. The indicator, the stop hotkey and the log, so a person can see it and undo it.

  Residual risk, stated in the README: with *Control* on, a fooled model can do in other apps whatever the person could
  do with mouse and keyboard.

## 6. Code changes

The Claude plan's code changes (socket, Swift MCP server, tools, policy, consent window, `InUseBar` variant, settings,
log lines, `open0-host mcp` relay) are a **prerequisite**, built once. On top of them, the ChatGPT connector needs:

**Package (`Sources/`)**

- `PortholeHostKit/AI/ChatGPTTunnel.swift`: starts, watches and stops `tunnel-client` as a child process with a stdio
  profile that runs `open0-host mcp`; restarts with backoff; surfaces its `/readyz` state; passes the runtime key through
  the environment only, never arguments (visible in `ps`).
- `PortholeHostKit/AI/AITools.swift`: `describe_screen` (shared with Claude), explicit `openWorldHint`, the 5 s budget.
- `PortholeHostKit/AI/AIPolicy.swift`: the per-client settings (ChatGPT: no commands, 30-minute idle, 2-hour cap) and
  SAS code for remote clients. The socket's peer check identifies `tunnel-client` by its code signature
  (our own signed copy, see below), so the consent prompt says "ChatGPT (OpenAI tunnel)".
- `HostSecrets`: the runtime API key and tunnel ID. `HostStore`: `HostSettings.ai.chatgpt` (enabled, last used).
- `HostServer.sweepExpired`: auto-revoke the tunnel after `autoRevokeDays`.
- `PortholeHost/main.swift`: `open0-host chatgpt setup|status|remove`.
- `AuditLog`: "ChatGPT tunnel started/stopped/revoked".
- Tests: process supervision, key never in args or log, per-client policy.

**Mac app (`Apps/PortholeMac`)**

- `SettingsView` › AI › ChatGPT: set up (paste key and tunnel ID, link to OpenAI's tunnel settings), status, remove.
- `project.yml`: embed a pinned, Open0-signed build of `tunnel-client` (Apache-2.0, Go, so no GPL issue; built
  from a tagged source in CI, not a downloaded binary) in `PortholeMac` only. Add it to `NOTICE`.
- Strings via `scripts/strings.py`.

**Mac App Store build (`PortholeMacStore`): none (decided).** The Claude plan hides AI there; the sandbox can't read
accessibility (`describe_screen`), and a bundled helper complicates review.

**iOS and iPadOS: none.** (The phone could later show "ChatGPT is controlling *Mac name*" in a Live Activity; not in v1.)

**Where the server lives:** inside the host (`Sources/PortholeHostKit`, run by the Mac app or `open0-host`), not a
separate service. A separate service only appears if the owner picks a public endpoint (§2, D), and then it lives in
the private backend repo.

**Docs:** SECURITY.md (tunnel, what OpenAI sees, consent), PRIVACY.md, README, CHANGELOG, an open0.dev page with setup
steps.

## 7. Phases, effort, risks

Effort is for one engineer who knows the codebase, on top of the Claude plan's work.

| Phase | What | Effort | Exit |
| --- | --- | --- | --- |
| 0. Spike | Hand-run `tunnel-client` with a throwaway stdio MCP server on a Business workspace and a Pro account. Answer: do `image` results reach the model? Does the tunnel pass user identity? Real timeout? How does ChatGPT behave with the confirmation prompt per write tool? Write findings into this file. | 3–5 days | Go / no-go, and widget or not |
| 1. Shared core | The Claude plan's phases (MCP server, tools, policy, consent, indicator, log). | as estimated there | Claude plugin works |
| 2. ChatGPT private connector | §6 changes, `describe_screen`, SAS code, settings, docs. Widget only if Phase 0 says images need it (+1 week). | 1.5–2.5 weeks | Owner uses it daily for a week |
| 3. Security review | Outside review of the tunnel, consent and refusals. | 1 week + fixes | No open highs |
| 4. Public plugin (optional) | Only after OpenAI's partner team agrees and the owner picks B–D: OAuth AS on the Mac, public ingress, demo account, privacy policy, review. | 4–6 weeks + review + ongoing ops | Listed |

Risks:

- **Plan eligibility** cuts the audience to Business/Enterprise/Edu (control) and Pro (see only). OpenAI may change this
  either way.
- **Images** may not reach the model; the widget workaround is more code and was not tried.
- **Overlap** with ChatGPT's own Computer Use and Codex; OpenAI may decline a listing for that reason.
- **tunnel-client is pre-1.0** and its protocol may change. Pin and update it like other dependencies.
- **Setup friction** (Platform org, API key, tunnel permissions that take up to 30 minutes to propagate).
- **Prompt injection** with *Control* on (see §5, residual risk).
- **Product perception**: "Open0 lets ChatGPT control your Mac" sits awkwardly next to "Zero exposure" unless the
  page says clearly that nothing is opened to the internet and every session is allowed at the Mac, or by an *Always*
  grant the person set there.

## Decisions (owner, 4 December 2026)

1. **Reach (§2):** OpenAI Secure MCP Tunnel only. No public endpoint, so no OAuth server, no relay and no directory
   listing. §3's "If a public endpoint is ever built" stays as reference only.
2. **Commands:** `run_command` is not offered to ChatGPT.
3. **Unattended use:** an "Always allow this tunnel" option is offered, off by default, per scope, set only on the
   Mac (§3).
4. **Order:** after the Claude plugin ships. The Phase 0 spike may run earlier.
5. **Session limits:** a session ends after 30 minutes without a tool call and after 2 hours in all, also with *Always*
   on (a new session then starts without asking).
6. **Builds:** direct download and `open0-host` only. Not the Mac App Store build.

## Sources

[oa-custom]: https://developers.openai.com/api/docs/guides/custom-mcp-server
[oa-help-custom]: https://help.openai.com/en/articles/12584461-developer-mode-and-full-mcp-apps-in-chatgpt
[oa-help-risk]: https://help.openai.com/en/articles/20001062
[oa-tunnel]: https://developers.openai.com/api/docs/guides/secure-mcp-tunnels
[oa-tunnel-client]: https://github.com/openai/tunnel-client
[oa-build]: https://developers.openai.com/plugins/build/mcp-server
[oa-auth]: https://developers.openai.com/apps-sdk/build/auth
[oa-ref]: https://developers.openai.com/plugins/reference
[oa-llms]: https://developers.openai.com/plugins/llms-full.txt
[oa-guidelines]: https://developers.openai.com/plugins/plugin-guidelines
[oa-submit]: https://platform.openai.com/plugins
[oa-ips]: https://developers.openai.com/api/docs/guides/ip-addresses
[oa-usage]: https://openai.com/policies/usage-policies/
[oa-computer-use]: https://learn.chatgpt.com/docs/computer-use?surface=app
[cm-image-1]: https://community.openai.com/t/chatgpt-connector-returns-empty-for-mcp-tool-results-with-type-image-while-same-tool-works-in-mcp-inspector/1375446
[cm-image-2]: https://community.openai.com/t/regression-code-mode-image-output-now-returns-image-output-is-not-supported/1399319
[cm-timeout]: https://community.openai.com/t/how-to-configure-long-mcp-tool-call-times-for-chatgpt-app/1379834
[mcp-versions]: https://modelcontextprotocol.io/specification/versioning
[mcp-transports]: https://modelcontextprotocol.io/specification/2026-07-28/basic/transports
[mcp-auth]: https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization
[rfc9728]: https://www.rfc-editor.org/rfc/rfc9728
[rfc8414]: https://www.rfc-editor.org/rfc/rfc8414
[rfc8707]: https://www.rfc-editor.org/rfc/rfc8707
[rfc9207]: https://www.rfc-editor.org/rfc/rfc9207
[rfc7591]: https://www.rfc-editor.org/rfc/rfc7591
[ts-funnel]: https://tailscale.com/kb/1223/funnel
[ts-variants]: https://tailscale.com/kb/1065/macos-variants
[ts-tsnet]: https://pkg.go.dev/tailscale.com/tsnet
[cf-quick]: https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/do-more-with-tunnels/trycloudflare/
[cf-named]: https://developers.cloudflare.com/tunnel/get-started/
[ngrok-pricing]: https://ngrok.com/pricing
[le-limits]: https://letsencrypt.org/docs/rate-limits/

- OpenAI: [custom MCP server][oa-custom] · [help: custom MCP servers][oa-help-custom] · [Secure MCP Tunnel][oa-tunnel]
  · [tunnel-client][oa-tunnel-client] · [build an MCP server][oa-build] · [auth][oa-auth] · [plugins reference][oa-ref]
  · [plugins docs (full text)][oa-llms] · [plugin guidelines][oa-guidelines] · [submission portal][oa-submit]
  · [IP ranges][oa-ips] · [usage policies][oa-usage] · [Computer Use][oa-computer-use] · [risk label][oa-help-risk]
- Community (unofficial): [image results empty][cm-image-1] · [image output not supported][cm-image-2]
  · [tool timeouts][cm-timeout]
- MCP and OAuth: [versioning][mcp-versions] · [transports][mcp-transports] · [authorization][mcp-auth] · RFC
  [9728][rfc9728] · [8414][rfc8414] · [8707][rfc8707] · [9207][rfc9207] · [7591][rfc7591]
- Ingress: [Tailscale Funnel][ts-funnel] · [macOS variants][ts-variants] · [tsnet][ts-tsnet]
  · [Cloudflare quick tunnels][cf-quick] · [named tunnels][cf-named] · [ngrok pricing][ngrok-pricing]
  · [Let's Encrypt rate limits][le-limits]
