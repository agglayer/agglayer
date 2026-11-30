// -*- mode: Bluespec; -*-
// HA agglayer-node: one leader and two full-nodes that hold checked copies. Model of the design, steps 1 to 7
// (../src/high-availability.md, section 6). Scope, properties and how to run: README.md.

// Enums live in their own module: a `const` set to a constructor of the same module does not parse.
module haTypes {
  type Status = Pending | Proven | Candidate | InError | Settled
  type Phase = Down | FullNode | Promoting | Leading
  // What the aggsender's start check concludes from the agglayer's latest certificate (aggkit
  // aggsender/statuschecker/initial_state.go, CASE 1 to 5; the periodic check reruns it, cert_status_checker.go:112).
  // `NotFound`: the poll by id of its pending certificate found nothing.
  type Verdict = Same | Insert | WipeNoCert | WipeLower | WipeOther | NotFound
  // One rule of the design removed, to check that a property notices. `NoMutant` is the design.
  type Mutant =
    | NoMutant
    | AnswerBeforeAck  // step 3: the leader answers OK before a full-node acked
    | UnfilteredReads  // step 3: reads show certificates no full-node acked
    | NoMirror         // step 3: an InError status is shown before a full-node acked it
    | NoFollowerCheck  // step 3: a leader with no full-node following it still sends txs
    | PushFromAny      // step 2: a full-node takes pushes from any node
    | NoVariantOrder   // step 2: variants are ignored; a push overwrites, a promote takes only empty heights
    | NoPeerTake       // step 4.2: B does not take C's bodies
    | UnsyncedSource   // step 4.2: B takes C's bodies although C is unsynced
    | NoAttemptTake    // step 4.2: B does not take C's settlement attempts
    | SendBeforeAck    // step 3: the leader sends a tx before a full-node acked its attempt
    | ReadyWithoutFollower  // step 3: readiness and reads ignore whether a full-node follows
    | FindClaimant     // step 5: a node with no target follows a node that claims to lead
    | PromoteUnsynced  // step 4: an unsynced node can be promoted
    | PushTieKeepsOld  // step 2: at equal variant a full-node keeps the body it holds
    | SwitchKeepsRank  // step 5: a former leader that joins another node keeps the variants of its bodies
    | NoPrevShown      // step 3: a replacement hides the InError it replaces until acked
    | ReplaceUnguarded // step 4.4: a replacement is allowed while a settlement attempt can still land
    | BootLeads        // step 4.6: a node whose disk says it leads boots leading
    | ClaimAny         // step 4.2: B claims a full-node whatever node it follows
    | NoRejoin         // step 7: no `rejoin` or `abort` command
}

module ha {
  import basicSpells.* from "./lib/basicSpells"
  import haTypes.*

  // ===== bounds =====
  const NETWORKS: Set[int]
  const MAX_HEIGHT: int       // heights are 0..MAX_HEIGHT
  const MAX_BUILDS: int       // certificates the aggsender builds for one height: a bound of the random walk only
  const MUTANT: Mutant

  // ===== operator actions and faults, each with a budget =====
  const STOPS: int            // a node stops; it boots again later on its disk
  const PROMOTES: int         // the operator promotes a full-node (step 4)
  const MAX_FAULTY: int       // nodes faulty at once: stopped, unresponsive, unsynced after a disk loss, or behind a cut link
  const PLANNED: int          // nodes that may be stopped on top of them: a planned restart during a fault
  const DISK_LOSSES: int      // a node comes back on an empty disk
  const UNRESPONSIVE: int     // a node answers nothing and takes no step for a while, then goes on
  const PARTITION: int        // a link between two nodes is cut; both still reach L1 and the Service
  const LATE_PUSH: int        // a push is delivered after its sender stopped leading
  const HIDDEN_PENDING: int   // the L1 provider does not report a pending tx (it must not matter: attempts are copied)
  const TX_DROPS: int         // a pending tx leaves the mempool unmined
  const OWN_ERRORS: int       // the leader puts a certificate in error for its own reason
  const FALSE_LEADS: int      // operator error: a node boots believing it leads
  const TIMEOUTS: int         // the aggsender stops waiting for an answer

  pure val NODES: Set[str] = Set("n1", "n2", "n3")
  pure val FIRST_LEADER: str = "n1"
  pure val NONE: str = "-"
  pure val HEIGHTS: Set[int] = 0.to(MAX_HEIGHT)
  pure val HLIST: List[int] = range(0, MAX_HEIGHT + 1)
  pure val LINKS: Set[(str, str)] = Set(("n1", "n2"), ("n1", "n3"), ("n2", "n3"))

  // ===== state =====
  type NodeId = str
  // A certificate body. `build` tells apart the bodies the aggsender builds for one height; `prev` is the build
  // it extends at height - 1 (-1 at height 0).
  type CertId = { net: int, height: int, build: int, prev: int }
  // One height of one network on one disk. `variant`: the leader's number for the body, 0 then +1 per
  // replacement (step 2). On the leader, `acked`: a full-node acked the body; `errAcked`: one acked its InError.
  // `prev`: on the leader, the InError body a replacement overwrote, shown until the replacement is acked.
  // `solo`: the node took the body in as leader and no full-node has acked it yet: it was never output (step 5).
  type Slot = { cur: Option[CertId], variant: int, status: Status, acked: bool, errAcked: bool, prev: Option[CertId],
                solo: bool }
  // A settlement attempt: one tx for one certificate at one nonce. Fees and fee bumps are out of the model.
  type Job = { nonce: int, cert: CertId }
  type Node = {
    phase: Phase,
    lead: bool,                  // disk: the node leads or promotes; it boots promoting (step 4.6)
    follows: NodeId,             // disk: the node it follows; while promoting, the one it followed; NONE on a leader
    linked: bool,                // its stream to `follows` is open
    slots: (int, int) -> Slot,   // disk, by (network, height)
    attempts: Set[Job],          // disk: settlement attempts, its own or copied (steps 2, 3, 4.2)
    attAcked: Set[Job],          // on the leader: attempts a full-node acked; its tx may go out
    attSolo: Set[Job],           // attempts the node stored as leader and no full-node has acked: never sent (step 5)
    hung: bool,                  // unresponsive: answers nothing, takes no step, keeps its memory
    fresh: bool,                 // its disk was lost and it does not yet hold what the leader holds (unsynced)
  }
  type Tx = { nonce: int, cert: CertId, sender: NodeId }
  // `mined` is the shared wallet's mined count. `hidden`: pending txs the provider does not report.
  type L1 = { settled: int -> List[CertId], mempool: Set[Tx], hidden: Set[Tx], mined: int }
  // `conn`: the node its connection ends on; it stays there until that node stops (aggkit keeps one gRPC channel,
  // grpc/client.go:289). `waiting`: a submission with no answer yet. `halted`: a wipe verdict; only an operator
  // gets it out (initial_state.go:213-219). `lostReply`: the halt is the lost-answer case, outside this design (see `lostReplyAt`).
  type Aggsender = { has: bool, cert: CertId, status: Status, nextBuild: int, conn: NodeId, waiting: Option[CertId], halted: bool,
                     lostReply: bool }
  // A push on the stream from `src` to `dst`: a body, its variant, and its status (Pending or InError).
  type Push = { src: NodeId, dst: NodeId, cert: CertId, variant: int, status: Status }
  // A push of a settlement attempt on the same stream.
  type APush = { src: NodeId, dst: NodeId, att: Job }
  type World = {
    nodes: NodeId -> Node,
    l1: L1,
    senders: int -> Aggsender,
    pushes: Set[Push],
    apushes: Set[APush],
    cut: Set[(NodeId, NodeId)],
  }
  // For properties only.
  // `replaced`: the verdict is the lost-answer case (`lostReplyAt`).
  type Answer = { v: Verdict, open: bool, replaced: bool }
  type Ghost = {
    answers: Set[Answer],       // what the aggsender concluded, apart from "same certificate"
    badAccepts: Set[CertId],    // answered OK while a tx for another body at that height could land
    last: NodeId,               // the node that started leading last
    oldActs: Set[NodeId],       // nodes that answered OK, showed an InError or sent a tx after another started leading
    stops: int, promotes: int, lost: int, hangs: int, cuts: int, latePushes: int, hides: int, drops: int,
    errs: int, falseLeads: int, timeouts: int,
  }

  var w: World
  var ghost: Ghost

  pure val NO_CERT: CertId = { net: -1, height: -1, build: -1, prev: -1 }
  pure val EMPTY_SLOT: Slot = { cur: None, variant: -1, status: Pending, acked: false, errAcked: false, prev: None, solo: false }
  pure val EMPTY_DISK: (int, int) -> Slot = tuples(NETWORKS, HEIGHTS).mapBy(_ => EMPTY_SLOT)

  // ===== readers =====
  pure def slotOf(node: Node, net: int, h: int): Slot = node.slots.getOrElse((net, h), EMPTY_SLOT)
  pure def certOf(s: Slot): CertId = match s.cur { | Some(c) => c | None => NO_CERT }
  pure def settledAt(node: Node, net: int, h: int): bool = {
    val s = slotOf(node, net, h)
    s.cur != None and s.status == Settled
  }
  // Heights the node holds as settled; also its next height.
  pure def localHeight(node: Node, net: int): int = HEIGHTS.filter(h => settledAt(node, net, h)).size()
  pure def l1Height(l1: L1, net: int): int = l1.settled.get(net).length()
  pure def l1Build(l1: L1, net: int, h: int): int = if (h >= 0 and h < l1Height(l1, net)) l1.settled.get(net)[h].build else -1
  pure def up(node: Node): bool = node.phase != Down and not(node.hung)
  pure def leads(node: Node): bool = node.phase == Leading and not(node.hung)
  pure def holds(node: Node, c: CertId): bool = slotOf(node, c.net, c.height).cur == Some(c)

