module image_store {
  type Blob = str
  type Img = str
  type Vm = str

  type Layer = { image: Img, blob: Blob }
  type Lease = { image: Img, expires: int }

  type Creator =
    | NotStarted
    | Published({ created: bool })
    | Backed({ created: bool })
    | Recorded
    | Rejected

  type Deleter =
    | Queued
    | Dropping({ todo: Set[Blob], holding: Set[Blob], unlinked: bool })
    | InUse
    | Unknown

  type Boot =
    | Off
    | Leased
    | Resolved(Set[Blob])
    | Mounted(Set[Blob])
    | Stopped
    | Failed

  type World = {
    files: Set[Blob],
    blobRows: Set[Blob],
    images: Set[Img],
    layers: Set[Layer],
    leases: Vm -> Lease,
    shared: Blob -> Set[Img],
    exclusive: Blob -> Set[Img],
    creators: Img -> Creator,
    deleters: Img -> Deleter,
    boots: Vm -> Boot,
    probedMissing: Set[Blob],
    now: int,
  }

  const BLOBS: Set[Blob]
  const CHAIN: Img -> Set[Blob]
  const PUBLISHES: Img -> Blob
  const DERIVED_FROM: Img -> Set[Img]
  const PRELOADED: Set[Img]
  const CREATIONS: Set[Img]
  const DELETIONS: Set[Img]
  const BOOTS: Vm -> Img
  const LEASES_WIRED: bool
  const HEARTBEATS_TIMELY: bool
  const GC_RUNS: bool
  const DROPS_MAY_FAIL: bool
  const LEASE_TTL: int
  const MAX_TIME: int

  var world: World

  pure def without(m: a -> b, k: a): a -> b =
    m.keys().exclude(Set(k)).mapBy(x => m.get(x))

  pure def parents(i: Img): Set[Blob] = CHAIN.get(i).exclude(Set(PUBLISHES.get(i)))

  pure def chainOf(w: World, i: Img): Set[Blob] =
    w.layers.filter(l => l.image == i).map(l => l.blob)

  pure def referenced(w: World, b: Blob): bool = w.layers.exists(l => l.blob == b)

  pure def unlocked(w: World, b: Blob): bool =
    w.shared.get(b) == Set() and w.exclusive.get(b) == Set()

  pure def leased(w: World, i: Img): bool =
    w.leases.keys().exists(v => w.leases.get(v).image == i and w.leases.get(v).expires > w.now)

  pure def unlock(w: World, holder: Img, blobs: Set[Blob]): World =
    { ...w, shared: blobs.fold(w.shared, (m, b) => m.setBy(b, hs => hs.exclude(Set(holder)))) }

  pure def publish(w: World, i: Img): World = {
    ...w,
    files: w.files.union(Set(PUBLISHES.get(i))),
    creators: w.creators.set(i, Published({ created: not(w.files.contains(PUBLISHES.get(i))) })),
  }

  pure def back(w: World, i: Img, created: bool): World =
    if (w.files.contains(PUBLISHES.get(i))) {
      ...w,
      shared: w.shared.setBy(PUBLISHES.get(i), hs => hs.union(Set(i))),
      creators: w.creators.set(i, Backed({ created: created })),
    } else {
      ...w,
      creators: w.creators.set(i, Rejected),
    }

  pure def record(w: World, i: Img, created: bool): World =
    if (parents(i).subseteq(w.blobRows)) {
      ...w.unlock(i, Set(PUBLISHES.get(i))),
      blobRows: w.blobRows.union(Set(PUBLISHES.get(i))),
      images: w.images.union(Set(i)),
      layers: w.layers.union(CHAIN.get(i).map(b => { image: i, blob: b })),
      creators: w.creators.set(i, Recorded),
    } else {
      ...w.unlock(i, Set(PUBLISHES.get(i))),
      files: if (created) w.files.exclude(Set(PUBLISHES.get(i))) else w.files,
      creators: w.creators.set(i, Rejected),
    }

  pure def forget(w: World, i: Img): World =
    if (not(w.images.contains(i))) {
      ...w,
      deleters: w.deleters.set(i, Unknown),
    } else if (leased(w, i)) {
      ...w,
      deleters: w.deleters.set(i, InUse),
    } else {
      ...w,
      images: w.images.exclude(Set(i)),
      layers: w.layers.filter(l => l.image != i),
      leases: w.leases.keys().filter(v => w.leases.get(v).image != i).mapBy(v => w.leases.get(v)),
      deleters: w.deleters.set(i, Dropping({ todo: chainOf(w, i), holding: Set(), unlinked: false })),
    }

