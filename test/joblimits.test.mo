/// Limits on service jobs: what a buyer paying from an EVM address may buy, how much a job may
/// store, and what an operator may do once a job has expired.
///
/// Time.now() is a small constant under mo:test, so an expired job is one loaded with
/// expiresAt = -1. Each test names the mutation that turns it red.
import ServiceRegistry "../src/ic402/ServiceRegistry";
import RestoreGuard "../src/ic402/RestoreGuard";
import Types "../src/ic402/Types";
import Principal "mo:base/Principal";
import Blob "mo:base/Blob";
import Array "mo:base/Array";
import Text "mo:base/Text";
import EvmSender "../src/ic402/EvmSender";
import { test; suite } "mo:test/async";

let canisterP = Principal.fromText("aaaaa-aa");
let buyerP = Principal.fromText("2vxsx-fae");
let operatorP = Principal.fromText("aaaaa-aa");
let evmBuyer = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";
let FAR : Int = 9_999_999_999_999_999_999;

func service(id : Text, verification : Types.VerificationMethod) : (Text, Types.ServiceDefinition) {
  (id, {
    id; name = "s"; description = ""; serviceType = #Async; pricing = #Exact(990); verification;
    delivery = #Poll; timeout = 300; operatorId = operatorP; enabled = true; createdAt = 0;
  });
};
let services = [
  service("bc", #BuyerConfirm({ disputeWindowSeconds = 3_600 })),
  service("auto", #AutoSettle),
];

func job(serviceId : Text, buyer : Text, status : Types.JobStatus, expiresAt : Int) : (Text, Types.Job) {
  ("job-1", {
    id = "job-1"; serviceId; buyer; operator = if (status == #Pending) { null } else { ?operatorP };
    params = Blob.fromArray([1]); paymentReceiptId = "rcpt-1"; amount = 1_000; actualCost = null;
    status; result = null; proof = null; createdAt = 0; expiresAt; completedAt = null;
    deliveryCallback = null; parkedTx = null;
  });
};

func mk(jobs : [(Text, Types.Job)], evmRails : ?[(Text, Types.EvmRail)]) : ServiceRegistry.ServiceRegistry {
  let reg = ServiceRegistry.ServiceRegistry(
    canisterP,
    { recipient = { owner = canisterP; subaccount = null }; tokens = []; ledgerFee = 10 },
  );
  // The interpreter has no management canister to ask whether a snapshot was loaded.
  reg.restoreGuard.setHistorySource(func() : async* RestoreGuard.History { { total_num_changes = 0; recent_changes = [] } });
  reg.loadStable({ services; jobs; serviceCounter = 0; jobCounter = jobs.size(); evmRails; operatorPayouts = ?[(operatorP, "0x2222222222222222222222222222222222222222")] });
  reg;
};

func bytes(n : Nat) : Blob = Blob.fromArray(Array.tabulate<Nat8>(n, func(_) = 0));
func refusedWith(r : { #ok; #err : Text }, part : Text) : Bool {
  switch (r) { case (#err(e)) { Text.contains(e, #text part) }; case (#ok) { false } };
};

await suite("a buyer paying from an EVM address", func() : async () {

  await test("cannot buy a BuyerConfirm service, which an ICP buyer still can; other services are open to both", func() : async () {
    // Mutations: drop the check (the buyer cannot dispute, so whatever is delivered is paid for);
    // apply it to an ICP buyer; or apply it to every verification method.
    let reg = mk([], null);
    assert refusedWith(reg.validateSubmittable(evmBuyer, "bc", 1_000), "cannot dispute");
    assert reg.validateSubmittable(Principal.toText(buyerP), "bc", 1_000) == #ok;
    assert reg.validateSubmittable(evmBuyer, "auto", 1_000) == #ok;
  });

  await test("a payment already taken still gets its job", func() : async () {
    // Mutation: refuse in createJobFromReceipt (its contract: a settled payment always has a job).
    let reg = mk([], null);
    let id = reg.createJobFromReceipt(evmBuyer, "bc", Blob.fromArray([]), {
      id = "r"; amount = 1_000; token = "0xaa"; sender = evmBuyer; recipient = "0xbb"; network = "eip155:8453";
      timestamp = 0; txHash = null; sessionId = null; refunded = null;
    }, null);
    assert reg.getJobStatus(id) == ?#Pending;
    // Mutation: submitRequest validates with validateSubmittable (it too gets a settled payment).
    switch (reg.submitRequest(evmBuyer, "bc", Blob.fromArray([]), {
      id = "r2"; amount = 1_000; token = "0xaa"; sender = evmBuyer; recipient = "0xbb"; network = "eip155:8453";
      timestamp = 0; txHash = null; sessionId = null; refunded = null;
    }, null)) {
      case (#ok(id2)) { assert reg.getJobStatus(id2) == ?#Pending };
      case (#err(_)) { assert false };
    };
  });
});

await suite("the size of a job", func() : async () {

  await test("validatePayload accepts params up to the limit and no more", func() : async () {
    // Mutation: `>=`, or no check.
    let reg = mk([], null);
    assert reg.validatePayload(bytes(reg.MAX_PARAMS_BYTES)) == #ok;
    assert refusedWith(reg.validatePayload(bytes(reg.MAX_PARAMS_BYTES + 1)), "Nothing was charged");
  });

  await test("submitResult refuses a result and proof larger together than the limit, and the operator can deliver again", func() : async () {
    // Mutations: check the result alone; or refuse after the job has been written.
    let reg = mk([job("bc", Principal.toText(buyerP), #Assigned, FAR)], null);
    let half = bytes(reg.MAX_RESULT_BYTES / 2);
    assert refusedWith(await reg.submitResult(operatorP, "job-1", half, ?bytes(reg.MAX_RESULT_BYTES / 2 + 1), null), "too large");
    assert reg.getJobStatus("job-1") == ?#Assigned;
    assert (await reg.submitResult(operatorP, "job-1", half, ?half, null)) == #ok;
    assert reg.getJobStatus("job-1") == ?#Submitted;
  });
});

await suite("a job past its expiry", func() : async () {

  await test("cannot be claimed or delivered; one not yet expired can", func() : async () {
    // Mutation: drop the check from claimJob or from submitResult.
    let late = mk([job("bc", Principal.toText(buyerP), #Pending, -1)], null);
    assert refusedWith(late.claimJob(operatorP, "job-1"), "expired");
    assert late.getJobStatus("job-1") == ?#Pending;
    let lateClaimed = mk([job("bc", Principal.toText(buyerP), #Assigned, -1)], null);
    assert refusedWith(await lateClaimed.submitResult(operatorP, "job-1", bytes(1), null, null), "expired");
    let inTime = mk([job("bc", Principal.toText(buyerP), #Pending, FAR)], null);
    assert inTime.claimJob(operatorP, "job-1") == #ok;
    assert (await inTime.submitResult(operatorP, "job-1", bytes(1), null, null)) == #ok;
  });

  await test("whose refund could not be sent yet does not reopen for its operator", func() : async () {
    // The refund meets a busy sender, so the sweep puts the job back #Assigned until its next try.
    // Mutation: drop the check from submitResult — the operator delivers, and is paid the refund.
    var sends : [Text] = [];
    var busy = true;
    let reg = mk([job("auto", evmBuyer, #Assigned, -1)], ?[("job-1", { network = "eip155:8453"; token = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" })]);
    reg.setEvmTransfer(func(_ : Nat, _ : Text, to : Text, _ : Nat) : async { #confirmed : Text; #reverted : Text; #pending : Text; #err : Text } {
      if (busy) { return #err(EvmSender.SEND_BUSY) };
      sends := Array.append(sends, [to]);
      #confirmed("0x01");
    });
    ignore await reg.expireJobs();
    assert reg.getJobStatus("job-1") == ?#Assigned;
    busy := false;
    assert refusedWith(await reg.submitResult(operatorP, "job-1", bytes(1), null, null), "expired");
    ignore await reg.expireJobs();
    assert reg.getJobStatus("job-1") == ?#Refunded;
    assert sends == [evmBuyer];
  });
});
