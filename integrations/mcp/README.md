# @ic402/mcp

An [MCP](https://modelcontextprotocol.io) (Model Context Protocol) server that exposes an
ic402-enabled ICP canister to an AI agent over **stdio**. It lets a model probe x402-gated
endpoints, open and settle streaming micropayment sessions, fetch encrypted content, drive the
ERC-8004 / marketplace flows, and — when an operator explicitly opts in — perform
controller-gated admin and signing actions.

The server identifies itself to MCP clients as:

```
name:    ic402
version: (tracks the @ic402/mcp package version)
```

(see the `new McpServer({ name, version }, { instructions })` registration in `src/index.ts`).

> **Security note up front.** This server is driven by an LLM whose inputs may be influenced by
> untrusted web content (prompt injection) while it holds a controller identity capable of
> signing value transfers from the canister's own EVM address. The security posture is therefore
> **operator-set, out-of-band** — see [Security model](#security-model). The LLM cannot loosen it.

## Build & run

The package builds with plain `tsc` (output goes to `dist/`, with `dist/index.js` as the
`ic402-mcp` bin):

```bash
# From the repo root — builds the client SDK, this MCP server, and the demo client:
pnpm build:demo

# Or build just this package (after the @ic402/client workspace dep is built):
pnpm --filter @ic402/mcp build
```

Run it directly over stdio:

```bash
node integrations/mcp/dist/index.js
# or, after build, the bin:
ic402-mcp
```

It speaks MCP JSON-RPC on **stdout** and prints diagnostics (including the security banner) to
**stderr**, so stdout is never polluted.

### Register with an MCP client

Point your MCP client at the built entrypoint, passing operator config via env vars and/or a
config file (see below). For example:

```json
{
  "mcpServers": {
    "ic402": {
      "command": "node",
      "args": ["/abs/path/to/ic402/integrations/mcp/dist/index.js"],
      "env": {
        "IC402_MCP_CANISTER_ID": "<your-canister-principal>",
        "IC402_MCP_HOST": "https://icp-api.io",
        "ICP_IDENTITY_PEM": "/abs/path/to/identity.pem",
        "IC402_MCP_LEDGER": "<ckUSDC-ledger-id>",
        "IC402_MCP_PER_CALL_MAX_ATOMIC": "1000000",
        "IC402_MCP_SESSION_MAX_ATOMIC": "5000000"
      }
    }
  }
}
```

You can also pass `--config <path>` (or `IC402_MCP_CONFIG=<path>`) to load a JSON config file.

## Configuration

### The `configure` tool

`configure` must be called before any other tool — every other tool throws
`Not configured. Call the "configure" tool first.` until an agent and client exist. It connects
to the operator's canister and loads the operator's signing identity:

| Param | Type | Default | Purpose |
|---|---|---|---|
| `canisterId` | string? | operator (`IC402_MCP_CANISTER_ID`) | Principal of the canister to interact with. |
| `host` | string? | operator (`IC402_MCP_HOST`, else `http://localhost:4944`) | ICP replica URL. The root key is fetched only with `localDev` and an exact `localhost` / `127.0.0.1` / `[::1]` host. |
| `network` | string | `icp:1` | CAIP-2 network identifier. |
| `identityPem` | string? | operator (`ICP_IDENTITY_PEM`), else [ephemeral](#identity) | Path to a secp256k1 PEM (SEC1 `EC PRIVATE KEY` or PKCS#8 `PRIVATE KEY`). |
| `ledger` | string? | operator (`IC402_MCP_LEDGER`), else none | ICRC-2 ledger canister ID that ICP payments spend from (e.g. ckUSDC). Without one they are refused. |
| `autoPayment` | boolean | `false` | Allow paid endpoints to auto-approve/pay (opt-in). |
| `localDev` | boolean | `false` | Allow `http://localhost` / private / loopback fetch targets (local development only). |
| `perCallMaxAtomic` | string? | — | Per-call max spend in atomic token units. |
| `sessionMaxAtomic` | string? | — | Cumulative session max spend in atomic token units. |

The identity loader surfaces failures loudly: if `identityPem` is supplied but cannot be parsed
(unsupported PEM, missing secp256k1 OID, wrong key length), `configure` throws rather than
silently falling back to another identity.

#### Identity

With no PEM the server makes a fresh key at startup and acts as that **ephemeral identity**. It
never acts as the anonymous principal, which everyone without an identity shares. The key exists
only in the server process: it is not written to disk or logged (only its principal is), and it is
gone when the server stops. **After a restart the server cannot use or close the sessions it opened,
nor move tokens the old principal holds** (with a PEM it can still close them by id). Close sessions before stopping the server, and send that
principal no tokens. `configure` and the startup banner say when the identity is ephemeral. Set
`ICP_IDENTITY_PEM` for anything that must outlive the process, for ICP payments (they need a funded
account), and for controller-gated tools.

**The four security knobs (`autoPayment`, `localDev`, `perCallMaxAtomic`, `sessionMaxAtomic`)
and the four connection params (`canisterId`, `host`, `identityPem`, `ledger`) are only honored when the
operator enabled `allowSecurityChanges` at startup.** Otherwise they are *ignored* — the
operator/default config stands — and the `configure` result reports which fields were dropped
(without an operator canister, `configure` fails), e.g.:

```
IGNORED security params ["autoPayment","perCallMaxAtomic"] — operator did not enable
LLM security changes (set IC402_MCP_ALLOW_SECURITY_CHANGES=1 to allow).
```

This stops a prompt-injected model from raising its own caps, enabling `localDev` / auto-pay,
pointing the server at another replica, canister or key file, or spending from another token's
ledger (where the same cap is worth a different amount) through the `configure` tool
(`resolveSecurityConfig` / `resolveConnection` in `guards.ts`). A tool's per-call `canisterId`
must likewise name the configured canister unless `allowSecurityChanges` is set
(`resolveTargetCanister`).

### Operator config (out-of-band) — startup only

The real security boundary is resolved once, in `main()`, from an **optional JSON config file +
environment variables — both inputs the LLM cannot influence**. Precedence is:

> built-in defaults  <  config file  <  env vars  (env wins)

A config file is loaded from `--config <path>` or `IC402_MCP_CONFIG`. A spend cap that is set but
cannot be read (`1,000`, `0.5`, an empty string) stops the server at startup with an error naming the
setting; a fallback could be looser than the limit you meant (`resolveOperatorConfig` in
`guards.ts`).

#### Environment flags

| Env var | Config file key | Gates |
|---|---|---|
| `IC402_MCP_CONFIG` | — | Path to the JSON config file (alt: `--config <path>`). |
| `IC402_MCP_CANISTER_ID` | `canisterId` | The ic402 canister the server talks to. Required unless `allowSecurityChanges` lets `configure` set it. |
| `IC402_MCP_HOST` | `host` | ICP replica / gateway URL. Default `http://localhost:4944`. |
| `ICP_IDENTITY_PEM` | `identityPem` | Path to the signing identity PEM. Default: an [ephemeral identity](#identity), lost at restart. |
| `IC402_MCP_LEDGER` | `ledger` | ICRC-2 ledger canister ID that ICP payments spend from (ckUSDC on mainnet: `xevnm-gaaaa-aaaar-qafnq-cai`). **Required for ICP payments**; the spend caps count this ledger's atomic units. Default: none. |
| `IC402_MCP_PER_CALL_MAX_ATOMIC` | `perCallMaxAtomic` | Per-call spend cap in atomic units. Default `1_000_000` (1.00 USDC at 6 decimals). |
| `IC402_MCP_SESSION_MAX_ATOMIC` | `sessionMaxAtomic` | Cumulative session spend cap. Default `5_000_000` (5.00 USDC). |
| `IC402_MCP_LOCAL_DEV` | `localDev` | Allow `http://localhost` / private / loopback fetch targets, and fetch a local replica's root key. Default `false`. |
| `IC402_MCP_AUTO_PAYMENT` | `autoPayment` | Allow paid endpoints to auto-approve/pay. Default `false`. |
| `IC402_MCP_ALLOW_SECURITY_CHANGES` | `allowSecurityChanges` | If set, the LLM may retune caps / `localDev` / `autoPayment` and change the canister / host / identity / ledger via the `configure` tool (and a per-call `canisterId`). Default `false`. |
| `IC402_MCP_ALLOW_DANGEROUS_TOOLS` | `allowDangerousTools` | If set, enables the default-denied dangerous tools `sign_typed_data` and `delete_content`. Default `false`. |
| `IC402_MCP_ALLOW_ADMIN_TOOLS` | `allowAdminTools` | If set, enables the default-denied state-changing admin tools (`register_service`, `enable_service`, `claim_job`, `submit_job_result`, `set_evm_payout`, `upload_content`, `register_agent`). Default `false` (SEC-3). |

Booleans are true when the value is exactly `"1"` or `"true"`. Amounts are parsed as
non-negative integer **strings** (a JS number that has already lost precision is rejected — see
`parseAtomicAmount`).


## Tool inventory

All tools are registered in `src/index.ts` via `server.tool(...)` (and `adminTool(...)` for the
controller-gated set).

### Read-only / query tools

- **`call`** — a generic escape hatch for **allowlisted** read methods on the canister. Signing
  and admin methods are blocked here; use the dedicated tool instead. **Exception:**
  `getContent` called *with* a PaymentSignature settles
  a payment from an ICRC-2 allowance the payer already granted — no spend cap, no confirmation.
  Arguments follow the method's Candid types: a value a tool returned (a principal as text, an
  amount as a decimal string, bytes as hex) can be passed on as it is, a content grant for example.
  The allowlist and blocklist are detailed under
  [The `call` allowlist & blocklist](#the-call-allowlist--blocklist).
- **`list_services`** — list available paid services from the canister.
- **`request_session`** — request a session intent (pricing: `suggestedDeposit`, `costPerCall`)
  *without* opening a session.
- **`get_session`** — state of an active session (consumed, remaining, voucher count).
- **`list_sessions`** — list all active sessions managed by this server.
- **`get_job_result`** — poll for a job result until it completes or times out.
- **`session_query`** — send a query through an open session (auto-signs a voucher). Each call
  consumes `costPerCall` from the already-escrowed deposit, so it is not separately confirm-gated.
- **`search`** — call the canister's `search` endpoint (x402 charge flow); returns results or a
  payment requirement.
- **`dispute_job`** — dispute a job result (for `BuyerConfirm` verification services).

### Payment / session tools (capped + confirmation-gated)

These move or settle value, so they enforce the spend caps and require an explicit `confirm:true`
(when `confirm` is `false` they return a structured `confirmation_required` proposal describing
amount / recipient / asset / chain; for an ICP payment `asset` is the ledger it spends from):

- **`fetch_x402`** — full x402 flow: probe a gated URL → canister signs the payment → retry with
  the payment header. Probe-only when `confirm:false`; signing the proposed payment requires
  `confirm:true` **plus the proposal's `amount`, `recipient`, `asset` and `chain`** (returned as
  `confirmWith`) — the re-probe is refused if the server's terms changed. Pays only USDC on the
  supported chains (`X402_USDC_BY_CHAIN` in `@ic402/client`): the cheapest USDC option on the
  requested chain, whatever else the server offers there. SSRF-guarded on the URL and every
  redirect hop (literal host + DNS), with a capped body read. The paid request waits as long as the
  requirement's `maxTimeoutSeconds` says, between 2 and 5 minutes, because a seller may settle on
  chain before it answers. Within that time it sends the same payment again after 5, 15 and 30 s
  while there is no verdict on it (no answer, HTTP 502/503/504, `settlement_pending` or
  `settlement_retry`). **Set your MCP client's own tool timeout above 5 minutes** (many default
  to 60 s). After a failure, or when the client gave up first, **call `fetch_x402` again with the same
  `url` and `chainId`**: it sends the same payment again, with or without `confirm`, and nothing new is
  signed, counted or confirmed. The server remembers a payment until its content was handed over, until
  the seller refused it after it expired, or for an hour, and only in memory: a restart forgets it, and
  the next call then proposes a new payment. A confirmation is good for one payment: the same
  `confirm:true` call, repeated after that, gets a proposal. With 100 such payments open it signs no
  more. A failure
  after the paid request is sent (network error, the time limit, an oversized body, a non-402
  status) is reported with `fundsMoved`: the payment may have settled, so do not pay again. A 402
  answer to the paid request is never retryable, and the error says until when the signed payment
  can still settle. Each of these failures also carries `authorization` (chain, asset, from, to,
  value, nonce, validBefore) and `check`, which says how to find out on chain whether it was used.
- **`fetch_content`** — fetch content from a `ContentDelivery` response. Supports `inline`,
  `httpUrl` (SSRF-guarded `safeFetch`), `assetCanister` (validated canister id + URL-API origin),
  and `canisterQuery` (restricted to the `getChunk` / `getContent` query methods).
- **`open_session`** — open a streaming micropayment session. ICP uses ICRC-2 escrow on the
  operator's ledger (`IC402_MCP_LEDGER`) and is refused without one. EVM needs `evmNetwork` (or an
  `eip155:` network in `configure`) and an EIP-3009 `authorization`, with which the canister pulls
  the USDC deposit. The network alone picks the rail, as on the canister: `authorization` or an
  `evm*` field with an ICP network is refused. A USDC transfer to the canister opens no session,
  and `evmTxHash` does not change that. The escrow deposit is
  capped + confirmed and passed to the client as `maxDeposit` (the most it approves and the
  canister pulls). The caps and the proposal count what leaves the wallet: on ICP the deposit
  plus the ledger's transfer fee and, when the client approves, the approve fee (`totalCost` in
  the result). The `confirm:true` call must repeat the proposal's `confirmWith` values,
  including `maxDeposit`, so it never pays a fresh `suggestedDeposit` the human did not see.
