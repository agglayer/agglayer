// -*- mode: Bluespec; -*-
// Scenario tests for ha.qnt: one run per scenario, explicit actions.
// Run: quint test ha_test.qnt --main=haTest --match='^s[0-9]'; haTestTwoNets (the same names); for each mutant witness
// module M (haTestPromoteUnsynced, haTestReplaceUnguarded, haTestSendBeforeAck, haTestNoAttemptTake):
// quint test ha_test.qnt --main=M --match='^m[0-9]'
module haTest {
  import basicSpells.* from "./lib/basicSpells"
  import haTypes.* from "./ha"
  import ha(NETWORKS = Set(0), MAX_HEIGHT = 1, MAX_BUILDS = 3, MUTANT = NoMutant,
            STOPS = 4, PROMOTES = 2, MAX_FAULTY = 2, PLANNED = 1, DISK_LOSSES = 1, UNRESPONSIVE = 1, PARTITION = 1,
            LATE_PUSH = 1, HIDDEN_PENDING = 1, TX_DROPS = 1, OWN_ERRORS = 1, FALSE_LEADS = 1, TIMEOUTS = 1).* from "./ha"

  // ===== values =====
  pure val C0: CertId = { net: 0, height: 0, build: 0, prev: -1 }
  pure val C0b1: CertId = { net: 0, height: 0, build: 1, prev: -1 }
  pure val C1: CertId = { net: 0, height: 1, build: 0, prev: 0 }       // extends C0
  pure val C1on1: CertId = { net: 0, height: 1, build: 0, prev: 1 }    // extends C0b1
  pure def psh(src: NodeId, dst: NodeId, c: CertId, v: int): Push = { src: src, dst: dst, cert: c, variant: v, status: Pending }
  pure def pErr(src: NodeId, dst: NodeId, c: CertId, v: int): Push = { src: src, dst: dst, cert: c, variant: v, status: InError }
  pure def apsh(src: NodeId, dst: NodeId, nonce: int, c: CertId): APush = { src: src, dst: dst, att: { nonce: nonce, cert: c } }
  pure def txOf(nonce: int, c: CertId, sender: NodeId): Tx = { nonce: nonce, cert: c, sender: sender }
  def nodeAt(n: NodeId): Node = w.nodes.get(n)

  // ===== building blocks =====
  // n1 leads, n2 and n3 hold C0 (acked), the aggsender got its answer.
  action accepted: bool = init.then(submit(0)).then(deliver(psh("n1", "n2", C0, 0)))
                            .then(deliver(psh("n1", "n3", C0, 0))).then(answer(0))
  // The leader stores the attempt (nonce, c) and the full-node f acks it; the tx may go out.
  action attAck(l: NodeId, f: NodeId, c: CertId, nonce: int): bool =
    attempt(l, 0).then(deliverAttempt(apsh(l, f, nonce, c)))
  action sendMine(l: NodeId, c: CertId, nonce: int): bool = send(l, 0).then(mine(txOf(nonce, c, l)))
  action settle(l: NodeId, f: NodeId, c: CertId, nonce: int): bool =
    prove(l, 0).then(attAck(l, f, c, nonce)).then(sendMine(l, c, nonce))
  action adoptPoll(l: NodeId, f: NodeId): bool = adopt(l, 0).then(adopt(f, 0)).then(poll(0))
  action land(l: NodeId, f: NodeId, c: CertId, nonce: int): bool = settle(l, f, c, nonce).then(adoptPoll(l, f))
  // One whole certificate: submit, push to f, answer, settle.
  action cycle(l: NodeId, f: NodeId, c: CertId, nonce: int): bool =
    submit(0).then(deliver(psh(l, f, c, 0))).then(answer(0)).then(land(l, f, c, nonce))
  // The promote of m with the full-node c, after the leader stopped.
  action takeOver(m: NodeId, c: NodeId): bool = promote(m).then(claim(m, c)).then(lead(m))

  val inv: bool = and {
    settledMatchesL1, settledIsPrefix, bodyOfLiveTxHeld, nonceUsedOnce, noNonceHole, aggsenderMatchesL1,
    heldBodiesChecked, acceptedOnTwoDisks, errorOnTwoDisks, leaderHoldsAccepted,
    noReplacementWhileTxAlive, oneOutputter, noWipeVerdict, neverNotFound, liveTxAttemptOnTwoDisks,
  }
  val a0: Aggsender = w.senders.get(0)

  // 1. Stop the leader right after an answer; promote n2; the aggsender reconnects and goes on.
  run s01_stopAfterAnswer =
    accepted.then(stop("n1")).then(takeOver("n2", "n3"))
      .expect(leads(nodeAt("n2")) and nodeAt("n3").follows == "n2" and a0.conn == NONE)
      .then(connect(0, "n2"))
      .expect(a0.conn == "n2" and a0.cert == C0 and a0.status == Pending and not(a0.halted) and inv)
      .then(land("n2", "n3", C0, 0)).then(cycle("n2", "n3", C1, 1))
      .expect(done(w) and inv)

  // 2. Stop the leader after it stored the body, before the answer; the call fails; the aggsender resubmits.
  // The stop itself fails the call (cutOff, ha.qnt:435-440), so `failCall` has nothing left to do.
  run s02_stopBeforeAnswer =
    init.then(submit(0))
      .expect(a0.waiting == Some(C0) and holds(nodeAt("n1"), C0) and not(holds(nodeAt("n2"), C0)))
      .then(stop("n1"))
      .expect(a0.waiting == None and a0.nextBuild == 1 and a0.conn == NONE and not(a0.has))
      .then(takeOver("n2", "n3")).then(connect(0, "n2"))
      .then(submit(0))
      .expect(a0.waiting == Some(C0b1))
      .then(deliver(psh("n2", "n3", C0b1, 0))).then(answer(0))
      .expect(a0.has and a0.cert == C0b1 and inv)
      .then(land("n2", "n3", C0b1, 0)).then(cycle("n2", "n3", C1on1, 1))
      .expect(done(w) and w.l1.settled.get(0)[0] == C0b1 and inv)

