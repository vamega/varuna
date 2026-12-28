-------------------------- MODULE UtpSharedPacket --------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS
    MANAGERS,       \* {1, 2} (up to 2 UtpManager generations)
    PKT_SLOTS,      \* {1, 2} (packet pool slots per manager)
    SEND_SLOTS      \* {1, 2} (utp_send_slots on EventLoop)

NONE == 0

VARIABLES
    \* Per-UtpManager state (src/net/utp_manager.zig)
    mgr_state,      \* [MANAGERS -> {"unborn", "alive", "freed"}]
    mgr_owners,     \* [MANAGERS -> Nat]
    mgr_sock_open,  \* [MANAGERS -> BOOLEAN]

    \* Per-manager packet pool slots (src/net/utp_packet_pool.zig & src/net/utp.zig)
    pkt_refs,           \* [MANAGERS -> [PKT_SLOTS -> Nat]]
    pkt_in_out_buf,     \* [MANAGERS -> [PKT_SLOTS -> BOOLEAN]]
    pkt_acked,          \* [MANAGERS -> [PKT_SLOTS -> BOOLEAN]]
    pkt_needs_resend,   \* [MANAGERS -> [PKT_SLOTS -> BOOLEAN]]

    \* EventLoop uTP send slots (src/io/utp_handler.zig & src/io/event_loop.zig)
    send_active,            \* [SEND_SLOTS -> BOOLEAN]
    send_mgr,               \* [SEND_SLOTS -> MANAGERS \cup {NONE}]
    send_pkt,               \* [SEND_SLOTS -> PKT_SLOTS \cup {NONE}]
    send_in_kernel,         \* [SEND_SLOTS -> BOOLEAN]
    send_mutated_while_lent,\* [SEND_SLOTS -> BOOLEAN]

    \* EventLoop control state
    utp_send_inflight,  \* Nat
    el_utp_manager,     \* MANAGERS \cup {NONE}
    shutting_down,      \* BOOLEAN
    shutdown_done,      \* BOOLEAN

    \* Safety fault latches
    uaf_fault,                  \* BOOLEAN
    retain_precond_fault,       \* BOOLEAN
    concurrent_mutation_fault   \* BOOLEAN

vars == <<
    mgr_state, mgr_owners, mgr_sock_open,
    pkt_refs, pkt_in_out_buf, pkt_acked, pkt_needs_resend,
    send_active, send_mgr, send_pkt, send_in_kernel, send_mutated_while_lent,
    utp_send_inflight, el_utp_manager, shutting_down, shutdown_done,
    uaf_fault, retain_precond_fault, concurrent_mutation_fault
>>

-----------------------------------------------------------------------------
(* Helpers *)

KernelSendCount(m, p) ==
    Cardinality({s \in SEND_SLOTS : send_active[s] /\ send_mgr[s] = m /\ send_pkt[s] = p})

KernelSendsForMgr(m) ==
    Cardinality({s \in SEND_SLOTS : send_active[s] /\ send_mgr[s] = m})

\* Free all out_buf packet handles belonging to manager m's socket (UtpSocket.deinit)
SocketDeinitRefs(refs_m, in_ob_m) ==
    [p \in PKT_SLOTS |->
        IF in_ob_m[p]
        THEN IF refs_m[p] > 0 THEN refs_m[p] - 1 ELSE 0
        ELSE refs_m[p]]

SocketDeinitUaf(refs_m, in_ob_m) ==
    \E p \in PKT_SLOTS : in_ob_m[p] /\ refs_m[p] = 0

-----------------------------------------------------------------------------
(* Initial State: Manager 1 is installed and listening, Manager 2 is unborn *)

