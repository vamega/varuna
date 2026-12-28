-------------------------- MODULE BlockingOpPool --------------------------
\* @provenance: commit=c932d447 files=[src/io/posix_file_pool.zig] symbols=[BlockingOpPool.workerFn,BlockingOpPool.closeFd,BlockingOpPool.unmapFd,BlockingOpPool.cancelPendingAt,BlockingOpPool.waitForOlder,BlockingOpPool.waitUntilUnused]
\* Models concurrent worker threads executing mmap syncs, resizes (which drop an
\* old mapping), standalone unmaps, queued cancellations, and fd closes on a
\* descriptor that can be reused by the OS once closed.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    WORKERS,        \* e.g. {1, 2, 3}
    MAPS,           \* e.g. {1, 2} (distinct mapping addresses)
    MAX_OPS,        \* bound on submitted ops to keep state space finite
    MODE            \* "fix_ordered" | "bug_register_after_wait" | "bug_wait_all_deadlock" | "bug_cancel_unmaps_early"

VARIABLES
    \* Descriptor and mapping liveness
    fd_open,            \* BOOLEAN (whether the descriptor is currently open in the OS)
    close_submitted,    \* BOOLEAN (whether the caller has already called closeFd for this fd)
    fd_gen,             \* Nat (increments on close to detect stale-fd access)
    active_map,         \* MAPS \cup {0} (currently installed mapping for fd)
    map_alive,          \* [MAPS -> BOOLEAN] (whether virtual address m is still mapped)
    next_map,           \* 1..(Cardinality(MAPS) + 1)
    ops_submitted,      \* 0..MAX_OPS

    \* Shared pool queue (guarded by pending_mutex in Zig)
    \* Each element is a record: [kind, map, gen, has_cb]
    \*   kind \in {"msync", "resize", "unmap", "close"}
    pending,            \* Seq(OpRecord)
    taken_total,        \* Nat (monotonic ticket counter)

    \* Per-worker state
    w_pc,               \* [WORKERS -> {"idle", "wait_older", "wait_unused", "exec"}]
    w_op,               \* [WORKERS -> OpRecord \cup {NoOp}]
    w_order,            \* [WORKERS -> Nat]
    running_fd,         \* [WORKERS -> BOOLEAN] (models running_fds[w].has(fd))
    running_order,      \* [WORKERS -> Nat]     (models running_order[w])

    \* Fault latches
    uaf_map_fault,      \* BOOLEAN: msync executed on an unmapped region
    stale_fd_fault,     \* BOOLEAN: resize/msync executed after fd was closed/reused
    double_unmap_fault  \* BOOLEAN: same mapping unmapped twice

NoOp == [kind |-> "none", map |-> 0, gen |-> 0, has_cb |-> FALSE]

vars == <<
    fd_open, close_submitted, fd_gen, active_map, map_alive, next_map, ops_submitted,
    pending, taken_total,
    w_pc, w_op, w_order, running_fd, running_order,
    uaf_map_fault, stale_fd_fault, double_unmap_fault
>>

-----------------------------------------------------------------------------
(* Helpers matching src/io/posix_file_pool.zig:470-497 *)

IsRunningOn == \E w \in WORKERS : running_fd[w]

IsOlderRunningOn(ord) ==
    \E w \in WORKERS : running_fd[w] /\ running_order[w] < ord

IsOtherRunningOn(self_w) ==
    \E w \in WORKERS : w /= self_w /\ running_fd[w]

HasQueuedOnFd == Len(pending) > 0

AllWorkersIdle == \A w \in WORKERS : w_pc[w] = "idle"

\* Cancel every queued entry with a callback (closeFd lines 435-443):
\* resize entries with a mapping to drop become .unmap in place; others are removed.
RECURSIVE CancelQueued(_)
CancelQueued(seq) ==
    IF Len(seq) = 0 THEN <<>>
    ELSE LET h == Head(seq)
             t == CancelQueued(Tail(seq))
         IN IF ~h.has_cb THEN <<h>> \o t
            ELSE IF h.kind = "resize" /\ h.map /= 0
            THEN <<[kind |-> "unmap", map |-> h.map, gen |-> h.gen, has_cb |-> FALSE]>> \o t
            ELSE t

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ fd_open = TRUE
    /\ close_submitted = FALSE
    /\ fd_gen = 1
    /\ active_map = 1
    /\ map_alive = [m \in MAPS |-> m = 1]
    /\ next_map = 2
    /\ ops_submitted = 0
    /\ pending = <<>>
    /\ taken_total = 0
    /\ w_pc = [w \in WORKERS |-> "idle"]
    /\ w_op = [w \in WORKERS |-> NoOp]
    /\ w_order = [w \in WORKERS |-> 0]
    /\ running_fd = [w \in WORKERS |-> FALSE]
    /\ running_order = [w \in WORKERS |-> 0]
    /\ uaf_map_fault = FALSE
    /\ stale_fd_fault = FALSE
    /\ double_unmap_fault = FALSE

