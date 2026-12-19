<!-- SPDX-License-Identifier: Apache-2.0 -->
# ChatGPT connector: plan

Status: **plan, saved for later. No code yet.** Rewritten on 5 December 2026 around an **Open0 relay** (§2), replacing
the tunnel-only decision of 4 December. Research checked on 4 December 2026; OpenAI's pages carry no dates, so re-check
the [sources](#sources) before building. Open decisions are listed under [Decisions](#decisions).

This plan is the ChatGPT side of `docs/AI-CONNECTOR.md`. Both share **one** MCP server, tool set, policy, consent and
log inside the Open0 host (`open0-host mcp`, shipped in 0.5.0, plus the elements tools and sensitive-button checks of
`docs/AI-NEXT.md`). Only the way a request arrives differs. Where the two disagree on shared parts, `AI-CONNECTOR.md`
wins and this file gets fixed.

## Goal

Someone using ChatGPT, in a browser anywhere, can ask it to look at, and if they allow it, operate **their own Mac**
through Open0: read the screen, click, type, read the clipboard. Setting it up should be as easy as adding any other
ChatGPT plugin: no developer account, no API key, no network setup. The person at the Mac stays in charge: off by
default, allowed per session on the Mac (or on their iPhone or Apple Watch), visible while it runs, stoppable at once,
logged.

Not a goal: controlling someone else's Mac, or reaching a Mac without Open0 running on it.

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

## 2. How ChatGPT reaches the Mac: the Open0 relay

ChatGPT calls MCP servers from OpenAI's cloud, over HTTPS, at a URL. Open0 never listens on the internet, so something
has to sit between the two. This plan adds an **Open0 relay**: a small hosted service that ChatGPT talks to, and that
each Mac reaches by dialing **out**. The Mac still opens no port and needs no router, DNS or Tailscale change.

```mermaid
flowchart LR
    subgraph OpenAI["OpenAI cloud"]
        CG["ChatGPT<br/>(the person's conversation)"]
    end
    subgraph Relay["Open0 relay (hosted)"]
        EDGE["HTTPS edge<br/>/mcp + OAuth"]
        ROUTER["Router<br/>Mac ID → open link"]
    end
    subgraph Mac["The person's Mac"]
        HOST["Open0 host<br/>MCP server, consent, log"]
        UI["Allow / Stop<br/>InUseBar"]
    end
    subgraph Phone["iPhone / Apple Watch"]
        APP["Open0 app<br/>Allow · Deny"]
    end
    CG -- "MCP over HTTPS<br/>(OAuth token)" --> EDGE
    EDGE --> ROUTER
    HOST -- "outbound link<br/>(WebSocket over TLS,<br/>signed by the Mac's key)" --> ROUTER
    HOST --- UI
    HOST -. "approve session<br/>(Tailscale / Tailcat)" .-> APP
```

The relay comes in two modes. They share the service, the Mac link and the setup flow; they differ in **where TLS ends**,
which decides whether the relay can read anything.

### Mode A: Shared (the listed plugin, default)

One public URL for everyone, the only shape ChatGPT's plugin directory accepts. The relay ends TLS, runs the OAuth
server, and forwards each MCP message to the right Mac over that Mac's link.

```mermaid
flowchart LR
    CG["ChatGPT"] -- "TLS ends here" --> R["Relay<br/>shared URL /mcp"]
    R -- "MCP message<br/>(in memory only)" --> L["Mac link"]
    L --> M["Mac"]
    style R fill:#fff3cd,stroke:#b58900
```

- **Easy:** the person finds Open0 in ChatGPT's plugins, clicks Connect, signs in once with a code shown on their Mac.
- **Honest cost:** the relay sees MCP messages in plain text while forwarding them, screenshots included. It keeps
  nothing: no message, screenshot or text is written to disk or a log, only counts and timings. OpenAI sees the same
  content anyway, because the model needs it.

### Mode B: Private (relay can't read)

A per-Mac URL (`<random>.<relay domain>`) that the person pastes into ChatGPT as a custom MCP server. The relay routes
the encrypted connection by its TLS server name (SNI) without opening it. TLS ends **on the Mac**, which holds the
certificate's private key and also runs the OAuth server.

```mermaid
flowchart LR
    CG["ChatGPT"] -- "TLS to the Mac<br/>(relay sees only the name)" --> R["Relay<br/>SNI router"]
    R -- "encrypted bytes,<br/>unopened" --> L["Mac link"]
    L --> M["Mac<br/>TLS ends here<br/>+ OAuth server"]
    style M fill:#d4edda,stroke:#2e7d32
```

- **Private:** a relay compromise reveals which Macs are connected and how much they send, not what.
- **Harder:** custom MCP servers are limited by ChatGPT plan (full use on Business, Enterprise and Edu; read-only on
  Pro, §1), the URL is pasted by hand, and the Mac needs a certificate (§4.3).

### Mode C: OpenAI Secure MCP Tunnel (kept, advanced)

The 4 December design stays as an option for people who want nothing of Open0's in the path: the Mac runs OpenAI's
`tunnel-client`, which dials OpenAI directly. It needs an OpenAI Platform org, an API key and a tunnel ID. Details are
in git history (this file at commit `a5c35ec`); build it only if people ask.

### Comparison

| | A. Shared relay | B. Private relay | C. OpenAI tunnel |
| --- | --- | --- | --- |
| Setup in ChatGPT | Find Open0, Connect | Paste a URL | Pick a tunnel |
| Setup on the Mac | Turn on, confirm a code | Turn on, confirm a code | Paste API key and tunnel ID |
| Listed in ChatGPT's directory | Yes (after review) | No | No |
| ChatGPT plans | Whatever OpenAI allows for listed plugins (Phase 0) | Business/Enterprise/Edu (Pro: see only) | Business/Enterprise/Edu (Pro: see only) |
| Who can read traffic | OpenAI, and the relay in memory | OpenAI only | OpenAI only |
| Open0 runs a service | Yes | Yes | No |
| Opens a port on the Mac | No | No | No |

## 3. Setup, auth and consent

### 3.1 Linking a Mac (both relay modes)

The Mac is the anchor. The relay learns a Mac only when its person turns the connector on, and a ChatGPT account is
linked to that Mac only after the person confirms a code **on the Mac**.

```mermaid
sequenceDiagram
    autonumber
    actor P as Person
    participant M as Mac (Open0)
    participant R as Open0 relay
    participant C as ChatGPT
    P->>M: Settings › AI › ChatGPT › Turn On
    M->>R: open link, register host public key (HostProof)
    R-->>M: Mac ID (and, in mode B, its URL + certificate, §4.3)
    P->>C: Add Open0 (mode A: from plugins · mode B: paste URL)
    C->>R: OAuth authorize (PKCE)
    R-->>P: browser page: "Enter the code shown on your Mac"
    M-->>P: Mac shows a 6-character code + Allow
    P->>R: types the code
    R->>M: "ChatGPT account … wants to link" (over the link)
    P->>M: Allow (Touch ID if the app lock is on)
    M-->>R: signed grant for this ChatGPT account
    R-->>C: authorization code → tokens
    Note over C,M: ChatGPT can now *ask*. Every session is still allowed on the Mac (3.2).
```

- In **mode A** the relay is the OAuth authorization server. Its tokens are bound to one Mac ID and to the signed
  grant; the relay refuses to forward for a grant the Mac has revoked.
- In **mode B** the Mac is the authorization server (as sketched in the earlier plan's "public endpoint" section): its
  `/authorize` page shows the code prompt, and the relay never holds a token.
- The code is typed in the browser, not displayed there, so a phishing page can't relay it without also seeing the
  Mac's screen. It expires after 5 minutes and works once, like Tailcat pairing.
- One link per ChatGPT account per Mac. Settings › AI › ChatGPT lists linked accounts with Remove, and the existing
  `autoRevokeDays` (default 30) removes a link not used for that long.

### 3.2 Every session asks

A link only lets ChatGPT *ask*. The first tool call of a new MCP session needs Allow, through the same path as AI
consent today: the Mac's panel **and** `ApprovalHub` to the devices the person chose (the bell in Settings › Devices),
so it can be answered on the iPhone or Apple Watch. The prompt shows a short code that the tool result also tells the
model to repeat, so the person can match the Mac's prompt to the conversation.

```mermaid
sequenceDiagram
    autonumber
    participant C as ChatGPT
    participant R as Relay
    participant M as Mac
    participant W as iPhone / Watch
    C->>R: tools/call screenshot
    R->>M: forward (mode A: message · mode B: encrypted bytes)
    M->>M: no session yet → ask
    par on the Mac
        M-->>M: "ChatGPT wants to see Studio · code 4821"
    and on chosen devices
        M-->>W: approvalPending (aiAccess, "see")
    end
    W->>M: Allow (Face ID / wrist)
    M-->>W: approvalClosed (yours)
    M->>M: session open, InUseBar shows "ChatGPT · Seeing the screen"
    M-->>R: result (image + text)
    R-->>C: result
    Note over M: Control asks again. Sensitive buttons (Send, Buy, Delete…) ask each time.
```

Unchanged from the 4 December decisions: *Always allow* per scope, off by default, set only in the Mac's Settings;
a session ends after 30 minutes without a tool call and after 2 hours in all; no `run_command` for ChatGPT.

## 4. The relay service

### 4.1 What it is

A small stateless service plus a tiny database, run by Open0. It lives in the **private backend repo**, not here, and
its address is configured like the backend's (never committed to this repo).

```mermaid
flowchart TB
    subgraph Relay["Open0 relay"]
        direction TB
        E["Edge<br/>HTTPS (mode A) · SNI pass-through (mode B)"]
        O["OAuth server<br/>(mode A only)"]
        RT["Router<br/>Mac ID → link, across instances"]
        LK["Link endpoint<br/>WebSocket, Mac key auth"]
        DB[("Small store<br/>Mac ID, public key,<br/>linked accounts, revocations<br/>— no content —")]
        CA["Certificate helper<br/>DNS-01 for mode B"]
    end
    E --> O
    E --> RT
    RT --> LK
    O --> DB
    LK --> DB
    CA --> DB
```

- **The Mac link:** one outbound WebSocket over TLS per Mac, opened only while the ChatGPT connector is on. The Mac
  proves who it is with the host signing key it already has (`HostProof`), so the relay stores public keys only.
  Reconnects with backoff, pings every 20 s, carries MCP messages (mode A) or a multiplexed byte stream (mode B).
- **Limits:** per Mac and per account rate limits, 10 MiB per message, a 60 s answer deadline (ChatGPT's own timeout is
  about that), and a cap on concurrent sessions per Mac (one, like the AI socket today).
- **No content at rest:** messages live in memory only while being forwarded. Logs carry Mac ID, account ID, tool name,
  sizes and timings; never arguments, results, screenshots or text.

### 4.2 Threat model

| If this happens | Mode A (shared) | Mode B (private) |
| --- | --- | --- |
| The relay is breached | Attacker can read and alter MCP traffic while in place, so could ask a Mac to act. Every session still needs Allow on the Mac or a chosen device, and Control and sensitive buttons ask separately, unless the person turned on *Always*. | Attacker sees which Macs are online and traffic sizes. Can't read or alter; TLS ends on the Mac. |
| The relay's database leaks | Public keys, account IDs, link list. No content, no tokens in plain form (hashed). | Same, plus certificate metadata. |
| A ChatGPT account is taken over | It can ask; each session still needs Allow at the Mac or a chosen device. | Same. |
| Someone guesses a Mac's URL (mode B) | — | Gets a TLS handshake and an OAuth page. Linking still needs the code from the Mac. |

Mode A's first row is the reason *Always allow* stays off by default and can only be turned on at the Mac, and the
reason the relay is a separate, minimal service with its own security review (Phase 4).

### 4.3 Certificates for mode B

The Mac needs a certificate for `<random>.<relay domain>` whose private key never leaves it:

1. The Mac makes a key pair (in the keychain, like `HostSecrets`) and a CSR.
2. The relay's certificate helper answers the ACME DNS-01 challenge for that name (it controls the zone) and returns the
   signed certificate. It never sees the private key.
3. Renewal runs on the Mac every 60 days over the same link.

Two things to settle before building mode B: certificate-authority rate limits per registered domain (ask for the relay
domain to be on the Public Suffix List, so each name counts on its own), and whether ChatGPT accepts a per-Mac URL that
changes only if the person resets it.

## 5. Tools and scopes

The tools are the shared set (`docs/AI-CONNECTOR.md`, plus `docs/AI-NEXT.md` Part 1): `screenshot` (with `region` and
`changed_since`), `elements`, `read_text`, `wait_for`, `press`, `set_value`, `click`, `type`, `scroll`, `key`,
`clipboard_read`, `clipboard_write`, `list_displays`, and `ask_person`. Each sets `readOnlyHint`, `destructiveHint`
and `openWorldHint` explicitly, as listed plugins must.

| Scope | Tools | Default |
| --- | --- | --- |
| See | `list_displays`, `screenshot`, `elements`, `read_text`, `wait_for` | On once the connector is on (still asks per session) |
| Control | `press`, `set_value`, `click`, `type`, `scroll`, `key`, `move`, `drag` | Off |
| Clipboard | `clipboard_read`, `clipboard_write` | Off |
| Commands | `run_command` | Never offered to ChatGPT (decided 4 December) |

ChatGPT-specific points:

- **Text first.** Screenshots may not reach the model in ChatGPT (§"What changed"). `elements` and `read_text` return
  text, which always does, and cost less. If Phase 0 shows images are dropped, add the MCP Apps widget that hands an
  image over with `imageIds`.
- **Time.** Every tool answers within 5 s; `wait_for` caps at 30 s.
- **Tools of a scope that is off are not listed**, so the model doesn't try them.

## 6. Safety

All of `AI-CONNECTOR.md`'s safety rules apply: off by default, per-session Allow, the InUseBar with Stop, the stop
hotkey, the person's mouse wins, nothing while locked, password fields and password managers out of reach, Open0's own
and system authentication windows refused, rate limits, one AI session at a time, the audit log without typed text or
clipboard contents. On top of them:

- **Approvals reach the person wherever they are**, through `ApprovalHub` (0.6.0), and the sensitive-button check
  (Send, Buy, Pay, Delete…) asks every time, on by default.
- **Short leash:** 30 minutes idle, 2 hours in all; the relay link closes when the connector is turned off or Open0
  quits.
- **Unattended use** (*Always allow*): the phone notice can't be turned off while it's on.
- **Prompt injection:** on-screen text is content, not instructions; tool descriptions and `elements` output say so.
  With Control on, a fooled model can do what the person could do with mouse and keyboard, minus the refusals and the
  sensitive-button checks. Settings and the open0.dev page say this plainly.
- **What leaves the Mac:** whatever the model asks for goes to OpenAI under the person's ChatGPT terms; in mode A it
  also passes through the relay's memory. PRIVACY.md and SECURITY.md change: today SECURITY.md says the backend takes
  no part in access. The relay would, so that section gets a relay part describing modes A and B.

## 7. Code changes

**This repo (Mac side)**

- `PortholeHostKit/AI/RelayLink.swift`: the outbound link, key-based auth with the host signing key, reconnects,
  message forwarding into the existing MCP server (mode A), and a local TLS listener fed by the link (mode B).
- `PortholeHostKit/AI/RelayOAuth.swift` (mode B): the Mac's authorization server endpoints, served over the link.
- `PortholeHostKit/AI/AIPolicy.swift`: a ChatGPT client kind (no commands, 30 minute idle, 2 hour cap, session code).
- `HostSecrets` / `HostStore`: linked ChatGPT accounts, the mode B certificate key, relay settings.
- `HostServer.sweepExpired`: drop links unused for `autoRevokeDays`.
- `open0-host chatgpt on|off|status|links|unlink`.
- Mac app: Settings › AI › ChatGPT (turn on, mode, linked accounts, code prompt), strings.
- iOS: nothing new; consent already arrives as an approval (#47).
- Tests: link auth, forwarding never logs content, policy, revocation, code expiry.

**Private backend repo:** the relay (edge, OAuth, router, link endpoint, store, certificate helper), its deployment and
monitoring.

**Docs:** SECURITY.md, PRIVACY.md (and `site/privacy.html`), README, an open0.dev page with setup steps.

## 8. Phases, effort, risks

| Phase | What | Effort | Exit |
| --- | --- | --- | --- |
| 0. Spike | A throwaway MCP server behind a temporary HTTPS URL, added to ChatGPT as a custom server. Answer: do `image` results reach the model? Which plans may use write tools from a **listed** plugin? Real timeouts? How does ChatGPT show per-tool confirmation? Write the findings here. | 3–5 days | Go / no-go, widget or not |
| 1. Relay, mode A | Edge, OAuth with the Mac code, router, link endpoint, store; Mac side `RelayLink`, settings, consent wiring. | 3–4 weeks | Owner uses it daily for a week as a custom server |
| 2. Directory submission | Privacy policy, demo account and demo Mac, screenshots, review. Write to OpenAI's partner team first: the guidelines ask plugins that need local or application access to get in touch. | 1–2 weeks + review | Listed |
| 3. Mode B | SNI routing, certificate helper, the Mac's OAuth server. | 2–3 weeks | Works with a pasted URL |
| 4. Security review | Outside review of the relay and the link, before the listing goes live. | 1 week + fixes | No open highs |

Risks:

- **Review:** OpenAI may decline a plugin that controls a computer, or ask for changes; ChatGPT has its own Computer
  Use. Talk to them before Phase 1 ends.
- **Images** may not reach the model; the widget workaround is extra work.
- **Running a service:** uptime, abuse, cost, on-call. Open0 has none in the access path today.
- **Positioning:** "Zero exposure" still holds for the Mac (no port opens), but mode A puts Open0 in the path. The
  site and Settings say exactly what the relay sees, and mode B exists for people who want it blind.
- **Plan limits** may keep custom-server writes (mode B, C) to business plans.
- **Prompt injection** with Control on (§6).

## Decisions

Kept from 4 December 2026:

1. `run_command` is not offered to ChatGPT.
2. *Always allow*, per scope, off by default, set only on the Mac.
3. Sessions end after 30 minutes idle and 2 hours in all.
4. Direct download and `open0-host` only, not the Mac App Store build.

Changed on 5 December 2026:

5. **Reach:** an Open0-run relay replaces "tunnel only". Mode A (shared, listed) is the default; mode B (private, relay
   can't read) and mode C (OpenAI tunnel) are options.

Open, for the owner when this is picked up:

6. Build mode B in the first release, or after mode A proves itself?
7. Free, or Premium? (Premium today gates connecting from iPhone and iPad; the Mac side is free.)
8. Relay domain and hosting region.
9. Order against the rest of the roadmap: after AI Part 1 (#39) merges, since the elements tools matter most here.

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
