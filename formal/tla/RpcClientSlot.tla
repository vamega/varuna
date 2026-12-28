--------------------------- MODULE RpcClientSlot ---------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS
    SLOTS,      \* e.g. {1, 2}
    MAX_GEN,    \* e.g. 2 (allows slot reuse across multiple client generations)
    MODE        \* "main_bug" | "fix_slab"

VARIABLES
    \* Per-ApiClient slot state (src/rpc/server.zig)
    state,              \* [SLOTS -> {"free", "open", "closing"}]
    fd_open,            \* [SLOTS -> BOOLEAN]
    recv_in_flight,     \* [SLOTS -> BOOLEAN]
    send_in_flight,     \* [SLOTS -> BOOLEAN]
    pause_in_flight,    \* [SLOTS -> BOOLEAN]
    pause_cancelled,    \* [SLOTS -> BOOLEAN]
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
    pause_cancelled, slot_gen, op_recv_gen, op_send_gen, op_pause_gen,
    op_corrupted, buf_alive,
    ops_in_flight, listener_open, deiniting, deinit_done,
    uaf_fault, reset_in_flight_fault, double_close_fault
>>

-----------------------------------------------------------------------------
(* Helpers *)

SlotOps(s) ==
    (IF recv_in_flight[s] THEN 1 ELSE 0)
  + (IF send_in_flight[s] THEN 1 ELSE 0)
  + (IF pause_in_flight[s] THEN 1 ELSE 0)

TotalSlotOps ==
    LET RECURSIVE Sum(_)
        Sum(S) == IF S = {} THEN 0
                  ELSE LET x == CHOOSE y \in S : TRUE
                       IN SlotOps(x) + Sum(S \ {x})
    IN Sum(SLOTS)

AnyOpInFlight(s) ==
    recv_in_flight[s] \/ send_in_flight[s] \/ pause_in_flight[s]

IsLiveClient(s, gen) ==
    /\ slot_gen[s] = gen
    /\ fd_open[s]
    /\ (IF MODE = "fix_slab" THEN state[s] = "open" ELSE TRUE)

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ state = [s \in SLOTS |-> "free"]
    /\ fd_open = [s \in SLOTS |-> FALSE]
    /\ recv_in_flight = [s \in SLOTS |-> FALSE]
    /\ send_in_flight = [s \in SLOTS |-> FALSE]
    /\ pause_in_flight = [s \in SLOTS |-> FALSE]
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
    \* main_bug (server.zig:780): checks only `client.fd < 0`!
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
        send_in_flight, pause_in_flight, pause_cancelled,
        op_send_gen, op_pause_gen, op_corrupted,
        listener_open, deiniting, deinit_done,
        uaf_fault, double_close_fault
       >>

