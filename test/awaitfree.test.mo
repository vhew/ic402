// @testmode wasi
/// 2.27.1 — the modules an integrator's synchronous tests import stay free of awaits.
///
/// A synchronous test compiled to wasm (`// @testmode wasi` with plain mo:test) cannot import a
/// module that contains an await anywhere in its imports: moc refuses it with M0086 "async
/// expressions are not supported". 2.27.0 put two awaiting ledger wrappers in Utils.mo, which
/// broke that for Utils and every module importing it (an integrator's wasi test of HttpHandler
/// failed). This file IS the check: it compiles only while all of these stay await-free. The
/// wrappers live in LedgerReads.mo and the EVM ones in EvmSender.mo, imported only by modules
/// that already await.
import Ed25519 "../src/ic402/Ed25519";
import Eip712 "../src/ic402/Eip712";
import EvmAddress "../src/ic402/EvmAddress";
import EvmEscrow "../src/ic402/EvmEscrow";
import EvmRpc "../src/ic402/EvmRpc";
import EvmSplits "../src/ic402/EvmSplits";
import EvmUtils "../src/ic402/EvmUtils";
import Grants "../src/ic402/Grants";
import HttpHandler "../src/ic402/HttpHandler";
import Keccak "../src/ic402/Keccak";
import Nonce "../src/ic402/Nonce";
import Policy "../src/ic402/Policy";
import Secp256k1Field "../src/ic402/Secp256k1Field";
import Secp256k1GTable "../src/ic402/Secp256k1GTable";
import Secp256k1Recover "../src/ic402/Secp256k1Recover";
import Types "../src/ic402/Types";
import Utils "../src/ic402/Utils";
import { test } "mo:test";

test("the await-free modules import into a synchronous wasm test", func() {
  // Touch one value from a few of them so the imports are used.
  assert Utils.satSub(3, 5) == 0;
  assert EvmRpc.RPC_CYCLES > 0;
  assert EvmUtils.hexToBytes("0x01").size() == 1;
  ignore (Ed25519, Eip712, EvmAddress, EvmEscrow, EvmSplits, Grants, HttpHandler, Keccak, Nonce, Policy, Secp256k1Field, Secp256k1GTable, Secp256k1Recover);
  let _ : ?Types.Account = null;
});