- **`close_session`** — settle the consumed amount on-chain and refund the remainder; returns a
  payment receipt. Requires `confirm:true` (the consumed amount was already counted at deposit
  time, so it is not re-charged against the cap). It also takes the id of a session this process did
  not open, such as one opened before a restart, while the server acts as the identity that opened
  it; the proposal then cannot show the amounts.
- **`recover_escrow`** — after a `close_session` whose refund failed ("recoverable by the payer via
  recoverEscrow"): return the remainder from the session's escrow to the identity the server acts as.
  Requires `confirm:true`. Nothing is counted against the caps: the canister pays the payer only, and
  at most what it recorded as owed. ICP sessions only.
- **`submit_request`** — submit a paid service request. If the service demands payment, the
  operator must have opted into `autoPayment` and set `IC402_MCP_LEDGER` (otherwise the result is
  `payment_required`, naming what is missing) *and* the caller must pass `confirm:true` after
  reviewing the amount. It pays only through ICRC-2, so a paid service is refused while the network
  set in `configure` is an `eip155:` one. The price is discovered via a **read-only**
  `quoteServiceRequest` query (no nonce minted). The cap and the proposal count what leaves the wallet: the canister's
  charge (`total` = price + its fee) plus the ledger's transfer and approve fees (`icrc1_fee`,
  queried as the client does). The charge is passed to the client as `maxAmount`, so the update
  call cannot make it approve more; `paidAmount` is what the client actually paid and
  `totalCost` adds the ledger fees. The `confirm:true` call must repeat the proposal's
  `confirmWith` values, including the charge as `amount`, and is refused if the canister now
  asks a different amount. Free /
  session-billed services (total `0`) submit with `maxAmount: 0` — refused if the canister then
  demands payment.
