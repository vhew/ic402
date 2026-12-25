/// Candid IDL factory for ic402 example canister.
/// Embedded following engramx pattern — no .did file dependency.
/// scripts/check-idl-did.mjs holds it to example/example.did in CI.
import { IDL } from '@icp-sdk/core/candid';

const PaymentRequirement = IDL.Record({
  scheme: IDL.Text,
  network: IDL.Text,
  token: IDL.Text,
  amount: IDL.Nat,
  recipient: IDL.Text,
  nonce: IDL.Vec(IDL.Nat8),
  expiry: IDL.Int,
  tokenName: IDL.Opt(IDL.Text),
  tokenVersion: IDL.Opt(IDL.Text),
});

// Eip3009Authorization/PaymentSignature/Voucher are exported (see the block at the bottom) so the
// encode-contract test can round-trip client-built wire payloads through the real record IDLs —
// catching a payload that drifts from the schema (e.g. a missing opt field) at fast-test time,
// not only against a live replica.
const Eip3009Authorization = IDL.Record({
  from: IDL.Text,
  to: IDL.Text,
  value: IDL.Nat,
  validAfter: IDL.Nat,
  validBefore: IDL.Nat,
  nonce: IDL.Vec(IDL.Nat8),
  v: IDL.Nat8,
  r: IDL.Vec(IDL.Nat8),
  s: IDL.Vec(IDL.Nat8),
});

const PaymentSignature = IDL.Record({
  scheme: IDL.Text,
  network: IDL.Text,
  signature: IDL.Vec(IDL.Nat8),
  publicKey: IDL.Opt(IDL.Vec(IDL.Nat8)),
  sender: IDL.Text,
  nonce: IDL.Vec(IDL.Nat8),
  authorization: IDL.Opt(Eip3009Authorization),
  // EVM token contract the payer signed for (multi-token chains); [] on ICP / single-token.
  asset: IDL.Opt(IDL.Text),
});

/**
 * Wire-form (agent-js Candid encoding) TypeScript types for the client-built message records —
 * the exact shapes passed as canister method arguments. Distinct from the ergonomic interfaces in
 * types.ts: Candid `opt T` is `[] | [T]`, `vec nat8` is `Uint8Array | number[]`, `nat` is bigint.
 * Annotate hand-built payloads with these so `tsc` flags a missing field (e.g. the v2.5.0 `asset`)
 * at compile time; idl-encode-contract.test.ts then verifies these shapes encode via the IDLs.
 */
export interface Eip3009AuthorizationArg {
  from: string;
  to: string;
  value: bigint | number;
  validAfter: bigint | number;
  validBefore: bigint | number;
  nonce: Uint8Array | number[];
  v: number;
  r: Uint8Array | number[];
  s: Uint8Array | number[];
}

export interface PaymentSignatureArg {
  scheme: string;
  network: string;
  signature: Uint8Array | number[];
  publicKey: [] | [Uint8Array | number[]];
  sender: string;
  nonce: Uint8Array | number[];
  authorization: [] | [Eip3009AuthorizationArg];
  asset: [] | [string];
}

const PaymentReceipt = IDL.Record({
  id: IDL.Text,
  amount: IDL.Nat,
  token: IDL.Text,
  sender: IDL.Text,
  recipient: IDL.Text,
  network: IDL.Text,
  timestamp: IDL.Int,
  txHash: IDL.Opt(IDL.Text),
  sessionId: IDL.Opt(IDL.Text),
  refunded: IDL.Opt(IDL.Nat),
});

const PaymentResult = IDL.Variant({
  ok: PaymentReceipt,
  insufficientFunds: IDL.Text,
  invalidSignature: IDL.Text,
  expired: IDL.Text,
  policyDenied: IDL.Text,
  tokenNotAccepted: IDL.Text,
  networkNotSupported: IDL.Text,
  settlementFailed: IDL.Text,
  settlementPending: IDL.Text, // v2 (H-1): EVM tx broadcast but not yet confirmed
  reputationTooLow: IDL.Nat,
  depositBelowMinimum: IDL.Nat,
});

const SessionIntent = IDL.Record({
  network: IDL.Text,
  token: IDL.Text,
  recipient: IDL.Text,
  suggestedDeposit: IDL.Nat,
  minDeposit: IDL.Opt(IDL.Nat),
  expiry: IDL.Int,
  costPerCall: IDL.Opt(IDL.Nat),
  description: IDL.Opt(IDL.Text),
});

