--------------------------- MODULE RpcClientSlot ---------------------------
\* @provenance: commit=c932d447 files=[src/rpc/server.zig] symbols=[ApiClient,ApiServer.closeClient,ApiServer.cancelPause,ApiServer.releaseClient,ApiServer.closeListener,ApiServer.deinit]
EXTENDS Naturals, FiniteSets

CONSTANTS
    SLOTS,      \* e.g. {1, 2}
    MAX_GEN,    \* e.g. 2 or 3 (allows slot reuse across multiple client generations)
    MODE        \* "main_bug" | "bug_no_cancel_pause" | "fix_slab"

VARIABLES
    \* Per-ApiClient slot state (src/rpc/server.zig)
    state,              \* [SLOTS -> {"free", "open", "closing"}]
    fd_open,            \* [SLOTS -> BOOLEAN]
    recv_in_flight,     \* [SLOTS -> BOOLEAN]
    send_in_flight,     \* [SLOTS -> BOOLEAN]
    pause_in_flight,    \* [SLOTS -> BOOLEAN]
    cancel_in_flight,   \* [SLOTS -> BOOLEAN] (4th ClientOp: cancel_op in server.zig:944)
    pause_cancelled,    \* [SLOTS -> BOOLEAN] (required for PauseCqe to drain during deinit)
    slot_gen,           \* [SLOTS -> 0..MAX_GEN]
    op_recv_gen,        \* [SLOTS -> 0..MAX_GEN]
    op_send_gen,        \* [SLOTS -> 0..MAX_GEN]
    op_pause_gen,       \* [SLOTS -> 0..MAX_GEN]
    op_corrupted,       \* [SLOTS -> BOOLEAN] (main_bug: client.* = .{} wiped in-flight ClientOp)
    buf_alive,          \* [SLOTS -> BOOLEAN] (recv_buf / header_buf / owned_body / stream)

    \* Server-level state
    ops_in_flight,      \* Nat (ApiServer.ops_in_flight)
    listener_open,      \* BOOLEAN
    deiniting,          \* BOOLEAN
    deinit_done,        \* BOOLEAN

    \* Safety fault latches
    uaf_fault,              \* BOOLEAN
    reset_in_flight_fault,  \* BOOLEAN
    double_close_fault      \* BOOLEAN

vars == <<
    state, fd_open, recv_in_flight, send_in_flight, pause_in_flight,
    cancel_in_flight, pause_cancelled, slot_gen, op_recv_gen, op_send_gen,
    op_pause_gen, op_corrupted, buf_alive,
    ops_in_flight, listener_open, deiniting, deinit_done,
    uaf_fault, reset_in_flight_fault, double_close_fault
>>

-----------------------------------------------------------------------------
(* Helpers *)

UsesSlab == MODE \in {"fix_slab", "bug_no_cancel_pause"}

SlotOps(s) ==
    (IF recv_in_flight[s] THEN 1 ELSE 0)
  + (IF send_in_flight[s] THEN 1 ELSE 0)
  + (IF pause_in_flight[s] THEN 1 ELSE 0)
  + (IF cancel_in_flight[s] THEN 1 ELSE 0)

TotalSlotOps ==
    LET RECURSIVE Sum(_)
        Sum(S) == IF S = {} THEN 0
                  ELSE LET x == CHOOSE y \in S : TRUE
                       IN SlotOps(x) + Sum(S \ {x})
    IN Sum(SLOTS)

AnyOpInFlight(s) ==
    recv_in_flight[s] \/ send_in_flight[s] \/ pause_in_flight[s] \/ cancel_in_flight[s]

IsLiveClient(s, gen) ==
    /\ slot_gen[s] = gen
    /\ fd_open[s]
    /\ (IF UsesSlab THEN state[s] = "open" ELSE TRUE)

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ state = [s \in SLOTS |-> "free"]
    /\ fd_open = [s \in SLOTS |-> FALSE]
    /\ recv_in_flight = [s \in SLOTS |-> FALSE]
    /\ send_in_flight = [s \in SLOTS |-> FALSE]
    /\ pause_in_flight = [s \in SLOTS |-> FALSE]
    /\ cancel_in_flight = [s \in SLOTS |-> FALSE]
    /\ pause_cancelled = [s \in SLOTS |-> FALSE]
    /\ slot_gen = [s \in SLOTS |-> 0]
    /\ op_recv_gen = [s \in SLOTS |-> 0]
    /\ op_send_gen = [s \in SLOTS |-> 0]
    /\ op_pause_gen = [s \in SLOTS |-> 0]
    /\ op_corrupted = [s \in SLOTS |-> FALSE]
    /\ buf_alive = [s \in SLOTS |-> FALSE]
    /\ ops_in_flight = 0
    /\ listener_open = TRUE
    /\ deiniting = FALSE
    /\ deinit_done = FALSE
    /\ uaf_fault = FALSE
    /\ reset_in_flight_fault = FALSE
    /\ double_close_fault = FALSE

-----------------------------------------------------------------------------
(* Actions *)