- **`register_agent`** — register the canister as an ERC-8004 agent on Base: get nonce + gas →
  canister signs → broadcast → poll receipt. Broadcasting spends native gas, which no spend cap
  counts, so it is off unless the operator sets `IC402_MCP_ALLOW_ADMIN_TOOLS=1`, and confirm-gated.
  A custom `rpcUrl` is SSRF-validated, and a registration never offers more than 500 gwei per gas.

### State-changing / signing tools (the 8 operator tools)

Registered via `adminTool(...)` (`set_evm_payout` on its own), each binds a **fixed** controller-gated canister method (the LLM
cannot choose the method) and requires `confirm:true`:

| Tool | Canister method | Notes |
|---|---|---|
| `upload_content` | `uploadContent` | Upload + encrypt content into the ContentStore (controller-gated). |
| `delete_content` | `deleteContent` | Destructive delete. **DEFAULT-DENIED** — see below. |
| `register_service` | `registerService` | Register a paid marketplace service (controller-gated). |
| `enable_service` | `enableService` | Enable a registered service so it can accept paid requests. |
| `claim_job` | `claimJob` | Operator claims a pending marketplace job. |
| `submit_job_result` | `submitJobResult` | Operator submits a job result (+ optional proof) for verification + settlement. |
| `set_evm_payout` | `setEvmPayout` | Operator registers the address its EVM-paid jobs pay out to. Without one those payouts are held. Takes `address` instead of `args`, and shows it for confirmation. |
| `sign_typed_data` | `signTypedData` | Sign arbitrary EIP-712 typed data with the canister tECDSA key. **DEFAULT-DENIED** — generic signing primitive. |