const SessionStatus = IDL.Variant({
  open: IDL.Null,
  closing: IDL.Null,
  closed: IDL.Null,
  expired: IDL.Null,
});

const SessionState = IDL.Record({
  id: IDL.Text,
  payer: IDL.Principal,
  deposited: IDL.Nat,
  consumed: IDL.Nat,
  remaining: IDL.Nat,
  voucherCount: IDL.Nat,
  status: SessionStatus,
  openedAt: IDL.Int,
  lastActivityAt: IDL.Int,
});

const SessionConfig = IDL.Record({
  maxDeposit: IDL.Nat,
  autoClose: IDL.Bool,
  idleTimeout: IDL.Opt(IDL.Int),
});

const Voucher = IDL.Record({
  sessionId: IDL.Text,
  cumulativeAmount: IDL.Nat,
  sequence: IDL.Nat,
  signature: IDL.Vec(IDL.Nat8),
});

const SpendingPolicy = IDL.Record({
  maxPerTransaction: IDL.Opt(IDL.Nat),
  maxPerDay: IDL.Opt(IDL.Nat),
  rateLimitPerMinute: IDL.Opt(IDL.Nat),
  maxSessionDeposit: IDL.Opt(IDL.Nat),
  maxConcurrentSessions: IDL.Opt(IDL.Nat),
  maxSessionDuration: IDL.Opt(IDL.Int),
  sessionIdleTimeout: IDL.Opt(IDL.Int),
  allowedCallers: IDL.Opt(IDL.Vec(IDL.Principal)),
  blockedCallers: IDL.Opt(IDL.Vec(IDL.Principal)),
});

// ── Content Delivery ──

const ContentRef = IDL.Record({
  id: IDL.Text,
  mimeType: IDL.Opt(IDL.Text),
  sizeBytes: IDL.Opt(IDL.Nat),
  metadata: IDL.Opt(IDL.Vec(IDL.Tuple(IDL.Text, IDL.Text))),
});

const AccessGrant = IDL.Record({
  grantId: IDL.Text,
  contentRef: ContentRef,
  grantee: IDL.Principal,
  receiptId: IDL.Text,
  issuedAt: IDL.Int,
  expiresAt: IDL.Int,
  hmac: IDL.Vec(IDL.Nat8),
});

const AccessGrantResult = IDL.Variant({
  ok: IDL.Null,
  expired: IDL.Text,
  invalidGrant: IDL.Text,
  revoked: IDL.Text,
});

const DeliveryMethod = IDL.Variant({
  inline: IDL.Vec(IDL.Nat8),
  canisterQuery: IDL.Record({ method: IDL.Text, chunkCount: IDL.Nat }),
  httpUrl: IDL.Text,
  assetCanister: IDL.Record({ canisterId: IDL.Principal, path: IDL.Text }),
});

const ContentDelivery = IDL.Record({
  grant: AccessGrant,
  delivery: DeliveryMethod,
  settlementTxHash: IDL.Opt(IDL.Text),
});

const GetContentResult = IDL.Variant({
  paymentRequired: IDL.Vec(PaymentRequirement),
  ok: ContentDelivery,
  error: IDL.Text,
});

const SearchResult = IDL.Variant({
  paymentRequired: IDL.Vec(PaymentRequirement),
  ok: IDL.Vec(IDL.Text),
  error: IDL.Text,
});

const OpenSessionResult = IDL.Variant({
  ok: SessionState,
  err: IDL.Text,
});

const SessionQueryResult = IDL.Variant({
  ok: IDL.Text,
  error: IDL.Text,
});

// ── Identity (ERC-8004) ──

const ServiceEntry = IDL.Record({
  name: IDL.Text,
  endpoint: IDL.Text,
  version: IDL.Text,
  skills: IDL.Vec(IDL.Text),
  domains: IDL.Vec(IDL.Text),
});

const AgentCard = IDL.Record({
  name: IDL.Text,
  description: IDL.Text,
  services: IDL.Vec(ServiceEntry),
  x402Support: IDL.Bool,
});

// ── Content Store ──

const ContentEntry = IDL.Record({
  id: IDL.Text,
  mimeType: IDL.Text,
  totalSize: IDL.Nat,
  chunkCount: IDL.Nat,
  createdAt: IDL.Int,
});

const ContentStoreResult = IDL.Variant({
  ok: IDL.Null,
  contentNotFound: IDL.Null,
  chunkNotFound: IDL.Nat,
  contentAlreadyExists: IDL.Null,
  chunkTooLarge: IDL.Nat,
});