  // 3. Disk lost on the leader after an answer; promote; the certificate survives on the full-node. The empty
  // node learns the leader from a full-node peer and is unsynced until it caught up.
  run s03_leaderDiskLost =
    accepted.then(loseDisk("n1"))
      .expect(nodeAt("n1").fresh and not(holds(nodeAt("n1"), C0)) and holds(nodeAt("n2"), C0) and holds(nodeAt("n3"), C0))
      .then(takeOver("n2", "n3")).then(connect(0, "n2"))
      .expect(leads(nodeAt("n2")) and a0.cert == C0 and a0.status == Pending and inv)
      .then(boot("n1")).expect(nodeAt("n1").phase == FullNode and not(canFind(w, "n1", "n2")))
      .then(findLeader("n1", "n3")).then(dial("n1"))
      .expect(not(nodeAt("n1").fresh) and not(nodeAt("n1").fresh) and holds(nodeAt("n1"), C0) and inv)
      .then(land("n2", "n3", C0, 0)).then(cycle("n2", "n3", C1, 1))
      .expect(done(w) and inv)

  // 4. Disk lost on a full-node; it learns the leader from its peer and catches up; it is no promote source while
  // unsynced.
  run s04_fullNodeDiskLost =
    accepted.then(loseDisk("n3")).then(boot("n3"))
      .expect(nodeAt("n3").fresh and nodeAt("n3").fresh and nodeAt("n3").follows == NONE and not(holds(nodeAt("n3"), C0)))
      .then(findLeader("n3", "n2")).then(promote("n2"))
      .expect(nodeAt("n3").follows == "n1" and not(canClaim(w, "n2", "n3")) and not(canPromote(w, "n3")))
      .then(dial("n3"))
      .expect(not(nodeAt("n3").fresh) and not(nodeAt("n3").fresh) and holds(nodeAt("n3"), C0) and inv)
      .then(stop("n1")).then(claim("n2", "n3")).then(lead("n2"))
      .expect(leads(nodeAt("n2")) and nodeAt("n3").follows == "n2" and inv)

  // 5. One full-node down for long: intake and settlement go on with the other.
  run s05_oneFullNodeDown =
    accepted.then(stop("n3"))
      .then(land("n1", "n2", C0, 0)).then(cycle("n1", "n2", C1, 1))
      .expect(done(w) and nodeAt("n3").phase == Down and leads(nodeAt("n1")) and inv)

  // 6. Both full-nodes down: the leader is not ready, answers nothing and sends no tx (step 3).
  run s06_bothFullNodesDown =
    init.then(stop("n2")).then(stop("n3"))
      .expect(not(ready(w, "n1")) and not(canSubmitN(w, 0, true)))
      .then(boot("n2")).then(dial("n2")).then(submit(0))
      .expect(a0.waiting == Some(C0) and not(slotOf(nodeAt("n1"), 0, 0).acked))
      .then(deliver(psh("n1", "n2", C0, 0))).then(answer(0))
      .expect(a0.has and a0.cert == C0 and inv)
      .then(stop("n2")).then(prove("n1", 0)).then(attempt("n1", 0))
      .expect(not(canSend(w, "n1", 0)) and not(ready(w, "n1")) and w.l1.mempool == Set() and inv)
      .then(boot("n2")).then(dial("n2"))
      .expect(canSend(w, "n1", 0))
      .then(sendMine("n1", C0, 0)).then(adoptPoll("n1", "n2")).then(cycle("n1", "n2", C1, 1))
      .expect(done(w) and inv)

  // 7. InError mirrored: the aggsender sees InError only after the full-node acked it.
  run s07_inErrorMirrored =
    accepted.then(ownError("n1", 0))
      .expect(slotOf(nodeAt("n1"), 0, 0).status == InError and not(slotOf(nodeAt("n1"), 0, 0).errAcked)
              and shownStatus(slotOf(nodeAt("n1"), 0, 0)) == Pending and a0.status == Pending)
      .expect(applyPoll(w, 0) == w)
      .then(deliver(pErr("n1", "n2", C0, 0)))
      .expect(slotOf(nodeAt("n1"), 0, 0).errAcked and slotOf(nodeAt("n2"), 0, 0).status == InError
              and shownStatus(slotOf(nodeAt("n1"), 0, 0)) == InError)
      .then(poll(0))
      .expect(a0.status == InError and inv)
      .then(submit(0))
      .expect(a0.waiting == Some(C0b1) and slotOf(nodeAt("n1"), 0, 0).variant == 1)
      .then(deliver(psh("n1", "n2", C0b1, 1))).then(answer(0))
      .then(land("n1", "n2", C0b1, 0)).then(cycle("n1", "n2", C1on1, 1))
      .expect(done(w) and w.l1.settled.get(0)[0] == C0b1 and inv)

  // 8. The old leader comes back after a promote: it boots promoting, cannot claim the new leader's full-node,
  // and becomes a full-node of the new leader. C0 was acked (output), so it keeps its variant.
  run s08_oldLeaderStepsDown =
    accepted.then(stop("n1")).then(takeOver("n2", "n3")).then(connect(0, "n2"))
      .then(boot("n1"))
      .expect(nodeAt("n1").phase == Promoting and not(canClaim(w, "n1", "n3")) and not(ready(w, "n1")))
      .then(stepDown("n1", "n3"))
      .expect(nodeAt("n1").phase == FullNode and nodeAt("n1").follows == "n2" and slotOf(nodeAt("n1"), 0, 0).variant == 0 and inv)
      .then(dial("n1"))
      .expect(nodeAt("n1").linked and not(nodeAt("n1").fresh) and followers(w, "n2") == Set("n1", "n3"))
      .then(land("n2", "n1", C0, 0)).then(cycle("n2", "n1", C1, 1))
      .expect(done(w) and inv)