**Default-denied tools (operator opt-in required).** Two categories throw unless the operator
enables them at startup — a prompt-injected LLM must not reach them via an in-band `confirm` alone:

- **Dangerous primitives** — `sign_typed_data` (a raw EIP-712 signing oracle that can authorize an
  arbitrary-value transfer and *bypasses the spend caps*) and `delete_content` (irreversible delete).
  Enable with `IC402_MCP_ALLOW_DANGEROUS_TOOLS=1`.
- **State-changing admin tools (SEC-3)** — `register_service`, `enable_service`, `claim_job`,
  `submit_job_result`, `upload_content` mutate the canister and drive the value-moving job lifecycle;
  `set_evm_payout` redirects what the operator earns;
  `register_agent` has the canister sign a transaction and pay its gas.
  Enable with `IC402_MCP_ALLOW_ADMIN_TOOLS=1`.

(`isToolAllowed` / `DANGEROUS_TOOLS` / `ADMIN_TOOLS` in `guards.ts`.)

## Security model

The server assumes the LLM driving it may be steered by untrusted web content while it holds a
controller identity that can sign value transfers from the canister's own EVM address. Every
money-moving or signing path is therefore capped, SSRF-guarded, and gated behind explicit
confirmation.

### Spend caps — per-call and cumulative