Init ==
    /\ mgr_state = [m \in MANAGERS |-> IF m = 1 THEN "alive" ELSE "unborn"]
    /\ mgr_owners = [m \in MANAGERS |-> IF m = 1 THEN 1 ELSE 0]
    /\ mgr_sock_open = [m \in MANAGERS |-> IF m = 1 THEN TRUE ELSE FALSE]
    /\ pkt_refs = [m \in MANAGERS |-> [p \in PKT_SLOTS |-> 0]]
    /\ pkt_in_out_buf = [m \in MANAGERS |-> [p \in PKT_SLOTS |-> FALSE]]
    /\ pkt_acked = [m \in MANAGERS |-> [p \in PKT_SLOTS |-> FALSE]]
    /\ pkt_needs_resend = [m \in MANAGERS |-> [p \in PKT_SLOTS |-> FALSE]]
    /\ send_active = [s \in SEND_SLOTS |-> FALSE]
    /\ send_mgr = [s \in SEND_SLOTS |-> NONE]
    /\ send_pkt = [s \in SEND_SLOTS |-> NONE]
    /\ send_in_kernel = [s \in SEND_SLOTS |-> FALSE]
    /\ send_mutated_while_lent = [s \in SEND_SLOTS |-> FALSE]
    /\ utp_send_inflight = 0
    /\ el_utp_manager = 1
    /\ shutting_down = FALSE
    /\ shutdown_done = FALSE
    /\ uaf_fault = FALSE
    /\ retain_precond_fault = FALSE
    /\ concurrent_mutation_fault = FALSE

-----------------------------------------------------------------------------
(* Actions *)

\* Open a socket on the currently active manager (if none open)
OpenSocket ==
    /\ ~shutting_down
    /\ el_utp_manager /= NONE
    /\ ~mgr_sock_open[el_utp_manager]
    /\ mgr_sock_open' = [mgr_sock_open EXCEPT ![el_utp_manager] = TRUE]
    /\ UNCHANGED <<
        mgr_state, mgr_owners,
        pkt_refs, pkt_in_out_buf, pkt_acked, pkt_needs_resend,
        send_active, send_mgr, send_pkt, send_in_kernel, send_mutated_while_lent,
        utp_send_inflight, el_utp_manager, shutting_down, shutdown_done,
        uaf_fault, retain_precond_fault, concurrent_mutation_fault
       >>

\* 1a. SendDataPacket (shared): alloc from pool + out_buf + submitPacket(share=true) -> retainSend
\* Models flushUtpPendingData -> bufferData -> sendPacket -> submitPacket (utp_handler.zig:798-809, 121-174)
SendDataPacketShared(p, s) ==
    /\ ~shutting_down
    /\ el_utp_manager /= NONE
    /\ LET m == el_utp_manager
       IN
       /\ mgr_sock_open[m]
       /\ pkt_refs[m][p] = 0          \* pool.alloc returns a free slot (refs == 0)
       /\ ~send_active[s]             \* acquireUtpSendSlot returns free send slot
       /\ LET lent_uaf == \E k \in SEND_SLOTS : send_active[k] /\ send_mgr[k] = m /\ send_pkt[k] = p
              mgr_uaf  == mgr_state[m] /= "alive"
              \* pool.alloc sets refs = 1, then retainSend asserts refs == 1 and sets refs = 2
          IN
          /\ uaf_fault' = (uaf_fault \/ lent_uaf \/ mgr_uaf)
          /\ pkt_refs' = [pkt_refs EXCEPT ![m][p] = 2]
          /\ pkt_in_out_buf' = [pkt_in_out_buf EXCEPT ![m][p] = TRUE]
          /\ pkt_acked' = [pkt_acked EXCEPT ![m][p] = FALSE]
          /\ pkt_needs_resend' = [pkt_needs_resend EXCEPT ![m][p] = FALSE]
          /\ mgr_owners' = [mgr_owners EXCEPT ![m] = @ + 1]
          /\ send_active' = [send_active EXCEPT ![s] = TRUE]
          /\ send_mgr' = [send_mgr EXCEPT ![s] = m]
          /\ send_pkt' = [send_pkt EXCEPT ![s] = p]
          /\ send_in_kernel' = [send_in_kernel EXCEPT ![s] = TRUE]
          /\ send_mutated_while_lent' = [send_mutated_while_lent EXCEPT ![s] = FALSE]
          /\ utp_send_inflight' = utp_send_inflight + 1
    /\ UNCHANGED <<
        mgr_state, mgr_sock_open, el_utp_manager, shutting_down, shutdown_done,
        retain_precond_fault, concurrent_mutation_fault
       >>