  // 9. A tx of the old leader is on L1 at a promote. Its attempt was acked by n3 only. The new leader takes it from
  // n3 (4.2), resumes it (4.3): the body is being settled, and no second tx goes out for it.
  run s09_sentTxResumed =
    accepted.then(prove("n1", 0)).then(attAck("n1", "n3", C0, 0)).then(send("n1", 0))
      .expect(w.l1.mempool == Set(txOf(0, C0, "n1")) and nodeAt("n2").attempts == Set())
      .then(stop("n1")).then(takeOver("n2", "n3")).then(connect(0, "n2"))
      .expect(nodeAt("n2").attempts == Set({ nonce: 0, cert: C0 }) and slotOf(nodeAt("n2"), 0, 0).status == Candidate
              and not(canProve(w, "n2", 0)) and not(canSend(w, "n2", 0)) and not(canAttempt(w, "n2", 0)) and inv)
      .then(mine(txOf(0, C0, "n1")))
      .expect(w.l1.settled.get(0) == [C0] and w.l1.mined == 1)
      .then(adoptPoll("n2", "n3")).then(cycle("n2", "n3", C1, 1))
      .expect(done(w) and inv)

  // 10. A pending tx that the RPC hides at a promote: n2 holds the attempt, sends it again at the same nonce, and
  // either tx settles C0. The hidden tx does not matter.
  action hiddenTx: bool =
    accepted.then(prove("n1", 0)).then(attAck("n1", "n3", C0, 0)).then(send("n1", 0)).then(hide(txOf(0, C0, "n1")))
      .then(stop("n1")).then(takeOver("n2", "n3")).then(connect(0, "n2"))
      .expect(nodeAt("n2").attempts == Set({ nonce: 0, cert: C0 }) and nextNonce(w.l1, nodeAt("n2")) == 1)
      .then(send("n2", 0))
  run s10a_hiddenTxMines =
    hiddenTx
      .expect(w.l1.mempool == Set(txOf(0, C0, "n1"), txOf(0, C0, "n2")) and inv)
      .then(mine(txOf(0, C0, "n1")))
      .expect(w.l1.settled.get(0) == [C0] and w.l1.mempool == Set() and inv)
      .then(adoptPoll("n2", "n3")).then(cycle("n2", "n3", C1, 1))
      .expect(done(w) and inv)
  run s10b_newTxMines =
    hiddenTx
      .then(mine(txOf(0, C0, "n2")))
      .expect(w.l1.settled.get(0) == [C0] and w.l1.mempool == Set() and inv)
      .then(adoptPoll("n2", "n3")).then(cycle("n2", "n3", C1, 1))
      .expect(done(w) and inv)

  // 11. Promote while the old leader is alive but unreachable: it outputs nothing after.
  run s11_promoteBehindCut =
    accepted.then(cutLink(("n1", "n2"))).then(promote("n2")).then(claim("n2", "n3")).then(lead("n2"))
      .expect(wTwoLeading and not(hasFollower(w, "n1")) and followers(w, "n2") == Set("n3") and inv)
      .then(prove("n1", 0)).expect(not(canSend(w, "n1", 0)))
      .then(ownError("n1", 0))
      .expect(shownStatus(slotOf(nodeAt("n1"), 0, 0)) == Pending and w.l1.mempool == Set() and inv)
      .then(connect(0, "n2"))
      .then(land("n2", "n3", C0, 0))
      .then(adopt("n1", 0))
      .expect(not(canStepDown(w, "n1", "n3")))   // n1 cannot reach n2 yet: it stays fenced, not stepped down
      .then(mendLink(("n1", "n2"))).then(stepDown("n1", "n3"))
      .expect(nodeAt("n1").phase == FullNode and nodeAt("n1").follows == "n2" and inv)
      .then(dial("n1"))
      .then(cycle("n2", "n3", C1, 1))
      .expect(done(w) and inv)

  // 12. Promote refused when the other full-node is unsynced. The old leader boots, resumes its own line with
  // that full-node (it follows the old leader, so it holds a subset of its bodies), and the stuck node rejoins.
  run s12_promoteRefusedWhileFresh =
    accepted.then(loseDisk("n3")).then(boot("n3")).then(findLeader("n3", "n2")).then(stop("n1")).then(promote("n2"))
      .expect(not(canClaim(w, "n2", "n3")) and not(canLead(w, "n2")))
      .expect(nodeAt("n2").phase == Promoting and NODES.filter(n => leads(nodeAt(n))).size() == 0 and w.l1.mempool == Set() and inv)
      .then(boot("n1"))
      .expect(nodeAt("n1").phase == Promoting and canClaim(w, "n1", "n3"))
      .then(claim("n1", "n3")).then(lead("n1"))
      .expect(leads(nodeAt("n1")) and not(nodeAt("n3").fresh) and not(nodeAt("n3").fresh) and holds(nodeAt("n3"), C0) and inv)
      .then(rejoin("n2")).then(dial("n2")).then(connect(0, "n1"))
      .expect(nodeAt("n2").phase == FullNode and followers(w, "n1") == Set("n2", "n3") and inv)
      .then(land("n1", "n3", C0, 0)).then(cycle("n1", "n3", C1, 1))
      .expect(done(w) and inv)