Two caps, in atomic token units (USDC has 6 decimals, so `1_000_000` atomic = 1.00 USDC):

- **`perCallMaxAtomic`** — caps a single signed transfer (default `1_000_000` = 1.00 USDC).
- **`sessionMaxAtomic`** — caps the cumulative total spent/approved across this server session
  (default `5_000_000` = 5.00 USDC).

The caps are bare numbers, so they mean dollars only for a 6-decimal dollar token. `fetch_x402` pays
only USDC. ICP payments spend from the operator's `IC402_MCP_LEDGER`: for a ledger other than
ckUSDC, set the caps to what its units are worth.

`checkSpend` (in `guards.ts`) rejects negative amounts, any single amount over the per-call cap,
and any amount that would push the running session total over the cumulative cap. The running
total (`sessionSpentAtomic`) is reserved at confirm time and released only when the client
proves no payment was sent (`Ic402Error.paymentNotSent`: price above or without a ceiling, approve
`#Err`, the unpaid request refused — `reservationReleasable` in `guards.ts`); a timeout or any
error after the paying call keeps it. The conservative defaults force the LLM to stay within a
trivial budget unless a human raises the caps out-of-band (and only when `allowSecurityChanges`
is set).

### Explicit confirmation gating

Money-moving / signing tools route through `requireConfirmation`, which **enforces the caps
first** (so an over-cap action is refused even before any confirmation) and then, when
`confirm:false`, returns a structured `confirmation_required` result echoing the proposed
`amount` / `recipient` / `asset` / `chain` plus the current caps and instructs the caller to
re-invoke with `confirm:true`. The instruction explicitly says *"Do NOT confirm automatically."*

### Operator-only escalation