  // The wallet's pending count as the provider reports it: the first nonce from `mined` with no visible tx.
  pure def visible(l1: L1): Set[Tx] = l1.mempool.exclude(l1.hidden)
  pure def pendingCount(l1: L1): int = {
    val vis = visible(l1).map(t => t.nonce)
    val top = l1.mined + vis.size()
    l1.mined.to(top).filter(k => not(vis.contains(k))).fold(top, (a, k) => min(a, k))
  }
  pure def maxNonce(node: Node): int = node.attempts.fold(-1, (a, j) => max(a, j.nonce))
  // A new tx takes a nonce above every nonce the node holds and above the provider's pending count (step 4.3;
  // settlement_task.rs:1107-1135).
  pure def nextNonce(l1: L1, node: Node): int = max(pendingCount(l1), maxNonce(node) + 1)
  pure def l1Holds(l1: L1, c: CertId): bool = l1Height(l1, c.net) > c.height and l1.settled.get(c.net)[c.height] == c
  // The node holds an attempt for the body in `s` that is not finished: its nonce is not mined, so its tx can still land.
  pure def attemptLive(l1: L1, node: Node, s: Slot): bool = node.attempts.exists(j => Some(j.cert) == s.cur and j.nonce >= l1.mined)

  pure def setNode(x: World, n: NodeId, node: Node): World = { ...x, nodes: x.nodes.set(n, node) }
  pure def setSlot(x: World, n: NodeId, net: int, h: int, s: Slot): World = {
    val node = x.nodes.get(n)
    setNode(x, n, { ...node, slots: node.slots.set((net, h), s) })
  }

  // ===== step 2: the copy, pushed =====
  pure def linkOk(x: World, a: NodeId, b: NodeId): bool = not(x.cut.contains((a, b))) and not(x.cut.contains((b, a)))
  pure def reaches(x: World, a: NodeId, b: NodeId): bool = a != b and up(x.nodes.get(b)) and linkOk(x, a, b)
  // The full-nodes the node `l` pushes to: they follow it over an open stream.
  pure def followers(x: World, l: NodeId): Set[NodeId] = NODES.filter(p => {
    val q = x.nodes.get(p)
    q.phase == FullNode and q.follows == l and q.linked
  })
  pure def hasFollower(x: World, l: NodeId): bool = followers(x, l).exists(p => reaches(x, l, p))

  // A node checks a body as the leader does: it extends the body the node holds one height below, or the one
  // L1 settled there.
  pure def checked(l1: L1, node: Node, c: CertId): bool =
    if (c.height == 0) c.prev == -1
    else or {
      slotOf(node, c.net, c.height - 1).cur != None and certOf(slotOf(node, c.net, c.height - 1)).build == c.prev,
      l1Build(l1, c.net, c.height - 1) == c.prev,
    }
  // What a full-node takes: a push from the node it follows, a checked body, and at one height the higher
  // variant, or a new status for the body it holds.
  pure def takes(x: World, p: Push): bool = {
    val node = x.nodes.get(p.dst)
    val s = slotOf(node, p.cert.net, p.cert.height)
    and {
      node.phase == FullNode,
      MUTANT == PushFromAny or node.follows == p.src,
      s.status != Settled,
      checked(x.l1, node, p.cert),
      // At equal variant the followed node's body wins.
      or { s.cur == None, MUTANT == NoVariantOrder, p.variant > s.variant,
           p.variant == s.variant and (MUTANT != PushTieKeepsOld or s.cur == Some(p.cert)) },
    }
  }
  pure def stored(s: Slot, p: Push): Slot =
    if (s.cur == Some(p.cert) and s.variant == p.variant) { ...s, status: if (p.status == InError) InError else s.status }
    else { cur: Some(p.cert), variant: p.variant, status: p.status, acked: false, errAcked: false, prev: None, solo: false }
  // The ack reaches the sender, which marks the body (and its InError) acked if it still holds that variant.
  pure def ackAt(x: World, p: Push): World = {
    val s = slotOf(x.nodes.get(p.src), p.cert.net, p.cert.height)
    if (up(x.nodes.get(p.src)) and s.cur == Some(p.cert) and s.variant == p.variant)
      setSlot(x, p.src, p.cert.net, p.cert.height,
              { ...s, acked: true, errAcked: s.errAcked or (p.status == InError and s.status == InError), solo: false })
    else x
  }
  // A full-node that holds the body as settled acks it and keeps its slot.
  pure def holdsSettled(x: World, p: Push): bool = {
    val s = slotOf(x.nodes.get(p.dst), p.cert.net, p.cert.height)
    x.nodes.get(p.dst).phase == FullNode and x.nodes.get(p.dst).follows == p.src and s.status == Settled and s.cur == Some(p.cert)
  }
  pure def applyPush(x: World, p: Push): World =
    if (holdsSettled(x, p)) ackAt(x, { ...p, status: Pending })
    else if (takes(x, p)) ackAt(setSlot(x, p.dst, p.cert.net, p.cert.height, stored(slotOf(x.nodes.get(p.dst), p.cert.net, p.cert.height), p)), p)
    else x
  // A full-node takes a settlement attempt from the node it follows and acks it. The attempt carries no check.
  pure def takesA(x: World, p: APush): bool = {
    val node = x.nodes.get(p.dst)
    node.phase == FullNode and (MUTANT == PushFromAny or node.follows == p.src)
  }
  // The ack reaches the sender if it still holds the attempt: its tx may now go out.
  pure def ackAttempt(x: World, p: APush): World = {
    val src = x.nodes.get(p.src)
    if (up(src) and src.attempts.contains(p.att))
      setNode(x, p.src, { ...src, attAcked: src.attAcked.union(Set(p.att)), attSolo: src.attSolo.exclude(Set(p.att)) })
    else x
  }
  pure def applyAPush(x: World, p: APush): World =
    if (takesA(x, p)) {
      val dst = x.nodes.get(p.dst)
      ackAttempt(setNode(x, p.dst, { ...dst, attempts: dst.attempts.union(Set(p.att)) }), p)
    } else x
  pure def pushAttemptToFollowers(x: World, l: NodeId, j: Job): World =
    { ...x, apushes: x.apushes.union(followers(x, l).map(p => { src: l, dst: p, att: j })) }
  // The attempts of a wallet go in nonce order on one stream.
  pure def canDeliverA(x: World, p: APush): bool = and {
    x.apushes.contains(p),
    reaches(x, p.src, p.dst),
    not(x.apushes.exists(q => q.src == p.src and q.dst == p.dst and q.att.nonce < p.att.nonce)),
  }
  pure def applyDeliverA(x: World, p: APush): World = {
    val y = applyAPush(x, p)
    { ...y, apushes: y.apushes.exclude(Set(p)) }
  }
  // The leader pushes a new body or status to every full-node that follows it.
  pure def pushToFollowers(x: World, l: NodeId, c: CertId, v: int, st: Status): World =
    { ...x, pushes: x.pushes.union(followers(x, l).map(p => { src: l, dst: p, cert: c, variant: v, status: st })) }
  // One stream is in order: a push goes after the earlier ones of its network.
  pure def rank(p: Push): int = p.cert.height * 2 * (MAX_BUILDS + 2) + p.variant * 2 + (if (p.status == InError) 1 else 0)
  pure def canDeliver(x: World, p: Push): bool = and {
    x.pushes.contains(p),
    reaches(x, p.src, p.dst),
    not(x.pushes.exists(q => q.src == p.src and q.dst == p.dst and q.cert.net == p.cert.net and rank(q) < rank(p))),
  }
  pure def applyDeliver(x: World, p: Push): World = {
    val y = applyPush(x, p)
    { ...y, pushes: y.pushes.exclude(Set(p)) }
  }
  // On a new stream the full-node sends its heights; the leader pushes what it lacks, lowest height first.
  // It also pushes the attempts the full-node lacks.
  pure def catchUp(x: World, l: NodeId, dst: NodeId): World = {
    val y = NETWORKS.fold(x, (acc, net) => HLIST.foldl(acc, (a, h) => {
      val s = slotOf(a.nodes.get(l), net, h)
      if (s.cur == None) a
      else applyPush(a, { src: l, dst: dst, cert: certOf(s), variant: s.variant, status: if (s.status == InError) InError else Pending })
    }))
    y.nodes.get(l).attempts.fold(y, (a, j) => applyAPush(a, { src: l, dst: dst, att: j }))
  }
  pure def hasAll(x: World, n: NodeId, l: NodeId): bool =
    x.nodes.get(l).attempts.subseteq(x.nodes.get(n).attempts) and
    NETWORKS.forall(net => HEIGHTS.forall(h =>
      slotOf(x.nodes.get(l), net, h).cur == None or slotOf(x.nodes.get(n), net, h).cur == slotOf(x.nodes.get(l), net, h).cur))
  // After a catch-up from `l`: a node that now holds all `l` holds is synced again.
  pure def markSynced(x: World, n: NodeId, l: NodeId): World = {
    val node = x.nodes.get(n)
    setNode(x, n, { ...node, fresh: node.fresh and not(hasAll(x, n, l)) })
  }
  pure def canDial(x: World, n: NodeId): bool = {
    val node = x.nodes.get(n)
    and {
      node.phase == FullNode, not(node.hung), node.follows != NONE, not(node.linked),
      reaches(x, n, node.follows), leads(x.nodes.get(node.follows)),
    }
  }
  pure def applyDial(x: World, n: NodeId): World = {
    val l = x.nodes.get(n).follows
    markSynced(catchUp(setNode(x, n, { ...x.nodes.get(n), linked: true }), l, n), n, l)
  }

