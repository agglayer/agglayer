# High availability: one leader, N full-nodes (draft)

## 1. The problem today

The agglayer node is a singleton: one process, one disk, one copy of every certificate. Most of today's difficulties come from that.

- **Every restart is downtime.** A crash, a release or a cluster move stops the service until the pod is back.
- **The disk is the only copy.** If it is lost, certificates the agglayer already answered are gone.
- **The backup does not close the gap.** The bucket backup lags behind L1. A node restored from it disagrees with L1 and with the aggsenders.
- **Nothing can take over.** No second node can serve while the first one is down or being repaired.

### What a lost certificate does to an aggsender

When the aggsender starts, it compares its own latest certificate with the agglayer's latest certificate (aggkit `initial_state.go`). Some cases end in a **wipe**: the aggsender stops and needs a manual database wipe.

| Case | Aggsender's copy vs the agglayer's copy | Result |
|---|---|---|
| 1, 2 | The aggsender has none | Fine: same, or insert the agglayer's |
| 2.1 | The aggsender has one, the agglayer has none | **Wipe** |
| 3.1 | The agglayer's height is lower | **Wipe** |
| 3.2 | The agglayer's height is the aggsender's + 1 | Fine: insert |
| 4 | Same height, different certificate | **Wipe** |
| 5 | Same certificate | Fine |

In short: the aggsender assumes the agglayer is never behind what it was told. HA must keep that promise across any single failure.

## 2. The idea in one minute

- Run three agglayer nodes. One **leader** serves the aggsenders and sends settlement txs. Two **full-nodes** keep a checked copy of everything the leader stores.
- **The output rule:** nothing leaves the leader before at least one full-node holds it. "Nothing" means an OK answer, a visible certificate, an `InError` status, or a settlement tx. So anything the outside world can act on is on two disks.
- **Promote:** one operator command turns a full-node into the leader. It handles a crash, a lost disk, an unreachable leader and a planned release in the same way.
- **The fence:** each full-node follows exactly one node, and acks only that node. A leader that no full-node follows gets no ack, so it cannot output anything. That is how an old leader is stopped, with no consensus, no election and no new database.

> [!NOTE]
> **The numbers are settings.** This page uses the default setup: two full-nodes, and the leader waits for one ack. Both are configurable, like most numbers in this design: the number of full-nodes `N`, and the number of acks `K` the leader waits for before it outputs.
>
> - Every output is on `K + 1` disks.
> - Intake goes on while at least `K` full-nodes are up.
> - A promote must reach at least `N - K` other full-nodes, so that the new leader sees every set of `K` full-nodes that could have acked an output. The old leader then keeps fewer than `K` followers, so it cannot output.
>
> With the default (`N = 2`, `K = 1`), a promote reaches the one other full-node.

## 3. What HA changes

| Event | Today | With HA |
|---|---|---|
| Leader process crashes, disk intact | Down until the pod restarts. | The same restart works: the leader boots, reconnects to its full-nodes and resumes. Nothing is lost. If the restart is slow or keeps failing, the operator promotes a full-node instead. |
| Leader's disk lost | Answered certificates are lost. Restore from a backup that lags L1. Aggsenders may need a database wipe. | Nothing is lost: everything the leader output is on a full-node. The operator promotes that full-node. |
| Leader's machine or zone unreachable | Down until it comes back. | The operator promotes a full-node. The old leader has no follower, so it cannot output, even if it is still running. |
| A full-node crashes or loses its disk | (No full-node today.) | No impact on service. The full-node catches up when it is back. |
| Release or cluster move | Downtime while the pod restarts. | Promote a full-node, then update the old leader: a gap of seconds. |

What HA does not change:

- **Failover is a command, not automatic.** After an unplanned crash, service is back once the operator promotes a node. The downtime is the time to page someone plus the promote (G9).
- **A shared bug stays a shared bug.** If the same input crashes every node, promoting another node does not help.

## 4. Requirements

Targets marked *to set* have no agreed number yet.

### 4.1 Goals