\* 1b. SendDataPacket (unshared fallback): slots full / queued copy / sendmsg failure
\* Packet is allocated in out_buf (refs = 1) without borrowing into a send slot.
SendDataPacketUnshared(p) ==
    /\ ~shutting_down
    /\ el_utp_manager /= NONE
    /\ LET m == el_utp_manager
       IN
       /\ mgr_sock_open[m]
       /\ pkt_refs[m][p] = 0
       /\ LET lent_uaf == \E k \in SEND_SLOTS : send_active[k] /\ send_mgr[k] = m /\ send_pkt[k] = p
              mgr_uaf  == mgr_state[m] /= "alive"
          IN
          /\ uaf_fault' = (uaf_fault \/ lent_uaf \/ mgr_uaf)
          /\ pkt_refs' = [pkt_refs EXCEPT ![m][p] = 1]
          /\ pkt_in_out_buf' = [pkt_in_out_buf EXCEPT ![m][p] = TRUE]
          /\ pkt_acked' = [pkt_acked EXCEPT ![m][p] = FALSE]
          /\ pkt_needs_resend' = [pkt_needs_resend EXCEPT ![m][p] = FALSE]
    /\ UNCHANGED <<
        mgr_state, mgr_owners, mgr_sock_open,
        send_active, send_mgr, send_pkt, send_in_kernel, send_mutated_while_lent,
        utp_send_inflight, el_utp_manager, shutting_down, shutdown_done,
        retain_precond_fault, concurrent_mutation_fault
       >>

\* 1c. Non-shared UDP send (SYN/ACK/RESET/queued copy via submitPacket with packet = null)
SendNonShared(s) ==
    /\ ~shutting_down
    /\ el_utp_manager /= NONE
    /\ ~send_active[s]
    /\ send_active' = [send_active EXCEPT ![s] = TRUE]
    /\ send_mgr' = [send_mgr EXCEPT ![s] = NONE]
    /\ send_pkt' = [send_pkt EXCEPT ![s] = NONE]
    /\ send_in_kernel' = [send_in_kernel EXCEPT ![s] = TRUE]
    /\ send_mutated_while_lent' = [send_mutated_while_lent EXCEPT ![s] = FALSE]
    /\ utp_send_inflight' = utp_send_inflight + 1
    /\ UNCHANGED <<
        mgr_state, mgr_owners, mgr_sock_open,
        pkt_refs, pkt_in_out_buf, pkt_acked, pkt_needs_resend,
        el_utp_manager, shutting_down, shutdown_done,
        uaf_fault, retain_precond_fault, concurrent_mutation_fault
       >>

\* 2. Timeout / fast-loss marks an unacked out_buf packet as needs_resend
\* Models handleTimeout -> markAllLost (utp.zig:794-800) and detectLosses (utp.zig:947)
MarkNeedsResend(p) ==
    /\ ~shutting_down
    /\ el_utp_manager /= NONE
    /\ LET m == el_utp_manager
       IN
       /\ mgr_sock_open[m]
       /\ pkt_in_out_buf[m][p]
       /\ ~pkt_acked[m][p]
       /\ ~pkt_needs_resend[m][p]
       /\ pkt_needs_resend' = [pkt_needs_resend EXCEPT ![m][p] = TRUE]
    /\ UNCHANGED <<
        mgr_state, mgr_owners, mgr_sock_open,
        pkt_refs, pkt_in_out_buf, pkt_acked,
        send_active, send_mgr, send_pkt, send_in_kernel, send_mutated_while_lent,
        utp_send_inflight, el_utp_manager, shutting_down, shutdown_done,
        uaf_fault, retain_precond_fault, concurrent_mutation_fault
       >>

\* 3. AckArrives: processAck marks pkt acked and calls pkt.deinit(pool) -> pool.free
\* Models src/net/utp.zig:893-900
AckArrives(p) ==
    /\ ~shutting_down
    /\ el_utp_manager /= NONE
    /\ LET m == el_utp_manager
       IN
       /\ mgr_sock_open[m]
       /\ pkt_in_out_buf[m][p]
       /\ ~pkt_acked[m][p]
       /\ LET bad_uaf == (mgr_state[m] /= "alive") \/ (pkt_refs[m][p] = 0)
              new_ref == IF pkt_refs[m][p] > 0 THEN pkt_refs[m][p] - 1 ELSE 0
          IN
          /\ uaf_fault' = (uaf_fault \/ bad_uaf)
          /\ pkt_refs' = [pkt_refs EXCEPT ![m][p] = new_ref]
          /\ pkt_in_out_buf' = [pkt_in_out_buf EXCEPT ![m][p] = FALSE]
          /\ pkt_acked' = [pkt_acked EXCEPT ![m][p] = TRUE]
          /\ pkt_needs_resend' = [pkt_needs_resend EXCEPT ![m][p] = FALSE]
    /\ UNCHANGED <<
        mgr_state, mgr_owners, mgr_sock_open,
        send_active, send_mgr, send_pkt, send_in_kernel, send_mutated_while_lent,
        utp_send_inflight, el_utp_manager, shutting_down, shutdown_done,
        retain_precond_fault, concurrent_mutation_fault
       >>