\* 2. RecvCqe: apiNoDelayComplete / apiRecvComplete (src/rpc/server.zig:378-439)
\* Outcome when live:
\*   "more_recv"   -> submitRecv (partial HTTP request / post-nodelay)
\*   "start_send"  -> sendResponse -> submitSend
\*   "start_pause" -> response.again -> submitPause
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
               /\ IF MODE = "fix_slab" /\ state[s] = "closing"
                     /\ ~send_in_flight[s] /\ ~pause_in_flight[s]
                  THEN \* Last op drained on closing slot: safely reset & free buffers!
                       /\ state' = [state EXCEPT ![s] = "free"]
                       /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                       /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
                  ELSE UNCHANGED <<state, buf_alive, pause_cancelled>>
               /\ UNCHANGED <<fd_open, send_in_flight, pause_in_flight,
                              op_recv_gen, op_send_gen, op_pause_gen,
                              reset_in_flight_fault, double_close_fault>>
          ELSE IF outcome = "more_recv"
          THEN /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = TRUE]
               /\ op_recv_gen' = [op_recv_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight \* -1 + 1
               /\ UNCHANGED <<state, fd_open, send_in_flight, pause_in_flight,
                              pause_cancelled, op_send_gen, op_pause_gen, buf_alive,
                              reset_in_flight_fault, double_close_fault>>
          ELSE IF outcome = "start_send"
          THEN /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = FALSE]
               /\ send_in_flight' = [send_in_flight EXCEPT ![s] = TRUE]
               /\ op_send_gen' = [op_send_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight \* -1 + 1
               /\ reset_in_flight_fault' = (reset_in_flight_fault \/ send_in_flight[s])
               /\ UNCHANGED <<state, fd_open, pause_in_flight, pause_cancelled,
                              op_recv_gen, op_pause_gen, buf_alive, double_close_fault>>
          ELSE IF outcome = "start_pause"
          THEN /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = FALSE]
               /\ pause_in_flight' = [pause_in_flight EXCEPT ![s] = TRUE]
               /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
               /\ op_pause_gen' = [op_pause_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight \* -1 + 1
               /\ reset_in_flight_fault' = (reset_in_flight_fault \/ pause_in_flight[s])
               /\ UNCHANGED <<state, fd_open, send_in_flight,
                              op_recv_gen, op_send_gen, buf_alive, double_close_fault>>
          ELSE \* outcome = "eof_close": closeClient(s)
               /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = FALSE]
               /\ ops_in_flight' = ops_in_flight - 1
               /\ fd_open' = [fd_open EXCEPT ![s] = FALSE]
               /\ IF MODE = "main_bug"
                  THEN /\ state' = [state EXCEPT ![s] = "free"]
                       /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                       /\ reset_in_flight_fault' = (reset_in_flight_fault \/ send_in_flight[s] \/ pause_in_flight[s])
                       /\ UNCHANGED <<send_in_flight, pause_in_flight, pause_cancelled,
                                      op_recv_gen, op_send_gen, op_pause_gen, double_close_fault>>
                  ELSE \* fix_slab: check remaining ops before resetting
                       IF ~send_in_flight[s] /\ ~pause_in_flight[s]
                       THEN /\ state' = [state EXCEPT ![s] = "free"]
                            /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                            /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
                            /\ UNCHANGED <<send_in_flight, pause_in_flight,
                                           op_recv_gen, op_send_gen, op_pause_gen,
                                           reset_in_flight_fault, double_close_fault>>
                       ELSE /\ state' = [state EXCEPT ![s] = "closing"]
                            /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = pause_in_flight[s]]
                            /\ UNCHANGED <<buf_alive, send_in_flight, pause_in_flight,
                                           op_recv_gen, op_send_gen, op_pause_gen,
                                           reset_in_flight_fault, double_close_fault>>
    /\ UNCHANGED <<slot_gen, op_corrupted, listener_open, deiniting, deinit_done>>