  // 13. The full-nodes hold different variants for one height; the promote takes the higher.
  run s13_higherVariantWins =
    accepted.then(ownError("n1", 0)).then(deliver(pErr("n1", "n2", C0, 0))).then(poll(0))
      .then(submit(0)).then(deliver(psh("n1", "n2", C0b1, 1))).then(answer(0))
      .expect(slotOf(nodeAt("n2"), 0, 0).cur == Some(C0b1) and slotOf(nodeAt("n2"), 0, 0).variant == 1
              and slotOf(nodeAt("n3"), 0, 0).cur == Some(C0) and slotOf(nodeAt("n3"), 0, 0).variant == 0
              and a0.cert == C0b1 and inv)
      .then(stop("n1")).then(promote("n3")).then(claim("n3", "n2"))
      .expect(slotOf(nodeAt("n3"), 0, 0).cur == Some(C0b1) and slotOf(nodeAt("n3"), 0, 0).variant == 1)
      .then(lead("n3")).then(connect(0, "n3"))
      .expect(leads(nodeAt("n3")) and a0.cert == C0b1 and inv)
      .then(land("n3", "n2", C0b1, 0)).then(cycle("n3", "n2", C1on1, 1))
      .expect(done(w) and w.l1.settled.get(0)[0] == C0b1 and inv)

  // 14. Own InError right after a promote while the old tx is on L1: n2 holds the attempt, so it takes no
  // replacement until the tx mines. The tx settles the certificate the aggsender holds.
  run s14_attemptBlocksReplacement =
    accepted.then(prove("n1", 0)).then(attAck("n1", "n3", C0, 0)).then(send("n1", 0))
      .then(stop("n1")).then(takeOver("n2", "n3")).then(connect(0, "n2"))
      .then(ownError("n2", 0)).then(deliver(pErr("n2", "n3", C0, 0))).then(poll(0))
      .expect(a0.status == InError and not(canIntake(w, "n2", C0b1)) and not(canSubmitN(w, 0, true)) and inv)
      .then(mine(txOf(0, C0, "n1")))
      .expect(not(canIntake(w, "n2", C0b1)) and inv)
      .then(adopt("n2", 0)).then(adopt("n3", 0)).then(recover(0))
      .expect(a0.status == Settled and a0.cert == C0 and noWipeVerdict and inv)

  // 15. The same with the tx hidden from the RPC: the attempt copy makes the hiding irrelevant.
  run s15_hiddenTxStillBlocks =
    accepted.then(prove("n1", 0)).then(attAck("n1", "n3", C0, 0)).then(send("n1", 0)).then(hide(txOf(0, C0, "n1")))
      .then(stop("n1")).then(takeOver("n2", "n3")).then(connect(0, "n2"))
      .then(ownError("n2", 0)).then(deliver(pErr("n2", "n3", C0, 0))).then(poll(0))
      .expect(not(canIntake(w, "n2", C0b1)) and inv)
      .then(mine(txOf(0, C0, "n1"))).then(adopt("n2", 0)).then(adopt("n3", 0)).then(recover(0))
      .expect(a0.status == Settled and noWipeVerdict and inv)

  // 16. B stops after claiming C and boots again. It does not lead from boot: it redoes the promote.
  run s16_halfPromoteResumes =
    accepted.then(prove("n1", 0)).then(attAck("n1", "n3", C0, 0)).then(send("n1", 0))
      .then(stop("n1")).then(promote("n2")).then(claim("n2", "n3")).then(stop("n2")).then(boot("n2"))
      .expect(nodeAt("n2").phase == Promoting and nodeAt("n3").follows == "n2" and not(ready(w, "n2")))
      .then(claim("n2", "n3")).then(lead("n2")).then(connect(0, "n2"))
      .expect(leads(nodeAt("n2")) and nodeAt("n2").attempts == Set({ nonce: 0, cert: C0 }) and inv)
      .then(mine(txOf(0, C0, "n1"))).then(adoptPoll("n2", "n3")).then(cycle("n2", "n3", C1, 1))
      .expect(done(w) and inv)

  // 17. the leader restarts. It boots promoting, claims its own full-node again, and leads.
  run s17_leaderRestartResumes =
    accepted.then(stop("n1")).then(boot("n1"))
      .expect(nodeAt("n1").phase == Promoting and not(ready(w, "n1")))
      .then(claim("n1", "n2")).then(lead("n1")).then(dial("n3")).then(connect(0, "n1"))
      .expect(followers(w, "n1") == Set("n2", "n3") and a0.cert == C0 and inv)
      .then(land("n1", "n2", C0, 0)).then(cycle("n1", "n2", C1, 1))
      .expect(done(w) and inv)

  // 18. a node with an empty disk booted as leader by mistake boots as an unsynced full-node.
  run s18_emptyFalseLeadIsFullNode =
    accepted.then(loseDisk("n1")).then(falseLead("n1"))
      .expect(nodeAt("n1").phase == FullNode and not(nodeAt("n1").lead) and nodeAt("n1").fresh)
      .then(takeOver("n2", "n3")).then(findLeader("n1", "n3")).then(dial("n1")).then(connect(0, "n2"))
      .expect(not(nodeAt("n1").fresh) and inv)

  // 19. C goes down during a promote while A still leads. The operator rejoins B to A; A goes on.
  run s19_stuckPromoteRejoins =
    accepted.then(promote("n2")).then(stop("n3"))
      .expect(not(canClaim(w, "n2", "n3")) and not(hasFollower(w, "n1")) and not(ready(w, "n1")))
      .then(rejoin("n2"))
      .expect(nodeAt("n2").phase == FullNode and nodeAt("n2").follows == "n1" and not(nodeAt("n2").lead))
      .then(dial("n2"))
      .expect(ready(w, "n1") and not(nodeAt("n2").fresh) and inv)
      .then(land("n1", "n2", C0, 0)).then(cycle("n1", "n2", C1, 1))
      .expect(done(w) and inv)