\* 4. SendComplete: CQE arrives -> releaseUtpSendSlot -> pool.free + mgr.release
\* Models src/io/utp_handler.zig:225-239 & src/net/utp_manager.zig:53-59
SendComplete(s) ==
    /\ send_active[s]
    /\ send_in_kernel[s]
    /\ LET m == send_mgr[s]
           p == send_pkt[s]
       IN
       /\ send_active' = [send_active EXCEPT ![s] = FALSE]
       /\ send_mgr' = [send_mgr EXCEPT ![s] = NONE]
       /\ send_pkt' = [send_pkt EXCEPT ![s] = NONE]
       /\ send_in_kernel' = [send_in_kernel EXCEPT ![s] = FALSE]
       /\ send_mutated_while_lent' = [send_mutated_while_lent EXCEPT ![s] = FALSE]
       /\ utp_send_inflight' = utp_send_inflight - 1
       /\ IF m = NONE
          THEN UNCHANGED <<mgr_state, mgr_owners, mgr_sock_open,
                           pkt_refs, pkt_in_out_buf, pkt_acked, pkt_needs_resend, uaf_fault>>
          ELSE LET bad_uaf == (mgr_state[m] /= "alive") \/ (pkt_refs[m][p] = 0) \/ (mgr_owners[m] = 0)
                   refs_after_send == [pkt_refs[m] EXCEPT ![p] = IF @ > 0 THEN @ - 1 ELSE 0]
                   new_owners == IF mgr_owners[m] > 0 THEN mgr_owners[m] - 1 ELSE 0
               IN
               /\ IF new_owners = 0
                  THEN \* mgr.release() destroys manager: calls sock.deinit() then packet_pool.deinit()
                       LET deinit_uaf == mgr_sock_open[m] /\ SocketDeinitUaf(refs_after_send, pkt_in_out_buf[m])
                           final_refs == IF mgr_sock_open[m]
                                         THEN SocketDeinitRefs(refs_after_send, pkt_in_out_buf[m])
                                         ELSE refs_after_send
                       IN /\ uaf_fault' = (uaf_fault \/ bad_uaf \/ deinit_uaf)
                          /\ mgr_owners' = [mgr_owners EXCEPT ![m] = 0]
                          /\ mgr_state' = [mgr_state EXCEPT ![m] = "freed"]
                          /\ mgr_sock_open' = [mgr_sock_open EXCEPT ![m] = FALSE]
                          /\ pkt_refs' = [pkt_refs EXCEPT ![m] = final_refs]
                          /\ pkt_in_out_buf' = [pkt_in_out_buf EXCEPT ![m] = [q \in PKT_SLOTS |-> FALSE]]
                          /\ pkt_acked' = [pkt_acked EXCEPT ![m] = [q \in PKT_SLOTS |-> FALSE]]
                          /\ pkt_needs_resend' = [pkt_needs_resend EXCEPT ![m] = [q \in PKT_SLOTS |-> FALSE]]
                  ELSE /\ uaf_fault' = (uaf_fault \/ bad_uaf)
                       /\ mgr_owners' = [mgr_owners EXCEPT ![m] = new_owners]
                       /\ pkt_refs' = [pkt_refs EXCEPT ![m] = refs_after_send]
                       /\ UNCHANGED <<mgr_state, mgr_sock_open, pkt_in_out_buf, pkt_acked, pkt_needs_resend>>
    /\ UNCHANGED <<el_utp_manager, shutting_down, shutdown_done, retain_precond_fault, concurrent_mutation_fault>>

