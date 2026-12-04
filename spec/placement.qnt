module placement {
  type Node = str
  type Req = int

  type Stage = Sent | Booted

  type Outcome =
    | Undecided
    | Placed(Node)
    | NoCapacity
    | NodeUnreachable

  type NodeState = {
    tasks: Req -> Stage,
    running: Set[Req],
    reserved: Set[Req],
    admitted: Set[Req],
    advertisedFree: int,
  }

  type ReqState = {
    candidates: Set[Node],
    ranked: bool,
    awaiting: Set[Node],
    outcome: Outcome,
  }

  type World = {
    nodes: Node -> NodeState,
    reqs: Req -> ReqState,
    crashes: int,
    respawns: int,
  }

  const NODES: Set[Node]
  const REQS: Set[Req]
  const CAPACITY: int
  const CALLS_CAN_BE_LOST: bool
  const RETRY_AFTER_LOSS: bool
  const ADMIT_TRUSTS_SNAPSHOT: bool
  const MAX_HARD_CRASHES: int
  const MAX_VM_RESPAWNS: int

  var world: World

  pure def without(m: a -> b, k: a): a -> b =
    m.keys().exclude(Set(k)).mapBy(x => m.get(x))

  pure def withNode(w: World, n: Node, f: NodeState => NodeState): World =
    { ...w, nodes: w.nodes.setBy(n, f) }

  pure def withReq(w: World, r: Req, f: ReqState => ReqState): World =
    { ...w, reqs: w.reqs.setBy(r, f) }

  pure def idle(w: World, r: Req): bool =
    w.reqs.get(r).outcome == Undecided and w.reqs.get(r).awaiting == Set()

  pure def stageIs(w: World, n: Node, r: Req, stage: Stage): bool =
    w.nodes.get(n).tasks.keys().contains(r) and w.nodes.get(n).tasks.get(r) == stage

  pure def rank(w: World, r: Req): World =
    w.withReq(r, q => {
      ...q,
      ranked: true,
      candidates: NODES.filter(n => w.nodes.get(n).advertisedFree >= 1),
    })

  pure def dispatch(w: World, r: Req, n: Node): World =
    w.withReq(r, q => { ...q, candidates: q.candidates.exclude(Set(n)), awaiting: Set(n) })
     .withNode(n, s => { ...s, tasks: s.tasks.put(r, Sent) })

  pure def exhaust(w: World, r: Req): World =
    w.withReq(r, q => { ...q, outcome: NoCapacity })

  pure def boot(w: World, n: Node, r: Req): World =
    w.withNode(n, s => { ...s, tasks: s.tasks.put(r, Booted), running: s.running.union(Set(r)) })

  pure def reply(w: World, n: Node, r: Req, outcome: Outcome): World =
    if (w.reqs.get(r).awaiting.contains(n))
      w.withReq(r, q => { ...q, awaiting: Set(), outcome: outcome })
    else w

  pure def refuse(w: World, n: Node, r: Req): World =
    w.withNode(n, s => { ...s, tasks: s.tasks.without(r), running: s.running.exclude(Set(r)) })
     .reply(n, r, Undecided)

  pure def fits(s: NodeState): bool =
    if (ADMIT_TRUSTS_SNAPSHOT) s.advertisedFree >= 1 else s.reserved.size() < CAPACITY

  pure def admit(w: World, n: Node, r: Req): World =
    if (fits(w.nodes.get(n)))
      w.withNode(n, s => {
        ...s,
        tasks: s.tasks.without(r),
        reserved: s.reserved.union(Set(r)),
        admitted: s.admitted.union(Set(r)),
      }).reply(n, r, Placed(n))
    else refuse(w, n, r)

  pure def lose(w: World, r: Req): World =
    w.withReq(r, q => {
      ...q,
      awaiting: Set(),
      outcome: if (RETRY_AFTER_LOSS) Undecided else NodeUnreachable,
    })

  pure def exit(w: World, n: Node, r: Req): World =
    w.withNode(n, s => {
      ...s,
      running: s.running.exclude(Set(r)),
      reserved: s.reserved.exclude(Set(r)),
      admitted: s.admitted.exclude(Set(r)),
    })

  pure def advertise(w: World, n: Node): World =
    w.withNode(n, s => { ...s, advertisedFree: CAPACITY - s.reserved.size() })

  pure def crashHard(w: World, n: Node): World =
    { ...w.withNode(n, s => { ...s, reserved: Set() }), crashes: w.crashes + 1 }

  pure def respawn(w: World, n: Node, r: Req): World =
    { ...w.withNode(n, s => { ...s, reserved: s.reserved.exclude(Set(r)) }), respawns: w.respawns + 1 }

  action init = world' = {
    nodes: NODES.mapBy(_ => {
      tasks: Map(),
      running: Set(),
      reserved: Set(),
      admitted: Set(),
      advertisedFree: CAPACITY,
    }),
    reqs: REQS.mapBy(_ => { candidates: Set(), ranked: false, awaiting: Set(), outcome: Undecided }),
    crashes: 0,
    respawns: 0,
  }

  action step = {
    nondet r = REQS.oneOf()
    nondet n = NODES.oneOf()
    any {
      all { idle(world, r), not(world.reqs.get(r).ranked), world' = rank(world, r) },
      all {
        idle(world, r),
        world.reqs.get(r).ranked,
        world.reqs.get(r).candidates.contains(n),
        world' = dispatch(world, r, n),
      },
      all {
        idle(world, r),
        world.reqs.get(r).ranked,
        world.reqs.get(r).candidates == Set(),
        world' = exhaust(world, r),
      },
      all { stageIs(world, n, r, Sent), world' = boot(world, n, r) },
      all { stageIs(world, n, r, Sent), world' = refuse(world, n, r) },
      all { stageIs(world, n, r, Booted), world' = admit(world, n, r) },
      all {
        CALLS_CAN_BE_LOST,
        world.reqs.get(r).awaiting != Set(),
        world' = lose(world, r),
      },
      all {
        world.nodes.get(n).running.contains(r),
        not(world.nodes.get(n).tasks.keys().contains(r)),
        world' = exit(world, n, r),
      },
      world' = advertise(world, n),
      all { world.crashes < MAX_HARD_CRASHES, world' = crashHard(world, n) },
      all {
        world.respawns < MAX_VM_RESPAWNS,
        world.nodes.get(n).running.contains(r),
        not(world.nodes.get(n).tasks.keys().contains(r)),
        world' = respawn(world, n, r),
      },
    }
  }

  invariant reservationsWithinCapacity =
    NODES.forall(n => world.nodes.get(n).reserved.size() <= CAPACITY)

  invariant admittedWithinCapacity =
    NODES.forall(n => world.nodes.get(n).admitted.size() <= CAPACITY)

  invariant placedAtMostOnce =
    REQS.forall(r => NODES.filter(n => world.nodes.get(n).running.contains(r)).size() <= 1)

  val runningWithinCapacity =
    NODES.forall(n => world.nodes.get(n).running.size() <= CAPACITY)

  val unreachableLeavesNothingAdmitted =
    REQS.forall(r =>
      world.reqs.get(r).outcome == NodeUnreachable implies
        NODES.forall(n => not(world.nodes.get(n).admitted.contains(r))))

  observation everyNodeFull =
    NODES.forall(n => world.nodes.get(n).admitted.size() == CAPACITY)
}

module placement_reliable {
  import placement(
    NODES = Set("a", "b"),
    REQS = Set(1, 2, 3),
    CAPACITY = 1,
    CALLS_CAN_BE_LOST = false,
    RETRY_AFTER_LOSS = false,
    ADMIT_TRUSTS_SNAPSHOT = false,
    MAX_HARD_CRASHES = 0,
    MAX_VM_RESPAWNS = 0
  ).*
}

module placement_lossy {
  import placement(
    NODES = Set("a", "b"),
    REQS = Set(1, 2, 3),
    CAPACITY = 1,
    CALLS_CAN_BE_LOST = true,
    RETRY_AFTER_LOSS = false,
    ADMIT_TRUSTS_SNAPSHOT = false,
    MAX_HARD_CRASHES = 0,
    MAX_VM_RESPAWNS = 0
  ).*
}

module placement_retrying {
  import placement(
    NODES = Set("a", "b"),
    REQS = Set(1, 2),
    CAPACITY = 1,
    CALLS_CAN_BE_LOST = true,
    RETRY_AFTER_LOSS = true,
    ADMIT_TRUSTS_SNAPSHOT = false,
    MAX_HARD_CRASHES = 0,
    MAX_VM_RESPAWNS = 0
  ).*
}

module placement_trusting {
  import placement(
    NODES = Set("a", "b"),
    REQS = Set(1, 2),
    CAPACITY = 1,
    CALLS_CAN_BE_LOST = false,
    RETRY_AFTER_LOSS = false,
    ADMIT_TRUSTS_SNAPSHOT = true,
    MAX_HARD_CRASHES = 0,
    MAX_VM_RESPAWNS = 0
  ).*
}

module placement_hard_crash {
  import placement(
    NODES = Set("a", "b"),
    REQS = Set(1, 2, 3),
    CAPACITY = 1,
    CALLS_CAN_BE_LOST = false,
    RETRY_AFTER_LOSS = false,
    ADMIT_TRUSTS_SNAPSHOT = false,
    MAX_HARD_CRASHES = 1,
    MAX_VM_RESPAWNS = 0
  ).*
}

module placement_vm_respawn {
  import placement(
    NODES = Set("a", "b"),
    REQS = Set(1, 2, 3),
    CAPACITY = 1,
    CALLS_CAN_BE_LOST = false,
    RETRY_AFTER_LOSS = false,
    ADMIT_TRUSTS_SNAPSHOT = false,
    MAX_HARD_CRASHES = 0,
    MAX_VM_RESPAWNS = 1
  ).*
}