  // 20. D: while a replacement waits for its ack, reads still show the InError it replaced.
  run s20_replacementShowsPrevious =
    accepted.then(ownError("n1", 0)).then(deliver(pErr("n1", "n2", C0, 0))).then(poll(0))
      .then(submit(0))
      .expect(latest(nodeAt("n1"), 0) == { has: true, cert: C0, status: InError } and verdict(a0, latest(nodeAt("n1"), 0)) == Same)
      .then(deliver(psh("n1", "n2", C0b1, 1)))
      .expect(latest(nodeAt("n1"), 0) == { has: true, cert: C0b1, status: Pending })
      .then(answer(0))
      .expect(a0.cert == C0b1 and inv)

  // 21. E: A's tx for C0 mines while C0 is InError. The promoted node takes C0 InError but cannot replace it: L1
  // settled the height.
  run s21_noReplacementAfterL1Settled =
    accepted.then(prove("n1", 0)).then(attAck("n1", "n2", C0, 0)).then(send("n1", 0)).then(ownError("n1", 0))
      .then(deliver(pErr("n1", "n2", C0, 0))).then(deliver(pErr("n1", "n3", C0, 0)))
      .then(mine(txOf(0, C0, "n1"))).then(stop("n1")).then(takeOver("n2", "n3"))
      .expect(slotOf(nodeAt("n2"), 0, 0).status == InError and w.l1.settled.get(0) == [C0])
      .expect(not(canIntake(w, "n2", C0b1)) and inv)
      .then(adopt("n2", 0))
      .expect(settledAt(nodeAt("n2"), 0, 0) and inv)

  // 22. The tx of an acked attempt leaves the mempool unmined: the leader sends it again at the same nonce.
  run s22_droppedTxResent =
    accepted.then(prove("n1", 0)).then(attAck("n1", "n2", C0, 0)).then(send("n1", 0))
      .then(dropTx(txOf(0, C0, "n1")))
      .expect(sendableTxs(w, "n1", 0) == Set(txOf(0, C0, "n1")) and noNonceHole and inv)
      .then(send("n1", 0))
      .expect(w.l1.mempool == Set(txOf(0, C0, "n1")) and nodeAt("n1").attempts.size() == 1)
      .then(mine(txOf(0, C0, "n1"))).then(adoptPoll("n1", "n2")).then(cycle("n1", "n2", C1, 1))
      .expect(done(w) and inv)

  // 23. n3 is promoted while n1 still runs, then n2 stops for good. Both lead and neither has a follower. The
  // operator tells n1 to rejoin n3, the node it promoted last.
  run s23_rejoinOldLeader =
    accepted.then(takeOver("n3", "n2")).then(stop("n2"))
      .expect(leads(nodeAt("n1")) and leads(nodeAt("n3")) and not(ready(w, "n1")) and not(ready(w, "n3")))
      .then(rejoin("n1"))
      .expect(nodeAt("n1").phase == FullNode and nodeAt("n1").follows == "n3" and slotOf(nodeAt("n1"), 0, 0).variant == 0)
      .then(dial("n1"))
      .expect(ready(w, "n3") and holds(nodeAt("n3"), C0) and inv)

  // 24. the old leader and the last promoted node both boot promoting, and the only full-node is gone. The
  // operator tells n1 to rejoin n2, which is still promoting; n2 then leads with n1 as its full-node.
  run s24_rejoinPromoting =
    accepted.then(stop("n1")).then(takeOver("n2", "n3")).then(boot("n1")).then(stop("n3"))
      .then(stop("n2")).then(boot("n2"))
      .expect(nodeAt("n1").phase == Promoting and nodeAt("n2").phase == Promoting and not(canLead(w, "n1")) and not(canLead(w, "n2")))
      .then(rejoin("n1"))
      .expect(nodeAt("n1").phase == FullNode and nodeAt("n1").follows == "n2")
      .then(claim("n2", "n1")).then(lead("n2"))
      .expect(ready(w, "n2") and holds(nodeAt("n2"), C0) and inv)

  // 25. Demote: the leader takes in C0 and stops before any full-node acks it. C0 was never output. Back as a
  // full-node of the new leader, it holds C0 at the lowest variant, below anything the new line outputs.
  run s25_unackedBodyDemoted =
    init.then(submit(0)).then(stop("n1")).then(takeOver("n2", "n3")).then(boot("n1"))
      .expect(slotOf(nodeAt("n1"), 0, 0).solo and slotOf(nodeAt("n1"), 0, 0).variant == 0)
      .then(stepDown("n1", "n3"))
      .expect(nodeAt("n1").follows == "n2" and slotOf(nodeAt("n1"), 0, 0).variant == -1 and inv)

  // 26. The tx goes out only after a full-node acked the attempt. The attempt is on two disks before that.
  run s26_sendAfterAck =
    accepted.then(prove("n1", 0)).then(attempt("n1", 0))
      .expect(nodeAt("n1").attempts == Set({ nonce: 0, cert: C0 }) and not(canSend(w, "n1", 0)) and w.l1.mempool == Set() and inv)
      .then(deliverAttempt(apsh("n1", "n2", 0, C0)))
      .expect(canSend(w, "n1", 0) and nodeAt("n2").attempts == Set({ nonce: 0, cert: C0 }))
      .then(send("n1", 0))
      .expect(w.l1.mempool == Set(txOf(0, C0, "n1")) and liveTxAttemptOnTwoDisks and inv)
      .then(mine(txOf(0, C0, "n1"))).then(adoptPoll("n1", "n2")).then(cycle("n1", "n2", C1, 1))
      .expect(done(w) and inv)