  pure def dropLock(w: World, i: Img, todo: Set[Blob], b: Blob): World =
    if (w.blobRows.contains(b)) {
      ...w,
      exclusive: w.exclusive.setBy(b, holders => holders.union(Set(i))),
      deleters: w.deleters.set(i, Dropping({ todo: todo, holding: Set(b), unlinked: false })),
    } else {
      ...w,
      deleters: w.deleters.set(i, Dropping({ todo: todo.exclude(Set(b)), holding: Set(), unlinked: false })),
    }

  pure def dropUnlink(w: World, i: Img, todo: Set[Blob], b: Blob): World =
    if (referenced(w, b)) {
      ...w,
      exclusive: w.exclusive.setBy(b, holders => holders.exclude(Set(i))),
      deleters: w.deleters.set(i, Dropping({ todo: todo.exclude(Set(b)), holding: Set(), unlinked: false })),
    } else {
      ...w,
      files: w.files.exclude(Set(b)),
      deleters: w.deleters.set(i, Dropping({ todo: todo, holding: Set(b), unlinked: true })),
    }

  pure def dropAbort(w: World, i: Img, todo: Set[Blob], b: Blob): World = {
    ...w,
    exclusive: w.exclusive.setBy(b, holders => holders.exclude(Set(i))),
    deleters: w.deleters.set(i, Dropping({ todo: todo.exclude(Set(b)), holding: Set(), unlinked: false })),
  }

  pure def dropCommit(w: World, i: Img, todo: Set[Blob], b: Blob): World = {
    ...dropAbort(w, i, todo, b),
    blobRows: w.blobRows.exclude(Set(b)),
  }

  pure def lease(w: World, v: Vm): World =
    if (w.images.contains(BOOTS.get(v))) {
      ...w,
      leases: w.leases.put(v, { image: BOOTS.get(v), expires: w.now + LEASE_TTL }),
      boots: w.boots.set(v, Leased),
    } else {
      ...w,
      boots: w.boots.set(v, Failed),
    }

  pure def abortBoot(w: World, v: Vm): World = {
    ...w,
    leases: if (w.leases.keys().contains(v)) w.leases.without(v) else w.leases,
    boots: w.boots.set(v, Failed),
  }

  pure def resolve(w: World, v: Vm): World =
    if (chainOf(w, BOOTS.get(v)) == Set()) abortBoot(w, v)
    else { ...w, boots: w.boots.set(v, Resolved(chainOf(w, BOOTS.get(v)))) }

  pure def mount(w: World, v: Vm, chain: Set[Blob]): World =
    if (chain.subseteq(w.files)) { ...w, boots: w.boots.set(v, Mounted(chain)) }
    else abortBoot(w, v)

  pure def stop(w: World, v: Vm): World = {
    ...w,
    leases: if (w.leases.keys().contains(v)) w.leases.without(v) else w.leases,
    boots: w.boots.set(v, Stopped),
  }

  pure def holdsImage(b: Boot): bool = match b {
    | Leased => true
    | Resolved(_) => true
    | Mounted(_) => true
    | _ => false
  }

  pure def heartbeat(w: World, v: Vm): World =
    if (w.images.contains(BOOTS.get(v))) {
      ...w,
      leases: w.leases.put(v, { image: BOOTS.get(v), expires: w.now + LEASE_TTL }),
    } else w

  pure def prune(w: World, b: Blob): World = {
    ...w,
    blobRows: if (referenced(w, b)) w.blobRows else w.blobRows.exclude(Set(b)),
    probedMissing: w.probedMissing.exclude(Set(b)),
  }

  pure def tickAllowed(w: World): bool =
    w.now < MAX_TIME and (
      not(HEARTBEATS_TIMELY) or
      w.leases.keys().forall(v => not(holdsImage(w.boots.get(v))) or w.leases.get(v).expires > w.now + 1)
    )