\* 1. AcceptClient: apiAcceptComplete allocates a slot and submits initial recv_op
\* (setsockopt TCP_NODELAY / submitRecv) (src/rpc/server.zig:344-373)
AcceptClient(s) ==
    /\ ~deiniting
    /\ listener_open
    /\ slot_gen[s] < MAX_GEN
    \* main_bug: checks only `client.fd < 0`!
    \* fix_slab: checks `state[s] = "free"` (skips "open" AND "closing")!
    /\ IF MODE = "main_bug" THEN ~fd_open[s] ELSE state[s] = "free"
    /\ LET new_gen == slot_gen[s] + 1
           rearm_conflict == recv_in_flight[s]
       IN
       /\ slot_gen' = [slot_gen EXCEPT ![s] = new_gen]
       /\ state' = [state EXCEPT ![s] = "open"]
       /\ fd_open' = [fd_open EXCEPT ![s] = TRUE]
       /\ buf_alive' = [buf_alive EXCEPT ![s] = TRUE]
       /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = TRUE]
       /\ op_recv_gen' = [op_recv_gen EXCEPT ![s] = new_gen]
       /\ ops_in_flight' = ops_in_flight + 1
       /\ reset_in_flight_fault' = (reset_in_flight_fault \/ rearm_conflict)
    /\ UNCHANGED <<
        send_in_flight, pause_in_flight, cancel_in_flight, pause_cancelled,
        op_send_gen, op_pause_gen, op_corrupted,
        listener_open, deiniting, deinit_done,
        uaf_fault, double_close_fault
       >>

\* 2. RecvCqe: apiNoDelayComplete / apiRecvComplete (src/rpc/server.zig:378-439)
\* Outcome when live:
\*   "more_recv"   -> submitRecv (partial HTTP request / post-nodelay)
\*   "start_send"  -> sendResponse -> submitSend
\*   "start_pause" -> response.again -> submitPause
\*   "outside_io"  -> deferred request queued (0 ops in flight while .open!)
\*   "eof_close"   -> EOF / error -> closeClient
RecvCqe(s, outcome) ==
    /\ recv_in_flight[s]
    \* In main_bug, a corrupted ClientOp (wiped by client.* = .{}) cannot safely complete;
    \* its userdata is undefined so ops_in_flight is permanently stranded!
    /\ ~op_corrupted[s]
    /\ LET gen == op_recv_gen[s]
           live == IsLiveClient(s, gen) /\ ~deiniting
           bad_uaf == ~buf_alive[s]
       IN
       /\ uaf_fault' = (uaf_fault \/ bad_uaf)
       /\ IF ~live
          THEN \* Stale / closing / deiniting CQE
               /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = FALSE]
               /\ ops_in_flight' = ops_in_flight - 1
               /\ IF UsesSlab /\ state[s] = "closing"
                     /\ ~send_in_flight[s] /\ ~pause_in_flight[s] /\ ~cancel_in_flight[s]
                  THEN \* Last op drained on closing slot: safely reset & free buffers!
                       /\ state' = [state EXCEPT ![s] = "free"]
                       /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                       /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
                  ELSE UNCHANGED <<state, buf_alive, pause_cancelled>>
               /\ UNCHANGED <<fd_open, send_in_flight, pause_in_flight, cancel_in_flight,
                              op_recv_gen, op_send_gen, op_pause_gen,
                              reset_in_flight_fault, double_close_fault>>
          ELSE IF outcome = "more_recv"
          THEN /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = TRUE]
               /\ op_recv_gen' = [op_recv_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ UNCHANGED <<state, fd_open, send_in_flight, pause_in_flight, cancel_in_flight,
                              pause_cancelled, op_send_gen, op_pause_gen, buf_alive,
                              reset_in_flight_fault, double_close_fault>>
          ELSE IF outcome = "start_send"
          THEN /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = FALSE]
               /\ send_in_flight' = [send_in_flight EXCEPT ![s] = TRUE]
               /\ op_send_gen' = [op_send_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ reset_in_flight_fault' = (reset_in_flight_fault \/ send_in_flight[s])
               /\ UNCHANGED <<state, fd_open, pause_in_flight, cancel_in_flight, pause_cancelled,
                              op_recv_gen, op_pause_gen, buf_alive, double_close_fault>>
          ELSE IF outcome = "start_pause"
          THEN /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = FALSE]
               /\ pause_in_flight' = [pause_in_flight EXCEPT ![s] = TRUE]
               /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
               /\ op_pause_gen' = [op_pause_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ reset_in_flight_fault' = (reset_in_flight_fault \/ pause_in_flight[s])
               /\ UNCHANGED <<state, fd_open, send_in_flight, cancel_in_flight,
                              op_recv_gen, op_send_gen, buf_alive, double_close_fault>>
          ELSE IF outcome = "outside_io"
          THEN \* Handler deferred outside I/O (server.zig:565,695-701): .open with 0 ops in flight
               /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = FALSE]
               /\ ops_in_flight' = ops_in_flight - 1
               /\ UNCHANGED <<state, fd_open, send_in_flight, pause_in_flight, cancel_in_flight,
                              pause_cancelled, op_recv_gen, op_send_gen, op_pause_gen,
                              buf_alive, reset_in_flight_fault, double_close_fault>>
          ELSE \* outcome = "eof_close": closeClient(s)
               /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = FALSE]
               /\ fd_open' = [fd_open EXCEPT ![s] = FALSE]
               /\ IF MODE = "main_bug"
                  THEN /\ ops_in_flight' = ops_in_flight - 1
                       /\ state' = [state EXCEPT ![s] = "free"]
                       /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                       /\ reset_in_flight_fault' = (reset_in_flight_fault \/ send_in_flight[s] \/ pause_in_flight[s])
                       /\ UNCHANGED <<send_in_flight, pause_in_flight, cancel_in_flight, pause_cancelled,
                                      op_recv_gen, op_send_gen, op_pause_gen, double_close_fault>>
                  ELSE \* slab mode: release only when all remaining ops are idle
                       IF ~send_in_flight[s] /\ ~pause_in_flight[s] /\ ~cancel_in_flight[s]
                       THEN /\ ops_in_flight' = ops_in_flight - 1
                            /\ state' = [state EXCEPT ![s] = "free"]
                            /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                            /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
                            /\ UNCHANGED <<send_in_flight, pause_in_flight, cancel_in_flight,
                                           op_recv_gen, op_send_gen, op_pause_gen,
                                           reset_in_flight_fault, double_close_fault>>
                       ELSE LET issue_cancel == (MODE = "fix_slab") /\ pause_in_flight[s] /\ ~cancel_in_flight[s]
                            IN
                            /\ state' = [state EXCEPT ![s] = "closing"]
                            /\ cancel_in_flight' = [cancel_in_flight EXCEPT ![s] = cancel_in_flight[s] \/ issue_cancel]
                            /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = pause_cancelled[s] \/ issue_cancel]
                            /\ ops_in_flight' = ops_in_flight - 1 + (IF issue_cancel THEN 1 ELSE 0)
                            /\ UNCHANGED <<buf_alive, send_in_flight, pause_in_flight,
                                           op_recv_gen, op_send_gen, op_pause_gen,
                                           reset_in_flight_fault, double_close_fault>>
    /\ UNCHANGED <<slot_gen, op_corrupted, listener_open, deiniting, deinit_done>>