  // ===== step 3: the leader and its output rule =====
  // Intake, today's rule (agglayer-rpc/src/lib.rs:403-458): the next height, empty or in error with a job that
  // ended without settling it. The body gets its variant and goes to every follower.
  pure def canIntake(x: World, n: NodeId, c: CertId): bool = {
    val node = x.nodes.get(n)
    val s = slotOf(node, c.net, c.height)
    and {
      leads(node),
      c.height == localHeight(node, c.net),
      s.cur == None or (s.status == InError and s.cur != Some(c) and replaceOk(x, node, s, c)),
    }
  }
  // Step 4.4: no replacement for a body whose settlement attempt can still land (held, not finished), and none at a
  // height L1 already settled (agglayer-rpc/src/lib.rs:294-353).
  pure def replaceOk(x: World, node: Node, s: Slot, c: CertId): bool =
    l1Height(x.l1, c.net) <= c.height and (MUTANT == ReplaceUnguarded or not(attemptLive(x.l1, node, s)))
  pure def applyIntake(x: World, n: NodeId, c: CertId): World = {
    val s = slotOf(x.nodes.get(n), c.net, c.height)
    val v = if (s.cur == None) 0 else s.variant + 1
    // D: a replaced InError that was shown stays shown until the replacement is acked.
    val keep = if (MUTANT != NoPrevShown and s.cur != None and s.errAcked) s.cur else None
    pushToFollowers(setSlot(x, n, c.net, c.height,
                            { cur: Some(c), variant: v, status: Pending, acked: false, errAcked: false, prev: keep, solo: true }), n, c, v, Pending)
  }
  pure def proofOk(node: Node, net: int): bool = {
    val k = localHeight(node, net)
    certOf(slotOf(node, net, k)).prev == (if (k == 0) -1 else certOf(slotOf(node, net, k - 1)).build)
  }
  pure def toError(x: World, n: NodeId, net: int): World = {
    val k = localHeight(x.nodes.get(n), net)
    val s = slotOf(x.nodes.get(n), net, k)
    pushToFollowers(setSlot(x, n, net, k, { ...s, status: InError, errAcked: false }), n, certOf(s), s.variant, InError)
  }
  pure def canProve(x: World, n: NodeId, net: int): bool = {
    val node = x.nodes.get(n)
    val k = localHeight(node, net)
    val s = slotOf(node, net, k)
    and { leads(node), k <= MAX_HEIGHT, s.cur != None, s.status == Pending }
  }
  // A body that does not extend the node's settled state fails to prove.
  pure def applyProve(x: World, n: NodeId, net: int): World = {
    val node = x.nodes.get(n)
    val k = localHeight(node, net)
    if (proofOk(node, net)) setSlot(x, n, net, k, { ...slotOf(node, net, k), status: Proven }) else toError(x, n, net)
  }
  // Step 3: the leader stores the attempt for a proven body whose certificate a full-node acked, and pushes it.
  // The body is then being settled. The tx goes out only once the attempt is acked (`canSend`).
  pure def canAttempt(x: World, n: NodeId, net: int): bool = {
    val node = x.nodes.get(n)
    val s = slotOf(node, net, localHeight(node, net))
    and { leads(node), s.cur != None, s.status == Proven, s.acked }
  }
  pure def applyAttempt(x: World, n: NodeId, net: int): World = {
    val node = x.nodes.get(n)
    val k = localHeight(node, net)
    val j = { nonce: nextNonce(x.l1, node), cert: certOf(slotOf(node, net, k)) }
    val y = setNode(x, n, { ...node, attempts: node.attempts.union(Set(j)), attSolo: node.attSolo.union(Set(j)),
                            slots: node.slots.set((net, k), { ...slotOf(node, net, k), status: Candidate }) })
    pushAttemptToFollowers(y, n, j)
  }
  // Nothing leaves before an ack: a full-node acked the attempt, and a full-node follows the sender.
  pure def mayOutputTx(x: World, n: NodeId): bool = MUTANT == NoFollowerCheck or hasFollower(x, n)
  // The txs of the node's unfinished attempts of the network that are not in the mempool: the first send of an
  // acked attempt, or the settlement task driving it again at the same nonce (settlement_task.rs:605-835).
  pure def sendableTxs(x: World, n: NodeId, net: int): Set[Tx] = {
    val node = x.nodes.get(n)
    node.attempts.filter(j => j.cert.net == net and j.nonce >= x.l1.mined and (MUTANT == SendBeforeAck or node.attAcked.contains(j)))
      .filter(j => not(visible(x.l1).exists(t => t.nonce == j.nonce and t.cert == j.cert)))
      .map(j => { nonce: j.nonce, cert: j.cert, sender: n }).exclude(x.l1.mempool)
  }
  pure def canSend(x: World, n: NodeId, net: int): bool =
    leads(x.nodes.get(n)) and sendableTxs(x, n, net) != Set() and mayOutputTx(x, n)
  pure def applySend(x: World, n: NodeId, net: int): World =
    { ...x, l1: { ...x.l1, mempool: x.l1.mempool.union(sendableTxs(x, n, net)) } }
  // The nonce was used and L1 did not settle the height: the attempt is over; the body gets a new attempt.
  pure def canRetry(x: World, n: NodeId, net: int): bool = {
    val node = x.nodes.get(n)
    val k = localHeight(node, net)
    val s = slotOf(node, net, k)
    and { leads(node), s.status == Candidate, s.cur != None, l1Height(x.l1, net) == k, not(attemptLive(x.l1, node, s)) }
  }
  pure def applyRetry(x: World, n: NodeId, net: int): World = {
    val k = localHeight(x.nodes.get(n), net)
    setSlot(x, n, net, k, { ...slotOf(x.nodes.get(n), net, k), status: Proven })
  }
  // The leader puts a certificate in error for a reason of its own (a prover failure, a timeout).
  pure def canOwnError(x: World, n: NodeId, net: int): bool = {
    val node = x.nodes.get(n)
    val s = slotOf(node, net, localHeight(node, net))
    and { leads(node), s.cur != None, s.status != InError, s.status != Settled }
  }

  // ===== L1, and every node following it =====
  pure def canLand(l1: L1, t: Tx): bool =
    NETWORKS.contains(t.cert.net) and t.cert.height == l1Height(l1, t.cert.net) and t.cert.prev == l1Build(l1, t.cert.net, t.cert.height - 1)
  pure def canMine(x: World, t: Tx): bool = x.l1.mempool.contains(t) and t.nonce == x.l1.mined
  // The contract takes the next height on top of its last root; anything else reverts. The nonce is used either way.
  pure def applyMine(x: World, t: Tx): World = {
    val gone = x.l1.mempool.filter(u => u.nonce == t.nonce)
    { ...x, l1: {
      settled: if (canLand(x.l1, t)) x.l1.settled.set(t.cert.net, x.l1.settled.get(t.cert.net).append(t.cert)) else x.l1.settled,
      mempool: x.l1.mempool.exclude(gone),
      hidden: x.l1.hidden.exclude(gone),
      mined: x.l1.mined + 1,
    } }
  }
  pure def l1Cert(x: World, n: NodeId, net: int): CertId = x.l1.settled.get(net)[localHeight(x.nodes.get(n), net)]
  // Where a node finds the body L1 settled when its disk lacks it: the node it follows, or its followers.
  pure def sources(x: World, n: NodeId): Set[NodeId] = {
    val node = x.nodes.get(n)
    if (node.phase == FullNode) NODES.filter(p => p == node.follows and node.linked and reaches(x, n, p))
    else followers(x, n).filter(p => reaches(x, n, p))
  }
  pure def canAdopt(x: World, n: NodeId, net: int): bool = {
    val node = x.nodes.get(n)
    and {
      up(node),
      localHeight(node, net) < l1Height(x.l1, net),
      holds(node, l1Cert(x, n, net)) or sources(x, n).exists(p => holds(x.nodes.get(p), l1Cert(x, n, net))),
    }
  }
  pure def applyAdopt(x: World, n: NodeId, net: int): World = {
    val c = l1Cert(x, n, net)
    val s = slotOf(x.nodes.get(n), net, c.height)
    val v = if (s.cur == Some(c)) s.variant
            else sources(x, n).fold(-1, (a, p) => if (holds(x.nodes.get(p), c)) slotOf(x.nodes.get(p), net, c.height).variant else a)
    setSlot(x, n, net, c.height, { cur: Some(c), variant: v, status: Settled, acked: true, errAcked: true, prev: None, solo: false })
  }