  action init = world' = {
    files: PRELOADED.map(i => CHAIN.get(i)).flatten(),
    blobRows: PRELOADED.map(i => CHAIN.get(i)).flatten(),
    images: PRELOADED,
    layers: PRELOADED.map(i => CHAIN.get(i).map(b => { image: i, blob: b })).flatten(),
    leases: Map(),
    shared: BLOBS.mapBy(_ => Set()),
    exclusive: BLOBS.mapBy(_ => Set()),
    creators: CREATIONS.mapBy(_ => NotStarted),
    deleters: DELETIONS.mapBy(_ => Queued),
    boots: BOOTS.keys().mapBy(_ => Off),
    probedMissing: Set(),
    now: 0,
  }

  action create = {
    nondet i = CREATIONS.oneOf()
    match world.creators.get(i) {
      | NotStarted => all { DERIVED_FROM.get(i).subseteq(world.images), world' = publish(world, i) }
      | Published(p) => all {
          world.exclusive.get(PUBLISHES.get(i)) == Set(),
          world.blobRows.contains(PUBLISHES.get(i)) or world.shared.get(PUBLISHES.get(i)) == Set(),
          world' = back(world, i, p.created),
        }
      | Backed(p) => all {
          parents(i).forall(b => world.exclusive.get(b) == Set()),
          world' = record(world, i, p.created),
        }
      | Recorded => all { false, world' = world }
      | Rejected => all { false, world' = world }
    }
  }

  action delete = {
    nondet i = DELETIONS.oneOf()
    nondet b = BLOBS.oneOf()
    match world.deleters.get(i) {
      | Queued => world' = forget(world, i)
      | Dropping(d) =>
          if (d.holding == Set()) all {
            d.todo.contains(b),
            unlocked(world, b),
            world' = dropLock(world, i, d.todo, b),
          } else if (not(d.unlinked)) all {
            d.holding.contains(b),
            world' = dropUnlink(world, i, d.todo, b),
          } else all {
            d.holding.contains(b),
            any {
              world' = dropCommit(world, i, d.todo, b),
              all { DROPS_MAY_FAIL, world' = dropAbort(world, i, d.todo, b) },
            },
          }
      | InUse => all { false, world' = world }
      | Unknown => all { false, world' = world }
    }
  }

  action boot = {
    nondet v = BOOTS.keys().oneOf()
    any {
      match world.boots.get(v) {
        | Off => world' = if (LEASES_WIRED) lease(world, v) else resolve(world, v)
        | Leased => world' = resolve(world, v)
        | Resolved(chain) => world' = mount(world, v, chain)
        | Mounted(_) => world' = stop(world, v)
        | Stopped => all { false, world' = world }
        | Failed => all { false, world' = world }
      },
      all {
        LEASES_WIRED,
        holdsImage(world.boots.get(v)),
        world' = heartbeat(world, v),
      },
    }
  }

  action collect = {
    nondet b = BLOBS.oneOf()
    all {
      GC_RUNS,
      any {
        all {
          world.blobRows.contains(b),
          not(world.files.contains(b)),
          world' = { ...world, probedMissing: world.probedMissing.union(Set(b)) },
        },
        all {
          world.probedMissing.contains(b),
          unlocked(world, b),
          world' = prune(world, b),
        },
      },
    }
  }

  action tick = all {
    tickAllowed(world),
    world' = { ...world, now: world.now + 1 },
  }

  action step = any { create, delete, boot, collect, tick }

  invariant layersHaveRows = world.layers.forall(l => world.blobRows.contains(l.blob))

  invariant layersHaveFiles = world.layers.forall(l => world.files.contains(l.blob))

  invariant mountedChainsPresent =
    BOOTS.keys().forall(v => match world.boots.get(v) {
      | Mounted(chain) => chain.subseteq(world.files)
      | _ => true
    })

  invariant writersExcludeReaders =
    BLOBS.forall(b =>
      world.exclusive.get(b).size() <= 1 and
      (world.exclusive.get(b) == Set() or world.shared.get(b) == Set()))

  observation everyDeletionSettles =
    DELETIONS.forall(i => match world.deleters.get(i) {
      | Queued => false
      | Dropping(d) => d.todo == Set()
      | _ => true
    })

  observation everyBootMounts =
    BOOTS.keys().forall(v => match world.boots.get(v) {
      | Mounted(_) => true
      | _ => false
    })

  observation everyCreationRecords = CREATIONS.forall(i => world.creators.get(i) == Recorded)
}

module image_store_as_built {
  import image_store(
    BLOBS = Set("base"),
    CHAIN = Map("img" -> Set("base")),
    PUBLISHES = Map("img" -> "base"),
    DERIVED_FROM = Map("img" -> Set()),
    PRELOADED = Set("img"),
    CREATIONS = Set(),
    DELETIONS = Set("img"),
    BOOTS = Map("vm" -> "img"),
    LEASES_WIRED = false,
    HEARTBEATS_TIMELY = true,
    GC_RUNS = false,
    DROPS_MAY_FAIL = false,
    LEASE_TTL = 2,
    MAX_TIME = 3
  ).*
}

module image_store_leased {
  import image_store(
    BLOBS = Set("base"),
    CHAIN = Map("img" -> Set("base")),
    PUBLISHES = Map("img" -> "base"),
    DERIVED_FROM = Map("img" -> Set()),
    PRELOADED = Set("img"),
    CREATIONS = Set(),
    DELETIONS = Set("img"),
    BOOTS = Map("vm" -> "img"),
    LEASES_WIRED = true,
    HEARTBEATS_TIMELY = true,
    GC_RUNS = false,
    DROPS_MAY_FAIL = false,
    LEASE_TTL = 2,
    MAX_TIME = 3
  ).*
}

module image_store_unfenced {
  import image_store(
    BLOBS = Set("base"),
    CHAIN = Map("img" -> Set("base")),
    PUBLISHES = Map("img" -> "base"),
    DERIVED_FROM = Map("img" -> Set()),
    PRELOADED = Set("img"),
    CREATIONS = Set(),
    DELETIONS = Set("img"),
    BOOTS = Map("vm" -> "img"),
    LEASES_WIRED = true,
    HEARTBEATS_TIMELY = false,
    GC_RUNS = false,
    DROPS_MAY_FAIL = false,
    LEASE_TTL = 2,
    MAX_TIME = 3
  ).*
}

module image_store_recreate {
  import image_store(
    BLOBS = Set("base"),
    CHAIN = Map("img" -> Set("base")),
    PUBLISHES = Map("img" -> "base"),
    DERIVED_FROM = Map("img" -> Set()),
    PRELOADED = Set("img"),
    CREATIONS = Set("img"),
    DELETIONS = Set("img"),
    BOOTS = Map("vm" -> "img"),
    LEASES_WIRED = true,
    HEARTBEATS_TIMELY = true,
    GC_RUNS = true,
    DROPS_MAY_FAIL = true,
    LEASE_TTL = 2,
    MAX_TIME = 2
  ).*
}

module image_store_fork_vs_delete {
  import image_store(
    BLOBS = Set("base", "delta"),
    CHAIN = Map("img" -> Set("base"), "fork" -> Set("base", "delta")),
    PUBLISHES = Map("img" -> "base", "fork" -> "delta"),
    DERIVED_FROM = Map("img" -> Set(), "fork" -> Set("img")),
    PRELOADED = Set("img"),
    CREATIONS = Set("fork"),
    DELETIONS = Set("img", "fork"),
    BOOTS = Map("vm" -> "fork"),
    LEASES_WIRED = true,
    HEARTBEATS_TIMELY = true,
    GC_RUNS = true,
    DROPS_MAY_FAIL = false,
    LEASE_TTL = 2,
    MAX_TIME = 2
  ).*
}

module image_store_failed_drop {
  import image_store(
    BLOBS = Set("base", "delta"),
    CHAIN = Map("img" -> Set("base"), "fork" -> Set("base", "delta")),
    PUBLISHES = Map("img" -> "base", "fork" -> "delta"),
    DERIVED_FROM = Map("img" -> Set(), "fork" -> Set("img")),
    PRELOADED = Set("img"),
    CREATIONS = Set("fork"),
    DELETIONS = Set("img", "fork"),
    BOOTS = Map("vm" -> "fork"),
    LEASES_WIRED = true,
    HEARTBEATS_TIMELY = true,
    GC_RUNS = true,
    DROPS_MAY_FAIL = true,
    LEASE_TTL = 2,
    MAX_TIME = 2
  ).*
}

module image_store_shared_delta {
  import image_store(
    BLOBS = Set("base1", "base2", "delta"),
    CHAIN = Map(
      "img1" -> Set("base1"),
      "img2" -> Set("base2"),
      "fork1" -> Set("base1", "delta"),
      "fork2" -> Set("base2", "delta")
    ),
    PUBLISHES = Map("img1" -> "base1", "img2" -> "base2", "fork1" -> "delta", "fork2" -> "delta"),
    DERIVED_FROM = Map("img1" -> Set(), "img2" -> Set(), "fork1" -> Set("img1"), "fork2" -> Set("img2")),
    PRELOADED = Set("img1", "img2"),
    CREATIONS = Set("fork1", "fork2"),
    DELETIONS = Set("img1"),
    BOOTS = Map(),
    LEASES_WIRED = true,
    HEARTBEATS_TIMELY = true,
    GC_RUNS = false,
    DROPS_MAY_FAIL = false,
    LEASE_TTL = 2,
    MAX_TIME = 0
  ).*
}