\* 2b. DispatchDeferred: dispatchDeferredRequests resumes an idle .open slot
DispatchDeferred(s, outcome) ==
    /\ ~deiniting
    /\ state[s] = "open"
    /\ fd_open[s]
    /\ ~AnyOpInFlight(s)
    /\ IF outcome = "start_send"
       THEN /\ send_in_flight' = [send_in_flight EXCEPT ![s] = TRUE]
            /\ op_send_gen' = [op_send_gen EXCEPT ![s] = slot_gen[s]]
            /\ ops_in_flight' = ops_in_flight + 1
            /\ UNCHANGED <<state, fd_open, buf_alive, recv_in_flight, pause_in_flight,
                           cancel_in_flight, pause_cancelled, op_recv_gen, op_pause_gen>>
       ELSE \* close immediately (0 ops in flight -> straight to free)
            /\ fd_open' = [fd_open EXCEPT ![s] = FALSE]
            /\ state' = [state EXCEPT ![s] = "free"]
            /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
            /\ UNCHANGED <<ops_in_flight, recv_in_flight, send_in_flight, pause_in_flight,
                           cancel_in_flight, pause_cancelled, op_recv_gen, op_send_gen, op_pause_gen>>
    /\ UNCHANGED <<slot_gen, op_corrupted, listener_open, deiniting, deinit_done,
                   uaf_fault, reset_in_flight_fault, double_close_fault>>