\* 5a. CollectRetransmit (shared submit): checks !isShared, mutates header in-place,
\* clears needs_resend, submits shared send -> retainSend.
\* Models src/net/utp.zig:805-842 & src/io/utp_handler.zig:900-907
CollectRetransmitShared(p, s) ==
    /\ ~shutting_down
    /\ el_utp_manager /= NONE
    /\ LET m == el_utp_manager
       IN
       /\ mgr_sock_open[m]
       /\ pkt_in_out_buf[m][p]
       /\ ~pkt_acked[m][p]
       /\ pkt_needs_resend[m][p]
       \* Guard in utp.zig:821: if (self.packet_pool.?.isShared(pkt.handle.?)) continue;
       /\ ~(pkt_refs[m][p] > 1)
       /\ ~send_active[s]
       /\ LET mutated_slots == {k \in SEND_SLOTS : send_in_kernel[k] /\ send_mgr[k] = m /\ send_pkt[k] = p}
              bad_mut == mutated_slots /= {}
              bad_uaf == (mgr_state[m] /= "alive") \/ (pkt_refs[m][p] = 0)
              \* retainSend asserts slot.refs == 1 (utp_packet_pool.zig:116)
              bad_ret == (pkt_refs[m][p] /= 1)
          IN
          /\ concurrent_mutation_fault' = (concurrent_mutation_fault \/ bad_mut)
          /\ uaf_fault' = (uaf_fault \/ bad_uaf)
          /\ retain_precond_fault' = (retain_precond_fault \/ bad_ret)
          /\ pkt_needs_resend' = [pkt_needs_resend EXCEPT ![m][p] = FALSE]
          /\ pkt_refs' = [pkt_refs EXCEPT ![m][p] = @ + 1]
          /\ mgr_owners' = [mgr_owners EXCEPT ![m] = @ + 1]
          /\ send_active' = [send_active EXCEPT ![s] = TRUE]
          /\ send_mgr' = [send_mgr EXCEPT ![s] = m]
          /\ send_pkt' = [send_pkt EXCEPT ![s] = p]
          /\ send_in_kernel' = [send_in_kernel EXCEPT ![s] = TRUE]
          /\ send_mutated_while_lent' = [k \in SEND_SLOTS |->
                                           IF k = s THEN FALSE
                                           ELSE send_mutated_while_lent[k] \/ (k \in mutated_slots)]
          /\ utp_send_inflight' = utp_send_inflight + 1
    /\ UNCHANGED <<mgr_state, mgr_sock_open, pkt_in_out_buf, pkt_acked,
                   el_utp_manager, shutting_down, shutdown_done>>

\* 5b. CollectRetransmit (slots full / fallback copy): mutates header, clears needs_resend,
\* does NOT borrow into send slot (queueUtpPacket copies bytes).
CollectRetransmitUnshared(p) ==
    /\ ~shutting_down
    /\ el_utp_manager /= NONE
    /\ LET m == el_utp_manager
       IN
       /\ mgr_sock_open[m]
       /\ pkt_in_out_buf[m][p]
       /\ ~pkt_acked[m][p]
       /\ pkt_needs_resend[m][p]
       /\ ~(pkt_refs[m][p] > 1)
       /\ LET mutated_slots == {k \in SEND_SLOTS : send_in_kernel[k] /\ send_mgr[k] = m /\ send_pkt[k] = p}
              bad_mut == mutated_slots /= {}
              bad_uaf == (mgr_state[m] /= "alive") \/ (pkt_refs[m][p] = 0)
          IN
          /\ concurrent_mutation_fault' = (concurrent_mutation_fault \/ bad_mut)
          /\ uaf_fault' = (uaf_fault \/ bad_uaf)
          /\ pkt_needs_resend' = [pkt_needs_resend EXCEPT ![m][p] = FALSE]
          /\ send_mutated_while_lent' = [k \in SEND_SLOTS |->
                                           send_mutated_while_lent[k] \/ (k \in mutated_slots)]
    /\ UNCHANGED <<
        mgr_state, mgr_owners, mgr_sock_open,
        pkt_refs, pkt_in_out_buf, pkt_acked,
        send_active, send_mgr, send_pkt, send_in_kernel,
        utp_send_inflight, el_utp_manager, shutting_down, shutdown_done,
        retain_precond_fault
       >>