  // 27. Demote: the leader stored an attempt and stopped before any full-node acked it. The tx was never sent.
  // Back as a full-node of the new leader, it drops the attempt; an acked attempt stays.
  run s27_unackedAttemptDropped =
    accepted.then(prove("n1", 0)).then(attempt("n1", 0))
      .expect(nodeAt("n1").attSolo == Set({ nonce: 0, cert: C0 }))
      .then(stop("n1")).then(takeOver("n2", "n3")).then(boot("n1"))
      .expect(nodeAt("n1").attempts == Set({ nonce: 0, cert: C0 }) and nodeAt("n2").attempts == Set())
      .then(stepDown("n1", "n3"))
      .expect(nodeAt("n1").follows == "n2" and nodeAt("n1").attempts == Set() and inv)
      .then(dial("n1")).then(connect(0, "n2"))
      .then(land("n2", "n1", C0, 0)).then(cycle("n2", "n1", C1, 1))
      .expect(done(w) and inv)

  // 28. 4.2: B takes the settlement attempt that only C holds. Without it B would not know the tx.
  run s28_promoteTakesAttempt =
    accepted.then(prove("n1", 0)).then(attAck("n1", "n3", C0, 0)).then(send("n1", 0)).then(stop("n1"))
      .then(promote("n2"))
      .expect(nodeAt("n2").attempts == Set() and nodeAt("n3").attempts == Set({ nonce: 0, cert: C0 }))
      .then(claim("n2", "n3"))
      .expect(nodeAt("n2").attempts == Set({ nonce: 0, cert: C0 }) and liveTxAttemptOnTwoDisks and inv)
}

// The case of the audit, setup twoNets: two networks on one wallet, one hidden tx, one own error. The old leader
// sends the txs at nonces 0 and 1 and the tx at nonce 0 is hidden. With attempts copied, the new leader holds both
// attempts: it refuses to replace the certificate whose attempt can still land, and the old tx settles what the
// aggsender holds.
module haTestTwoNets {
  import basicSpells.* from "./lib/basicSpells"
  import haTypes.* from "./ha"
  import ha(NETWORKS = Set(0, 1), MAX_HEIGHT = 1, MAX_BUILDS = 3, MUTANT = NoMutant,
            STOPS = 4, PROMOTES = 2, MAX_FAULTY = 2, PLANNED = 1, DISK_LOSSES = 0, UNRESPONSIVE = 0, PARTITION = 0,
            LATE_PUSH = 0, HIDDEN_PENDING = 1, TX_DROPS = 1, OWN_ERRORS = 1, FALSE_LEADS = 0, TIMEOUTS = 0).* from "./ha"

  pure val X: CertId = { net: 0, height: 0, build: 0, prev: -1 }
  pure val Z: CertId = { net: 1, height: 0, build: 0, prev: -1 }
  pure val Z2: CertId = { net: 1, height: 0, build: 1, prev: -1 }
  pure def psh(src: NodeId, dst: NodeId, c: CertId, v: int): Push = { src: src, dst: dst, cert: c, variant: v, status: Pending }
  pure def pErr(src: NodeId, dst: NodeId, c: CertId, v: int): Push = { src: src, dst: dst, cert: c, variant: v, status: InError }
  pure def apsh(src: NodeId, dst: NodeId, nonce: int, c: CertId): APush = { src: src, dst: dst, att: { nonce: nonce, cert: c } }
  pure def txOf(nonce: int, c: CertId, sender: NodeId): Tx = { nonce: nonce, cert: c, sender: sender }
  def nodeAt(n: NodeId): Node = w.nodes.get(n)

  val inv: bool = and {
    settledMatchesL1, settledIsPrefix, bodyOfLiveTxHeld, nonceUsedOnce, noNonceHole, aggsenderMatchesL1,
    heldBodiesChecked, acceptedOnTwoDisks, errorOnTwoDisks, leaderHoldsAccepted,
    noReplacementWhileTxAlive, oneOutputter, noWipeVerdict, neverNotFound, liveTxAttemptOnTwoDisks,
  }

  // 1. A answers X (network 0) and Z (network 1), stores both attempts (nonces 0 and 1), n3 acks them, A sends both
  // txs. The tx at nonce 0 is hidden: the provider's pending count is 0.
  // 2. B (n2) is promoted, takes both attempts from n3, resumes them, sends X again at nonce 0, and puts Z in error.
  // 3. The aggsender polls and builds Z2, but B holds the attempt for Z, which can still land: B refuses.
  // 4. The old txs mine. L1 settles Z, which is what the aggsender holds. Its next start check says "same".
  run s29_hiddenTxCannotCauseWipe =
    init.then(submit(0)).then(deliver(psh("n1", "n2", X, 0))).then(deliver(psh("n1", "n3", X, 0))).then(answer(0))
      .then(submit(1)).then(deliver(psh("n1", "n2", Z, 0))).then(deliver(psh("n1", "n3", Z, 0))).then(answer(1))
      .then(prove("n1", 0)).then(prove("n1", 1)).then(attempt("n1", 0)).then(attempt("n1", 1))
      .expect(nodeAt("n1").attempts == Set({ nonce: 0, cert: X }, { nonce: 1, cert: Z }))
      .then(deliverAttempt(apsh("n1", "n3", 0, X))).then(deliverAttempt(apsh("n1", "n3", 1, Z)))
      .then(send("n1", 0)).then(send("n1", 1))
      .then(hide(txOf(0, X, "n1")))
      .expect(pendingCount(w.l1) == 0 and w.l1.mempool.size() == 2 and inv)
      .then(stop("n1")).then(promote("n2")).then(claim("n2", "n3")).then(lead("n2"))
      .expect(nodeAt("n2").attempts == Set({ nonce: 0, cert: X }, { nonce: 1, cert: Z }) and nextNonce(w.l1, nodeAt("n2")) == 2 and inv)
      .then(connect(0, "n2")).then(connect(1, "n2"))
      .then(send("n2", 0))
      .expect(w.l1.mempool.size() == 3 and inv)
      .then(ownError("n2", 1)).then(deliver(pErr("n2", "n3", Z, 0))).then(poll(1))
      .expect(w.senders.get(1).status == InError and not(canIntake(w, "n2", Z2)) and not(canSubmitN(w, 1, true)) and inv)
      .then(mine(txOf(0, X, "n1"))).then(mine(txOf(1, Z, "n1")))
      .expect(w.l1.settled.get(1) == [Z] and not(canIntake(w, "n2", Z2)) and inv)
      .then(adopt("n2", 1)).then(adopt("n3", 1)).then(recover(1))
      .expect(w.senders.get(1).status == Settled and w.senders.get(1).cert == Z and noWipeVerdict and inv)
}