\* 3. SendCqe: apiSendComplete (src/rpc/server.zig:487-541)
SendCqe(s, outcome) ==
    /\ send_in_flight[s]
    /\ ~op_corrupted[s]
    /\ LET gen == op_send_gen[s]
           live == IsLiveClient(s, gen) /\ ~deiniting
           bad_uaf == ~buf_alive[s]
       IN
       /\ uaf_fault' = (uaf_fault \/ bad_uaf)
       /\ IF ~live
          THEN /\ send_in_flight' = [send_in_flight EXCEPT ![s] = FALSE]
               /\ ops_in_flight' = ops_in_flight - 1
               /\ IF UsesSlab /\ state[s] = "closing"
                     /\ ~recv_in_flight[s] /\ ~pause_in_flight[s] /\ ~cancel_in_flight[s]
                  THEN /\ state' = [state EXCEPT ![s] = "free"]
                       /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                       /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
                  ELSE UNCHANGED <<state, buf_alive, pause_cancelled>>
               /\ UNCHANGED <<fd_open, recv_in_flight, pause_in_flight, cancel_in_flight,
                              op_recv_gen, op_send_gen, op_pause_gen,
                              reset_in_flight_fault, double_close_fault>>
          ELSE IF outcome = "more_send"
          THEN /\ send_in_flight' = [send_in_flight EXCEPT ![s] = TRUE]
               /\ op_send_gen' = [op_send_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ UNCHANGED <<state, fd_open, recv_in_flight, pause_in_flight, cancel_in_flight,
                              pause_cancelled, op_recv_gen, op_pause_gen, buf_alive,
                              reset_in_flight_fault, double_close_fault>>
          ELSE IF outcome = "stream_pause"
          THEN /\ send_in_flight' = [send_in_flight EXCEPT ![s] = FALSE]
               /\ pause_in_flight' = [pause_in_flight EXCEPT ![s] = TRUE]
               /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
               /\ op_pause_gen' = [op_pause_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ reset_in_flight_fault' = (reset_in_flight_fault \/ pause_in_flight[s])
               /\ UNCHANGED <<state, fd_open, recv_in_flight, cancel_in_flight,
                              op_recv_gen, op_send_gen, buf_alive, double_close_fault>>
          ELSE IF outcome = "keepalive_recv"
          THEN /\ send_in_flight' = [send_in_flight EXCEPT ![s] = FALSE]
               /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = TRUE]
               /\ op_recv_gen' = [op_recv_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ reset_in_flight_fault' = (reset_in_flight_fault \/ recv_in_flight[s])
               /\ UNCHANGED <<state, fd_open, pause_in_flight, cancel_in_flight, pause_cancelled,
                              op_send_gen, op_pause_gen, buf_alive, double_close_fault>>
          ELSE \* outcome = "done_close"
               /\ send_in_flight' = [send_in_flight EXCEPT ![s] = FALSE]
               /\ fd_open' = [fd_open EXCEPT ![s] = FALSE]
               /\ IF MODE = "main_bug"
                  THEN /\ ops_in_flight' = ops_in_flight - 1
                       /\ state' = [state EXCEPT ![s] = "free"]
                       /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                       /\ reset_in_flight_fault' = (reset_in_flight_fault \/ recv_in_flight[s] \/ pause_in_flight[s])
                       /\ UNCHANGED <<recv_in_flight, pause_in_flight, cancel_in_flight, pause_cancelled,
                                      op_recv_gen, op_send_gen, op_pause_gen, double_close_fault>>
                  ELSE IF ~recv_in_flight[s] /\ ~pause_in_flight[s] /\ ~cancel_in_flight[s]
                       THEN /\ ops_in_flight' = ops_in_flight - 1
                            /\ state' = [state EXCEPT ![s] = "free"]
                            /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                            /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
                            /\ UNCHANGED <<recv_in_flight, pause_in_flight, cancel_in_flight,
                                           op_recv_gen, op_send_gen, op_pause_gen,
                                           reset_in_flight_fault, double_close_fault>>
                       ELSE LET issue_cancel == (MODE = "fix_slab") /\ pause_in_flight[s] /\ ~cancel_in_flight[s]
                            IN
                            /\ state' = [state EXCEPT ![s] = "closing"]
                            /\ cancel_in_flight' = [cancel_in_flight EXCEPT ![s] = cancel_in_flight[s] \/ issue_cancel]
                            /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = pause_cancelled[s] \/ issue_cancel]
                            /\ ops_in_flight' = ops_in_flight - 1 + (IF issue_cancel THEN 1 ELSE 0)
                            /\ UNCHANGED <<buf_alive, recv_in_flight, pause_in_flight,
                                           op_recv_gen, op_send_gen, op_pause_gen,
                                           reset_in_flight_fault, double_close_fault>>
    /\ UNCHANGED <<slot_gen, op_corrupted, listener_open, deiniting, deinit_done>>

