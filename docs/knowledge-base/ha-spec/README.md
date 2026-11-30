# HA model: one leader, two full-nodes

`ha.qnt` is a Quint model of agglayer-node high availability. One node leads; two full-nodes keep a checked copy of every certificate. An operator `promote` moves the lead. The model checks that no single failure loses a certificate the agglayer answered OK to, and that the aggsender never has to wipe its database.

The design is described in [High availability (draft)](../src/high-availability.md), section 6.

> [!NOTE]
> In the design, the number of full-nodes and the number of acks the leader waits for are settings. The model checks the default only: three nodes (one leader, two full-nodes) and one ack.

Comments in `ha.qnt` refer to the design steps:

1. One leader, two full-nodes. Each full-node follows one node.
2. Copy: the full-node opens a stream and sends its heights. The leader pushes what is missing, then each new certificate, status or settlement attempt. The full-node checks, stores and acks. At one height, the higher variant wins; at an equal variant, the followed node's body wins. A full-node takes pushes only from the node it follows.
3. Output rule: nothing leaves the leader before one full-node acked it: OK answers, reads, `InError` and settlement txs. Readiness needs a follower. A replaced `InError` stays shown until its replacement is acked. The leader stores each settlement attempt (nonce, certificate), pushes it, and sends the tx to L1 only after an ack. Fees and fee bumps are not modelled.
4. Promote B: 4.0 B is synced. 4.1 B writes the lead role and stops following A. 4.2 C, which follows A or B, follows B, and B takes C's newer bodies and every settlement attempt C holds that B lacks. 4.3 B restores its settlement jobs from its own store: each unfinished attempt resumes, and its tx is sent again at the same nonce if it is not on L1; a new tx takes a nonce above every nonce B holds and above L1's pending count. 4.4 No replacement for a certificate whose attempt can still land (held, not finished), and none at a height L1 already settled. 4.5 B leads. 4.6 A node with the lead role on disk boots promoting, never leading.
5. Step down, demote and find: a leading or promoting node that sees a full-node follow another leader follows it too. When a node starts to follow another node, it marks its unsettled bodies that no full-node acked lowest, and drops every settlement attempt that no full-node acked (that tx was never sent). A node with no target follows what a peer follows.
6. Planned handover: stop A, promote B, A boots and steps down.
7. Operator commands `rejoin` (follow the last promoted node) and `abort` (undo a promote), and the runbook.

Out of scope: the proof system, aggkit itself (only its start check and poll are modelled), Byzantine nodes, gas and fees (so fee bumps too).

## Files

| File | Content |
|---|---|
| `ha.qnt` | Types (`haTypes`), the model (`ha`), its properties, and `calm` (no faults). |
| `ha_test.qnt` | Scenario runs: one per failure story. |
| `gen.py` | Writes `setups.qnt` (one module per fault setup) and `mutants.qnt` (`<setup>_<Mutant>`). Both are generated and ignored by git. |
| `tools/check.sh` | Lists every property the simulator breaks in a module, with seeds. |
| `tools/matrix.sh` | Runs `check.sh` over many modules in parallel; `tools/summary.py` summarises. |
| `tools/mutants.py` | Compares mutant runs with their baseline: which property each mutant breaks. |
| `tools/trace.sh` | Prints the trace for one seed, one changed field per line. |

## Run

```sh
quint typecheck ha.qnt
quint test ha_test.qnt --main=haTest --match='^s[0-9]'     # the scenario runs (~20 s)
quint test ha_test.qnt --main=haTestTwoNets --match='^s[0-9]'     # the hidden-tx replay on two networks
for m in haTestPromoteUnsynced haTestReplaceUnguarded haTestNoAttemptTake haTestSendBeforeAck; do quint test ha_test.qnt --main=$m --match='^m[0-9]'; done   # mutant witnesses random runs miss
python3 gen.py
PROPS=state tools/check.sh ops 3000 60                      # one setup (~1 min)
NS=3000 NP=300 JOBS=13 tools/matrix.sh all $(rg -o '^module (\S+)' -r '$1' setups.qnt)   # ~3 min
FILE=mutants.qnt NS=3000 NP=300 tools/matrix.sh mut $(rg -o '^module (\S+)' -r '$1' mutants.qnt)
python3 tools/mutants.py out/matrix_all.txt -- out/matrix_mut.txt
FILE=setups.qnt tools/trace.sh ops <seed> <property> 3000 60
```