| Id | Requirement |
|---|---|
| G1 | Releases and cluster moves without downtime: a gap of seconds. |
| G2 | A certificate the agglayer answered OK to is never lost, even if the leader's disk is lost. |
| G3 | A full-node can be down for any length of time, and intake goes on. |
| G4 | Minimalistic: few states, few transitions, few rules. A stepping stone toward an open agglayer. |

### 4.2 Correctness

| Id | Requirement |
|---|---|
| G5 | The agglayer never takes back what it told an aggsender: an OK answer, an `InError` status, or the latest certificate. G2 is the disk-loss case of G5. |
| G6 | At each height, L1 settles only the certificate the aggsender holds there. No tx may settle a certificate the agglayer already replaced. |
| G7 | Settlement goes on after a leader change: no nonce stays stuck, and no nonce settles two certificates. |
| G8 | A full-node checks every certificate before it stores it, as a future validator would. |

### 4.3 Operations

| Id | Requirement |
|---|---|
| G9 | Unplanned failure: an alert pages the operator, and service is back within a target time after the page (*to set*). |
| G10 | Waiting for a full-node's ack adds at most a set latency to a submission (*to set*). |
| G11 | A node on a new disk is synced within a set time (*to set*). Until then, an acked certificate may be on one disk only. |
| G12 | Each node reports its role, the node it follows, its lag, and the last promote it saw. The operator never relies on memory. |
| G13 | Operator actions survive a leader change: settlement overrides (`admin_markSettlementAttemptDefinitelyFailed`, `admin_unlinkCertificateSettlementJob`) and network freezes. |

### 4.4 Compatibility and rollout

| Id | Requirement |
|---|---|
| G14 | Versions N and N+1 run side by side during a rolling release: the stream between nodes and the stored format work across both. |
| G15 | A path from today's single node to three nodes, and back to one node. |
| G16 | Every deployed aggkit version works unchanged, and so does every other reader of the agglayer API. |

### 4.5 Security

| Id | Requirement |
|---|---|
| G17 | The stream between nodes is authenticated (mTLS). Only an authenticated operator can run `promote`, `rejoin` and `abort`. Today the admin listener has no authentication. |
| G18 | The settlement wallet, shared by all nodes, is held in KMS, and every access to it is logged. |
| G19 | The three disks are in separate failure domains (zones), so "two disks" in G2 means two independent copies. |

### 4.6 Constraints

- HA ships in Q1 2027, ahead of the zkEVM mainnet launch in March.
- One operator command moves the lead. There is no automatic failover.

### 4.7 Non-goals

- Automatic failover or leader election.
- Byzantine (malicious) nodes.
- Changes to aggkit, and changes to the L1 contracts.
- Two faults at once: two disks lost, or the leader and a full-node down together.
- L1 reorgs inside the design: the code uses finalized blocks.
- Zero downtime for an unplanned failure. G1 covers planned events only.
- Full-nodes serving client traffic, scaling reads, or higher throughput.
- Several regions or clusters.
- Full-nodes run by third parties.
- Removing the backup system (including the GCP bucket) now. HA makes it redundant; removing it can follow later.

## 5. Words we use

| Term | Meaning |
|---|---|
| Leader | The one node that takes submissions, proves, and sends settlement txs. |
| Full-node | A node that follows one node. It checks everything that node pushes, stores it, acks it, and watches L1 for settlements. |
| Push | The leader sends each new certificate, status (such as `InError`) or settlement attempt on a stream that the full-node opened. |
| Ack | The full-node's reply: "I stored this". |
| Variant | A counter per height, set by the leader when it takes a certificate: 0, then +1 for each replacement after an `InError`. A higher variant wins. |
| Settlement attempt | One settlement tx for one certificate: its nonce, its fee, and the certificate it settles. A fee bump is a new attempt at the same nonce. |
| Output | Anything the outside world can act on: an OK answer, a read of the latest certificate, an `InError` status, or a settlement tx. |
| Synced, unsynced | A node on a new disk is unsynced until it holds everything its leader holds. |
| Promote | The operator command that turns a full-node into the leader. |
| Lead role | A flag on disk: this node leads, or is being promoted. |
| Last promoted | The node the operator promoted most recently. |