\* 4. PauseCqe: apiPauseComplete (src/rpc/server.zig:622-634)
\* During deiniting, SimIO's tick() does NOT advance virtual time: a pause timer
\* can only complete once cancelled (`deiniting => pause_cancelled[s]`)!
PauseCqe(s, outcome) ==
    /\ pause_in_flight[s]
    /\ ~op_corrupted[s]
    /\ (deiniting => pause_cancelled[s])
    /\ LET gen == op_pause_gen[s]
           live == IsLiveClient(s, gen) /\ ~deiniting
       IN
       /\ IF ~live
          THEN /\ pause_in_flight' = [pause_in_flight EXCEPT ![s] = FALSE]
               /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
               /\ ops_in_flight' = ops_in_flight - 1
               /\ IF UsesSlab /\ state[s] = "closing"
                     /\ ~recv_in_flight[s] /\ ~send_in_flight[s] /\ ~cancel_in_flight[s]
                  THEN /\ state' = [state EXCEPT ![s] = "free"]
                       /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                  ELSE UNCHANGED <<state, buf_alive>>
               /\ UNCHANGED <<fd_open, recv_in_flight, send_in_flight, cancel_in_flight,
                              op_recv_gen, op_send_gen, op_pause_gen,
                              uaf_fault, reset_in_flight_fault, double_close_fault>>
          ELSE IF outcome = "start_send"
          THEN /\ pause_in_flight' = [pause_in_flight EXCEPT ![s] = FALSE]
               /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
               /\ send_in_flight' = [send_in_flight EXCEPT ![s] = TRUE]
               /\ op_send_gen' = [op_send_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ reset_in_flight_fault' = (reset_in_flight_fault \/ send_in_flight[s])
               /\ UNCHANGED <<state, fd_open, recv_in_flight, cancel_in_flight,
                              op_recv_gen, op_pause_gen, buf_alive,
                              uaf_fault, double_close_fault>>
          ELSE IF outcome = "more_pause"
          THEN /\ pause_in_flight' = [pause_in_flight EXCEPT ![s] = TRUE]
               /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
               /\ op_pause_gen' = [op_pause_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ UNCHANGED <<state, fd_open, recv_in_flight, send_in_flight, cancel_in_flight,
                              op_recv_gen, op_send_gen, buf_alive,
                              uaf_fault, reset_in_flight_fault, double_close_fault>>
          ELSE \* outcome = "close"
               /\ pause_in_flight' = [pause_in_flight EXCEPT ![s] = FALSE]
               /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
               /\ ops_in_flight' = ops_in_flight - 1
               /\ fd_open' = [fd_open EXCEPT ![s] = FALSE]
               /\ IF MODE = "main_bug"
                  THEN /\ state' = [state EXCEPT ![s] = "free"]
                       /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                       /\ reset_in_flight_fault' = (reset_in_flight_fault \/ recv_in_flight[s] \/ send_in_flight[s])
                       /\ UNCHANGED <<recv_in_flight, send_in_flight, cancel_in_flight,
                                      op_recv_gen, op_send_gen, op_pause_gen,
                                      uaf_fault, double_close_fault>>
                  ELSE IF ~recv_in_flight[s] /\ ~send_in_flight[s] /\ ~cancel_in_flight[s]
                       THEN /\ state' = [state EXCEPT ![s] = "free"]
                            /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                            /\ UNCHANGED <<recv_in_flight, send_in_flight, cancel_in_flight,
                                           op_recv_gen, op_send_gen, op_pause_gen,
                                           uaf_fault, reset_in_flight_fault, double_close_fault>>
                       ELSE /\ state' = [state EXCEPT ![s] = "closing"]
                            /\ UNCHANGED <<buf_alive, recv_in_flight, send_in_flight, cancel_in_flight,
                                           op_recv_gen, op_send_gen, op_pause_gen,
                                           uaf_fault, reset_in_flight_fault, double_close_fault>>
    /\ UNCHANGED <<slot_gen, op_corrupted, listener_open, deiniting, deinit_done>>

\* 4b. CancelCqe: apiCancelComplete (src/rpc/server.zig:639-644)
\* Note: may complete either BEFORE or AFTER PauseCqe!
CancelCqe(s) ==
    /\ cancel_in_flight[s]
    /\ ~op_corrupted[s]
    /\ cancel_in_flight' = [cancel_in_flight EXCEPT ![s] = FALSE]
    /\ ops_in_flight' = ops_in_flight - 1
    /\ IF UsesSlab /\ state[s] = "closing"
          /\ ~recv_in_flight[s] /\ ~send_in_flight[s] /\ ~pause_in_flight[s]
       THEN /\ state' = [state EXCEPT ![s] = "free"]
            /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
            /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
       ELSE UNCHANGED <<state, buf_alive, pause_cancelled>>
    /\ UNCHANGED <<fd_open, recv_in_flight, send_in_flight, pause_in_flight,
                   slot_gen, op_recv_gen, op_send_gen, op_pause_gen, op_corrupted,
                   listener_open, deiniting, deinit_done,
                   uaf_fault, reset_in_flight_fault, double_close_fault>>