The security boundary is resolved at startup from a config file + env vars the LLM cannot touch
(see [Operator config](#operator-config-out-of-band--startup-only)). The `configure` tool can
loosen caps / `localDev` / `autoPayment`, or change the canister / host / identity / ledger, **only** when
`allowSecurityChanges` is enabled; otherwise those request fields are ignored and reported. The two dangerous tools stay off unless
`allowDangerousTools` is enabled.

### SSRF guard (and a known limitation)

Every outbound fetch path (`fetch_x402`, and the `httpUrl` / `assetCanister` deliveries in
`fetch_content`) is validated by `validateFetchUrl` and uses the redirect-safe `safeFetch` (both in
`security.ts`). A custom `rpcUrl` gets the same checks once, and its connection refuses redirects:

- Requires `https:` (or `http://localhost` / `127.0.0.1` / `::1` only when `localDev` is set).
- Rejects literal private / loopback / link-local / CGNAT / reserved IPv4 ranges (10/8,
  172.16/12, 192.168/16, 127/8, 169.254/16, 100.64/10, 0/8, 198.18/15, 240/4), the
  `169.254.169.254` cloud-metadata endpoint, private/loopback/link-local IPv6 literals, IPv6 forms
  that embed a private IPv4 (IPv4-mapped `::ffff:`, NAT64 `64:ff9b::/96`, 6to4 `2002::/16`), and
  `.local` / `.internal` TLDs. Hostnames are never read as IPv6 (`fda.gov` is allowed).
- `safeFetch` follows redirects **manually** (default max 5) and **re-validates every hop's
  `Location` — literal host and DNS — before following it**, closing the TOCTOU redirect-bypass
  where an allowlisted origin 30x's to an internal/metadata target. The x402 probe goes through
  `safeFetch` too (`probeChallenge`).
- Fetched bodies (the x402 probe, the paid response, `fetch_content` downloads) are read up to
  10 MiB (`readTextCapped`); a larger body is refused.

> **Residual — check-vs-connect rebinding window.** DNS rebinding is closed: `safeFetch` resolves
> every host and every redirect hop and rejects the request if *any* resolved address is
> private/loopback/link-local/metadata (`assertResolvedHostIsPublic`, the SEC-0 fix). What remains is
> a narrow TOCTOU window — the OS re-resolves at connection time, so a name that flips to an internal
> IP between the check and the connect is not caught. Fully closing it requires pinning the validated
> IP at the connection layer (a custom undici dispatcher); noted in `security.ts`.

### The `call` allowlist & blocklist

The generic `call` tool is restricted to read methods by `isCallMethodAllowed` in `guards.ts`
(the get-prefix fallback admits the dual-mode `getContent`, which settles a payment when passed a
PaymentSignature — see the tool description):

1. **Curated read-only allowlist (authoritative):** `listContent`, `getChunk`, `getAgentCard`,
   `getAgentId`, `verifyGrant`, `listServices`, `getJobStatus`, `getJob`, `getJobResult`,
   `getPolicyConfig`. These are accepted even if their name contains a blocked
   substring (`getPolicyConfig` contains `policy`).
2. **Hard blocklist of substrings** that denote signing/admin/value-moving methods (each has a
   dedicated tool): `sign`, `set`, `submit`, `open`, `close`, `transfer`, `register`, `pay`,
   `approve`, `policy`, `upload`, `delete`, `claim`, `confirm`, `dispute`, `enable`, `disable`,
   `end`. Any method whose name contains one of these is rejected.
3. **Forward-compat fallback:** after the blocklist clears a name, read-only getter prefixes
   (`get…`, `list…`, `fetch…`, `is…`) are allowed. Anything else is rejected with a message
   pointing the LLM at the dedicated, capped, confirmation-gated tool.

### Startup security banner

On startup the server prints the **effective** security posture to **stderr** (stdout is the MCP
JSON-RPC channel) so the operator can verify what's active before the agent connects. The banner
shows the config source (config file path or `env vars / defaults`), the host / canister /
identity / ledger, `perCallMaxAtomic`, `sessionMaxAtomic`, `localDev`, `autoPayment`,
`allowSecurityChanges`, and `allowDangerousTools`, and warns when any loosened knob is enabled:

```
───────────────────────────────────────────────────────────────
 ic402 MCP — effective security config (operator-set, out-of-band)
   source                 : env vars / defaults
   host                   : https://icp-api.io
   canisterId             : rrkah-fqaaa-aaaaa-aaaaq-cai
   identity               : /abs/path/to/identity.pem
   ledger                 : <ckUSDC-ledger-id>
   perCallMaxAtomic       : 1000000
   sessionMaxAtomic       : 5000000
   localDev               : false
   autoPayment            : false
   allowSecurityChanges   : false  (LLM may retune caps / host / canister / identity / ledger via "configure")
   allowDangerousTools    : false  (sign_typed_data / delete_content)
───────────────────────────────────────────────────────────────
```

When `allowSecurityChanges` or `allowDangerousTools` is enabled, the banner adds:

```
   ⚠  a loosened knob is enabled — only do this in a TRUSTED context (no prompt-injection risk).
```

## Source layout

- `src/index.ts` — `McpServer` registration, all tool definitions, the `configure` flow, the
  confirmation gate, the `call` allowlist/blocklist, the `adminTool` helper, and `main()`
  (operator-config resolution + security banner + stdio transport).
- `src/guards.ts` — pure, unit-tested guards: `parseAtomicAmount`, `checkSpend`,
  `resolveSecurityConfig`, `isToolAllowed` / `DANGEROUS_TOOLS`, `resolveOperatorConfig`.
- `src/security.ts` — pure SSRF validation (`validateFetchUrl` and the IPv4/IPv6 helpers) and the
  redirect-safe `safeFetch`.
- `package.json` — `@ic402/mcp` package metadata; `build` runs `tsc`, `start` runs `node dist/index.js`,
  and the `ic402-mcp` bin maps to `dist/index.js`.