\* 6. CloseSocket: mgr.reset / freeSlot -> sock.deinit() frees all out_buf handles
\* Models src/net/utp_manager.zig:449-459 & src/net/utp.zig:350-353
CloseSocket ==
    /\ ~shutting_down
    /\ el_utp_manager /= NONE
    /\ LET m == el_utp_manager
       IN
       /\ mgr_sock_open[m]
       /\ LET bad_uaf == (mgr_state[m] /= "alive") \/ SocketDeinitUaf(pkt_refs[m], pkt_in_out_buf[m])
          IN
          /\ uaf_fault' = (uaf_fault \/ bad_uaf)
          /\ mgr_sock_open' = [mgr_sock_open EXCEPT ![m] = FALSE]
          /\ pkt_refs' = [pkt_refs EXCEPT ![m] = SocketDeinitRefs(pkt_refs[m], pkt_in_out_buf[m])]
          /\ pkt_in_out_buf' = [pkt_in_out_buf EXCEPT ![m] = [p \in PKT_SLOTS |-> FALSE]]
          /\ pkt_acked' = [pkt_acked EXCEPT ![m] = [p \in PKT_SLOTS |-> FALSE]]
          /\ pkt_needs_resend' = [pkt_needs_resend EXCEPT ![m] = [p \in PKT_SLOTS |-> FALSE]]
    /\ UNCHANGED <<
        mgr_state, mgr_owners,
        send_active, send_mgr, send_pkt, send_in_kernel, send_mutated_while_lent,
        utp_send_inflight, el_utp_manager, shutting_down, shutdown_done,
        retain_precond_fault, concurrent_mutation_fault
       >>

\* 7. DetachListener: detachUtpListener() closes peer sockets (or leaves unaccepted socket
\* for mgr.deinit), calls mgr.release(), sets el_utp_manager = null.
\* Models src/io/event_loop.zig:2238-2263
DetachListener(close_sock) ==
    /\ ~shutting_down
    /\ el_utp_manager /= NONE
    /\ LET m == el_utp_manager
           bad_mgr_uaf == (mgr_state[m] /= "alive") \/ (mgr_owners[m] = 0)
           new_owners == IF mgr_owners[m] > 0 THEN mgr_owners[m] - 1 ELSE 0
           will_deinit == (new_owners = 0)
           should_close == mgr_sock_open[m] /\ (close_sock \/ will_deinit)
           sock_uaf == should_close /\ SocketDeinitUaf(pkt_refs[m], pkt_in_out_buf[m])
       IN
       /\ uaf_fault' = (uaf_fault \/ bad_mgr_uaf \/ sock_uaf)
       /\ el_utp_manager' = NONE
       /\ mgr_owners' = [mgr_owners EXCEPT ![m] = new_owners]
       /\ mgr_state' = IF will_deinit THEN [mgr_state EXCEPT ![m] = "freed"] ELSE mgr_state
       /\ IF should_close
          THEN /\ mgr_sock_open' = [mgr_sock_open EXCEPT ![m] = FALSE]
               /\ pkt_refs' = [pkt_refs EXCEPT ![m] = SocketDeinitRefs(pkt_refs[m], pkt_in_out_buf[m])]
               /\ pkt_in_out_buf' = [pkt_in_out_buf EXCEPT ![m] = [p \in PKT_SLOTS |-> FALSE]]
               /\ pkt_acked' = [pkt_acked EXCEPT ![m] = [p \in PKT_SLOTS |-> FALSE]]
               /\ pkt_needs_resend' = [pkt_needs_resend EXCEPT ![m] = [p \in PKT_SLOTS |-> FALSE]]
          ELSE UNCHANGED <<mgr_sock_open, pkt_refs, pkt_in_out_buf, pkt_acked, pkt_needs_resend>>
    /\ UNCHANGED <<
        send_active, send_mgr, send_pkt, send_in_kernel, send_mutated_while_lent,
        utp_send_inflight, shutting_down, shutdown_done,
        retain_precond_fault, concurrent_mutation_fault
       >>

\* 8. InstallNewListener: useUtpListener installs generation 2 manager (even while gen 1
\* may still have in-flight sends in utp_send_slots!).
\* Models src/io/event_loop.zig:2175-2228
InstallNewListener ==
    /\ ~shutting_down
    /\ el_utp_manager = NONE
    /\ mgr_state[2] = "unborn"
    /\ mgr_state' = [mgr_state EXCEPT ![2] = "alive"]
    /\ mgr_owners' = [mgr_owners EXCEPT ![2] = 1]
    /\ mgr_sock_open' = [mgr_sock_open EXCEPT ![2] = TRUE]
    /\ el_utp_manager' = 2
    /\ UNCHANGED <<
        pkt_refs, pkt_in_out_buf, pkt_acked, pkt_needs_resend,
        send_active, send_mgr, send_pkt, send_in_kernel, send_mutated_while_lent,
        utp_send_inflight, shutting_down, shutdown_done,
        uaf_fault, retain_precond_fault, concurrent_mutation_fault
       >>