\* 5. CloseListener: interface lost -> ApiServer.closeListener() (src/rpc/server.zig:210-226)
CloseListener(sync_cqe) ==
    /\ ~deiniting
    /\ listener_open
    /\ listener_open' = FALSE
    /\ IF MODE = "main_bug"
       THEN LET affected == {s \in SLOTS : fd_open[s]}
                has_io(s) == recv_in_flight[s] \/ send_in_flight[s]
                sync_dc == sync_cqe /\ \E s \in affected : has_io(s)
                async_uaf == ~sync_cqe /\ \E s \in affected : has_io(s)
                async_rif == ~sync_cqe /\ \E s \in affected : AnyOpInFlight(s)
                sync_rif == sync_cqe /\ \E s \in affected : pause_in_flight[s]
                sync_drained == IF sync_cqe
                                THEN LET RECURSIVE SumIO(_)
                                         SumIO(S) == IF S = {} THEN 0
                                                     ELSE LET x == CHOOSE y \in S : TRUE
                                                          IN (IF recv_in_flight[x] THEN 1 ELSE 0)
                                                           + (IF send_in_flight[x] THEN 1 ELSE 0)
                                                           + SumIO(S \ {x})
                                     IN SumIO(affected)
                                ELSE 0
            IN
            /\ fd_open' = [s \in SLOTS |-> IF s \in affected THEN FALSE ELSE fd_open[s]]
            /\ state' = [s \in SLOTS |-> IF s \in affected THEN "free" ELSE state[s]]
            /\ buf_alive' = [s \in SLOTS |-> IF s \in affected THEN FALSE ELSE buf_alive[s]]
            /\ recv_in_flight' = [s \in SLOTS |-> IF sync_cqe /\ s \in affected THEN FALSE ELSE recv_in_flight[s]]
            /\ send_in_flight' = [s \in SLOTS |-> IF sync_cqe /\ s \in affected THEN FALSE ELSE send_in_flight[s]]
            /\ ops_in_flight' = ops_in_flight - sync_drained
            /\ op_corrupted' = [s \in SLOTS |->
                                  IF s \in affected /\ (IF sync_cqe THEN pause_in_flight[s] ELSE AnyOpInFlight(s))
                                  THEN TRUE ELSE op_corrupted[s]]
            /\ double_close_fault' = (double_close_fault \/ sync_dc)
            /\ uaf_fault' = (uaf_fault \/ async_uaf)
            /\ reset_in_flight_fault' = (reset_in_flight_fault \/ async_rif \/ sync_rif)
            /\ UNCHANGED <<pause_in_flight, cancel_in_flight, pause_cancelled,
                           slot_gen, op_recv_gen, op_send_gen, op_pause_gen>>
       ELSE \* UsesSlab ("fix_slab" or "bug_no_cancel_pause"):
            \* Set state = "closing" & fd_open = FALSE BEFORE closeSocket!
            \* In fix_slab, submit cancel_op for any in-flight pause_op.
            LET affected == {s \in SLOTS : state[s] = "open"}
                new_recv == [s \in SLOTS |-> IF sync_cqe /\ s \in affected THEN FALSE ELSE recv_in_flight[s]]
                new_send == [s \in SLOTS |-> IF sync_cqe /\ s \in affected THEN FALSE ELSE send_in_flight[s]]
                new_cancel_added(s) == (MODE = "fix_slab") /\ s \in affected /\ pause_in_flight[s] /\ ~cancel_in_flight[s]
                new_cancel == [s \in SLOTS |-> cancel_in_flight[s] \/ new_cancel_added(s)]
                drained == IF sync_cqe
                           THEN LET RECURSIVE SumIO(_)
                                    SumIO(S) == IF S = {} THEN 0
                                                ELSE LET x == CHOOSE y \in S : TRUE
                                                     IN (IF recv_in_flight[x] THEN 1 ELSE 0)
                                                      + (IF send_in_flight[x] THEN 1 ELSE 0)
                                                      + SumIO(S \ {x})
                                IN SumIO(affected)
                           ELSE 0
                cancels_added == LET RECURSIVE SumC(_)
                                     SumC(S) == IF S = {} THEN 0
                                                ELSE LET x == CHOOSE y \in S : TRUE
                                                     IN (IF new_cancel_added(x) THEN 1 ELSE 0) + SumC(S \ {x})
                                 IN SumC(affected)
                still_busy(s) == new_recv[s] \/ new_send[s] \/ pause_in_flight[s] \/ new_cancel[s]
            IN
            /\ fd_open' = [s \in SLOTS |-> IF s \in affected THEN FALSE ELSE fd_open[s]]
            /\ recv_in_flight' = new_recv
            /\ send_in_flight' = new_send
            /\ cancel_in_flight' = new_cancel
            /\ ops_in_flight' = ops_in_flight - drained + cancels_added
            /\ pause_cancelled' = [s \in SLOTS |->
                                     IF new_cancel_added(s)
                                     THEN TRUE
                                     ELSE IF s \in affected /\ ~still_busy(s)
                                     THEN FALSE
                                     ELSE pause_cancelled[s]]
            /\ state' = [s \in SLOTS |->
                           IF s \in affected
                           THEN (IF still_busy(s) THEN "closing" ELSE "free")
                           ELSE state[s]]
            /\ buf_alive' = [s \in SLOTS |->
                               IF s \in affected /\ ~still_busy(s)
                               THEN FALSE
                               ELSE buf_alive[s]]
            /\ UNCHANGED <<pause_in_flight, slot_gen, op_recv_gen, op_send_gen, op_pause_gen,
                           op_corrupted, uaf_fault, reset_in_flight_fault, double_close_fault>>
    /\ UNCHANGED <<deiniting, deinit_done>>

\* 6. ReopenListener: interface returns -> checkListeners opens listener again
ReopenListener ==
    /\ ~deiniting
    /\ ~listener_open
    /\ listener_open' = TRUE
    /\ UNCHANGED <<
        state, fd_open, recv_in_flight, send_in_flight, pause_in_flight,
        cancel_in_flight, pause_cancelled, slot_gen, op_recv_gen, op_send_gen,
        op_pause_gen, op_corrupted, buf_alive,
        ops_in_flight, deiniting, deinit_done,
        uaf_fault, reset_in_flight_fault, double_close_fault
       >>