## 6. How it works

### Step 1. The nodes

```mermaid
flowchart LR
  AS[aggsenders] -->|submit / read| A
  A[Leader A] -->|push| B[Full-node B]
  A -->|push| C[Full-node C]
  B -.->|ack| A
  C -.->|ack| A
  A -->|settlement tx| L1[(L1)]
  L1 -.->|settled certificates| B
  L1 -.->|settled certificates| C
```

Every node signs settlement txs with the same wallet.

### Step 2. Copy: the full-node opens a stream to its leader

1. The full-node connects to the node it follows. It sends what it already holds: its height per network, and its last settlement attempt.
2. The leader pushes what is missing. Then it pushes every new certificate, status and settlement attempt as soon as it stores it.
3. The full-node checks each certificate as the leader would: it must extend the certificate one height below, or L1's. Then it stores it and acks.
4. If two certificates meet at one height, the higher variant wins. At an equal variant, the one from the followed node wins.
5. The full-node refuses pushes from any node it does not follow.
6. After a disconnect, it starts again at point 1.

> **Why it works.** The full-node chooses whom to follow. That single choice is the fence: a leader that nobody follows gets no ack, so it cannot output.

### Step 3. The output rule

```mermaid
sequenceDiagram
  participant S as aggsender
  participant A as Leader
  participant B as Full-node
  S->>A: submit certificate (height h)
  A->>A: check, store (variant v)
  A->>B: push (h, v)
  B->>B: check, store
  B-->>A: ack (h, v)
  A-->>S: OK
  Note over A,B: InError, reads and settlement txs wait for an ack the same way
```

- **Answers.** The answer to a submission waits for one ack (`K`, see the note in section 2).
- **Errors.** An `InError` status becomes visible only after its ack.
- **Reads.** Reads of the latest certificate show only acked certificates. While the replacement for an `InError` certificate is not acked yet, reads still show the old one as `InError`.
- **Readiness.** A leader that no full-node follows is not ready, and serves no reads.
- **Settlement txs.** The leader stores an attempt only for an acked certificate. It pushes attempts in nonce order, and sends each tx to L1 only after its attempt is acked. A fee bump follows the same rule.
- **Both full-nodes down.** The leader outputs nothing. Intake pauses, and nothing is lost.

> **Why it works.** Anything an aggsender or L1 could act on exists on two disks, so one lost disk cannot make the agglayer go back on its word (G2). One ack is enough, so one full-node down does not stop intake (G3). Settlement txs follow the same rule so that a new leader knows every tx the old leader may have sent. Otherwise it would have to guess them from L1, and a tx it missed could settle a certificate after the new leader had replaced it.

### Step 4. Promote: full-node B becomes the leader

```mermaid
sequenceDiagram
  participant Op as operator
  participant B as Full-node B
  participant C as Full-node C
  Op->>B: promote (B is synced)
  B->>B: 4.1 write lead role, stop following A
  B->>C: 4.2 follow me
  C-->>B: certificates and settlement attempts B lacks
  Note over B,C: only if C follows A or B
  B->>B: 4.3 resume settlement jobs from its store
  B->>B: 4.5 lead (ready once C follows)
```

- **4.0** Only a synced full-node can be promoted.
- **4.1** B writes the lead role to its disk and stops following A.
- **4.2** B tells C to follow B. C accepts only if it follows A (the node B followed) or already follows B. C then drops A. B takes every certificate C holds at a higher height or variant than its own; taking a certificate B already holds never lowers its variant. B also takes every settlement attempt C holds that B lacks. An unsynced C counts only if it already follows B.
- **4.3** B resumes settlement as today's node does after a restart: it loads each unfinished settlement job and its attempts from its store, watches L1 for them, and sends again at the same nonce if needed. New txs get a nonce above every nonce B holds.
- **4.4** Replacements follow today's rule. B takes no replacement for a certificate whose settlement job can still settle, and none at a height that L1 already settled. Since B holds every attempt A could have sent, this rule now covers A's txs too.
- **4.5** B leads.
- **4.6** A node never leads straight from boot. A node that finds the lead role on its disk boots as *promoting*, and redoes 4.2 to 4.5. A node on a new disk boots as a full-node.

