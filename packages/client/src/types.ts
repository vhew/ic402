/// Mirrors the Motoko types from src/ic402/Types.mo.

export interface PaymentRequirement {
  scheme: string;
  network: string;
  token: string;
  amount: bigint;
  recipient: string;
  nonce: Uint8Array;
  expiry: bigint;
  // EIP-712 domain name/version for the token (EVM rails). Candid `opt text` → [] | [string];
  // typed loosely here to match the file's existing optional convention.
  tokenName?: string;
  tokenVersion?: string;
}

export interface PaymentReceipt {
  id: string;
  amount: bigint;
  token: string;
  sender: string;
  recipient: string;
  network: string;
  timestamp: bigint;
  txHash?: string;
  sessionId?: string;
  refunded?: bigint;
}

export interface SessionIntent {
  network: string;
  token: string;
  recipient: string;
  suggestedDeposit: bigint;
  minDeposit?: bigint;
  expiry: bigint;
  costPerCall?: bigint;
  description?: string;
}

export interface SessionState {
  id: string;
  payer: string; // caller principal (Candid `principal`; read via .toText() when it's a Principal object)
  deposited: bigint;
  consumed: bigint;
  remaining: bigint;
  voucherCount: bigint;
  status: 'open' | 'closing' | 'closed' | 'expired';
  openedAt: bigint;
  lastActivityAt: bigint;
}

export interface Voucher {
  sessionId: string;
  cumulativeAmount: bigint;
  sequence: bigint;
  signature: Uint8Array;
}

// ── EIP-3009 Authorization (standard x402 EVM payments) ──

export interface Eip3009Authorization {
  from: string; // payer EVM address (0x-prefixed)
  to: string; // recipient EVM address
  value: bigint; // USDC amount
  validAfter: bigint; // unix timestamp
  validBefore: bigint;
  nonce: Uint8Array; // random bytes32
  v: number;
  r: Uint8Array; // 32 bytes
  s: Uint8Array; // 32 bytes
}

// x402 v2 PaymentRequirements (one entry in PaymentRequired.accepts[])
export interface X402PaymentRequirement {
  scheme: string;
  network: string; // CAIP-2, e.g. "eip155:84532"
  asset: string; // token contract address
  amount: string; // v2 amount (atomic units, decimal string)
  maxAmountRequired?: string; // v1 back-compat alias for `amount`
  payTo: string; // recipient address
  maxTimeoutSeconds: number;
  // extra carries the EIP-712 domain, the default asset-transfer method, and the
  // NON-STANDARD ic402 server nonce/expiry (ignored by stock x402 clients).
  extra?: {
    name?: string;
    version?: string;
    assetTransferMethod?: string;
    ic402Nonce?: string;
    ic402Expiry?: number;
  };
}

// ── Content Delivery ──

export interface ContentRef {
  id: string;
  mimeType?: string;
  sizeBytes?: bigint;
  metadata?: [string, string][];
}

export interface AccessGrant {
  grantId: string;
  contentRef: ContentRef;
  grantee: string;
  receiptId: string;
  issuedAt: bigint;
  expiresAt: bigint;
  hmac: Uint8Array;
}

export type AccessGrantResult =
  { ok: null } | { expired: null } | { invalidGrant: null } | { revoked: null };

export type DeliveryMethod =
  | { inline: Uint8Array }
  | { canisterQuery: { method: string; chunkCount: bigint } }
  | { httpUrl: string }
  | { assetCanister: { canisterId: string; path: string } };

export interface ContentDelivery {
  grant: AccessGrant;
  delivery: DeliveryMethod;
  /** On-chain proof of the settling payment: EVM tx hash or ICP ledger block index. */
  settlementTxHash?: string;
}

// ── Content Store ──

export interface ContentEntry {
  id: string;
  mimeType: string;
  totalSize: bigint;
  chunkCount: bigint;
  createdAt: bigint;
}

export type ContentStoreResult =
  | { ok: null }
  | { contentNotFound: null }
  | { chunkNotFound: bigint }
  | { contentAlreadyExists: null }
  | { chunkTooLarge: bigint };

// ── Remote Signer (sign-only mode) ──

export interface SignedTransaction {
  rawTx: string; // 0x-prefixed hex RLP-encoded signed tx
  txHash: string; // 0x-prefixed hash for tracking
}

export interface SignedAuthorization {
  header: string; // Base64-encoded x402 v2 payment header
  paidAmount: bigint;
  authorization: {
    from: string;
    to: string;
    value: bigint;
    validAfter: bigint;
    validBefore: bigint;
    nonce: string; // hex
    signature: string; // hex (r || s || v)
  };
}

// ── EIP-712 Generic Signing ──

export interface SignedTypedData {
  signature: string; // 0x-prefixed hex (r || s || v)
  signer: string; // signer's EVM address
  digest: string; // the EIP-712 digest that was signed
  v: number;
  r: string; // 0x-prefixed hex, 32 bytes
  s: string; // 0x-prefixed hex, 32 bytes
}

// ── Service Marketplace ──

export type ServiceType = { Sync: null } | { Async: null };

export type PricingScheme = { Exact: bigint } | { Upto: bigint } | { Session: null };

export type VerificationMethod =
  | {
      ZkGroth16: {
        verificationKey: Uint8Array;
        verifierCanister: string;
        /** Whether the proof must commit to the delivered result. */
        bindResult?: boolean;
      };
    }
  | { HashMatch: null }
  | { BuyerConfirm: { disputeWindowSeconds: bigint } }
  | { AutoSettle: null };

export type ServiceDeliveryMethod = { Poll: null } | { Callback: null } | { Both: null };

export interface ServiceDefinition {
  id: string;
  name: string;
  description: string;
  serviceType: ServiceType;
  pricing: PricingScheme;
  verification: VerificationMethod;
  delivery: ServiceDeliveryMethod;
  timeout: bigint;
  operatorId: string;
  enabled: boolean;
  createdAt: bigint;
}

export type JobStatus =
  | { Pending: null }
  | { Assigned: null }
  | { Computing: null }
  | { Submitted: null }
  | { Verified: null }
  | { Settled: null }
  | { Disputed: null }
  | { Expired: null }
  | { Refunded: null };

export interface Job {
  id: string;
  serviceId: string;
  buyer: string;
  operator: [] | [string];
  params: Uint8Array;
  paymentReceiptId: string;
  amount: bigint;
  actualCost: [] | [bigint];
  status: JobStatus;
  result: [] | [Uint8Array];
  proof: [] | [Uint8Array];
  createdAt: bigint;
  expiresAt: bigint;
  completedAt: [] | [bigint];
  deliveryCallback: [] | [string];
  /** The on-chain transfer a job waits on while it is Settling. */
  parkedTx?:
    | []
    | [
        {
          chainId: bigint;
          leg: { Settle: null } | { Refund: null } | { UptoRemainder: null };
          parkedAt: bigint;
          token: string;
          txHash: string;
        },
      ];
}