// ── Remote Signer (sign-only mode) ──

const SignedTransaction = IDL.Record({
  rawTx: IDL.Text,
  txHash: IDL.Text,
});

const SignedAuthorizationFields = IDL.Record({
  from: IDL.Text,
  to: IDL.Text,
  value: IDL.Nat,
  validAfter: IDL.Nat,
  validBefore: IDL.Nat,
  nonce: IDL.Text,
  signature: IDL.Text,
});

const SignedAuthorization = IDL.Record({
  header: IDL.Text,
  paidAmount: IDL.Nat,
  authorization: SignedAuthorizationFields,
});

const SignedTxResult = IDL.Variant({ ok: SignedTransaction, err: IDL.Text });
const SignedAuthResult = IDL.Variant({ ok: SignedAuthorization, err: IDL.Text });

const SignedTypedDataRecord = IDL.Record({
  signature: IDL.Text,
  signer: IDL.Text,
  digest: IDL.Text,
  v: IDL.Nat8,
  r: IDL.Text,
  s: IDL.Text,
});
const SignedTypedDataResult = IDL.Variant({ ok: SignedTypedDataRecord, err: IDL.Text });

// ── Threshold Schnorr ──

const SchnorrAlgorithm = IDL.Variant({
  ed25519: IDL.Null,
  bip340secp256k1: IDL.Null,
});
// Only variant; valid for bip340secp256k1 alone. merkle_root_hash is empty (key-path-only
// spend) or exactly 32 bytes.
const SchnorrAux = IDL.Variant({
  bip341: IDL.Record({ merkle_root_hash: IDL.Vec(IDL.Nat8) }),
});
const SchnorrPublicKeyRecord = IDL.Record({
  publicKey: IDL.Vec(IDL.Nat8),
  chainCode: IDL.Vec(IDL.Nat8),
});
const SchnorrPublicKeyResult = IDL.Variant({
  ok: SchnorrPublicKeyRecord,
  err: IDL.Text,
});
const SchnorrSignResult = IDL.Variant({ ok: IDL.Vec(IDL.Nat8), err: IDL.Text });

// ── Service Marketplace ──

const ServiceType = IDL.Variant({ Sync: IDL.Null, Async: IDL.Null });
const PricingScheme = IDL.Variant({ Exact: IDL.Nat, Upto: IDL.Nat, Session: IDL.Null });
const VerificationMethod = IDL.Variant({
  ZkGroth16: IDL.Record({
    verificationKey: IDL.Vec(IDL.Nat8),
    verifierCanister: IDL.Principal,
    bindResult: IDL.Bool,
  }),
  HashMatch: IDL.Null,
  BuyerConfirm: IDL.Record({ disputeWindowSeconds: IDL.Nat }),
  AutoSettle: IDL.Null,
});
const ServiceDeliveryMethod = IDL.Variant({ Poll: IDL.Null, Callback: IDL.Null, Both: IDL.Null });

const ServiceDef = IDL.Record({
  id: IDL.Text,
  name: IDL.Text,
  description: IDL.Text,
  serviceType: ServiceType,
  pricing: PricingScheme,
  verification: VerificationMethod,
  delivery: ServiceDeliveryMethod,
  timeout: IDL.Nat,
  operatorId: IDL.Principal,
  enabled: IDL.Bool,
  createdAt: IDL.Int,
});

const JobStatusVariant = IDL.Variant({
  Pending: IDL.Null,
  Assigned: IDL.Null,
  Computing: IDL.Null,
  Submitted: IDL.Null,
  Verified: IDL.Null,
  Settling: IDL.Null, // v2 (H-5): settlement-in-progress re-entry guard
  Settled: IDL.Null,
  Disputed: IDL.Null,
  Expired: IDL.Null,
  Refunded: IDL.Null,
});

// The on-chain transfer a job waits on while it is #Settling.
const ParkedTx = IDL.Record({
  chainId: IDL.Nat,
  leg: IDL.Variant({ Refund: IDL.Null, Settle: IDL.Null, UptoRemainder: IDL.Null }),
  parkedAt: IDL.Int,
  token: IDL.Text,
  txHash: IDL.Text,
});