> **Why it works.** Every acked certificate and every sent tx is on B or C, and 4.2 merges the two. So after 4.2, B holds everything that was ever output. From there, B is in the same position as today's single node after a restart, and today's recovery code does the rest. 4.6 makes every way into leading go through the merge.

### Step 5. The old leader and lost nodes

- **Step down.** A leading or promoting node steps down when it reaches a full-node that follows another node, and that other node leads. It becomes a full-node of the new leader. A promoting node steps down only if that full-node no longer follows the node it followed.
- **Demote.** When a node starts to follow another node, it gives the lowest variant to every unsettled certificate it took in as leader that no full-node acked. Such a certificate was never output. It also drops every settlement attempt that no full-node acked: that tx was never sent. Everything else keeps its variant, because it may be the last copy of an answered certificate.
- **Find.** A full-node with no target (new disk, or the node it followed is gone) follows what a full-node or promoting peer follows. It never follows a node only because that node says it leads.

Once C follows B, A gets no ack: it answers nothing and sends no tx. A node that boots with the lead role by mistake is promoting, not leading (4.6), so the same rules apply to it.

### Step 6. Planned handover

A planned release and a lost disk take the same path: stop A, promote B, then A boots and steps down. There is no drain step.

### Step 7. Operator commands and runbook

Besides `promote`, the operator has two commands:

- `rejoin n`: node `n` follows the last promoted node, which leads or is promoting. It works on a full-node, a promoting node, or a leading node.
- `abort n`: a promoting node `n` goes back to being a full-node.

When the cluster does not recover alone:

1. Every other node rejoins the last promoted node.
2. If that node is gone or lost its disk: abort every other promote, promote a node that followed it, then have every other node rejoin that node. If the last promoted node is up on its own disk, promote it again instead.
3. If an aggsender halted on the lost-answer case (section 9.2, aggkit), wipe its database as today.

### Step 8. Backup

The backup system stays as it is, even though HA no longer needs it.

### Node phases

```mermaid
stateDiagram-v2
  [*] --> FullNode
  FullNode --> Promoting: promote (synced)
  Promoting --> Leading: a follower, merge and job restore done
  Promoting --> FullNode: abort, rejoin, step down
  Leading --> FullNode: step down, rejoin
  FullNode --> FullNode: find, rejoin
  FullNode --> Down: stop or crash
  Leading --> Down: stop or crash
  Promoting --> Down: stop or crash
  Down --> FullNode: boot (no lead role, or new disk)
  Down --> Promoting: boot (lead role on disk)
```

## 7. Scenarios

| Scenario | Expected |
|---|---|
| Leader stops right after answering | B or C holds the certificate. Promote. The aggsender continues. |
| Leader stops before answering | The call fails. The aggsender resubmits to the new leader. |
| Leader's disk lost | Same as a stop: the acked copy survives on a full-node. |
| A full-node down for days | Intake goes on with the other one. On return, it reconnects and catches up. |
| Both full-nodes down | The leader outputs nothing. Intake pauses. Nothing is lost. |
| Leader cut off from both full-nodes | Not ready. Reads and answers stop. Nothing is lost. |
| `InError` at the leader | Visible only after a full-node holds it. |
| Replacement for an `InError` certificate | Reads show the old `InError` until the replacement is acked. |
| Old leader comes back | Boots promoting, steps down, follows the new leader. |
| Old leader held a certificate no full-node acked | It drops to the lowest variant. Answered certificates keep theirs. |
| Leader restarts with no promote | Boots promoting and resumes with its full-nodes. |
| Node booted with the lead role by mistake | Promoting, not leading. Steps down. |
| Promote stuck (C gone) | `rejoin` or `abort` undoes it. |
| Old leader had a settlement tx in flight | B holds the attempt, because it was acked before the tx was sent. B resumes the job and watches L1. |
| Attempt acked, but the tx was never sent | B sends it at the same nonce. Either way the same certificate settles. |
| B wants to put a certificate `InError` while an old tx for it may still land | No replacement until the job ends, as today. |
| L1 settled a certificate while it was `InError` | No replacement at that height. |
| The other full-node is unsynced | Promote refused. |
| Full-nodes hold different variants | Promote keeps the higher one. |