-----------------------------------------------------------------------------
(* Main-thread submissions *)

\* Submit an msync on the currently installed mapping (epoll_mmap_io / kqueue_mmap_io)
SubmitMsync ==
    /\ fd_open
    /\ ~close_submitted
    /\ active_map /= 0
    /\ ops_submitted < MAX_OPS
    /\ pending' = Append(pending, [kind |-> "msync", map |-> active_map, gen |-> fd_gen, has_cb |-> TRUE])
    /\ ops_submitted' = ops_submitted + 1
    /\ UNCHANGED <<fd_open, close_submitted, fd_gen, active_map, map_alive, next_map, taken_total,
                   w_pc, w_op, w_order, running_fd, running_order,
                   uaf_map_fault, stale_fd_fault, double_unmap_fault>>

\* Submit a resize that takes ownership of dropping active_map and installs a fresh mapping (or 0)
SubmitResize ==
    /\ fd_open
    /\ ~close_submitted
    /\ active_map /= 0
    /\ ops_submitted < MAX_OPS
    /\ pending' = Append(pending, [kind |-> "resize", map |-> active_map, gen |-> fd_gen, has_cb |-> TRUE])
    /\ active_map' = IF next_map \in MAPS THEN next_map ELSE 0
    /\ map_alive' = IF next_map \in MAPS THEN [map_alive EXCEPT ![next_map] = TRUE] ELSE map_alive
    /\ next_map' = IF next_map \in MAPS THEN next_map + 1 ELSE next_map
    /\ ops_submitted' = ops_submitted + 1
    /\ UNCHANGED <<fd_open, close_submitted, fd_gen, taken_total,
                   w_pc, w_op, w_order, running_fd, running_order,
                   uaf_map_fault, stale_fd_fault, double_unmap_fault>>

\* Standalone unmapFd (installing a larger mapping while dropping the smaller one)
SubmitUnmap ==
    /\ fd_open
    /\ ~close_submitted
    /\ active_map /= 0
    /\ next_map \in MAPS
    /\ ops_submitted < MAX_OPS
    /\ pending' = Append(pending, [kind |-> "unmap", map |-> active_map, gen |-> fd_gen, has_cb |-> FALSE])
    /\ active_map' = next_map
    /\ map_alive' = [map_alive EXCEPT ![next_map] = TRUE]
    /\ next_map' = next_map + 1
    /\ ops_submitted' = ops_submitted + 1
    /\ UNCHANGED <<fd_open, close_submitted, fd_gen, taken_total,
                   w_pc, w_op, w_order, running_fd, running_order,
                   uaf_map_fault, stale_fd_fault, double_unmap_fault>>

\* Cancel one queued op with callback (tryCancelPending, posix_file_pool.zig:576-586)
TryCancelPending(idx) ==
    /\ idx \in 1..Len(pending)
    /\ pending[idx].has_cb
    /\ LET entry == pending[idx]
           prefix == SubSeq(pending, 1, idx - 1)
           suffix == SubSeq(pending, idx + 1, Len(pending))
       IN
       IF entry.kind = "resize" /\ entry.map /= 0
       THEN IF MODE = "bug_cancel_unmaps_early"
            \* Historical bug: orderedRemove + immediate executeUnmap(mapping) under older msync!
            THEN /\ pending' = prefix \o suffix
                 /\ double_unmap_fault' = (double_unmap_fault \/ ~map_alive[entry.map])
                 /\ map_alive' = [map_alive EXCEPT ![entry.map] = FALSE]
            ELSE /\ pending' = prefix \o <<[kind |-> "unmap", map |-> entry.map, gen |-> entry.gen, has_cb |-> FALSE]>> \o suffix
                 /\ UNCHANGED <<map_alive, double_unmap_fault>>
       ELSE /\ pending' = prefix \o suffix
            /\ UNCHANGED <<map_alive, double_unmap_fault>>
    /\ UNCHANGED <<fd_open, close_submitted, fd_gen, active_map, next_map, ops_submitted,
                   taken_total, w_pc, w_op, w_order, running_fd, running_order,
                   uaf_map_fault, stale_fd_fault>>