\* 3. SendCqe: apiSendComplete (src/rpc/server.zig:487-541)
\* Outcome when live:
\*   "more_send"      -> partial send, submitSend again
\*   "stream_pause"   -> streaming pause, submitPause
\*   "keepalive_recv" -> response done, keep-alive -> submitRecv
\*   "done_close"     -> !keep_alive or send error -> closeClient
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
               /\ IF MODE = "fix_slab" /\ state[s] = "closing"
                     /\ ~recv_in_flight[s] /\ ~pause_in_flight[s]
                  THEN /\ state' = [state EXCEPT ![s] = "free"]
                       /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                       /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
                  ELSE UNCHANGED <<state, buf_alive, pause_cancelled>>
               /\ UNCHANGED <<fd_open, recv_in_flight, pause_in_flight,
                              op_recv_gen, op_send_gen, op_pause_gen,
                              reset_in_flight_fault, double_close_fault>>
          ELSE IF outcome = "more_send"
          THEN /\ send_in_flight' = [send_in_flight EXCEPT ![s] = TRUE]
               /\ op_send_gen' = [op_send_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ UNCHANGED <<state, fd_open, recv_in_flight, pause_in_flight,
                              pause_cancelled, op_recv_gen, op_pause_gen, buf_alive,
                              reset_in_flight_fault, double_close_fault>>
          ELSE IF outcome = "stream_pause"
          THEN /\ send_in_flight' = [send_in_flight EXCEPT ![s] = FALSE]
               /\ pause_in_flight' = [pause_in_flight EXCEPT ![s] = TRUE]
               /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
               /\ op_pause_gen' = [op_pause_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ reset_in_flight_fault' = (reset_in_flight_fault \/ pause_in_flight[s])
               /\ UNCHANGED <<state, fd_open, recv_in_flight,
                              op_recv_gen, op_send_gen, buf_alive, double_close_fault>>
          ELSE IF outcome = "keepalive_recv"
          THEN /\ send_in_flight' = [send_in_flight EXCEPT ![s] = FALSE]
               /\ recv_in_flight' = [recv_in_flight EXCEPT ![s] = TRUE]
               /\ op_recv_gen' = [op_recv_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ reset_in_flight_fault' = (reset_in_flight_fault \/ recv_in_flight[s])
               /\ UNCHANGED <<state, fd_open, pause_in_flight, pause_cancelled,
                              op_send_gen, op_pause_gen, buf_alive, double_close_fault>>
          ELSE \* outcome = "done_close"
               /\ send_in_flight' = [send_in_flight EXCEPT ![s] = FALSE]
               /\ ops_in_flight' = ops_in_flight - 1
               /\ fd_open' = [fd_open EXCEPT ![s] = FALSE]
               /\ IF MODE = "main_bug"
                  THEN /\ state' = [state EXCEPT ![s] = "free"]
                       /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                       /\ reset_in_flight_fault' = (reset_in_flight_fault \/ recv_in_flight[s] \/ pause_in_flight[s])
                       /\ UNCHANGED <<recv_in_flight, pause_in_flight, pause_cancelled,
                                      op_recv_gen, op_send_gen, op_pause_gen, double_close_fault>>
                  ELSE IF ~recv_in_flight[s] /\ ~pause_in_flight[s]
                       THEN /\ state' = [state EXCEPT ![s] = "free"]
                            /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                            /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
                            /\ UNCHANGED <<recv_in_flight, pause_in_flight,
                                           op_recv_gen, op_send_gen, op_pause_gen,
                                           reset_in_flight_fault, double_close_fault>>
                       ELSE /\ state' = [state EXCEPT ![s] = "closing"]
                            /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = pause_in_flight[s]]
                            /\ UNCHANGED <<buf_alive, recv_in_flight, pause_in_flight,
                                           op_recv_gen, op_send_gen, op_pause_gen,
                                           reset_in_flight_fault, double_close_fault>>
    /\ UNCHANGED <<slot_gen, op_corrupted, listener_open, deiniting, deinit_done>>

\* 4. PauseCqe: apiPauseComplete (src/rpc/server.zig:622-634)
\* Outcome when live:
\*   "start_send" -> handler/stream ready -> submitSend
\*   "more_pause" -> response.again again -> submitPause
\*   "close"      -> error -> closeClient
PauseCqe(s, outcome) ==
    /\ pause_in_flight[s]
    /\ ~op_corrupted[s]
    /\ LET gen == op_pause_gen[s]
           live == IsLiveClient(s, gen) /\ ~deiniting
       IN
       /\ IF ~live
          THEN /\ pause_in_flight' = [pause_in_flight EXCEPT ![s] = FALSE]
               /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
               /\ ops_in_flight' = ops_in_flight - 1
               /\ IF MODE = "fix_slab" /\ state[s] = "closing"
                     /\ ~recv_in_flight[s] /\ ~send_in_flight[s]
                  THEN /\ state' = [state EXCEPT ![s] = "free"]
                       /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                  ELSE UNCHANGED <<state, buf_alive>>
               /\ UNCHANGED <<fd_open, recv_in_flight, send_in_flight,
                              op_recv_gen, op_send_gen, op_pause_gen,
                              uaf_fault, reset_in_flight_fault, double_close_fault>>
          ELSE IF outcome = "start_send"
          THEN /\ pause_in_flight' = [pause_in_flight EXCEPT ![s] = FALSE]
               /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
               /\ send_in_flight' = [send_in_flight EXCEPT ![s] = TRUE]
               /\ op_send_gen' = [op_send_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ reset_in_flight_fault' = (reset_in_flight_fault \/ send_in_flight[s])
               /\ UNCHANGED <<state, fd_open, recv_in_flight,
                              op_recv_gen, op_pause_gen, buf_alive,
                              uaf_fault, double_close_fault>>
          ELSE IF outcome = "more_pause"
          THEN /\ pause_in_flight' = [pause_in_flight EXCEPT ![s] = TRUE]
               /\ pause_cancelled' = [pause_cancelled EXCEPT ![s] = FALSE]
               /\ op_pause_gen' = [op_pause_gen EXCEPT ![s] = slot_gen[s]]
               /\ ops_in_flight' = ops_in_flight
               /\ UNCHANGED <<state, fd_open, recv_in_flight, send_in_flight,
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
                       /\ UNCHANGED <<recv_in_flight, send_in_flight,
                                      op_recv_gen, op_send_gen, op_pause_gen,
                                      uaf_fault, double_close_fault>>
                  ELSE IF ~recv_in_flight[s] /\ ~send_in_flight[s]
                       THEN /\ state' = [state EXCEPT ![s] = "free"]
                            /\ buf_alive' = [buf_alive EXCEPT ![s] = FALSE]
                            /\ UNCHANGED <<recv_in_flight, send_in_flight,
                                           op_recv_gen, op_send_gen, op_pause_gen,
                                           uaf_fault, reset_in_flight_fault, double_close_fault>>
                       ELSE /\ state' = [state EXCEPT ![s] = "closing"]
                            /\ UNCHANGED <<buf_alive, recv_in_flight, send_in_flight,
                                           op_recv_gen, op_send_gen, op_pause_gen,
                                           uaf_fault, reset_in_flight_fault, double_close_fault>>
    /\ UNCHANGED <<slot_gen, op_corrupted, listener_open, deiniting, deinit_done>>