\* 9a. ShutdownBegin: deinit resets active uTP connections and starts draining sends
\* Models src/io/event_loop.zig:870, 901-926
ShutdownBegin ==
    /\ ~shutting_down
    /\ shutting_down' = TRUE
    /\ IF el_utp_manager /= NONE /\ mgr_sock_open[el_utp_manager]
       THEN LET m == el_utp_manager
                sock_uaf == SocketDeinitUaf(pkt_refs[m], pkt_in_out_buf[m])
            IN /\ uaf_fault' = (uaf_fault \/ sock_uaf)
               /\ mgr_sock_open' = [mgr_sock_open EXCEPT ![m] = FALSE]
               /\ pkt_refs' = [pkt_refs EXCEPT ![m] = SocketDeinitRefs(pkt_refs[m], pkt_in_out_buf[m])]
               /\ pkt_in_out_buf' = [pkt_in_out_buf EXCEPT ![m] = [p \in PKT_SLOTS |-> FALSE]]
               /\ pkt_acked' = [pkt_acked EXCEPT ![m] = [p \in PKT_SLOTS |-> FALSE]]
               /\ pkt_needs_resend' = [pkt_needs_resend EXCEPT ![m] = [p \in PKT_SLOTS |-> FALSE]]
       ELSE UNCHANGED <<mgr_sock_open, pkt_refs, pkt_in_out_buf, pkt_acked, pkt_needs_resend, uaf_fault>>
    /\ UNCHANGED <<
        mgr_state, mgr_owners,
        send_active, send_mgr, send_pkt, send_in_kernel, send_mutated_while_lent,
        utp_send_inflight, el_utp_manager, shutdown_done,
        retain_precond_fault, concurrent_mutation_fault
       >>

\* 9b. ShutdownDrainFinish: after utp_send_inflight == 0 (drainRemainingCqes),
\* releases el_utp_manager (event_loop.zig:1064).
ShutdownDrainFinish ==
    /\ shutting_down
    /\ ~shutdown_done
    /\ utp_send_inflight = 0
    /\ shutdown_done' = TRUE
    /\ IF el_utp_manager /= NONE
       THEN LET m == el_utp_manager
                bad_uaf == (mgr_state[m] /= "alive") \/ (mgr_owners[m] = 0)
                new_owners == IF mgr_owners[m] > 0 THEN mgr_owners[m] - 1 ELSE 0
                will_deinit == (new_owners = 0)
                should_close == mgr_sock_open[m] /\ will_deinit
                sock_uaf == should_close /\ SocketDeinitUaf(pkt_refs[m], pkt_in_out_buf[m])
            IN /\ uaf_fault' = (uaf_fault \/ bad_uaf \/ sock_uaf)
               /\ el_utp_manager' = NONE
               /\ mgr_owners' = [mgr_owners EXCEPT ![m] = new_owners]
               /\ mgr_state' = IF will_deinit THEN [mgr_state EXCEPT ![m] = "freed"] ELSE mgr_state
               /\ IF should_close
                  THEN /\ mgr_sock_open' = [mgr_sock_open EXCEPT ![m] = FALSE]
                       /\ pkt_refs' = [pkt_refs EXCEPT ![m] = SocketDeinitRefs(pkt_refs[m], pkt_in_out_buf[m])]
                       /\ pkt_in_out_buf' = [pkt_in_out_buf EXCEPT ![m] = [p \in PKT_SLOTS |-> FALSE]]
                       /\ pkt_acked' = [pkt_acked EXCEPT ![m] = [p \in PKT_SLOTS |-> FALSE]]
                       /\ pkt_needs_resend' = [pkt_needs_resend EXCEPT ![m] = [p \in PKT_SLOTS |-> FALSE]]
                  ELSE UNCHANGED <<mgr_sock_open, pkt_refs, pkt_in_out_buf, pkt_acked, pkt_needs_resend>>
       ELSE UNCHANGED <<el_utp_manager, mgr_owners, mgr_state, mgr_sock_open,
                        pkt_refs, pkt_in_out_buf, pkt_acked, pkt_needs_resend, uaf_fault>>
    /\ UNCHANGED <<
        send_active, send_mgr, send_pkt, send_in_kernel, send_mutated_while_lent,
        utp_send_inflight, shutting_down,
        retain_precond_fault, concurrent_mutation_fault
       >>