const JobRecord = IDL.Record({
  id: IDL.Text,
  serviceId: IDL.Text,
  buyer: IDL.Text,
  operator: IDL.Opt(IDL.Principal),
  params: IDL.Vec(IDL.Nat8),
  paymentReceiptId: IDL.Text,
  amount: IDL.Nat,
  actualCost: IDL.Opt(IDL.Nat),
  status: JobStatusVariant,
  result: IDL.Opt(IDL.Vec(IDL.Nat8)),
  proof: IDL.Opt(IDL.Vec(IDL.Nat8)),
  createdAt: IDL.Int,
  expiresAt: IDL.Int,
  completedAt: IDL.Opt(IDL.Int),
  deliveryCallback: IDL.Opt(IDL.Text),
  parkedTx: IDL.Opt(ParkedTx),
});

export const exampleIdlFactory = () =>
  IDL.Service({
    // Paid service
    search: IDL.Func([IDL.Text, IDL.Opt(PaymentSignature)], [SearchResult], []),
    // Sessions
    requestSession: IDL.Func([], [SessionIntent], []),
    openSession: IDL.Func([SessionConfig, PaymentSignature], [OpenSessionResult], []),
    sessionQuery: IDL.Func([Voucher, IDL.Text], [SessionQueryResult], []),
    endSession: IDL.Func([IDL.Text], [PaymentResult], []),
    // The payer takes back what a close whose refund failed left in escrow (capped at what is owed).
    recoverEscrow: IDL.Func([IDL.Text, IDL.Nat], [IDL.Variant({ ok: IDL.Nat, err: IDL.Text })], []),
    // In-canister content (ContentStore)
    uploadContent: IDL.Func([IDL.Text, IDL.Text, IDL.Vec(IDL.Nat8)], [ContentStoreResult], []),
    uploadContentInit: IDL.Func([IDL.Text, IDL.Text, IDL.Nat, IDL.Nat], [ContentStoreResult], []),
    uploadContentChunk: IDL.Func([IDL.Text, IDL.Nat, IDL.Vec(IDL.Nat8)], [ContentStoreResult], []),
    deleteContent: IDL.Func([IDL.Text], [ContentStoreResult], []),
    listContent: IDL.Func([], [IDL.Vec(ContentEntry)], ['query']),
    getContent: IDL.Func([IDL.Text, IDL.Opt(PaymentSignature)], [GetContentResult], []),
    getChunk: IDL.Func([AccessGrant, IDL.Nat], [IDL.Opt(IDL.Vec(IDL.Nat8))], ['query']),
    // Identity (ERC-8004)
    getAgentCard: IDL.Func([], [AgentCard], ['query']),
    getAgentId: IDL.Func([], [IDL.Opt(IDL.Nat)], ['query']),
    getEvmPublicKey: IDL.Func([], [IDL.Vec(IDL.Nat8)], []),
    getEvmAddress: IDL.Func([], [IDL.Text], []),
    // Admin
    verifyGrant: IDL.Func([AccessGrant], [AccessGrantResult], ['query']),
    setPolicy: IDL.Func([SpendingPolicy], [], []),
    setIcpOverHttp: IDL.Func([IDL.Bool], [], []),
    getPolicyConfig: IDL.Func([], [SpendingPolicy], ['query']),
    forceCloseSession: IDL.Func([IDL.Text], [PaymentResult], []),
    // Operator health (controller-only). `timers` explains the canister's FIXED cycle burn: a
    // recurring timer is billed per tick regardless of what its callback finds, so ic402's expiry
    // sweeps arm only while there is state to sweep. Steady state on an idle canister is
    // sessionExpiryArmed = false and jobExpiryActive = false.
    health: IDL.Func(
      [],
      [
        IDL.Record({
          cyclesBalance: IDL.Nat,
          jobs: IDL.Record({
            total: IDL.Nat,
            settling: IDL.Nat,
            settled: IDL.Nat,
            refunded: IDL.Nat,
            expired: IDL.Nat,
            active: IDL.Nat,
            parked: IDL.Nat,
          }),
          sessions: IDL.Record({
            total: IDL.Nat,
            open: IDL.Nat,
            closing: IDL.Nat,
            closed: IDL.Nat,
            expired: IDL.Nat,
            refundOwed: IDL.Nat, // 2.18.0: closed ICP sessions still owed a refund
          }),
          timers: IDL.Record({
            sessionExpiryArmed: IDL.Bool,
            jobExpiryArmed: IDL.Bool,
            jobExpiryActive: IDL.Bool,
            maintenanceArmed: IDL.Bool, // 2.19.0: the gateway's hourly clean-up
          }),
        }),
      ],
      ['query'],
    ),
    // Remote signer: sign-only endpoints (client broadcasts)
    signX402Payment: IDL.Func(
      [IDL.Nat, IDL.Text, IDL.Text, IDL.Nat, IDL.Text, IDL.Text],
      [SignedAuthResult],
      [],
    ),
    signErc20Transfer: IDL.Func(
      [IDL.Nat, IDL.Text, IDL.Text, IDL.Nat, IDL.Nat, IDL.Nat, IDL.Nat],
      [SignedTxResult],
      [],
    ),
    signEthTransfer: IDL.Func(
      [IDL.Nat, IDL.Text, IDL.Nat, IDL.Nat, IDL.Nat, IDL.Nat, IDL.Nat],
      [SignedTxResult],
      [],
    ),
    signAgentRegistration: IDL.Func([IDL.Nat, IDL.Nat, IDL.Nat], [SignedTxResult], []),
    // EIP-712 generic signing
    signTypedData: IDL.Func([IDL.Vec(IDL.Nat8), IDL.Vec(IDL.Nat8)], [SignedTypedDataResult], []),
    keccak256: IDL.Func([IDL.Vec(IDL.Nat8)], [IDL.Vec(IDL.Nat8)], ['query']),
    // Derivation-path EVM signers (2.15.0)
    evmAddressAt: IDL.Func(
      [IDL.Vec(IDL.Vec(IDL.Nat8))],
      [IDL.Variant({ ok: IDL.Text, err: IDL.Text })],
      [],
    ),
    signTypedDataAt: IDL.Func(
      [IDL.Vec(IDL.Vec(IDL.Nat8)), IDL.Vec(IDL.Nat8), IDL.Vec(IDL.Nat8)],
      [SignedTypedDataResult],
      [],
    ),
    // Derivation-path deriving sites (2.16.0)
    senderAddressAt: IDL.Func(
      [IDL.Vec(IDL.Vec(IDL.Nat8))],
      [IDL.Variant({ ok: IDL.Text, err: IDL.Text })],
      [],
    ),
    identityAddressAt: IDL.Func(
      [IDL.Vec(IDL.Vec(IDL.Nat8))],
      [IDL.Variant({ ok: IDL.Text, err: IDL.Text })],
      [],
    ),
    setGatewayDerivationPath: IDL.Func(
      [IDL.Vec(IDL.Vec(IDL.Nat8))],
      [IDL.Variant({ ok: IDL.Null, err: IDL.Text })],
      [],
    ),
    gatewayDerivationPath: IDL.Func([], [IDL.Vec(IDL.Vec(IDL.Nat8))], ['query']),
    gatewaySenderAddress: IDL.Func([], [IDL.Variant({ ok: IDL.Text, err: IDL.Text })], []),
    deriveGatewayRecipientAt: IDL.Func(
      [IDL.Vec(IDL.Vec(IDL.Nat8))],
      [IDL.Variant({ ok: IDL.Null, err: IDL.Text })],
      [],
    ),
    gatewayRecipient: IDL.Func([], [IDL.Opt(IDL.Text)], ['query']),
    // Ed25519 verification (2.16.1) — raw RFC 8032 check + a cost diagnostic
    ed25519Verify: IDL.Func(
      [IDL.Vec(IDL.Nat8), IDL.Vec(IDL.Nat8), IDL.Vec(IDL.Nat8)],
      [IDL.Bool],
      ['query'],
    ),
    ed25519VerifyCost: IDL.Func(
      [IDL.Vec(IDL.Nat8), IDL.Vec(IDL.Nat8), IDL.Vec(IDL.Nat8)],
      [IDL.Record({ valid: IDL.Bool, instructions: IDL.Nat64, allocatedBytes: IDL.Nat })],
      ['query'],
    ),
    // Threshold Schnorr signing
    schnorrPublicKey: IDL.Func(
      [SchnorrAlgorithm, IDL.Vec(IDL.Vec(IDL.Nat8))],
      [SchnorrPublicKeyResult],
      [],
    ),
    schnorrSign: IDL.Func(
      [SchnorrAlgorithm, IDL.Vec(IDL.Vec(IDL.Nat8)), IDL.Vec(IDL.Nat8), IDL.Opt(SchnorrAux)],
      [SchnorrSignResult],
      [],
    ),
    // Service marketplace
    registerService: IDL.Func(
      [
        IDL.Text,
        IDL.Text,
        ServiceType,
        PricingScheme,
        IDL.Text,
        IDL.Opt(IDL.Text),
        IDL.Opt(IDL.Vec(IDL.Nat8)),
        ServiceDeliveryMethod,
        IDL.Nat,
      ],
      [IDL.Variant({ ok: IDL.Text, err: IDL.Text })],
      [],
    ),
    enableService: IDL.Func([IDL.Text], [IDL.Variant({ ok: IDL.Null, err: IDL.Text })], []),
    disableService: IDL.Func([IDL.Text], [IDL.Variant({ ok: IDL.Null, err: IDL.Text })], []),
    listServices: IDL.Func([], [IDL.Vec(ServiceDef)], ['query']),
    // C4: read-only price quote (no nonce minted) so callers can cap-check before paying.
    quoteServiceRequest: IDL.Func(
      [IDL.Text],
      [
        IDL.Variant({
          // A1: amount = service price, fee = ckUSDC ledger fee, total = amount + fee (what the buyer pays).
          ok: IDL.Record({
            amount: IDL.Nat,
            fee: IDL.Nat,
            total: IDL.Nat,
            pricingKind: IDL.Text,
            enabled: IDL.Bool,
          }),
          err: IDL.Text,
        }),
      ],
      ['query'],
    ),
    submitServiceRequest: IDL.Func(
      [IDL.Text, IDL.Vec(IDL.Nat8), IDL.Opt(PaymentSignature)],
      [
        IDL.Variant({
          paymentRequired: IDL.Vec(PaymentRequirement),
          ok: IDL.Record({ jobId: IDL.Text }),
          error: IDL.Text,
        }),
      ],
      [],
    ),
    claimJob: IDL.Func([IDL.Text], [IDL.Variant({ ok: IDL.Null, err: IDL.Text })], []),
    submitJobResult: IDL.Func(
      [IDL.Text, IDL.Vec(IDL.Nat8), IDL.Opt(IDL.Vec(IDL.Nat8)), IDL.Opt(IDL.Nat)],
      [IDL.Variant({ ok: IDL.Null, err: IDL.Text })],
      [],
    ),
    confirmJob: IDL.Func([IDL.Text], [IDL.Variant({ ok: IDL.Null, err: IDL.Text })], []),
    disputeJob: IDL.Func([IDL.Text, IDL.Text], [IDL.Variant({ ok: IDL.Null, err: IDL.Text })], []),
    // A buyer who paid on an EVM chain signs buyerActionTypedData (or the raw hash of
    // buyerActionMessage); anyone may relay the signature.
    buyerActionMessage: IDL.Func([IDL.Text, IDL.Text], [IDL.Text], ['query']),
    confirmJobEvm: IDL.Func(
      [IDL.Text, IDL.Vec(IDL.Nat8)],
      [IDL.Variant({ ok: IDL.Null, err: IDL.Text })],
      [],
    ),
    disputeJobEvm: IDL.Func(
      [IDL.Text, IDL.Vec(IDL.Nat8), IDL.Text],
      [IDL.Variant({ ok: IDL.Null, err: IDL.Text })],
      [],
    ),
    // Where the calling operator is paid for jobs bought on an EVM chain.
    setEvmPayout: IDL.Func([IDL.Text], [IDL.Variant({ ok: IDL.Null, err: IDL.Text })], []),
    getJobStatus: IDL.Func([IDL.Text], [IDL.Opt(JobStatusVariant)], ['query']),
    getJob: IDL.Func([IDL.Text], [IDL.Opt(JobRecord)], ['query']),
    getJobResult: IDL.Func([IDL.Text], [IDL.Opt(IDL.Vec(IDL.Nat8))], ['query']),
    getJobResultEvm: IDL.Func(
      [IDL.Text, IDL.Vec(IDL.Nat8)],
      [IDL.Variant({ ok: IDL.Opt(IDL.Vec(IDL.Nat8)), err: IDL.Text })],
      ['query'],
    ),
  });

export {
  PaymentRequirement,
  Eip3009Authorization,
  PaymentSignature,
  PaymentReceipt,
  PaymentResult,
  SessionIntent,
  SessionState,
  SessionConfig,
  Voucher,
  SpendingPolicy,
  ContentRef,
  AccessGrant,
  AccessGrantResult,
  DeliveryMethod,
  ContentDelivery,
  GetContentResult,
  ContentEntry,
  ContentStoreResult,
  ServiceEntry,
  AgentCard,
  SignedTransaction,
  SignedAuthorization,
  SignedTxResult,
  SignedAuthResult,
};
