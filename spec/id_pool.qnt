module id_pool {
  type Id = int
  type Pid = int
  type Ref = int

  type Msg =
    | Free(Id)
    | Down(Ref)

  type Phase =
    | Idle
    | Claimed(Id)
    | Started({ id: Id, pid: Pid })
    | Finished

  type Pool = {
    bump: Id,
    freed: List[Id],
    owners: Ref -> Id,
    mailbox: List[Msg],
  }

  type World = {
    pool: Pool,
    monitors: Ref -> Pid,
    phase: int -> Phase,
    alive: Set[Pid],
    idOf: Pid -> Id,
    restarts: int,
  }

  const MAX_ID: Id
  const ATTEMPTS: Set[int]
  const MAX_RESTARTS: int

  var world: World

  pure val emptyPool: Pool = { bump: 0, freed: List(), owners: Map(), mailbox: List() }

  pure def without(m: a -> b, k: a): a -> b =
    m.keys().exclude(Set(k)).mapBy(x => m.get(x))

  pure def enqueue(p: Pool, msg: Msg): Pool = { ...p, mailbox: p.mailbox.append(msg) }

  pure def freshRef(w: World): Ref =
    w.pool.owners.keys().union(w.monitors.keys()).fold(0, (m, r) => if (r >= m) r + 1 else m)

  pure def freshPid(w: World): Pid = w.idOf.keys().size()

  pure def claimedId(p: Phase): Id = match p {
    | Claimed(id) => id
    | _ => -1
  }

  pure def startedPid(p: Phase): Pid = match p {
    | Started(s) => s.pid
    | _ => -1
  }

  pure def startedId(p: Phase): Id = match p {
    | Started(s) => s.id
    | _ => -1
  }

  pure def claim(w: World, a: int): World =
    if (w.pool.bump <= MAX_ID) {
      ...w,
      pool: { ...w.pool, bump: w.pool.bump + 1 },
      phase: w.phase.set(a, Claimed(w.pool.bump)),
    } else if (w.pool.freed.length() > 0) {
      ...w,
      pool: { ...w.pool, freed: w.pool.freed.tail() },
      phase: w.phase.set(a, Claimed(w.pool.freed.head())),
    } else {
      ...w,
      phase: w.phase.set(a, Finished),
    }

  pure def release(w: World, a: int): World = {
    ...w,
    pool: w.pool.enqueue(Free(claimedId(w.phase.get(a)))),
    phase: w.phase.set(a, Finished),
  }

  pure def spawn(w: World, a: int): World = {
    ...w,
    alive: w.alive.union(Set(freshPid(w))),
    idOf: w.idOf.put(freshPid(w), claimedId(w.phase.get(a))),
    phase: w.phase.set(a, Started({ id: claimedId(w.phase.get(a)), pid: freshPid(w) })),
  }

  pure def bind(w: World, a: int): World = {
    val pid = startedPid(w.phase.get(a))
    val ref = freshRef(w)
    val bound = { ...w.pool, owners: w.pool.owners.put(ref, startedId(w.phase.get(a))) }
    if (w.alive.contains(pid)) {
      ...w,
      pool: bound,
      monitors: w.monitors.put(ref, pid),
      phase: w.phase.set(a, Finished),
    } else {
      ...w,
      pool: bound.enqueue(Down(ref)),
      phase: w.phase.set(a, Finished),
    }
  }

  pure def exit(w: World, pid: Pid): World = {
    val watching = w.monitors.keys().filter(r => w.monitors.get(r) == pid)
    {
      ...w,
      alive: w.alive.exclude(Set(pid)),
      pool: watching.fold(w.pool, (p, r) => p.enqueue(Down(r))),
      monitors: w.monitors.keys().exclude(watching).mapBy(r => w.monitors.get(r)),
    }
  }

  pure def respawn(w: World, pid: Pid): World = {
    val exited = exit(w, pid)
    {
      ...exited,
      alive: exited.alive.union(Set(freshPid(w))),
      idOf: w.idOf.put(freshPid(w), w.idOf.get(pid)),
      restarts: w.restarts + 1,
    }
  }

  pure def deliver(p: Pool): Pool = {
    val rest = { ...p, mailbox: p.mailbox.tail() }
    match p.mailbox.head() {
      | Free(id) => { ...rest, freed: rest.freed.append(id) }
      | Down(ref) =>
          if (p.owners.keys().contains(ref)) {
            ...rest,
            freed: rest.freed.append(p.owners.get(ref)),
            owners: p.owners.without(ref),
          } else rest
    }
  }

  action init = world' = {
    pool: emptyPool,
    monitors: Map(),
    phase: ATTEMPTS.mapBy(_ => Idle),
    alive: Set(),
    idOf: Map(),
    restarts: 0,
  }

  action claimId(a: int): bool = all {
    world.phase.get(a) == Idle,
    world' = claim(world, a),
  }

  action releaseId(a: int): bool = all {
    claimedId(world.phase.get(a)) >= 0,
    world' = release(world, a),
  }

  action spawnVm(a: int): bool = all {
    claimedId(world.phase.get(a)) >= 0,
    world' = spawn(world, a),
  }

  action bindOwner(a: int): bool = all {
    startedPid(world.phase.get(a)) >= 0,
    world' = bind(world, a),
  }

  action deliverMessage = all {
    world.pool.mailbox.length() > 0,
    world' = { ...world, pool: deliver(world.pool) },
  }

  action vmExits(pid: Pid): bool = all {
    world.alive.contains(pid),
    world' = exit(world, pid),
  }

  action vmRespawns(pid: Pid): bool = all {
    world.alive.contains(pid),
    world.restarts < MAX_RESTARTS,
    world' = respawn(world, pid),
  }

  action poolRestarts = all {
    world.restarts < MAX_RESTARTS,
    world' = { ...world, pool: emptyPool, monitors: Map(), alive: Set(), restarts: world.restarts + 1 },
  }

  action lifecycle = {
    nondet a = ATTEMPTS.oneOf()
    nondet pid = world.idOf.keys().union(Set(-1)).oneOf()
    any {
      claimId(a),
      releaseId(a),
      spawnVm(a),
      bindOwner(a),
      deliverMessage,
      vmExits(pid),
    }
  }

  action step = lifecycle

  action stepTransientRestart = any {
    lifecycle,
    {
      nondet pid = world.idOf.keys().union(Set(-1)).oneOf()
      vmRespawns(pid)
    },
  }

  action stepPoolRestart = any {
    lifecycle,
    poolRestarts,
  }

  invariant idExclusive =
    world.alive.forall(p => world.alive.forall(q => p == q or world.idOf.get(p) != world.idOf.get(q)))

  invariant freedDistinct = {
    val freed = world.pool.freed
    freed.indices().forall(i => freed.indices().forall(j => i == j or freed.nth(i) != freed.nth(j)))
  }

  invariant freedUnused = {
    val freed = world.pool.freed
    world.alive.forall(p => freed.indices().forall(i => freed.nth(i) != world.idOf.get(p)))
  }

  observation idReusedAfterExit =
    world.alive.exists(p => world.idOf.keys().exists(q =>
      q < p and not(world.alive.contains(q)) and world.idOf.get(q) == world.idOf.get(p)))

  observation exhausted =
    world.pool.bump > MAX_ID and world.pool.freed.length() == 0 and world.alive.size() == MAX_ID + 1
}

module id_pool_small {
  import id_pool(MAX_ID = 1, ATTEMPTS = Set(0, 1, 2), MAX_RESTARTS = 1).*
}

module id_pool_replay {
  import id_pool(MAX_ID = 3, ATTEMPTS = 0.to(7), MAX_RESTARTS = 2).*
}