  // ===== step 4: promote B =====
  // 4.1: B stops following A. Its disk records that it promotes and the node it followed. 4.0: B is not unsynced.
  pure def canPromote(x: World, b: NodeId): bool = and {
    x.nodes.get(b).phase == FullNode, not(x.nodes.get(b).hung), MUTANT == PromoteUnsynced or not(x.nodes.get(b).fresh),
  }
  pure def applyPromote(x: World, b: NodeId): World =
    setNode(x, b, { ...x.nodes.get(b), phase: Promoting, lead: true, linked: false })
  // 4.2: B tells C to follow B. C drops A, and B takes from C each checked body at a height where C holds a
  // higher variant than B, or where B holds none, and each settlement attempt B lacks. B does not go on while C is unreachable or unsynced, unless C
  // already follows B: C then holds a subset of B's bodies. C accepts only if it follows B already or the node B
  // followed: a claim never crosses to another leader's line.
  pure def canClaim(x: World, b: NodeId, c: NodeId): bool = and {
    x.nodes.get(b).phase == Promoting, not(x.nodes.get(b).hung),
    reaches(x, b, c), x.nodes.get(c).phase == FullNode,
    MUTANT == UnsyncedSource or not(x.nodes.get(c).fresh) or x.nodes.get(c).follows == b,
    MUTANT == ClaimAny or (x.nodes.get(c).follows != NONE
                           and (x.nodes.get(c).follows == b or x.nodes.get(c).follows == x.nodes.get(b).follows)),
    followers(x, b) == Set(),
  }
  pure def takeFrom(x: World, b: NodeId, c: NodeId): World = {
    val y = takeBodies(x, b, c)
    if (MUTANT == NoAttemptTake) y
    else setNode(y, b, { ...y.nodes.get(b), attempts: y.nodes.get(b).attempts.union(y.nodes.get(c).attempts) })
  }
  pure def takeBodies(x: World, b: NodeId, c: NodeId): World =
    NETWORKS.fold(x, (acc, net) => HLIST.foldl(acc, (a, h) => {
      val sc = slotOf(a.nodes.get(c), net, h)
      val sb = slotOf(a.nodes.get(b), net, h)
      val newer = if (MUTANT == NoVariantOrder) sb.cur == None
                  else sb.cur == None or sc.variant > sb.variant or (sc.cur == sb.cur and sc.status == InError)
      if (MUTANT == NoPeerTake or sc.cur == None or sb.status == Settled or not(checked(a.l1, a.nodes.get(b), certOf(sc))) or not(newer)) a
      // The same body taken again (for its InError status) keeps B's variant if higher: a take never lowers it.
      else setSlot(a, b, net, h, { cur: sc.cur, variant: if (sc.cur == sb.cur) max(sc.variant, sb.variant) else sc.variant,
                                   status: if (sc.status == InError) InError else Pending,
                                   acked: false, errAcked: false, prev: None, solo: false })
    }))
  pure def applyClaim(x: World, b: NodeId, c: NodeId): World = {
    markSynced(takeFrom(setNode(x, c, { ...x.nodes.get(c), follows: b, linked: true }), b, c), b, c)
  }
  // 4.3 to 4.5: B restores its settlement jobs from its own store, like a restarted node: each unfinished attempt
  // resumes, so its body is being settled and no new tx is made for it. The tx of an attempt that is not on L1 is
  // sent again at the same nonce (`send`); a new tx takes a nonce above every attempt B holds (`nextNonce`). Nothing
  // B holds counts as acked until C acks it again: B pushes to C what C lacks. B does not lead without a follower.
  pure def canLead(x: World, b: NodeId): bool = x.nodes.get(b).phase == Promoting and not(x.nodes.get(b).hung) and hasFollower(x, b)
  pure def applyLead(x: World, b: NodeId): World = {
    val node = x.nodes.get(b)
    val y = setNode(x, b, { ...node, phase: Leading, lead: true, follows: NONE, attAcked: Set(),
      slots: node.slots.keys().mapBy(k => {
        val s = node.slots.get(k)
        val s1 = if (s.status == Settled) s else { ...s, acked: false, errAcked: false }
        if ((s.status == Pending or s.status == Proven) and attemptLive(x.l1, node, s)) { ...s1, status: Candidate } else s1
      }) })
    followers(y, b).fold(y, (acc, p) => if (reaches(acc, b, p)) markSynced(catchUp(acc, b, p), p, b) else acc)
  }

  // ===== step 5: the old leader, and nodes that follow no one =====
  // A leader, or a promoting node, that reaches a full-node following another node B becomes a full-node of B,
  // once it reaches B and B leads. A node B that never finished its promote takes no one.
  pure def canStepDown(x: World, n: NodeId, p: NodeId): bool = {
    val node = x.nodes.get(n)
    val q = x.nodes.get(p)
    and {
      leads(node) or (node.phase == Promoting and not(node.hung) and MUTANT != BootLeads),
      reaches(x, n, p), q.phase == FullNode, q.follows != NONE, q.follows != n,
      node.phase == Leading or q.follows != node.follows,
      reaches(x, n, q.follows), leads(x.nodes.get(q.follows)),
    }
  }
  // A: a node that led (it follows no one) and joins another node keeps its unsettled bodies as copies, but ranks
  // them below every body of its new leader's line (variant -1): its variants and the line's are not comparable.
  // Step 5, demote: a body the node took in as leader and no full-node acked was never output. It gets the lowest
  // variant, so it never wins against a body that was output. Every other body keeps its variant. An attempt that
  // no full-node acked was never sent: the node drops it.
  pure def switchTo(node: Node, l: NodeId): Node =
    { ...node, phase: FullNode, lead: false, follows: l, linked: false,
      attempts: node.attempts.exclude(node.attSolo), attAcked: Set(), attSolo: Set(),
      slots: if (MUTANT == SwitchKeepsRank) node.slots
             else node.slots.transformValues(s => if (s.solo and s.status != Settled and s.cur != None)
                                                    { ...s, variant: -1, acked: false, errAcked: false, prev: None, solo: false }
                                                  else s) }
  pure def unlinkFrom(x: World, n: NodeId): World =
    { ...x, nodes: x.nodes.transformValues(q => if (q.follows == n) { ...q, linked: false } else q) }
  pure def applyStepDown(x: World, n: NodeId, p: NodeId): World =
    setNode(unlinkFrom(x, n), n, switchTo(x.nodes.get(n), x.nodes.get(p).follows))
  // A node that follows no one (new disk) follows the node a full-node peer follows (for a promoting peer, the
  // node it followed), never a node that only claims to lead.
  pure def foundVia(x: World, n: NodeId, p: NodeId): NodeId = {
    val q = x.nodes.get(p)
    if (q.phase == Leading and MUTANT == FindClaimant) p
    else if ((q.phase == FullNode or q.phase == Promoting) and q.follows != NONE and q.follows != n) q.follows else NONE
  }
  pure def canFind(x: World, n: NodeId, p: NodeId): bool = {
    val node = x.nodes.get(n)
    node.phase == FullNode and not(node.hung) and node.follows == NONE and reaches(x, n, p) and foundVia(x, n, p) != NONE
  }
  pure def applyFind(x: World, n: NodeId, p: NodeId): World = setNode(x, n, switchTo(x.nodes.get(n), foundVia(x, n, p)))
  // Step 7: the operator tells any other node to follow `l`, the node it promoted last, which leads or is
  // promoting. It undoes a promote that cannot finish, fences an old leader no full-node reaches, and gives a
  // promoting node the follower it needs.
  pure def canRejoin(x: World, n: NodeId, l: NodeId): bool = {
    val node = x.nodes.get(n)
    and {
      MUTANT != NoRejoin, n != l, l != NONE, not(node.hung),
      leads(x.nodes.get(l)) or (x.nodes.get(l).phase == Promoting and not(x.nodes.get(l).hung)),
      node.phase == Promoting or node.phase == Leading or (node.phase == FullNode and node.follows != l),
    }
  }
  pure def applyRejoin(x: World, n: NodeId, l: NodeId): World = setNode(unlinkFrom(x, n), n, switchTo(x.nodes.get(n), l))
  // Step 7: the operator aborts a promote: the node becomes again a full-node of the node it followed.
  pure def canAbort(x: World, n: NodeId): bool =
    MUTANT != NoRejoin and x.nodes.get(n).phase == Promoting and not(x.nodes.get(n).hung)
  pure def applyAbort(x: World, n: NodeId): World =
    setNode(unlinkFrom(x, n), n, { ...x.nodes.get(n), phase: FullNode, lead: false, linked: false })