\* closeFd (queued path, posix_file_pool.zig:432-448): cancels queued ops and appends .close
SubmitClose ==
    /\ fd_open
    /\ ~close_submitted
    /\ ops_submitted < MAX_OPS
    /\ close_submitted' = TRUE
    /\ pending' = Append(CancelQueued(pending), [kind |-> "close", map |-> active_map, gen |-> fd_gen, has_cb |-> FALSE])
    /\ active_map' = 0
    /\ ops_submitted' = ops_submitted + 1
    /\ UNCHANGED <<fd_open, fd_gen, map_alive, next_map, taken_total,
                   w_pc, w_op, w_order, running_fd, running_order,
                   uaf_map_fault, stale_fd_fault, double_unmap_fault>>

-----------------------------------------------------------------------------
(* Worker transitions (workerFn, posix_file_pool.zig:594-652) *)

WorkerTake(w) ==
    /\ w_pc[w] = "idle"
    /\ Len(pending) > 0
    /\ LET entry == Head(pending)
           ord == taken_total + 1
       IN
       /\ pending' = Tail(pending)
       /\ taken_total' = ord
       /\ w_op' = [w_op EXCEPT ![w] = entry]
       /\ w_order' = [w_order EXCEPT ![w] = ord]
       /\ IF entry.kind = "close"
          THEN /\ w_pc' = [w_pc EXCEPT ![w] = "wait_unused"]
               /\ UNCHANGED <<running_fd, running_order>>
          ELSE IF entry.kind = "unmap"
          THEN /\ w_pc' = [w_pc EXCEPT ![w] = "wait_older"]
               /\ UNCHANGED <<running_fd, running_order>>
          ELSE IF entry.kind = "resize"
          THEN IF MODE = "bug_register_after_wait"
               \* Historical bug: wait FIRST, register in running_fds AFTER -> close overtakes!
               THEN /\ w_pc' = [w_pc EXCEPT ![w] = "wait_older"]
                    /\ UNCHANGED <<running_fd, running_order>>
               ELSE \* fix_ordered / bug_wait_all_deadlock: register BEFORE waiting
                    /\ w_pc' = [w_pc EXCEPT ![w] = "wait_older"]
                    /\ running_fd' = [running_fd EXCEPT ![w] = TRUE]
                    /\ running_order' = [running_order EXCEPT ![w] = ord]
          ELSE \* msync: register and run immediately
               /\ w_pc' = [w_pc EXCEPT ![w] = "exec"]
               /\ running_fd' = [running_fd EXCEPT ![w] = TRUE]
               /\ running_order' = [running_order EXCEPT ![w] = ord]
    /\ UNCHANGED <<fd_open, close_submitted, fd_gen, active_map, map_alive, next_map, ops_submitted,
                   uaf_map_fault, stale_fd_fault, double_unmap_fault>>

\* Finish waitForOlder (posix_file_pool.zig:488-497)
WorkerFinishWaitOlder(w) ==
    /\ w_pc[w] = "wait_older"
    /\ IF MODE = "bug_wait_all_deadlock" /\ w_op[w].kind = "resize"
       \* Naive "wait until no other worker uses fd" deadlocks two concurrent resizes!
       THEN ~IsOtherRunningOn(w)
       ELSE ~IsOlderRunningOn(w_order[w])
    /\ w_pc' = [w_pc EXCEPT ![w] = "exec"]
    /\ IF MODE = "bug_register_after_wait" /\ w_op[w].kind = "resize"
       THEN /\ running_fd' = [running_fd EXCEPT ![w] = TRUE]
            /\ running_order' = [running_order EXCEPT ![w] = w_order[w]]
       ELSE UNCHANGED <<running_fd, running_order>>
    /\ UNCHANGED <<fd_open, close_submitted, fd_gen, active_map, map_alive, next_map, ops_submitted,
                   pending, taken_total, w_op, w_order,
                   uaf_map_fault, stale_fd_fault, double_unmap_fault>>

\* Finish waitUntilUnused (posix_file_pool.zig:481-483)
WorkerFinishWaitUnused(w) ==
    /\ w_pc[w] = "wait_unused"
    /\ ~IsRunningOn
    /\ w_pc' = [w_pc EXCEPT ![w] = "exec"]
    /\ UNCHANGED <<fd_open, close_submitted, fd_gen, active_map, map_alive, next_map, ops_submitted,
                   pending, taken_total, w_op, w_order, running_fd, running_order,
                   uaf_map_fault, stale_fd_fault, double_unmap_fault>>