## 8. How we check it

The design is written as a formal model in [Quint](https://quint-lang.org/). The model is in [`docs/knowledge-base/ha-spec/`](../ha-spec/README.md). It checks the default setup: two full-nodes and one ack. It:

- **Injects faults:** stops and boots, promotes (also while the leader is alive), `rejoin` and `abort`, disk loss, an unresponsive node, a network partition, late pushes, dropped txs, `InError` at the leader, a node booted with the lead role by mistake, and aggsender call timeouts. One setup has two networks sharing one wallet.
- **Checks safety:**
  - every certificate the aggsender counts on is on two disks;
  - the aggsender's start check never says wipe;
  - after a promote, only one node outputs;
  - what nodes call settled matches L1;
  - each nonce settles at most one certificate, and no nonce stays stuck;
  - every stored certificate extends its parent.
- **Checks progress:**
  - once faults stop, the cluster recovers alone or with the runbook;
  - with one node down for good, the other two keep working;
  - a planned handover returns to a healthy state.

It runs scenario tests and random simulation. Over the iterations, the model found the holes that shaped the rules in section 6. Random simulation is not a proof: a manual replay found one more hole that the simulation had missed. That hole is why settlement txs now wait for an ack. The model replays that case as a scenario, and it now passes.

## 9. Current limitations and possible directions

### 9.1 Where each goal stands

| Id | Status |
|---|---|
| G1 | Partly. A handover finishes, but the gap is not measured: the merge, catch-up, readiness, and the aggsender's reconnect. |
| G2 | Yes in the model, for one fault at a time. Only one copy exists while a lost disk is rebuilt. |
| G3 | Yes in the model. |
| G4 | Not yet: about fifteen rules, about ten stored fields, three operator commands, and an operator who must know the last promoted node. Section 9.5 is a possible answer. |
| G5 | Yes in the model. |
| G6, G7 | Yes in the model, in quick runs. The long runs are still to do (section 9.3). |
| G8 | Partly. The model checks only that a certificate extends its parent. The real check is wider. |
| G9 to G19 | Not in the model. G12 is not met (the operator must remember the last promoted node). The rest is design and deployment work still to do (section 9.4). |

### 9.2 Points to consolidate

Each point has a planned answer. What is left is to confirm it against the code or in the model.

- **Attempt acked but never sent.** The new leader sends it at the same nonce, so the same certificate settles either way. To confirm against today's settlement code.
- **Fee bumps.** Each fee bump is a new attempt, acked before it is sent. To measure: the added latency, expected small next to L1 block times.
- **Resync of attempts.** Attempts are per wallet, not per network. Attempts travel in nonce order, and reconnect carries a per-wallet resync point next to the per-network heights.
- **Nonce choice after a promote.** New txs take a nonce above every nonce B holds and above L1's pending count. To confirm against how today's code picks nonces.
- **Old leader's unacked attempts.** On step-down, the old leader drops them (section 6, step 5): those txs were never sent. In the model; quick runs pass.
- **Claim order in code.** C writes "I follow B" to disk and stops acking A before it sends its certificates to B. The model treats the claim as one step.
- **One copy during a rebuild.** Accepted: while a node is unsynced, an acked certificate may be on one disk only. G11 bounds how long.
- **Operator memory.** Nodes report the last promote they saw (G12). The promote epoch (section 9.5) would remove the need.
- **L1 reorgs.** Settlement watching and job restore use finalized blocks, as the code does today.
- **Aggkit, lost answer to a replacement.** Outside this design: it exists today. If the answer to a replacement certificate is lost, the aggsender's start check says wipe. Suggested aggkit fix: treat case 4 at its own `InError` height as an insert. Until then, the runbook wipes that aggsender's database as today.

### 9.3 Model limits

- Since the settlement-attempt copy was added, only quick runs have been done: scenario tests and a short simulation of every setup. The long simulation and the mutant runs are still to do.
- The simulation is random, not exhaustive. A clean run is not a proof.
- Only the default setup is modelled: two full-nodes and one ack. Other values of `N` and `K` are not checked.
- Progress is checked on one schedule of events, not on every fair schedule.
- Three steps are atomic in the model but not in code: the claim in 4.2, connecting with a full catch-up, and "has a follower, then output".
- Catch-up is one step, which hides how long a rebuilt disk leaves only one copy.
- There is no timing property for G1.
- No property says directly that reads show only acked certificates. Only the wipe checks cover it.
- L1 is final in the model: no reorgs.

### 9.4 Requirements still to design

- G1: measure the handover gap.
- G9, G10, G11: agree on the targets.
- G12: each node reports its role, the node it follows, its lag and the last promote.
- G13: operator overrides and network freezes travel on the push stream, like settlement attempts.
- G14: version the stream and the stored format for rolling releases.
- G15: migration path from one node to three, and back.
- G16: who reads the settlement `(epoch, index)` values the agglayer reports? They can differ on a new leader.
- G17: mTLS on the stream, and authentication on the admin commands.
- G18: the shared settlement wallet in KMS. Confirm that every node can sign with the same wallet.
- G19: one disk per zone.

### 9.5 Possible direction: a promote epoch

> [!NOTE]
> Not part of the design yet, and not checked.

**Problem.** No node knows durably who leads now: the operator does. Most rules in steps 5 and 7 of section 6 exist only to rebuild that knowledge: the tie rule in step 2.4, demote, the claim condition in 4.2, find, and "last promoted".

**Proposal.** Each promote takes the highest epoch it has seen, plus one. The epoch is a promote counter; it is unrelated to the settlement `(epoch, index)` on L1.

- A full-node accepts a claim only from a higher epoch than any it has seen.
- Certificates rank by epoch, then variant.
- A node that sees a higher epoch steps down.
- Every node reports its epoch, so the runbook becomes "follow the highest epoch".

**What it would remove:** the tie rule, demote, the claim condition, find, the operator's memory of the last promoted node (G12), and probably `rejoin` and `abort`.

**What it adds:** an epoch stored on each node, an epoch stamp on every stored certificate, and epoch checks on claim, push and step-down.

**Open problems:**

- Without a quorum, "highest seen + 1" is not unique: two promotes can pick the same epoch. It stays safe only if a full-node never accepts the same epoch twice.
- A node on a new disk forgets its epoch. It must learn the highest one from its peers before it acks anyone. That is the find rule again, in a simpler form.
- Epochs are "terms". Terms were refused earlier, so this needs team agreement.
- It is not in the model.

Net: it would simplify the rules and the runbook more than the code, and it mainly helps G4 and G12.

### 9.6 Rough build size

Already in the code: the role file and admin RPC, the intake gate, the settlement job and attempt store with its restart recovery (`recover_from_storage` in `agglayer-settlement-service`), and the rule "no replacement while the settlement job is live" (`agglayer-rpc`). Storage keeps one certificate per height today.

| Part | Size |
|---|---|
| Push stream with acks: certificates, statuses, settlement attempts | L |
| Variant in storage | M to L |
| Output rule: answers, reads, readiness and txs wait for an ack | M to L |
| Promoting boot state, follow record, claim and merge | M |
| Step down, demote, `rejoin`, `abort` | M |

No new estimate yet. It is below the earlier figure of two to three engineer-months, because the attempt copy reuses today's recovery code instead of new L1 logic.