  // ===== stop, boot, faults =====
  // Streams to and from `n` close, pushes to it are lost, and the aggsender's call to it fails.
  pure def cutOff(x: World, n: NodeId): World = {
    val y = unlinkFrom(x, n)
    { ...y, pushes: y.pushes.filter(p => p.dst != n), apushes: y.apushes.filter(p => p.dst != n),
      senders: y.senders.transformValues(a => if (a.conn != n) a
        else { ...a, conn: NONE, waiting: None, nextBuild: if (a.waiting != None) a.nextBuild + 1 else a.nextBuild }) }
  }
  pure def applyStop(x: World, n: NodeId): World = cutOff(setNode(x, n, { ...x.nodes.get(n), phase: Down, hung: false, linked: false }), n)
  // Step 4.6: a node never leads straight from boot. A node whose disk says it leads or promotes boots
  // promoting and redoes 4.2 to 4.5; one on a new disk boots as a full-node. `falseLead`: operator error, it boots
  // believing it leads.
  pure def applyBoot(x: World, n: NodeId, falseLead: bool): World = {
    val node = x.nodes.get(n)
    val want = node.lead or falseLead
    if (MUTANT == BootLeads)
      setNode(x, n, { ...node, phase: if (want) Leading else FullNode, lead: want, follows: if (want) NONE else node.follows,
                      linked: false, hung: false })
    else {
      val lead = want and not(node.fresh)
      setNode(x, n, { ...node, phase: if (lead) Promoting else FullNode, lead: lead, linked: false, hung: false })
    }
  }
  pure def applyLoseDisk(x: World, n: NodeId): World =
    cutOff(setNode(x, n, { phase: Down, lead: false, follows: NONE, linked: false, slots: EMPTY_DISK, attempts: Set(),
                           attAcked: Set(), attSolo: Set(), hung: false, fresh: true }), n)
  // A cut link closes the stream across it.
  pure def unlinkPair(x: World, a: NodeId, b: NodeId): World = {
    val na = x.nodes.get(a)
    val nb = x.nodes.get(b)
    setNode(setNode(x, a, { ...na, linked: na.linked and na.follows != b }), b, { ...nb, linked: nb.linked and nb.follows != a })
  }
  // Fault accounting: unresponsive and unsynced nodes, and cut links, are blamed on at most MAX_FAULTY nodes; a
  // stopped node too, except PLANNED of them.
  pure def faulty(x: World): Set[NodeId] = NODES.filter(n => x.nodes.get(n).hung or x.nodes.get(n).fresh)
  pure def downs(x: World): Set[NodeId] = NODES.filter(n => x.nodes.get(n).phase == Down)
  pure def within(blamed: Set[NodeId], down: Set[NodeId], cut: Set[(NodeId, NodeId)]): bool =
    NODES.powerset().exists(f => and {
      f.size() <= MAX_FAULTY, blamed.subseteq(f), cut.forall(l => f.contains(l._1) or f.contains(l._2)),
      down.exclude(f).size() <= PLANNED,
    })
  pure def canStop(x: World, n: NodeId): bool = x.nodes.get(n).phase != Down and within(faulty(x), downs(x).union(Set(n)), x.cut)
  pure def canFail(x: World, n: NodeId): bool = within(faulty(x).union(Set(n)), downs(x), x.cut)

  // ===== the aggsender =====
  pure def viewOf(st: Status): Status = if (st == Proven or st == Candidate) Pending else st
  // The next certificate it builds: the first one, the next height, or a rebuild after an error or a failed call.
  pure def nextCert(a: Aggsender, net: int): CertId =
    if (not(a.has)) { net: net, height: 0, build: a.nextBuild, prev: -1 }
    else if (a.status == Settled) { net: net, height: a.cert.height + 1, build: a.nextBuild, prev: a.cert.build }
    else { ...a.cert, build: a.nextBuild }
  // The Service sends the aggsender to a ready node: it leads and a full-node follows it (step 4.5).
  pure def ready(x: World, n: NodeId): bool =
    n != NONE and leads(x.nodes.get(n)) and (MUTANT == ReadyWithoutFollower or hasFollower(x, n))
  // A refused submission changes nothing (aggkit aggsender.go:487-492), so only a stored one is a step.
  pure def canSubmitN(x: World, net: int, bounded: bool): bool = {
    val a = x.senders.get(net)
    val c = nextCert(a, net)
    and {
      not(a.halted), a.waiting == None,
      not(a.has) or a.status == Settled or a.status == InError,
      c.height <= MAX_HEIGHT,
      not(bounded) or c.build < MAX_BUILDS,
      ready(x, a.conn),
      canIntake(x, a.conn, c),
    }
  }
  pure def applySubmit(x: World, net: int): World = {
    val a = x.senders.get(net)
    val c = nextCert(a, net)
    val y = applyIntake(x, a.conn, c)
    { ...y, senders: y.senders.set(net, { ...a, waiting: Some(c) }) }
  }
  pure def waitedCert(a: Aggsender): CertId = match a.waiting { | Some(c) => c | None => NO_CERT }
  // Step 3: the answer waits for an ack.
  pure def canAnswer(x: World, net: int): bool = {
    val a = x.senders.get(net)
    val c = waitedCert(a)
    val node = x.nodes.get(a.conn)
    a.waiting != None and ready(x, a.conn) and holds(node, c)
      and (slotOf(node, c.net, c.height).acked or MUTANT == AnswerBeforeAck)
  }
  pure def applyAnswer(x: World, net: int): World = {
    val a = x.senders.get(net)
    val c = waitedCert(a)
    { ...x, senders: x.senders.set(net, { ...a, has: true, cert: c, status: Pending, waiting: None, nextBuild: c.build + 1 }) }
  }
  // The call fails: its node no longer leads or no longer holds the body. A timeout is the same, at any time.
  pure def canFailCall(x: World, net: int): bool = {
    val a = x.senders.get(net)
    a.waiting != None and (not(ready(x, a.conn)) or not(holds(x.nodes.get(a.conn), waitedCert(a))))
  }
  pure def applyFailCall(x: World, net: int): World = {
    val a = x.senders.get(net)
    { ...x, senders: x.senders.set(net, { ...a, waiting: None, nextBuild: a.nextBuild + 1 }) }
  }
  // Reads show only acked certificates, and an InError only once acked (step 3).
  pure def shown(s: Slot): bool = s.acked or MUTANT == UnfilteredReads
  pure def shownStatus(s: Slot): Status =
    if (s.status == InError and not(s.errAcked) and MUTANT != NoMirror) Pending else viewOf(s.status)
  // The highest certificate the node shows; a settled one is always shown. While a replacement waits for its ack,
  // the InError it replaced is shown.
  pure def latest(node: Node, net: int): { has: bool, cert: CertId, status: Status } = {
    val hs = HEIGHTS.filter(h => {
      val s = slotOf(node, net, h)
      s.cur != None and (shown(s) or settledAt(node, net, h) or s.prev != None)
    })
    if (hs == Set()) { has: false, cert: NO_CERT, status: Pending }
    else {
      val s = slotOf(node, net, hs.fold(-1, (a, h) => max(a, h)))
      if (shown(s) or s.status == Settled or s.prev == None) { has: true, cert: certOf(s), status: shownStatus(s) }
      else { has: true, cert: match s.prev { | Some(c) => c | None => NO_CERT }, status: InError }
    }
  }
  pure def verdict(a: Aggsender, l: { has: bool, cert: CertId, status: Status }): Verdict =
    if (not(a.has)) (if (l.has) Insert else Same)                // CASE 1, 2
    else if (not(l.has)) WipeNoCert                                 // CASE 2.1
    else if (l.cert.height < a.cert.height) WipeLower               // CASE 3.1
    else if (l.cert.height == a.cert.height + 1) Insert             // CASE 3.2
    else if (l.cert != a.cert) WipeOther                            // CASE 4
    else Same                                                       // CASE 5
  pure def isWipe(v: Verdict): bool = v == WipeNoCert or v == WipeLower or v == WipeOther
  pure def canRecover(x: World, net: int): bool = {
    val a = x.senders.get(net)
    not(a.halted) and a.waiting == None and ready(x, a.conn)
  }
  pure def recoverAnswer(x: World, net: int): Answer = {
    val a = x.senders.get(net)
    val l = latest(x.nodes.get(a.conn), net)
    { v: verdict(a, l), open: a.has and a.status != Settled,
      replaced: lostReplyAt(a, l) }
  }
  // The lost-answer case, outside this design: CASE 4 at the aggsender's own InError height, where the node shows a replacement
  // this aggsender built (a higher build than its own, below its next one) and whose answer it lost.
  pure def lostReplyAt(a: Aggsender, l: { has: bool, cert: CertId, status: Status }): bool = and {
    verdict(a, l) == WipeOther, a.status == InError, l.cert.height == a.cert.height,
    l.cert.build > a.cert.build, l.cert.build < a.nextBuild,
  }
  pure def applyRecover(x: World, net: int): World = {
    val a = x.senders.get(net)
    val l = latest(x.nodes.get(a.conn), net)
    val v = verdict(a, l)
    val a2 = if (isWipe(v)) { ...a, halted: true, lostReply: lostReplyAt(a, l) }
             else if (v == Same and a.has) { ...a, status: l.status, nextBuild: if (l.status == Settled and a.status != Settled) 0 else a.nextBuild }
             else if (v == Insert) { ...a, has: true, cert: l.cert, status: l.status,
                                     nextBuild: if (l.status == Settled) 0 else max(a.nextBuild, l.cert.build + 1) }
             else a
    { ...x, senders: x.senders.set(net, a2) }
  }
  // The periodic poll of its pending certificate by id (cert_status_checker.go:120-178).
  pure def knows(node: Node, c: CertId): bool = holds(node, c) and shown(slotOf(node, c.net, c.height))
  pure def canPoll(x: World, net: int): bool = {
    val a = x.senders.get(net)
    a.has and not(a.halted) and a.waiting == None and a.status == Pending and ready(x, a.conn)
  }
  pure def pollAnswer(x: World, net: int): Answer = {
    val a = x.senders.get(net)
    { v: if (knows(x.nodes.get(a.conn), a.cert)) Same else NotFound, open: true, replaced: false }
  }
  pure def applyPoll(x: World, net: int): World = {
    val a = x.senders.get(net)
    val node = x.nodes.get(a.conn)
    if (not(knows(node, a.cert))) x
    else {
      val st = shownStatus(slotOf(node, a.cert.net, a.cert.height))
      { ...x, senders: x.senders.set(net, { ...a, status: st, nextBuild: if (st == Settled) 0 else a.nextBuild }) }
    }
  }

