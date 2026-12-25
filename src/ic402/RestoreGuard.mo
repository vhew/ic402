/// ic402 — Holds payouts after a snapshot of the canister was loaded.
///
/// Loading a snapshot puts back the canister's memory as it was when the snapshot was taken. The
/// ledger and the chain do not go back with it, so a session or a job that has been paid out since
/// reads as unpaid again, and the next close or sweep pays it a second time from money that belongs
/// to others. The canister runs no code when a snapshot is loaded, and nothing in its own memory can
/// tell. The IC's record of the canister's changes can: it does not go back either.
///
/// So each payout from pooled money first reads that record, and once it shows a loaded snapshot,
/// payouts stop until a controller has checked and resumes them.
import Principal "mo:base/Principal";
import Nat "mo:base/Nat";
import Nat64 "mo:base/Nat64";
import Error "mo:base/Error";
import Debug "mo:base/Debug";

module {

  /// One change of the canister, as far as it matters here. `details` is optional on purpose: a kind
  /// of change this list does not know would otherwise trap the reply; it reads as null instead.
  public type Change = {
    timestamp_nanos : Nat64;
    details : ?{
      #creation : Any;
      #code_uninstall : Any;
      #code_deployment : Any;
      #load_snapshot : Any;
      #controllers_change : Any;
      #rename_canister : Any;
    };
  };
  /// What the management canister's `canister_info` says; `recent_changes` is oldest first.
  public type History = { total_num_changes : Nat64; recent_changes : [Change] };

  /// How long before the running code was installed a loaded snapshot still counts, when the canister
  /// has not looked at its history since that install: 30 days. An upgrade forgets the hold and what
  /// was seen, so for that long it holds again. Beyond it, a restore dealt with long ago would hold
  /// payouts at every upgrade.
  public let BEFORE_INSTALL_NANOS : Nat = 2_592_000_000_000_000;

  // The IC keeps at least this many changes.
  let CHANGES : Nat64 = 20;

  /// Whether `h` shows a snapshot loaded that this code has not seen yet: when it was loaded.
  /// `seen` is the number of changes at the last look, null when there was none since the install.
  public func newLoad(h : History, seen : ?Nat64) : ?Nat64 {
    let n = h.recent_changes.size();
    var i = n;
    var installedAt : ?Nat64 = null; // the latest install among the changes after index i
    while (i > 0) {
      i -= 1;
      let c = h.recent_changes[i];
      switch (seen) {
        // The n changes listed are the last n of total_num_changes.
        case (?s) { if (h.total_num_changes < Nat64.fromNat(n - i : Nat) + s) return null };
        case (null) {};
      };
      switch (c.details) {
        case (?#load_snapshot(_)) {
          switch (seen, installedAt) {
            case (null, ?at) {
              return if (Nat64.toNat(c.timestamp_nanos) + BEFORE_INSTALL_NANOS >= Nat64.toNat(at)) { ?c.timestamp_nanos } else { null };
            };
            case (_, _) { return ?c.timestamp_nanos };
          };
        };
        case (?#code_deployment(_)) { if (installedAt == null) { installedAt := ?c.timestamp_nanos } };
        case (_) {};
      };
    };
    null;
  };

  /// The refusal of a payout while payouts are held.
  public func heldText(loadedAt : Nat64) : Text {
    "Payouts are on hold: a snapshot of this canister was loaded at " # Nat.toText(Nat64.toNat(loadedAt) / 1_000_000_000)
    # " (Unix seconds), so its records may be older than what it has already paid. Nothing was sent. A controller compares its open sessions and jobs with the ledger and the chain, closes those already paid (forceResolveSession, resolveJob), then calls resumePayouts (docs/recovery-runbook.md).";
  };

  public class RestoreGuard(canister : Principal) {
    var seen : ?Nat64 = null;
    var held : ?Nat64 = null;

    var read : () -> async* History = func() : async* History {
      let ic : actor {
        canister_info : { canister_id : Principal; num_requested_changes : ?Nat64 } -> async History;
      } = actor "aaaaa-aa";
      await ic.canister_info({ canister_id = canister; num_requested_changes = ?CHANGES });
    };

    /// Read the history from `f` instead of the management canister (tests, which have none).
    public func setHistorySource(f : () -> async* History) { read := f };

    /// Null when a payout may go out, else why not. One call to the management canister (about 6M
    /// cycles), none while payouts are held. When the history cannot be read, that payout is refused
    /// and nothing is held: the next one looks again.
    public func refusal() : async* ?Text {
      switch (held) { case (?at) { return ?heldText(at) }; case (null) {} };
      let before = seen;
      let h = try { await* read() } catch (e) {
        return ?("Payouts wait: the canister's history could not be read (" # Error.message(e) # "), so whether an old snapshot was loaded is unknown. Nothing was sent; it can be tried again.");
      };
      // Looks overlap. This one is judged by what was seen when it began: one that ended meanwhile
      // may have found the load, and must not be the only one to refuse. It holds only if none did:
      // a controller may have resumed since.
      let load = newLoad(h, before);
      let isNew = newLoad(h, seen) != null;
      seen := ?h.total_num_changes;
      switch (load) {
        case (?at) {
          if (isNew) {
            held := ?at;
            Debug.print("ic402: " # heldText(at));
          };
          ?heldText(at);
        };
        case (null) { null };
      };
    };

    /// When the snapshot that holds payouts was loaded (nanoseconds); null when nothing is held. It
    /// reads what the last payout found, so it is null until one has been tried.
    public func heldSince() : ?Nat64 { held };

    /// Let payouts go out again. True when they were held.
    public func resume() : Bool {
      let was = held != null;
      held := null;
      was;
    };
  };
};