\* 5. CloseListener: interface lost -> checkListeners -> closeListener (server.zig:175-203)
\* sync_cqe models backends (epoll/kqueue/SimIO) where closeSocket synchronously
\* dispatches the cancelled recv/send CQE before closeSocket returns.
CloseListener(sync_cqe) ==
    /\ ~deiniting
    /\ listener_open
    /\ listener_open' = FALSE
    /\ IF MODE = "main_bug"
       THEN \* Current main at d75f2e93 (server.zig:200-202, 757-776):
            \* Calls closeClient(slot) IMMEDIATELY for every client with fd >= 0!
            \* (a) closeFd(client.fd) runs BEFORE client.fd = -1 -> sync_cqe sees fd >= 0 -> double-close!
            \* (b) Frees buffers & executes client.* = .{} while ops are in flight -> UAF + reset-in-flight!
            LET affected == {s \in SLOTS : fd_open[s]}
                has_io(s) == recv_in_flight[s] \/ send_in_flight[s]
                sync_dc == sync_cqe /\ \E s \in affected : has_io(s)
                async_uaf == ~sync_cqe /\ \E s \in affected : has_io(s)
                async_rif == ~sync_cqe /\ \E s \in affected : AnyOpInFlight(s)
                \* In sync_cqe case, recv/send CQE ran synchronously inside closeFd (still leaves pause_in_flight!)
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
            /\ UNCHANGED <<pause_in_flight, pause_cancelled, slot_gen, op_recv_gen, op_send_gen, op_pause_gen>>
       ELSE \* MODE = "fix_slab":
            \* For each open slot: set state = "closing" & fd_open = FALSE BEFORE closeSocket!
            \* Cancel pause_op if in flight. Only reset/free slot when all 3 ops are FALSE.
            \* Even if sync_cqe fires recv/send CQEs inside closeSocket, fd_open is already FALSE
            \* and state is "closing", so no double-close and clean drain!
            LET affected == {s \in SLOTS : state[s] = "open"}
                new_recv == [s \in SLOTS |-> IF sync_cqe /\ s \in affected THEN FALSE ELSE recv_in_flight[s]]
                new_send == [s \in SLOTS |-> IF sync_cqe /\ s \in affected THEN FALSE ELSE send_in_flight[s]]
                drained == IF sync_cqe
                           THEN LET RECURSIVE SumIO(_)
                                    SumIO(S) == IF S = {} THEN 0
                                                ELSE LET x == CHOOSE y \in S : TRUE
                                                     IN (IF recv_in_flight[x] THEN 1 ELSE 0)
                                                      + (IF send_in_flight[x] THEN 1 ELSE 0)
                                                      + SumIO(S \ {x})
                                IN SumIO(affected)
                           ELSE 0
                still_busy(s) == new_recv[s] \/ new_send[s] \/ pause_in_flight[s]
            IN
            /\ fd_open' = [s \in SLOTS |-> IF s \in affected THEN FALSE ELSE fd_open[s]]
            /\ recv_in_flight' = new_recv
            /\ send_in_flight' = new_send
            /\ ops_in_flight' = ops_in_flight - drained
            /\ pause_cancelled' = [s \in SLOTS |->
                                     IF s \in affected /\ pause_in_flight[s]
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
        pause_cancelled, slot_gen, op_recv_gen, op_send_gen, op_pause_gen,
        op_corrupted, buf_alive,
        ops_in_flight, deiniting, deinit_done,
        uaf_fault, reset_in_flight_fault, double_close_fault
       >>