// Mutant witness: random runs rarely reach this case, so it is spelled out.
module haTestPromoteUnsynced {
  import basicSpells.* from "./lib/basicSpells"
  import haTypes.* from "./ha"
  import ha(NETWORKS = Set(0), MAX_HEIGHT = 1, MAX_BUILDS = 3, MUTANT = PromoteUnsynced,
            STOPS = 4, PROMOTES = 2, MAX_FAULTY = 2, PLANNED = 1, DISK_LOSSES = 1, UNRESPONSIVE = 1, PARTITION = 1,
            LATE_PUSH = 1, HIDDEN_PENDING = 1, TX_DROPS = 1, OWN_ERRORS = 1, FALSE_LEADS = 1, TIMEOUTS = 1).* from "./ha"

  pure val C0: CertId = { net: 0, height: 0, build: 0, prev: -1 }
  pure val C0b1: CertId = { net: 0, height: 0, build: 1, prev: -1 }
  pure def psh(src: NodeId, dst: NodeId, c: CertId, v: int): Push = { src: src, dst: dst, cert: c, variant: v, status: Pending }
  pure def pErr(src: NodeId, dst: NodeId, c: CertId, v: int): Push = { src: src, dst: dst, cert: c, variant: v, status: InError }
  pure def apsh(src: NodeId, dst: NodeId, nonce: int, c: CertId): APush = { src: src, dst: dst, att: { nonce: nonce, cert: c } }
  pure def txOf(nonce: int, c: CertId, sender: NodeId): Tx = { nonce: nonce, cert: c, sender: sender }
  def nodeAt(n: NodeId): Node = w.nodes.get(n)
  action accepted: bool = init.then(submit(0)).then(deliver(psh("n1", "n2", C0, 0)))
                            .then(deliver(psh("n1", "n3", C0, 0))).then(answer(0))
  action takeOver(m: NodeId, c: NodeId): bool = promote(m).then(claim(m, c)).then(lead(m))

  // Without 4.0: n2 acked C0, lost its disk and came back empty. Promoted anyway, it takes from n3, which
  // never got C0, and leads without the answered certificate.
  run m03_promoteUnsyncedBreaks =
    init.then(submit(0)).then(deliver(psh("n1", "n2", C0, 0))).then(answer(0))
      .then(loseDisk("n2")).then(boot("n2")).then(findLeader("n2", "n3"))
      .then(promote("n2")).then(claim("n2", "n3")).then(lead("n2"))
      .expect(not(leaderHoldsAccepted))
}

// Mutant witness: random runs rarely reach this case, so it is spelled out.
module haTestReplaceUnguarded {
  import basicSpells.* from "./lib/basicSpells"
  import haTypes.* from "./ha"
  import ha(NETWORKS = Set(0), MAX_HEIGHT = 1, MAX_BUILDS = 3, MUTANT = ReplaceUnguarded,
            STOPS = 4, PROMOTES = 2, MAX_FAULTY = 2, PLANNED = 1, DISK_LOSSES = 1, UNRESPONSIVE = 1, PARTITION = 1,
            LATE_PUSH = 1, HIDDEN_PENDING = 1, TX_DROPS = 1, OWN_ERRORS = 1, FALSE_LEADS = 1, TIMEOUTS = 1).* from "./ha"

  pure val C0: CertId = { net: 0, height: 0, build: 0, prev: -1 }
  pure val C0b1: CertId = { net: 0, height: 0, build: 1, prev: -1 }
  pure def psh(src: NodeId, dst: NodeId, c: CertId, v: int): Push = { src: src, dst: dst, cert: c, variant: v, status: Pending }
  pure def pErr(src: NodeId, dst: NodeId, c: CertId, v: int): Push = { src: src, dst: dst, cert: c, variant: v, status: InError }
  pure def apsh(src: NodeId, dst: NodeId, nonce: int, c: CertId): APush = { src: src, dst: dst, att: { nonce: nonce, cert: c } }
  pure def txOf(nonce: int, c: CertId, sender: NodeId): Tx = { nonce: nonce, cert: c, sender: sender }
  def nodeAt(n: NodeId): Node = w.nodes.get(n)
  action accepted: bool = init.then(submit(0)).then(deliver(psh("n1", "n2", C0, 0)))
                            .then(deliver(psh("n1", "n3", C0, 0))).then(answer(0))
  action takeOver(m: NodeId, c: NodeId): bool = promote(m).then(claim(m, c)).then(lead(m))

