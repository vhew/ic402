/// ic402 — Counts the operations that move money, and stops new ones before an upgrade.
///
/// An operation cut off half way by an upgrade can lose what the canister knew about it: the hash of a
/// transaction it sent, or a deposit not credited yet. Stopping the canister first is not enough: a
/// stopping canister refuses its own calls to itself, so an operation between two of them fails there.
/// So the operator pauses, waits until none is running, and only then stops the canister.
module {

  /// The refusal of a charge or a session open while paused. It speaks of this attempt only: a payment
  /// that settled before the last upgrade, or on the ICP rail, is not remembered.
  public let PAUSED_PAYMENT : Text = "Payments are paused for an upgrade of this canister. This attempt sent and charged nothing; retry this same payment shortly. If an earlier attempt got no answer, check that one before paying anew.";

  /// The answer while paused to a payment of which an earlier attempt was sent, or is still running.
  public let PAUSED_EARLIER_ATTEMPT : Text = "An earlier attempt at this payment was sent or is still being settled: do NOT pay again. Payments are paused for an upgrade of this canister. Wait for that attempt's result, or look the payment up on chain (on the ledger, for ICP) before paying anew.";

  /// The refusal of a close, a payout or a recovery while paused.
  public let PAUSED_PAYOUT : Text = "Payouts are paused for an upgrade of this canister. Nothing was sent; it can be tried again once the pause ends.";

  public class MoneyOps() {
    var on = false;
    var running : Nat = 0;

    /// Start an operation: false, and nothing counted, while paused. Call leave when it ends, in a
    /// `finally`, so that a trap after an await ends it too.
    public func enter() : Bool {
      if (on) { return false };
      running += 1;
      true;
    };

    /// As enter, for the operator's own reconcile calls, which must work during a pause.
    public func enterAlways() { running += 1 };

    public func leave() { if (running > 0) { running -= 1 } };

    public func pause(value : Bool) { on := value };
    public func paused() : Bool { on };
    public func inFlight() : Nat { running };
  };
};