\* 7. ServerDeinit: ApiServer.deinit() begins shutdown (src/rpc/server.zig:229-260)
ServerDeinit ==
    /\ ~deiniting
    /\ deiniting' = TRUE
    /\ listener_open' = FALSE
    /\ IF MODE = "main_bug"
       THEN \* deinit closes all open client fds (clearing fd BEFORE closeFd),
            \* does NOT cancel pause_op, and waits for ops_in_flight == 0.
            /\ fd_open' = [s \in SLOTS |-> FALSE]
            /\ UNCHANGED <<state, recv_in_flight, send_in_flight, pause_in_flight,
                           pause_cancelled, slot_gen, op_recv_gen, op_send_gen, op_pause_gen,
                           op_corrupted, buf_alive, ops_in_flight, deinit_done,
                           uaf_fault, reset_in_flight_fault, double_close_fault>>
       ELSE \* fix_slab: transition all open clients to closing (or free if idle),
            \* clear fd_open BEFORE closeSocket, and cancel any in-flight pause_op.
            /\ fd_open' = [s \in SLOTS |-> FALSE]
            /\ pause_cancelled' = [s \in SLOTS |->
                                     IF pause_in_flight[s] THEN TRUE ELSE pause_cancelled[s]]
            /\ state' = [s \in SLOTS |->
                           IF state[s] = "open"
                           THEN (IF AnyOpInFlight(s) THEN "closing" ELSE "free")
                           ELSE state[s]]
            /\ buf_alive' = [s \in SLOTS |->
                               IF state[s] = "open" /\ ~AnyOpInFlight(s)
                               THEN FALSE
                               ELSE buf_alive[s]]
            /\ UNCHANGED <<recv_in_flight, send_in_flight, pause_in_flight,
                           slot_gen, op_recv_gen, op_send_gen, op_pause_gen,
                           op_corrupted, ops_in_flight, deinit_done,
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
        recv_in_flight, send_in_flight, pause_in_flight, pause_cancelled,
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
    \/ \E s \in SLOTS, o \in {"more_recv", "start_send", "start_pause", "eof_close"} :
          deiniting /\ RecvCqe(s, o)
    \/ \E s \in SLOTS, o \in {"more_send", "stream_pause", "keepalive_recv", "done_close"} :
          deiniting /\ SendCqe(s, o)
    \/ \E s \in SLOTS, o \in {"start_send", "more_pause", "close"} :
          deiniting /\ PauseCqe(s, o)
    \/ FinishDeinit

Next ==
    \/ \E s \in SLOTS : AcceptClient(s)
    \/ \E s \in SLOTS, o \in {"more_recv", "start_send", "start_pause", "eof_close"} : RecvCqe(s, o)
    \/ \E s \in SLOTS, o \in {"more_send", "stream_pause", "keepalive_recv", "done_close"} : SendCqe(s, o)
    \/ \E s \in SLOTS, o \in {"start_send", "more_pause", "close"} : PauseCqe(s, o)
    \/ \E sc \in BOOLEAN : CloseListener(sc)
    \/ ReopenListener
    \/ ServerDeinit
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
    /\ pause_cancelled \in [SLOTS -> BOOLEAN]
    /\ buf_alive \in [SLOTS -> BOOLEAN]
    /\ ops_in_flight \in Nat
    /\ listener_open \in BOOLEAN
    /\ deiniting \in BOOLEAN
    /\ deinit_done \in BOOLEAN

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
