/// ic402 — ledger reads with an optional wait bound (2.27.0, Gateway.setReadWaits).
///
/// Its own module, imported only by Gateway and Sessions, so that Utils.mo and the modules that
/// import it (HttpHandler, Nonce, Grants, ...) stay free of awaits: a synchronous test compiled to
/// wasm cannot import a module with an await (M0086). test/awaitfree.test.mo checks that.
import Types "Types";

module {
  /// A ledger's `icrc1_fee`, as a bounded-wait call of `wait` seconds when set (null waits for the
  /// answer). A timeout throws, exactly like a rejected call.
  public func fee(ledger : actor { icrc1_fee : () -> async Nat }, wait : ?Nat32) : async* Nat {
    switch (wait) {
      case (null) { await ledger.icrc1_fee() };
      case (?t) { await (with timeout = t) ledger.icrc1_fee() };
    };
  };

  /// A ledger's `icrc1_balance_of`, bounded as `fee` is.
  public func balance(ledger : actor { icrc1_balance_of : (Types.Account) -> async Nat }, wait : ?Nat32, account : Types.Account) : async* Nat {
    switch (wait) {
      case (null) { await ledger.icrc1_balance_of(account) };
      case (?t) { await (with timeout = t) ledger.icrc1_balance_of(account) };
    };
  };
};