  // ===== recoverability: faults stop, then fair rounds =====
  // Faults stop: unresponsive nodes go on, links are back, the provider reports every pending tx, and a push
  // whose sender no longer leads is lost. The nodes of `gone` stop for good; the other stopped nodes boot in `order`.
  pure def healBut(x: World, gone: Set[NodeId], order: List[NodeId]): World = {
    val a = { ...x, cut: Set(), l1: { ...x.l1, hidden: Set() },
              nodes: x.nodes.transformValues(q => { ...q, hung: false }),
              pushes: x.pushes.filter(p => leads(x.nodes.get(p.src))),
              apushes: x.apushes.filter(p => leads(x.nodes.get(p.src))) }
    val b = gone.fold(a, (acc, n) => if (acc.nodes.get(n).phase == Down) acc else applyStop(acc, n))
    order.foldl(b, (acc, n) => if (not(gone.contains(n)) and acc.nodes.get(n).phase == Down) applyBoot(acc, n, false) else acc)
  }
  pure val RUNBOOK: List[NodeId] = List("n3", "n2", "n1")
  pure val ORDERS: Set[List[NodeId]] = Set(RUNBOOK, List("n1", "n2", "n3"))
  // The boot orders that can differ: one order when fewer than two nodes of `some` are down.
  pure def ordersOf(x: World, some: Set[NodeId]): Set[List[NodeId]] =
    if (some.filter(n => x.nodes.get(n).phase == Down).size() >= 2) ORDERS else Set(RUNBOOK)
  // A promote in progress goes on (4.2 to 4.5).
  pure def promoteAll(x: World): World = NODES.fold(x, (acc, b) => {
    val y = NODES.fold(acc, (a, c) => if (canClaim(a, b, c)) applyClaim(a, b, c) else a)
    if (canLead(y, b)) applyLead(y, b) else y
  })
  pure def findAll(x: World): World = NODES.fold(x, (acc, n) => NODES.fold(acc, (a, p) =>
    if (canStepDown(a, n, p)) applyStepDown(a, n, p) else if (canFind(a, n, p)) applyFind(a, n, p) else a))
  pure def dialAll(x: World): World = NODES.fold(x, (acc, n) => if (canDial(acc, n)) applyDial(acc, n) else acc)
  pure def deliverAll(x: World): World = {
    val y = 1.to(x.pushes.size()).fold(x, (acc, _) => acc.pushes.fold(acc, (a, p) => if (canDeliver(a, p)) applyDeliver(a, p) else a))
    1.to(y.apushes.size()).fold(y, (acc, _) => acc.apushes.fold(acc, (a, p) => if (canDeliverA(a, p)) applyDeliverA(a, p) else a))
  }
  pure def leadAll(x: World): World = NODES.fold(x, (acc, n) => NETWORKS.fold(acc, (a, net) => {
    val b = if (canRetry(a, n, net)) applyRetry(a, n, net) else a
    val c = if (canProve(b, n, net)) applyProve(b, n, net) else b
    val d = if (canAttempt(c, n, net)) applyAttempt(c, n, net) else c
    if (canSend(d, n, net)) applySend(d, n, net) else d
  }))
  pure def mineAll(x: World): World =
    1.to(x.l1.mempool.size()).fold(x, (acc, _) => acc.l1.mempool.fold(acc, (a, t) => if (canMine(a, t)) applyMine(a, t) else a))
  pure def adoptAll(x: World): World = NODES.fold(x, (acc, n) => NETWORKS.fold(acc, (a, net) =>
    HEIGHTS.fold(a, (b, _) => if (canAdopt(b, n, net)) applyAdopt(b, n, net) else b)))
  pure def connectTo(x: World, net: int): World = {
    val a = x.senders.get(net)
    if (a.waiting != None or ready(x, a.conn)) x
    else NODES.fold(x, (acc, n) => if (ready(acc, n) and not(ready(acc, acc.senders.get(net).conn)))
                                      { ...acc, senders: acc.senders.set(net, { ...acc.senders.get(net), conn: n }) } else acc)
  }
  // One tick of each aggsender: the answer it waits for, else the start check (halt on a wipe), the poll, and
  // the next certificate.
  pure def senderAll(x: World): World = NETWORKS.fold(x, (acc, net) => {
    if (acc.senders.get(net).waiting != None)
      (if (canAnswer(acc, net)) applyAnswer(acc, net) else if (canFailCall(acc, net)) applyFailCall(acc, net) else acc)
    else {
      val r = connectTo(acc, net)
      val a = if (canRecover(r, net)) applyRecover(r, net) else r
      val b = if (canPoll(a, net)) applyPoll(a, net) else a
      if (canSubmitN(b, net, false)) applySubmit(b, net) else b
    }
  })
  pure def calmRound(x: World): World =
    senderAll(adoptAll(mineAll(leadAll(deliverAll(dialAll(findAll(promoteAll(x))))))))
  // The end state: every height settled on L1, each aggsender settled on L1's last certificate.
  pure def l1Full(x: World): bool = NETWORKS.forall(net => l1Height(x.l1, net) == MAX_HEIGHT + 1)
  pure def senderDone(x: World): bool = NETWORKS.forall(net => {
    val a = x.senders.get(net)
    a.has and not(a.halted) and a.status == Settled and a.cert.height == MAX_HEIGHT and l1Holds(x.l1, a.cert)
  })
  // One node leads, and every other node that is up is a full-node of it: no orphan, no stuck promote.
  pure def done(x: World): bool = and {
    l1Full(x), senderDone(x), NODES.filter(n => leads(x.nodes.get(n))).size() == 1,
    NODES.forall(n => x.nodes.get(n).phase == Down or leads(x.nodes.get(n))
                      or (x.nodes.get(n).phase == FullNode and x.nodes.get(n).follows == leaderOf(x))),
  }
  pure val ROUNDS: int = 5 * (MAX_HEIGHT + 1) + 6
  pure def rounds(x: World): World = 1.to(ROUNDS).fold(calmRound(x), (acc, _) => if (done(acc)) acc else calmRound(acc))
  pure def promoteNow(x: World, m: NodeId): World = if (canPromote(x, m)) applyPromote(x, m) else x
  // The node that leads, when exactly one does.
  pure def leaderOf(x: World): NodeId = {
    val ls = NODES.filter(n => leads(x.nodes.get(n)))
    if (ls.size() == 1) ls.fold(NONE, (a, n) => n) else NONE
  }
  // Every other node rejoins `l`, the node the operator promoted last, if it is up (never a node that merely leads).
  pure def rejoinAll(x: World, l: NodeId): World =
    NODES.fold(x, (a, n) => if (canRejoin(a, n, l)) applyRejoin(a, n, l) else a)
  pure def abortAllBut(x: World, m: NodeId): World =
    NODES.fold(x, (a, n) => if (n != m and canAbort(a, n)) applyAbort(a, n) else a)
  // The runbook when the rounds do not get there alone: every other node rejoins the node promoted last. If that is
  // not enough (it is gone), the operator aborts every promote but `m`'s, promotes `m` if it is not promoting, and
  // the others rejoin it.
  // The lost-answer case is outside this design: the operator wipes the aggsender's database, as today; it then starts empty.
  pure def wipeLostReply(x: World): World = { ...x, senders: x.senders.transformValues(a =>
    if (a.halted and a.lostReply) { ...a, has: false, cert: NO_CERT, status: Pending, nextBuild: 0, waiting: None, halted: false, lostReply: false }
    else a) }
  // Rounds under the operator: a lost-answer halt is wiped and the rounds go on.
  pure def opRounds(x: World): World = rounds(wipeLostReply(rounds(x)))
  pure def rejoinLast(y: World, last: NodeId): World = opRounds(rejoinAll(wipeLostReply(y), last))
  pure def promoteOther(z: World, m: NodeId): World = opRounds(rejoinAll(opRounds(promoteNow(abortAllBut(z, m), m)), m))
  // The nodes the operator may pick as `m`: the node promoted last if it is up on its own disk, else any node that
  // is up, not on a new disk, and followed it.
  pure def pickable(z: World, n: NodeId): bool =
    (z.nodes.get(n).phase == FullNode or z.nodes.get(n).phase == Promoting) and not(z.nodes.get(n).fresh)
  pure def picks(z: World, last: NodeId): Set[NodeId] =
    if (pickable(z, last)) Set(last) else NODES.filter(n => pickable(z, n) and z.nodes.get(n).follows == last)
  // The runbook works: rejoin the node promoted last is enough, or every pick of `m` gets there.
  pure def runbookWorks(y: World, last: NodeId): bool = {
    val z = rejoinLast(y, last)
    done(z) or (picks(z, last) != Set() and picks(z, last).forall(m => done(promoteOther(z, m))))
  }
  // `d` stays down for good. If the others do not get there alone, the operator follows the runbook.
  pure def worksWithout(x: World, d: NodeId, order: List[NodeId], last: NodeId): bool = {
    val y = rounds(healBut(x, Set(d), order))
    done(y) or runbookWorks(y, last)
  }
  // Planned handover (step 6): stop the leader `a`, promote `m`, then `a` boots again.
  pure def handover(x: World, a: NodeId, m: NodeId): World = {
    val y = rounds(promoteNow(applyStop(x, a), m))
    rounds(applyBoot(y, a, false))
  }

  // ===== state machine =====
  pure val INIT: World = {
    nodes: NODES.mapBy(n => {
      phase: if (n == FIRST_LEADER) Leading else FullNode,
      lead: n == FIRST_LEADER,
      follows: if (n == FIRST_LEADER) NONE else FIRST_LEADER,
      linked: n != FIRST_LEADER,
      slots: EMPTY_DISK,
      attempts: Set(),
      attAcked: Set(),
      attSolo: Set(),
      hung: false,
      fresh: false,
    }),
    l1: { settled: NETWORKS.mapBy(_ => List()), mempool: Set(), hidden: Set(), mined: 0 },
    senders: NETWORKS.mapBy(_ => { has: false, cert: NO_CERT, status: Pending, nextBuild: 0, conn: FIRST_LEADER, waiting: None, halted: false, lostReply: false }),
    pushes: Set(),
    apushes: Set(),
    cut: Set(),
  }