\* 7. ServerDeinit: ApiServer.deinit() begins shutdown (src/rpc/server.zig:229-260)
\* sync_cqe models backends where closeSocket dispatches recv/send CQEs inline.
ServerDeinit(sync_cqe) ==
    /\ ~deiniting
    /\ deiniting' = TRUE
    /\ listener_open' = FALSE
    /\ IF MODE = "main_bug"
       THEN LET affected == {s \in SLOTS : fd_open[s]}
                drained == IF sync_cqe
                           THEN LET RECURSIVE SumIO(_)
                                    SumIO(S) == IF S = {} THEN 0
                                                ELSE LET x == CHOOSE y \in S : TRUE
                                                     IN (IF recv_in_flight[x] THEN 1 ELSE 0)
                                                      + (IF send_in_flight[x] THEN 1 ELSE 0)
                                                      + SumIO(S \ {x})
                                IN SumIO(affected)
                           ELSE 0
            IN
            /\ fd_open' = [s \in SLOTS |-> FALSE]
            /\ recv_in_flight' = [s \in SLOTS |-> IF sync_cqe /\ s \in affected THEN FALSE ELSE recv_in_flight[s]]
            /\ send_in_flight' = [s \in SLOTS |-> IF sync_cqe /\ s \in affected THEN FALSE ELSE send_in_flight[s]]
            /\ ops_in_flight' = ops_in_flight - drained
            /\ UNCHANGED <<state, pause_in_flight, cancel_in_flight, pause_cancelled,
                           slot_gen, op_recv_gen, op_send_gen, op_pause_gen,
                           op_corrupted, buf_alive, deinit_done,
                           uaf_fault, reset_in_flight_fault, double_close_fault>>
       ELSE \* UsesSlab ("fix_slab" cancels pause_op; "bug_no_cancel_pause" omits cancelPause!)
            LET open_slots == {s \in SLOTS : state[s] = "open"}
                new_recv == [s \in SLOTS |-> IF sync_cqe /\ s \in open_slots THEN FALSE ELSE recv_in_flight[s]]
                new_send == [s \in SLOTS |-> IF sync_cqe /\ s \in open_slots THEN FALSE ELSE send_in_flight[s]]
                new_cancel_added(s) == (MODE = "fix_slab") /\ pause_in_flight[s] /\ ~cancel_in_flight[s] /\ ~pause_cancelled[s]
                new_cancel == [s \in SLOTS |-> cancel_in_flight[s] \/ new_cancel_added(s)]
                drained == IF sync_cqe
                           THEN LET RECURSIVE SumIO(_)
                                    SumIO(S) == IF S = {} THEN 0
                                                ELSE LET x == CHOOSE y \in S : TRUE
                                                     IN (IF recv_in_flight[x] THEN 1 ELSE 0)
                                                      + (IF send_in_flight[x] THEN 1 ELSE 0)
                                                      + SumIO(S \ {x})
                                IN SumIO(open_slots)
                           ELSE 0
                cancels_added == LET RECURSIVE SumC(_)
                                     SumC(S) == IF S = {} THEN 0
                                                ELSE LET x == CHOOSE y \in S : TRUE
                                                     IN (IF new_cancel_added(x) THEN 1 ELSE 0) + SumC(S \ {x})
                                 IN SumC(SLOTS)
                still_busy(s) == new_recv[s] \/ new_send[s] \/ pause_in_flight[s] \/ new_cancel[s]
            IN
            /\ fd_open' = [s \in SLOTS |-> FALSE]
            /\ recv_in_flight' = new_recv
            /\ send_in_flight' = new_send
            /\ cancel_in_flight' = new_cancel
            /\ ops_in_flight' = ops_in_flight - drained + cancels_added
            /\ pause_cancelled' = [s \in SLOTS |-> pause_cancelled[s] \/ new_cancel_added(s)]
            /\ state' = [s \in SLOTS |->
                           IF s \in open_slots
                           THEN (IF still_busy(s) THEN "closing" ELSE "free")
                           ELSE state[s]]
            /\ buf_alive' = [s \in SLOTS |->
                               IF s \in open_slots /\ ~still_busy(s)
                               THEN FALSE
                               ELSE buf_alive[s]]
            /\ UNCHANGED <<pause_in_flight, slot_gen, op_recv_gen, op_send_gen, op_pause_gen,
                           op_corrupted, deinit_done,
                           uaf_fault, reset_in_flight_fault, double_close_fault>>

\* 8. FinishDeinit: while (self.ops_in_flight > 0) loop exits and deinit frees remaining buffers
FinishDeinit ==
    /\ deiniting
    /\ ~deinit_done
    /\ ops_in_flight = 0
    /\ deinit_done' = TRUE
    /\ state' = [s \in SLOTS |-> "free"]
    /\ buf_alive' = [s \in SLOTS |-> FALSE]
    /\ fd_open' = [s \in SLOTS |-> FALSE]
    /\ UNCHANGED <<
        recv_in_flight, send_in_flight, pause_in_flight, cancel_in_flight, pause_cancelled,
        slot_gen, op_recv_gen, op_send_gen, op_pause_gen, op_corrupted,
        ops_in_flight, listener_open, deiniting,
        uaf_fault, reset_in_flight_fault, double_close_fault
       >>