  // n1 sent the tx for C0 (its attempt acked by n3) and put C0 in error. n2 takes the attempt and, promoted, puts
  // C0 in error as well and takes a replacement while the tx can still land.
  run m07_replaceWhileAttemptLiveBreaks =
    accepted.then(prove("n1", 0)).then(attempt("n1", 0)).then(deliverAttempt(apsh("n1", "n3", 0, C0))).then(send("n1", 0))
      .then(ownError("n1", 0)).then(deliver(pErr("n1", "n2", C0, 0))).then(deliver(pErr("n1", "n3", C0, 0)))
      .then(stop("n1")).then(takeOver("n2", "n3")).then(connect(0, "n2"))
      .then(poll(0))
      .then(submit(0)).then(deliver(psh("n2", "n3", C0b1, 1))).then(answer(0))
      .expect(not(noReplacementWhileTxAlive))
}

// Mutant witness: random runs rarely reach this case, so it is spelled out.
module haTestNoAttemptTake {
  import basicSpells.* from "./lib/basicSpells"
  import haTypes.* from "./ha"
  import ha(NETWORKS = Set(0), MAX_HEIGHT = 1, MAX_BUILDS = 3, MUTANT = NoAttemptTake,
            STOPS = 4, PROMOTES = 2, MAX_FAULTY = 2, PLANNED = 1, DISK_LOSSES = 1, UNRESPONSIVE = 1, PARTITION = 1,
            LATE_PUSH = 1, HIDDEN_PENDING = 1, TX_DROPS = 1, OWN_ERRORS = 1, FALSE_LEADS = 1, TIMEOUTS = 1).* from "./ha"

  pure val C0: CertId = { net: 0, height: 0, build: 0, prev: -1 }
  pure val C0b1: CertId = { net: 0, height: 0, build: 1, prev: -1 }
  pure def psh(src: NodeId, dst: NodeId, c: CertId, v: int): Push = { src: src, dst: dst, cert: c, variant: v, status: Pending }
  pure def pErr(src: NodeId, dst: NodeId, c: CertId, v: int): Push = { src: src, dst: dst, cert: c, variant: v, status: InError }
  pure def apsh(src: NodeId, dst: NodeId, nonce: int, c: CertId): APush = { src: src, dst: dst, att: { nonce: nonce, cert: c } }
  pure def txOf(nonce: int, c: CertId, sender: NodeId): Tx = { nonce: nonce, cert: c, sender: sender }
  def nodeAt(n: NodeId): Node = w.nodes.get(n)
  action accepted: bool = init.then(submit(0)).then(deliver(psh("n1", "n2", C0, 0)))
                            .then(deliver(psh("n1", "n3", C0, 0))).then(answer(0))
  action takeOver(m: NodeId, c: NodeId): bool = promote(m).then(claim(m, c)).then(lead(m))

  // n3 alone holds the attempt of the tx n1 sent. n2 does not take it, so it does not know the tx: it replaces C0
  // while that tx can still land.
  run m08_noAttemptTakeBreaks =
    accepted.then(prove("n1", 0)).then(attempt("n1", 0)).then(deliverAttempt(apsh("n1", "n3", 0, C0))).then(send("n1", 0))
      .then(stop("n1")).then(takeOver("n2", "n3")).then(connect(0, "n2"))
      .then(ownError("n2", 0)).then(deliver(pErr("n2", "n3", C0, 0))).then(poll(0))
      .then(submit(0)).then(deliver(psh("n2", "n3", C0b1, 1))).then(answer(0))
      .expect(not(noReplacementWhileTxAlive))
}

// Mutant witness: the property that kills it is a state property, this is the shortest trace.
module haTestSendBeforeAck {
  import basicSpells.* from "./lib/basicSpells"
  import haTypes.* from "./ha"
  import ha(NETWORKS = Set(0), MAX_HEIGHT = 1, MAX_BUILDS = 3, MUTANT = SendBeforeAck,
            STOPS = 4, PROMOTES = 2, MAX_FAULTY = 2, PLANNED = 1, DISK_LOSSES = 1, UNRESPONSIVE = 1, PARTITION = 1,
            LATE_PUSH = 1, HIDDEN_PENDING = 1, TX_DROPS = 1, OWN_ERRORS = 1, FALSE_LEADS = 1, TIMEOUTS = 1).* from "./ha"

  pure val C0: CertId = { net: 0, height: 0, build: 0, prev: -1 }
  pure val C0b1: CertId = { net: 0, height: 0, build: 1, prev: -1 }
  pure def psh(src: NodeId, dst: NodeId, c: CertId, v: int): Push = { src: src, dst: dst, cert: c, variant: v, status: Pending }
  pure def pErr(src: NodeId, dst: NodeId, c: CertId, v: int): Push = { src: src, dst: dst, cert: c, variant: v, status: InError }
  pure def apsh(src: NodeId, dst: NodeId, nonce: int, c: CertId): APush = { src: src, dst: dst, att: { nonce: nonce, cert: c } }
  pure def txOf(nonce: int, c: CertId, sender: NodeId): Tx = { nonce: nonce, cert: c, sender: sender }
  def nodeAt(n: NodeId): Node = w.nodes.get(n)
  action accepted: bool = init.then(submit(0)).then(deliver(psh("n1", "n2", C0, 0)))
                            .then(deliver(psh("n1", "n3", C0, 0))).then(answer(0))
  action takeOver(m: NodeId, c: NodeId): bool = promote(m).then(claim(m, c)).then(lead(m))

  // The leader sends the tx of an attempt no full-node acked: the attempt is on one disk only.
  run m09_sendBeforeAckBreaks =
    accepted.then(prove("n1", 0)).then(attempt("n1", 0)).then(send("n1", 0))
      .expect(not(liveTxAttemptOnTwoDisks))
}