  action init: bool = all {
    w' = INIT,
    ghost' = { answers: Set(), badAccepts: Set(), last: FIRST_LEADER, oldActs: Set(),
               stops: 0, promotes: 0, lost: 0, hangs: 0, cuts: 0, latePushes: 0, hides: 0, drops: 0, errs: 0,
               falseLeads: 0, timeouts: 0 },
  }

  // A pending tx for another body at the height of `c` can still land.
  pure def rivalAlive(x: World, c: CertId): bool =
    x.l1.mempool.exists(t => t.cert.net == c.net and t.cert.height == c.height and t.cert != c and canLand(x.l1, t))
  // The node outputs (an OK answer, an InError shown, a tx) although another node started leading after it.
  def outputBy(n: NodeId): Set[NodeId] = if (n == ghost.last) ghost.oldActs else ghost.oldActs.union(Set(n))
  def noteAnswer(r: Answer): Set[Answer] = if (r.v == Same) ghost.answers else ghost.answers.union(Set(r))

  action submit(net: int): bool = all { canSubmitN(w, net, true), w' = applySubmit(w, net), ghost' = ghost }
  action answer(net: int): bool = all {
    canAnswer(w, net),
    w' = applyAnswer(w, net),
    ghost' = { ...ghost, oldActs: outputBy(w.senders.get(net).conn),
               badAccepts: if (rivalAlive(w, waitedCert(w.senders.get(net)))) ghost.badAccepts.union(Set(waitedCert(w.senders.get(net))))
                           else ghost.badAccepts },
  }
  action failCall(net: int): bool = all { canFailCall(w, net), w' = applyFailCall(w, net), ghost' = ghost }
  action timeout(net: int): bool = all {
    ghost.timeouts < TIMEOUTS, w.senders.get(net).waiting != None,
    w' = applyFailCall(w, net),
    ghost' = { ...ghost, timeouts: ghost.timeouts + 1 },
  }
  action connect(net: int, n: NodeId): bool = all {
    w.senders.get(net).waiting == None, ready(w, n), w.senders.get(net).conn != n,
    w' = { ...w, senders: w.senders.set(net, { ...w.senders.get(net), conn: n }) },
    ghost' = ghost,
  }
  // A poll or a start check is a step when it changes the aggsender or gives an answer not seen before.
  action poll(net: int): bool = all {
    canPoll(w, net),
    applyPoll(w, net) != w or not(ghost.answers.contains(pollAnswer(w, net))),
    pollAnswer(w, net).v != Same or applyPoll(w, net) != w,
    w' = applyPoll(w, net),
    ghost' = { ...ghost, answers: noteAnswer(pollAnswer(w, net)),
               oldActs: if (applyPoll(w, net).senders.get(net).status == InError) outputBy(w.senders.get(net).conn) else ghost.oldActs },
  }
  action recover(net: int): bool = all {
    canRecover(w, net),
    applyRecover(w, net) != w or not(ghost.answers.contains(recoverAnswer(w, net))),
    recoverAnswer(w, net).v != Same or applyRecover(w, net) != w,
    w' = applyRecover(w, net),
    ghost' = { ...ghost, answers: noteAnswer(recoverAnswer(w, net)),
               oldActs: if (applyRecover(w, net).senders.get(net).status == InError and w.senders.get(net).status != InError)
                          outputBy(w.senders.get(net).conn) else ghost.oldActs },
  }
  action prove(n: NodeId, net: int): bool = all { canProve(w, n, net), w' = applyProve(w, n, net), ghost' = ghost }
  action send(n: NodeId, net: int): bool = all {
    canSend(w, n, net),
    w' = applySend(w, n, net),
    ghost' = { ...ghost, oldActs: outputBy(n) },
  }
  action attempt(n: NodeId, net: int): bool = all { canAttempt(w, n, net), w' = applyAttempt(w, n, net), ghost' = ghost }
  action retry(n: NodeId, net: int): bool = all { canRetry(w, n, net), w' = applyRetry(w, n, net), ghost' = ghost }
  action ownError(n: NodeId, net: int): bool = all {
    ghost.errs < OWN_ERRORS, canOwnError(w, n, net),
    w' = toError(w, n, net),
    ghost' = { ...ghost, errs: ghost.errs + 1 },
  }
  // A push whose sender no longer leads is a late push, and has a budget.
  action deliver(p: Push): bool = all {
    canDeliver(w, p),
    leads(w.nodes.get(p.src)) or ghost.latePushes < LATE_PUSH,
    w' = applyDeliver(w, p),
    ghost' = if (leads(w.nodes.get(p.src))) ghost else { ...ghost, latePushes: ghost.latePushes + 1 },
  }
  action deliverAttempt(p: APush): bool = all {
    canDeliverA(w, p),
    leads(w.nodes.get(p.src)) or ghost.latePushes < LATE_PUSH,
    w' = applyDeliverA(w, p),
    ghost' = if (leads(w.nodes.get(p.src))) ghost else { ...ghost, latePushes: ghost.latePushes + 1 },
  }
  action dial(n: NodeId): bool = all { canDial(w, n), w' = applyDial(w, n), ghost' = ghost }
  action findLeader(n: NodeId, p: NodeId): bool = all { canFind(w, n, p), w' = applyFind(w, n, p), ghost' = ghost }
  action stepDown(n: NodeId, p: NodeId): bool = all { canStepDown(w, n, p), w' = applyStepDown(w, n, p), ghost' = ghost }
  action promote(b: NodeId): bool = all {
    ghost.promotes < PROMOTES, canPromote(w, b),
    w' = applyPromote(w, b),
    ghost' = { ...ghost, promotes: ghost.promotes + 1 },
  }
  // `rejoin` is an operator command: it shares the promote budget.
  action rejoin(n: NodeId): bool = all {
    ghost.promotes < PROMOTES, canRejoin(w, n, ghost.last),
    w' = applyRejoin(w, n, ghost.last),
    ghost' = { ...ghost, promotes: ghost.promotes + 1 },
  }
  action abort(n: NodeId): bool = all {
    ghost.promotes < PROMOTES, canAbort(w, n),
    w' = applyAbort(w, n),
    ghost' = { ...ghost, promotes: ghost.promotes + 1 },
  }
  action claim(b: NodeId, c: NodeId): bool = all { canClaim(w, b, c), w' = applyClaim(w, b, c), ghost' = ghost }
  action lead(b: NodeId): bool = all {
    canLead(w, b),
    w' = applyLead(w, b),
    ghost' = { ...ghost, last: b },
  }
  action mine(t: Tx): bool = all { canMine(w, t), w' = applyMine(w, t), ghost' = ghost }
  action adopt(n: NodeId, net: int): bool = all { canAdopt(w, n, net), w' = applyAdopt(w, n, net), ghost' = ghost }
  action stop(n: NodeId): bool = all {
    ghost.stops < STOPS, canStop(w, n),
    w' = applyStop(w, n),
    ghost' = { ...ghost, stops: ghost.stops + 1 },
  }
  action boot(n: NodeId): bool = all { w.nodes.get(n).phase == Down, w' = applyBoot(w, n, false), ghost' = ghost }
  action falseLead(n: NodeId): bool = all {
    ghost.falseLeads < FALSE_LEADS, w.nodes.get(n).phase == Down, not(w.nodes.get(n).lead),
    w' = applyBoot(w, n, true),
    ghost' = { ...ghost, falseLeads: ghost.falseLeads + 1 },
  }
  action loseDisk(n: NodeId): bool = all {
    ghost.lost < DISK_LOSSES, canFail(w, n),
    w' = applyLoseDisk(w, n),
    ghost' = { ...ghost, lost: ghost.lost + 1 },
  }
  action hang(n: NodeId): bool = all {
    ghost.hangs < UNRESPONSIVE, up(w.nodes.get(n)), canFail(w, n),
    w' = setNode(w, n, { ...w.nodes.get(n), hung: true }),
    ghost' = { ...ghost, hangs: ghost.hangs + 1 },
  }
  action wake(n: NodeId): bool = all { w.nodes.get(n).hung, w' = setNode(w, n, { ...w.nodes.get(n), hung: false }), ghost' = ghost }
  action cutLink(l: (NodeId, NodeId)): bool = all {
    ghost.cuts < PARTITION, not(w.cut.contains(l)), within(faulty(w), downs(w), w.cut.union(Set(l))),
    w' = unlinkPair({ ...w, cut: w.cut.union(Set(l)) }, l._1, l._2),
    ghost' = { ...ghost, cuts: ghost.cuts + 1 },
  }
  action mendLink(l: (NodeId, NodeId)): bool = all { w.cut.contains(l), w' = { ...w, cut: w.cut.exclude(Set(l)) }, ghost' = ghost }
  action hide(t: Tx): bool = all {
    ghost.hides < HIDDEN_PENDING, w.l1.mempool.contains(t), not(w.l1.hidden.contains(t)),
    w' = { ...w, l1: { ...w.l1, hidden: w.l1.hidden.union(Set(t)) } },
    ghost' = { ...ghost, hides: ghost.hides + 1 },
  }
  action dropTx(t: Tx): bool = all {
    ghost.drops < TX_DROPS, w.l1.mempool.contains(t),
    w' = { ...w, l1: { ...w.l1, mempool: w.l1.mempool.exclude(Set(t)), hidden: w.l1.hidden.exclude(Set(t)) } },
    ghost' = { ...ghost, drops: ghost.drops + 1 },
  }

  action step: bool = {
    nondet n = NODES.oneOf()
    nondet p = NODES.oneOf()
    nondet net = NETWORKS.oneOf()
    nondet l = LINKS.oneOf()
    // Drawn from the mempool and the pushes when they have some: the actions require membership.
    nondet t = (if (w.l1.mempool.size() > 0) w.l1.mempool else Set({ nonce: -1, cert: NO_CERT, sender: n })).oneOf()
    nondet m = (if (w.pushes.size() > 0) w.pushes else Set({ src: n, dst: n, cert: NO_CERT, variant: -1, status: Pending })).oneOf()
    nondet ma = (if (w.apushes.size() > 0) w.apushes else Set({ src: n, dst: n, att: { nonce: -1, cert: NO_CERT } })).oneOf()
    any {
      submit(net), answer(net), failCall(net), timeout(net), connect(net, n), poll(net), recover(net),
      prove(n, net), attempt(n, net), send(n, net), retry(n, net), ownError(n, net),
      deliver(m), deliverAttempt(ma), dial(n), findLeader(n, p), stepDown(n, p),
      promote(n), rejoin(n), abort(n), claim(n, p), lead(n),
      mine(t), adopt(n, net),
      stop(n), boot(n), falseLead(n), loseDisk(n), hang(n), wake(n), cutLink(l), mendLink(l), hide(t), dropTx(t),
    }
  }

  // ===== state properties =====
  pure def copies(x: World, c: CertId): int = NODES.filter(n => holds(x.nodes.get(n), c)).size()
  // Two disks, or one while a node that lost its disk is unsynced.
  val MIN_COPIES: int = if (NODES.exists(n => w.nodes.get(n).fresh)) 1 else 2
  // An accepted certificate the aggsender counts on: OK answered and not settled.
  def counted(net: int): bool = {
    val a = w.senders.get(net)
    a.has and a.status == Pending
  }

  // A node's settled certificate at a height is L1's.
  val settledMatchesL1: bool = NODES.forall(n => NETWORKS.forall(net => HEIGHTS.forall(h =>
    settledAt(w.nodes.get(n), net, h) implies
      (h < l1Height(w.l1, net) and slotOf(w.nodes.get(n), net, h).cur == Some(w.l1.settled.get(net)[h])))))
  // A node's settled heights are 0..k.
  val settledIsPrefix: bool = NODES.forall(n => NETWORKS.forall(net => HEIGHTS.forall(h =>
    settledAt(w.nodes.get(n), net, h) implies (h == 0 or settledAt(w.nodes.get(n), net, h - 1)))))
  // Each tx that can still land, and each height L1 settled, has its body on two disks: L1 never settles a body
  // no node holds.
  val bodyOfLiveTxHeld: bool = and {
    w.l1.mempool.forall(t => canLand(w.l1, t) implies copies(w, t.cert) >= MIN_COPIES),
    NETWORKS.forall(net => w.l1.settled.get(net).indices().forall(i => copies(w, w.l1.settled.get(net)[i]) >= MIN_COPIES)),
  }
  // No two txs in flight carry different certificates at one nonce.
  val nonceUsedOnce: bool = w.l1.mempool.forall(a => w.l1.mempool.forall(b => a.nonce == b.nonce implies a.cert == b.cert))
  // Every tx that can still land has its attempt on two disks (the attempt copy, steps 3 and 4.2).
  val liveTxAttemptOnTwoDisks: bool = w.l1.mempool.forall(t => canLand(w.l1, t) implies
    NODES.filter(n => w.nodes.get(n).attempts.contains({ nonce: t.nonce, cert: t.cert })).size() >= MIN_COPIES)
  // No pending tx sits above a nonce nothing will fill: each lower unmined nonce has a tx, or a node that leads
  // or promotes will send its job for it again or picks it next. Checked only while some node leads or promotes.
  val noNonceHole: bool = {
    val fillers = NODES.filter(n => w.nodes.get(n).phase == Leading or w.nodes.get(n).phase == Promoting)
    fillers == Set() or w.l1.mempool.forall(t => w.l1.mined.to(t.nonce - 1).forall(k => or {
      w.l1.mempool.exists(u => u.nonce == k),
      fillers.exists(n => nextNonce(w.l1, w.nodes.get(n)) == k or w.nodes.get(n).attempts.exists(j => j.nonce == k)),
    }))
  }
  // L1 never settles, at the aggsender's height, a certificate other than the aggsender's.
  val aggsenderMatchesL1: bool = NETWORKS.forall(net => {
    val a = w.senders.get(net)
    if (not(a.has)) true
    else (l1Height(w.l1, net) > a.cert.height and a.status != InError) implies w.l1.settled.get(net)[a.cert.height] == a.cert
  })
  // Every unsettled body a node holds extends the body it holds one height below, or L1's.
  val heldBodiesChecked: bool = NODES.forall(n => NETWORKS.forall(net => HEIGHTS.forall(h => {
    val s = slotOf(w.nodes.get(n), net, h)
    (s.cur != None and s.status != Settled) implies checked(w.l1, w.nodes.get(n), certOf(s))
  })))
  // An accepted certificate the aggsender counts on is on two disks.
  val acceptedOnTwoDisks: bool = NETWORKS.forall(net => counted(net) implies copies(w, w.senders.get(net).cert) >= MIN_COPIES)
  // Every ready node (it leads and has a follower) holds every accepted certificate the aggsender counts on, or
  // L1 settled past it.
  val leaderHoldsAccepted: bool = NETWORKS.forall(net => {
    val a = w.senders.get(net)
    NODES.forall(n => (counted(net) and ready(w, n)) implies (holds(w.nodes.get(n), a.cert) or l1Height(w.l1, net) > a.cert.height))
  })
  // A certificate the aggsender holds InError is on two disks, as the body shown in error or as the body that
  // replaces it, until L1 settles its height.
  pure def errHeldAt(node: Node, c: CertId): bool = {
    val s = slotOf(node, c.net, c.height)
    or { s.cur == Some(c), s.prev == Some(c), s.cur != None and certOf(s).build > c.build }
  }
  val errorOnTwoDisks: bool = NETWORKS.forall(net => {
    val a = w.senders.get(net)
    (a.has and a.status == InError and l1Height(w.l1, net) <= a.cert.height) implies
      NODES.filter(n => errHeldAt(w.nodes.get(n), a.cert)).size() >= MIN_COPIES
  })

  // ===== history properties =====
  // No certificate was answered OK at a height while a tx for another body there could still land.
  val noReplacementWhileTxAlive: bool = ghost.badAccepts == Set()
  // At most one node outputs: no node answered OK, showed an InError or sent a tx after another started leading.
  val oneOutputter: bool = ghost.oldActs == Set()
  // The aggsender's start check never returned a wipe row.
  val noWipeVerdict: bool = ghost.answers.forall(r => not(isWipe(r.v)) or r.replaced)
  // The aggsender was never told "not found" for its pending certificate.
  val neverNotFound: bool = ghost.answers.forall(r => r.v != NotFound)

  // ===== progress, as state properties =====
  // P1. Faults stop and stopped nodes boot; the rounds reach the end state, or the runbook gets there.
  val alwaysRecoverable: bool = ordersOf(w, NODES).forall(o => {
    val y = rounds(healBut(w, Set(), o))
    done(y) or runbookWorks(y, ghost.last)
  })
  // P2. One node stays down for good. The two others reach the end state, alone or by the runbook. Asked only when
  // no other node is faulty.
  val liveWithOneDown: bool =
    NODES.filter(d => within(faulty(w).union(Set(d)), downs(w), Set())).forall(d =>
      ordersOf(w, NODES.exclude(Set(d))).forall(o => worksWithout(w, d, o, ghost.last)))
  // P3. Planned handover, from the healed state: stop the leader, promote any other node, the old leader boots
  // again. Asked once the healed rounds end.
  val handoverWorks: bool = {
    val y = rounds(healBut(w, Set(), RUNBOOK))
    done(y) implies NODES.filter(a => leads(y.nodes.get(a))).forall(a =>
      NODES.exclude(Set(a)).forall(m => done(handover(y, a, m))))
  }

  // ===== witnesses: each should be reachable =====
  val wPromoted: bool = ghost.last != FIRST_LEADER
  val wTwoLeading: bool = NODES.filter(n => w.nodes.get(n).phase == Leading).size() > 1
  val wNewLeaderSettled: bool = ghost.last != FIRST_LEADER and NETWORKS.exists(net => l1Height(w.l1, net) == MAX_HEIGHT + 1)
}

// The smallest runnable instance, with no fault. The fault setups are generated in setups.qnt (gen.py).
module calm {
  import haTypes.*
  import ha(NETWORKS = Set(0), MAX_HEIGHT = 1, MAX_BUILDS = 3, MUTANT = NoMutant,
            STOPS = 0, PROMOTES = 0, MAX_FAULTY = 1, PLANNED = 0, DISK_LOSSES = 0, UNRESPONSIVE = 0, PARTITION = 0,
            LATE_PUSH = 0, HIDDEN_PENDING = 0, TX_DROPS = 0, OWN_ERRORS = 0, FALSE_LEADS = 0, TIMEOUTS = 0).*
}