DeinitIdle ==
    /\ deinit_done
    /\ UNCHANGED vars

-----------------------------------------------------------------------------
(* Next-state relation & Fairness *)

DrainStep ==
    \/ \E s \in SLOTS, o \in {"more_recv", "start_send", "start_pause", "outside_io", "eof_close"} :
          deiniting /\ RecvCqe(s, o)
    \/ \E s \in SLOTS, o \in {"more_send", "stream_pause", "keepalive_recv", "done_close"} :
          deiniting /\ SendCqe(s, o)
    \/ \E s \in SLOTS, o \in {"start_send", "more_pause", "close"} :
          deiniting /\ PauseCqe(s, o)
    \/ \E s \in SLOTS : deiniting /\ CancelCqe(s)
    \/ FinishDeinit

Next ==
    \/ \E s \in SLOTS : AcceptClient(s)
    \/ \E s \in SLOTS, o \in {"more_recv", "start_send", "start_pause", "outside_io", "eof_close"} : RecvCqe(s, o)
    \/ \E s \in SLOTS, o \in {"start_send", "close"} : DispatchDeferred(s, o)
    \/ \E s \in SLOTS, o \in {"more_send", "stream_pause", "keepalive_recv", "done_close"} : SendCqe(s, o)
    \/ \E s \in SLOTS, o \in {"start_send", "more_pause", "close"} : PauseCqe(s, o)
    \/ \E s \in SLOTS : CancelCqe(s)
    \/ \E sc \in BOOLEAN : CloseListener(sc)
    \/ ReopenListener
    \/ \E sc \in BOOLEAN : ServerDeinit(sc)
    \/ FinishDeinit
    \/ DeinitIdle

Spec == Init /\ [][Next]_vars
FairSpec == Init /\ [][Next]_vars /\ WF_vars(DrainStep)

-----------------------------------------------------------------------------
(* Safety Invariants *)

TypeOK ==
    /\ state \in [SLOTS -> {"free", "open", "closing"}]
    /\ fd_open \in [SLOTS -> BOOLEAN]
    /\ recv_in_flight \in [SLOTS -> BOOLEAN]
    /\ send_in_flight \in [SLOTS -> BOOLEAN]
    /\ pause_in_flight \in [SLOTS -> BOOLEAN]
    /\ cancel_in_flight \in [SLOTS -> BOOLEAN]
    /\ pause_cancelled \in [SLOTS -> BOOLEAN]
    /\ slot_gen \in [SLOTS -> 0..MAX_GEN]
    /\ op_recv_gen \in [SLOTS -> 0..MAX_GEN]
    /\ op_send_gen \in [SLOTS -> 0..MAX_GEN]
    /\ op_pause_gen \in [SLOTS -> 0..MAX_GEN]
    /\ op_corrupted \in [SLOTS -> BOOLEAN]
    /\ buf_alive \in [SLOTS -> BOOLEAN]
    /\ ops_in_flight \in Nat
    /\ listener_open \in BOOLEAN
    /\ deiniting \in BOOLEAN
    /\ deinit_done \in BOOLEAN
    /\ uaf_fault \in BOOLEAN
    /\ reset_in_flight_fault \in BOOLEAN
    /\ double_close_fault \in BOOLEAN

NoUAF ==
    /\ ~uaf_fault
    /\ \A s \in SLOTS : (recv_in_flight[s] \/ send_in_flight[s]) => buf_alive[s]

NoDoubleClose == ~double_close_fault

NoResetInFlight ==
    /\ ~reset_in_flight_fault
    /\ \A s \in SLOTS : ~op_corrupted[s]
    /\ \A s \in SLOTS : (state[s] = "free") => (~AnyOpInFlight(s) /\ ~fd_open[s] /\ ~buf_alive[s])

OpsInFlightExact ==
    ops_in_flight = TotalSlotOps

ClosingSlotInvariant ==
    \A s \in SLOTS :
        /\ (state[s] = "closing") => (~fd_open[s] /\ AnyOpInFlight(s) /\ buf_alive[s])
        /\ (state[s] = "open") => (fd_open[s] /\ buf_alive[s])

ShutdownClean ==
    deinit_done =>
        /\ ops_in_flight = 0
        /\ \A s \in SLOTS :
              state[s] = "free" /\ ~fd_open[s] /\ ~buf_alive[s] /\ ~AnyOpInFlight(s)

-----------------------------------------------------------------------------
(* Temporal Liveness Property: Shutdown Termination *)

ShutdownTermination ==
    deiniting ~> (deinit_done /\ ops_in_flight = 0 /\ \A s \in SLOTS : state[s] = "free" /\ ~buf_alive[s] /\ ~fd_open[s])

=============================================================================
