/// TEST FIXTURE ONLY, installed and driven by scripts/test-timers.sh on a local replica: `mops test` has
/// no timers. Its key name does not exist, so the gateway's address derive fails every time.
import Principal "mo:base/Principal";
import Timer "mo:base/Timer";
import ContentStore "../../../src/ic402/ContentStore";
import Gateway "../../../src/ic402/Gateway";

persistent actor Self {
  transient let gate = Gateway.Gateway(
    {
      recipient = { owner = Principal.fromActor(Self); subaccount = null };
      tokens = [];
      evmChains = [];
      evmRpcCanister = null;
      ecdsaKeyName = ?"no_such_key";
      nonceExpirySeconds = null;
    },
    Principal.fromActor(Self),
  );
  transient let store = ContentStore.ContentStore(Principal.fromActor(Self));

  // Timer ids count up, so a new one tells how many were set since the last.
  transient var last = 0;
  func newest<system>() : Nat {
    let id = Timer.setTimer<system>(#seconds 86_400, func() : async () {});
    Timer.cancelTimer(id);
    id;
  };

  /// How many timers were set since the last call.
  public func timersSet() : async Nat {
    let id = newest<system>();
    let n = id - last - 1 : Nat;
    last := id;
    n;
  };

  /// Two starts, the second without the hourly clean-up.
  public func startTwice() : async () {
    gate.startTimersWith<system>({ hourlyGc = true });
    gate.startTimersWith<system>({ hourlyGc = false });
  };
  public func stop() : async () { gate.stopTimers() };
  public func armSweep() : async () { gate.armSessionExpiryTimer<system>() };
  public query func armed() : async { sweep : Bool; hourly : Bool } {
    { sweep = gate.sessionExpiryTimerArmed(); hourly = gate.maintenanceTimerArmed() };
  };

  /// Stop while the derive's management call is out: both timers are due at once and run in the order
  /// they were set, and the answer to the call comes after both.
  public func startAndStopDuringTheCall() : async () {
    gate.startTimersWith<system>({ hourlyGc = false });
    ignore Timer.setTimer<system>(#seconds 0, func() : async () { gate.stopTimers() });
  };

  /// Stop and start again while the call of the first start is out.
  public func startAndRestartDuringTheCall() : async () {
    gate.startTimersWith<system>({ hourlyGc = false });
    ignore Timer.setTimer<system>(#seconds 0, func() : async () {
      gate.stopTimers();
      gate.startTimersWith<system>({ hourlyGc = false });
    });
  };

  /// What a host without stopTimers does: cancel every id it can know, then start again.
  public func cancelByIdAndStart() : async () {
    ignore gate.setSessionExpiryIntervalSeconds<system>(1);
    gate.startTimersWith<system>({ hourlyGc = false });
    var id = newest<system>();
    while (id > 0) { Timer.cancelTimer(id); id -= 1 };
    gate.startTimersWith<system>({ hourlyGc = false });
  };

  public func startStore() : async () { store.startTimers<system>() };
  public func startAndStopStore() : async () { store.startTimers<system>(); store.stopTimers() };
  public query func storeReady() : async Bool { store.contentReady() };
};