\* Execute the operation outside pending_mutex and clear running_fd on completion
WorkerExec(w) ==
    /\ w_pc[w] = "exec"
    /\ LET op == w_op[w]
       IN
       /\ w_pc' = [w_pc EXCEPT ![w] = "idle"]
       /\ w_op' = [w_op EXCEPT ![w] = NoOp]
       /\ running_fd' = [running_fd EXCEPT ![w] = FALSE]
       /\ IF op.kind = "msync"
          THEN /\ uaf_map_fault' = (uaf_map_fault \/ ~map_alive[op.map])
               /\ stale_fd_fault' = (stale_fd_fault \/ ~fd_open \/ fd_gen /= op.gen)
               /\ UNCHANGED <<fd_open, fd_gen, map_alive, double_unmap_fault>>
          ELSE IF op.kind = "resize"
          THEN /\ stale_fd_fault' = (stale_fd_fault \/ ~fd_open \/ fd_gen /= op.gen)
               /\ double_unmap_fault' = (double_unmap_fault \/ (op.map /= 0 /\ ~map_alive[op.map]))
               /\ map_alive' = IF op.map /= 0 THEN [map_alive EXCEPT ![op.map] = FALSE] ELSE map_alive
               /\ UNCHANGED <<fd_open, fd_gen, uaf_map_fault>>
          ELSE IF op.kind = "unmap"
          THEN /\ double_unmap_fault' = (double_unmap_fault \/ ~map_alive[op.map])
               /\ map_alive' = [map_alive EXCEPT ![op.map] = FALSE]
               /\ UNCHANGED <<fd_open, fd_gen, uaf_map_fault, stale_fd_fault>>
          ELSE \* close / mmap_close: unmap active mapping (if any) and close fd
               /\ double_unmap_fault' = (double_unmap_fault \/ (op.map /= 0 /\ ~map_alive[op.map]))
               /\ map_alive' = IF op.map /= 0 THEN [map_alive EXCEPT ![op.map] = FALSE] ELSE map_alive
               /\ fd_open' = FALSE
               /\ fd_gen' = fd_gen + 1
               /\ UNCHANGED <<uaf_map_fault, stale_fd_fault>>
    /\ UNCHANGED <<close_submitted, active_map, next_map, ops_submitted, pending, taken_total, w_order, running_order>>

\* Stutter once everything is idle and no more ops can be submitted (so normal termination != deadlock)
Done ==
    /\ ~HasQueuedOnFd
    /\ AllWorkersIdle
    /\ (ops_submitted = MAX_OPS \/ close_submitted)
    /\ UNCHANGED vars

-----------------------------------------------------------------------------
(* Next-state & Fairness *)

WorkerStep ==
    \E w \in WORKERS :
        WorkerTake(w) \/ WorkerFinishWaitOlder(w) \/ WorkerFinishWaitUnused(w) \/ WorkerExec(w)

Next ==
    \/ SubmitMsync
    \/ SubmitResize
    \/ SubmitUnmap
    \/ \E idx \in 1..MAX_OPS : TryCancelPending(idx)
    \/ SubmitClose
    \/ WorkerStep
    \/ Done

Spec == Init /\ [][Next]_vars
FairSpec == Init /\ [][Next]_vars /\ WF_vars(WorkerStep)

-----------------------------------------------------------------------------
(* Invariants & Liveness *)

TypeOK ==
    /\ fd_open \in BOOLEAN
    /\ close_submitted \in BOOLEAN
    /\ fd_gen \in Nat
    /\ active_map \in MAPS \cup {0}
    /\ map_alive \in [MAPS -> BOOLEAN]
    /\ ops_submitted \in 0..MAX_OPS
    /\ w_pc \in [WORKERS -> {"idle", "wait_older", "wait_unused", "exec"}]
    /\ running_fd \in [WORKERS -> BOOLEAN]
    /\ uaf_map_fault \in BOOLEAN
    /\ stale_fd_fault \in BOOLEAN
    /\ double_unmap_fault \in BOOLEAN

NoUseAfterUnmap ==
    /\ ~uaf_map_fault
    /\ \A w \in WORKERS : (w_pc[w] = "exec" /\ w_op[w].kind = "msync") => map_alive[w_op[w].map]

NoStaleFdAccess == ~stale_fd_fault

NoDoubleUnmap == ~double_unmap_fault

\* Once closed and all workers finish, every mapping has been unmapped (no leak)
NoMappingLeakAfterClose ==
    (~fd_open /\ ~HasQueuedOnFd /\ AllWorkersIdle) => \A m \in MAPS : ~map_alive[m]

\* Liveness: any queued or active work eventually drains (no worker deadlock)
WorkDrains ==
    (HasQueuedOnFd \/ ~AllWorkersIdle) ~> (~HasQueuedOnFd /\ AllWorkersIdle)

=============================================================================