ShutdownIdle ==
    /\ shutdown_done
    /\ UNCHANGED vars

-----------------------------------------------------------------------------
(* Next-state relation *)

Next ==
    \/ OpenSocket
    \/ \E p \in PKT_SLOTS, s \in SEND_SLOTS : SendDataPacketShared(p, s)
    \/ \E p \in PKT_SLOTS : SendDataPacketUnshared(p)
    \/ \E s \in SEND_SLOTS : SendNonShared(s)
    \/ \E p \in PKT_SLOTS : MarkNeedsResend(p)
    \/ \E p \in PKT_SLOTS : AckArrives(p)
    \/ \E s \in SEND_SLOTS : SendComplete(s)
    \/ \E p \in PKT_SLOTS, s \in SEND_SLOTS : CollectRetransmitShared(p, s)
    \/ \E p \in PKT_SLOTS : CollectRetransmitUnshared(p)
    \/ CloseSocket
    \/ \E cs \in BOOLEAN : DetachListener(cs)
    \/ InstallNewListener
    \/ ShutdownBegin
    \/ ShutdownDrainFinish
    \/ ShutdownIdle

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants *)

TypeOK ==
    /\ mgr_state \in [MANAGERS -> {"unborn", "alive", "freed"}]
    /\ mgr_owners \in [MANAGERS -> Nat]
    /\ mgr_sock_open \in [MANAGERS -> BOOLEAN]
    /\ send_active \in [SEND_SLOTS -> BOOLEAN]
    /\ send_in_kernel \in [SEND_SLOTS -> BOOLEAN]
    /\ send_mutated_while_lent \in [SEND_SLOTS -> BOOLEAN]
    /\ utp_send_inflight \in Nat
    /\ shutting_down \in BOOLEAN
    /\ shutdown_done \in BOOLEAN

NoConcurrentHeaderMutation ==
    /\ ~concurrent_mutation_fault
    /\ \A s \in SEND_SLOTS : ~send_mutated_while_lent[s]

NoUseAfterFree ==
    /\ ~uaf_fault
    /\ \A s \in SEND_SLOTS :
          (send_active[s] /\ send_mgr[s] /= NONE) =>
              /\ mgr_state[send_mgr[s]] = "alive"
              /\ pkt_refs[send_mgr[s]][send_pkt[s]] > 0

RetainPrecondition == ~retain_precond_fault

RefCountExact ==
    \A m \in MANAGERS, p \in PKT_SLOTS :
        pkt_refs[m][p] = (IF pkt_in_out_buf[m][p] THEN 1 ELSE 0) + KernelSendCount(m, p)

ManagerOwnersExact ==
    \A m \in MANAGERS :
        /\ mgr_owners[m] = (IF el_utp_manager = m THEN 1 ELSE 0) + KernelSendsForMgr(m)
        /\ (mgr_state[m] = "alive") <=> (mgr_owners[m] > 0)

InflightExact ==
    utp_send_inflight = Cardinality({s \in SEND_SLOTS : send_active[s]})

NoLeakOnQuiesce ==
    ( /\ el_utp_manager = NONE
      /\ utp_send_inflight = 0
      /\ \A m \in MANAGERS : ~mgr_sock_open[m]
    ) => \A m \in MANAGERS :
            /\ mgr_state[m] /= "alive"
            /\ mgr_owners[m] = 0
            /\ \A p \in PKT_SLOTS : pkt_refs[m][p] = 0

ShutdownClean ==
    shutdown_done =>
        /\ el_utp_manager = NONE
        /\ utp_send_inflight = 0
        /\ \A m \in MANAGERS :
              /\ mgr_state[m] /= "alive"
              /\ mgr_owners[m] = 0
              /\ ~mgr_sock_open[m]
              /\ \A p \in PKT_SLOTS : pkt_refs[m][p] = 0

=============================================================================