Pass the same sample and step counts to `trace.sh` as the run that gave the seed.

## Properties

Requirements (ids from the design page): G1 releases without downtime; G2 an answered certificate is never lost; G3 a full-node can be down for any length of time; G4 minimalistic.

| Property | Meaning | Req |
|---|---|---|
| `acceptedOnTwoDisks` | A certificate the aggsender counts on is on two disks (one while a node is on a new disk). | G2 |
| `errorOnTwoDisks` | A certificate the aggsender holds `InError`, or its replacement, is on two disks until L1 settles its height. | G2 |
| `leaderHoldsAccepted` | Every ready node holds every certificate the aggsender counts on, or L1 settled past it. | G2 |
| `noWipeVerdict` | The aggsender's start check never returns a wipe row, except the lost-answer case: CASE 4 on its own replacement whose answer it lost (outside the design). | G1, G2 |
| `neverNotFound` | A poll for the pending certificate never returns "not found". | G2 |
| `bodyOfLiveTxHeld` | Every tx that can still land settles a body that a live node holds. | G2 |
| `oneOutputter` | Once a node leads, no other node answers, shows `InError` or sends a tx. | step 3 |
| `settledMatchesL1`, `settledIsPrefix` | What a node calls settled is a prefix of L1. | correctness |
| `aggsenderMatchesL1` | The aggsender's settled view agrees with L1. | correctness |
| `noReplacementWhileTxAlive` | No replacement is accepted at a height while a tx for another body there can land. | step 4.4 |
| `nonceUsedOnce`, `noNonceHole` | Each nonce settles one tx; no nonce stays stuck. | step 4.3 |
| `liveTxAttemptOnTwoDisks` | Every tx that can still land has its settlement attempt on two disks (one while a node is on a new disk). | G2 |
| `heldBodiesChecked` | Every stored unsettled body extends its parent. | step 2 |
| `alwaysRecoverable` | Once faults stop, the rounds reach the end state, or the runbook does with every allowed pick. | G1 |
| `liveWithOneDown` | With one node down for good, the other two reach the end state, alone or by the runbook. | G3 |
| `handoverWorks` | From the end state: stop the leader, promote any other node, the old leader boots. The end state comes back. | G1 |

The end state: L1 settled every height, each aggsender settled on L1's last certificate, one node leads, and every other node that is up is its full-node. The runbook (`runbookWorks`): every node rejoins the last promoted node; if that is not enough, abort other promotes and promote the last promoted node if it is up on its disk, else every node that followed it must work as the pick; an aggsender halted on the lost-answer case is wiped, as today.

## Faults and mutants

Fault budgets are constants: `STOPS`, `PROMOTES`, `MAX_FAULTY`, `PLANNED`, `DISK_LOSSES`, `UNRESPONSIVE`, `PARTITION`, `LATE_PUSH`, `HIDDEN_PENDING`, `TX_DROPS`, `OWN_ERRORS`, `FALSE_LEADS`, `TIMEOUTS`. `gen.py` lists the setups.

`MUTANT` removes one rule: `AnswerBeforeAck`, `UnfilteredReads`, `NoMirror`, `NoFollowerCheck`, `PushFromAny`, `NoVariantOrder`, `NoPeerTake`, `UnsyncedSource`, `NoAttemptTake`, `SendBeforeAck`, `ReadyWithoutFollower`, `FindClaimant`, `PromoteUnsynced`, `PushTieKeepsOld`, `SwitchKeepsRank`, `NoPrevShown`, `ReplaceUnguarded` (a replacement is allowed while an attempt can still land), `BootLeads`, `ClaimAny`, `NoRejoin`. Each should break a property that holds without it. `ha_test.qnt` has witness modules for `PromoteUnsynced`, `ReplaceUnguarded`, `NoAttemptTake` and `SendBeforeAck`, for cases random runs rarely reach. The mutant matrix has not been rerun since the attempt copy was added.
