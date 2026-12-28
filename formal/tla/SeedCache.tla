----------------------------- MODULE SeedCache -----------------------------
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    BUFFERS,        \* e.g. {1, 2} or {1, 2, 3}
    TORRENTS,       \* e.g. {1, 2}
    PIECES,         \* e.g. {1, 2}
    LIVE_LIMIT,     \* e.g. 1 (exact boundary where 1 cached piece fills live_limit)
    MAX_QUEUED,     \* e.g. 2
    MAX_SENDS,      \* e.g. 2
    MODE            \* "main_bug" | "fix_deferred" | "fix_refcounted"

NONE == 0
NO_PIECE == [torrent |-> 0, piece |-> 0]

VARIABLES
    \* Per-PieceBuffer state (src/io/buffer_pools.zig)
    ref_count,          \* [BUFFERS -> Nat]
    in_deferred,        \* [BUFFERS -> BOOLEAN]
    in_retained,        \* [BUFFERS -> BOOLEAN]
    in_free_wrappers,   \* [BUFFERS -> BOOLEAN]
    in_use_by_read,     \* [BUFFERS -> BOOLEAN]
    in_use_by_hasher,   \* [BUFFERS -> BOOLEAN]
    in_use_by_send,     \* [BUFFERS -> Nat]
    read_owner,         \* [BUFFERS -> {NONE} \cup [torrent: TORRENTS, piece: PIECES]]

    \* EventLoop seed cache & batching state (src/io/event_loop.zig, src/io/seed_handler.zig)
    cached_piece,           \* NONE or [torrent: TORRENTS, piece: PIECES]
    cached_piece_buffer,    \* NONE or b \in BUFFERS
    deferred_piece_buffers, \* Seq(BUFFERS) - models intrusive singly-linked list
    queued_responses,       \* Seq([buf: BUFFERS, torrent: TORRENTS])
    live_bytes,             \* Nat (each buffer has storage size = 1 unit)

    \* Torrent & lifecycle state
    torrents_alive,     \* SUBSET TORRENTS
    shutting_down,      \* BOOLEAN
    shutdown_done,      \* BOOLEAN

    \* Safety fault latches
    uaf_fault,          \* BOOLEAN
    double_free_fault,  \* BOOLEAN
    list_alias_fault    \* BOOLEAN

vars == <<
    ref_count, in_deferred, in_retained, in_free_wrappers,
    in_use_by_read, in_use_by_hasher, in_use_by_send, read_owner,
    cached_piece, cached_piece_buffer, deferred_piece_buffers, queued_responses,
    live_bytes, torrents_alive, shutting_down, shutdown_done,
    uaf_fault, double_free_fault, list_alias_fault
>>

-----------------------------------------------------------------------------
(* Helpers *)

CountInQueued(seq, b) ==
    Cardinality({i \in 1..Len(seq) : seq[i].buf = b})

CountInSeq(seq, b) ==
    Cardinality({i \in 1..Len(seq) : seq[i] = b})

TotalSends ==
    LET RECURSIVE Sum(_)
        Sum(S) == IF S = {} THEN 0
                  ELSE LET x == CHOOSE y \in S : TRUE
                       IN in_use_by_send[x] + Sum(S \ {x})
    IN Sum(BUFFERS)

\* Exact model of seed_handler.zig:201-222 hasUploadRoom()
HasUploadRoom(t, p) ==
    \/ live_bytes < LIVE_LIMIT
    \/ /\ cached_piece /= NO_PIECE
       /\ cached_piece.torrent = t
       /\ cached_piece.piece = p
    \/ /\ cached_piece /= NO_PIECE
       /\ cached_piece_buffer /= NONE
       /\ ref_count[cached_piece_buffer] = 1
       /\ 1 = live_bytes
    \/ \E b \in BUFFERS :
          /\ (in_use_by_read[b] \/ in_use_by_hasher[b])
          /\ read_owner[b] = [torrent |-> t, piece |-> p]

\* Release a map of decrement counts [BUFFERS -> Nat] from ref_count.
\* For buffers whose ref_count drops to 0, decrement live_bytes and place into
\* retained_heap or free_wrappers (chosen by ret_choice[b] \in BOOLEAN).
\* cleared_deferred is the set of buffers being unlinked from deferred_piece_buffers
\* right before releasePieceBuffer is called.
ApplyReleases(decs, cleared_deferred, ret_choice) ==
    LET bad_df == \E b \in BUFFERS : decs[b] > ref_count[b]
        new_rc == [b \in BUFFERS |->
                    IF decs[b] <= ref_count[b] THEN ref_count[b] - decs[b] ELSE 0]
        newly_freed == {b \in BUFFERS : ref_count[b] > 0 /\ new_rc[b] = 0}
        still_def == [b \in BUFFERS |-> in_deferred[b] /\ b \notin cleared_deferred]
        bad_alias == \E b \in newly_freed :
                        still_def[b] \/ in_retained[b] \/ in_free_wrappers[b]
    IN [
        rc |-> new_rc,
        lb |-> live_bytes - Cardinality(newly_freed),
        def |-> still_def,
        ret |-> [b \in BUFFERS |->
                    IF b \in newly_freed THEN ret_choice[b] ELSE in_retained[b]],
        fw  |-> [b \in BUFFERS |->
                    IF b \in newly_freed THEN ~ret_choice[b] ELSE in_free_wrappers[b]],
        df_fault |-> double_free_fault \/ bad_df,
        al_fault |-> list_alias_fault \/ bad_alias
    ]

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ ref_count = [b \in BUFFERS |-> 0]
    /\ in_deferred = [b \in BUFFERS |-> FALSE]
    /\ in_retained = [b \in BUFFERS |-> FALSE]
    /\ in_free_wrappers = [b \in BUFFERS |-> FALSE]
    /\ in_use_by_read = [b \in BUFFERS |-> FALSE]
    /\ in_use_by_hasher = [b \in BUFFERS |-> FALSE]
    /\ in_use_by_send = [b \in BUFFERS |-> 0]
    /\ read_owner = [b \in BUFFERS |-> NO_PIECE]
    /\ cached_piece = NO_PIECE
    /\ cached_piece_buffer = NONE
    /\ deferred_piece_buffers = <<>>
    /\ queued_responses = <<>>
    /\ live_bytes = 0
    /\ torrents_alive = TORRENTS
    /\ shutting_down = FALSE
    /\ shutdown_done = FALSE
    /\ uaf_fault = FALSE
    /\ double_free_fault = FALSE
    /\ list_alias_fault = FALSE

-----------------------------------------------------------------------------
(* Actions *)

\* 1. Cache hit in serveBlock (seed_handler.zig:282-290)
ServeCachedHit(t, p) ==
    /\ ~shutting_down
    /\ t \in torrents_alive
    /\ cached_piece = [torrent |-> t, piece |-> p]
    /\ cached_piece_buffer /= NONE
    /\ Len(queued_responses) < MAX_QUEUED
    /\ queued_responses' = Append(queued_responses, [buf |-> cached_piece_buffer, torrent |-> t])
    /\ ref_count' = IF MODE = "fix_refcounted"
                    THEN [ref_count EXCEPT ![cached_piece_buffer] = @ + 1]
                    ELSE ref_count
    /\ UNCHANGED <<
        in_deferred, in_retained, in_free_wrappers,
        in_use_by_read, in_use_by_hasher, in_use_by_send, read_owner,
        cached_piece, cached_piece_buffer, deferred_piece_buffers,
        live_bytes, torrents_alive, shutting_down, shutdown_done,
        uaf_fault, double_free_fault, list_alias_fault
       >>

\* 2. StartRead: serveBlock allocates a PieceBuffer and submits disk read (seed_handler.zig:331-387)
StartRead(t, p, b) ==
    /\ ~shutting_down
    /\ t \in torrents_alive
    /\ HasUploadRoom(t, p)
    /\ cached_piece /= [torrent |-> t, piece |-> p]
    /\ ~\E ob \in BUFFERS : (in_use_by_read[ob] \/ in_use_by_hasher[ob]) /\ read_owner[ob] = [torrent |-> t, piece |-> p]
    /\ ref_count[b] = 0
    /\ ref_count' = [ref_count EXCEPT ![b] = 1]
    /\ in_retained' = [in_retained EXCEPT ![b] = FALSE]
    /\ in_free_wrappers' = [in_free_wrappers EXCEPT ![b] = FALSE]
    /\ in_use_by_read' = [in_use_by_read EXCEPT ![b] = TRUE]
    /\ read_owner' = [read_owner EXCEPT ![b] = [torrent |-> t, piece |-> p]]
    /\ live_bytes' = live_bytes + 1
    /\ UNCHANGED <<
        in_deferred, in_use_by_hasher, in_use_by_send,
        cached_piece, cached_piece_buffer, deferred_piece_buffers, queued_responses,
        torrents_alive, shutting_down, shutdown_done,
        uaf_fault, double_free_fault, list_alias_fault
       >>

\* 3a. FinishReadToHasher: finishReadSpan -> startCheck (seed_handler.zig:409, 415-430)
FinishReadToHasher(b) ==
    /\ ~shutting_down
    /\ in_use_by_read[b]
    /\ read_owner[b].torrent \in torrents_alive
    /\ in_use_by_read' = [in_use_by_read EXCEPT ![b] = FALSE]
    /\ in_use_by_hasher' = [in_use_by_hasher EXCEPT ![b] = TRUE]
    /\ UNCHANGED <<
        ref_count, in_deferred, in_retained, in_free_wrappers,
        in_use_by_send, read_owner,
        cached_piece, cached_piece_buffer, deferred_piece_buffers, queued_responses,
        live_bytes, torrents_alive, shutting_down, shutdown_done,
        uaf_fault, double_free_fault, list_alias_fault
       >>

\* 3b. FinishReadDrop: finishReadSpan -> dropRead (torrent gone, read error, or shutdown)
FinishReadDrop(b, to_retained) ==
    /\ in_use_by_read[b]
    /\ LET decs == [x \in BUFFERS |-> IF x = b THEN 1 ELSE 0]
           ret_choice == [x \in BUFFERS |-> to_retained]
           res == ApplyReleases(decs, {}, ret_choice)
       IN /\ in_use_by_read' = [in_use_by_read EXCEPT ![b] = FALSE]
          /\ read_owner' = [read_owner EXCEPT ![b] = NO_PIECE]
          /\ ref_count' = res.rc
          /\ live_bytes' = res.lb
          /\ in_deferred' = res.def
          /\ in_retained' = res.ret
          /\ in_free_wrappers' = res.fw
          /\ double_free_fault' = res.df_fault
          /\ list_alias_fault' = res.al_fault
    /\ UNCHANGED <<
        in_use_by_hasher, in_use_by_send,
        cached_piece, cached_piece_buffer, deferred_piece_buffers, queued_responses,
        torrents_alive, shutting_down, shutdown_done, uaf_fault
       >>

\* 4. AnswerRead helper (shared by FinishReadDirectToCache and FinishHashToCache)
\* Models seed_handler.zig:467-498 (answerRead + answerFromRead)
AnswerRead(b, from_hasher, queue_it, to_retained) ==
    /\ read_owner[b].torrent \in torrents_alive
    /\ (~queue_it \/ Len(queued_responses) < MAX_QUEUED)
    /\ LET owner == read_owner[b]
           old == cached_piece_buffer
           \* In fix_refcounted, old is released immediately; in main_bug/fix_deferred, old is deferred.
           rc_after_q == IF queue_it /\ MODE = "fix_refcounted"
                         THEN [ref_count EXCEPT ![b] = @ + 1]
                         ELSE ref_count
           \* Check list aliasing if deferring old
           defer_alias == /\ MODE \in {"main_bug", "fix_deferred"}
                          /\ old /= NONE
                          /\ (in_deferred[old] \/ in_retained[old] \/ in_free_wrappers[old])
       IN
       /\ in_use_by_read' = IF from_hasher THEN in_use_by_read ELSE [in_use_by_read EXCEPT ![b] = FALSE]
       /\ in_use_by_hasher' = IF from_hasher THEN [in_use_by_hasher EXCEPT ![b] = FALSE] ELSE in_use_by_hasher
       /\ read_owner' = [read_owner EXCEPT ![b] = NO_PIECE]
       /\ cached_piece' = owner
       /\ cached_piece_buffer' = b
       /\ queued_responses' = IF queue_it
                              THEN Append(queued_responses, [buf |-> b, torrent |-> owner.torrent])
                              ELSE queued_responses
       /\ IF MODE = "fix_refcounted"
          THEN IF old /= NONE
               THEN LET bad_df == rc_after_q[old] < 1
                        new_old_rc == IF bad_df THEN 0 ELSE rc_after_q[old] - 1
                        freed == rc_after_q[old] > 0 /\ new_old_rc = 0
                        bad_al == freed /\ (in_deferred[old] \/ in_retained[old] \/ in_free_wrappers[old])
                    IN /\ ref_count' = [rc_after_q EXCEPT ![old] = new_old_rc]
                       /\ live_bytes' = IF freed THEN live_bytes - 1 ELSE live_bytes
                       /\ in_retained' = IF freed THEN [in_retained EXCEPT ![old] = to_retained] ELSE in_retained
                       /\ in_free_wrappers' = IF freed THEN [in_free_wrappers EXCEPT ![old] = ~to_retained] ELSE in_free_wrappers
                       /\ in_deferred' = in_deferred
                       /\ deferred_piece_buffers' = deferred_piece_buffers
                       /\ double_free_fault' = (double_free_fault \/ bad_df)
                       /\ list_alias_fault' = (list_alias_fault \/ bad_al)
               ELSE /\ ref_count' = rc_after_q
                    /\ UNCHANGED <<live_bytes, in_retained, in_free_wrappers, in_deferred,
                                   deferred_piece_buffers, double_free_fault, list_alias_fault>>
          ELSE \* main_bug or fix_deferred: defer old cached_piece_buffer
               /\ ref_count' = rc_after_q
               /\ IF old /= NONE
                  THEN /\ in_deferred' = [in_deferred EXCEPT ![old] = TRUE]
                       /\ deferred_piece_buffers' = Append(deferred_piece_buffers, old)
                       /\ list_alias_fault' = (list_alias_fault \/ defer_alias)
                  ELSE UNCHANGED <<in_deferred, deferred_piece_buffers, list_alias_fault>>
               /\ UNCHANGED <<live_bytes, in_retained, in_free_wrappers, double_free_fault>>
    /\ UNCHANGED <<in_use_by_send, torrents_alive, shutting_down, shutdown_done, uaf_fault>>

FinishReadDirectToCache(b, queue_it, to_retained) ==
    /\ in_use_by_read[b]
    /\ AnswerRead(b, FALSE, queue_it, to_retained)

FinishHashToCache(b, queue_it, to_retained) ==
    /\ ~shutting_down
    /\ in_use_by_hasher[b]
    /\ AnswerRead(b, TRUE, queue_it, to_retained)

FinishHashDrop(b, to_retained) ==
    /\ ~shutting_down
    /\ in_use_by_hasher[b]
    /\ LET decs == [x \in BUFFERS |-> IF x = b THEN 1 ELSE 0]
           ret_choice == [x \in BUFFERS |-> to_retained]
           res == ApplyReleases(decs, {}, ret_choice)
       IN /\ in_use_by_hasher' = [in_use_by_hasher EXCEPT ![b] = FALSE]
          /\ read_owner' = [read_owner EXCEPT ![b] = NO_PIECE]
          /\ ref_count' = res.rc
          /\ live_bytes' = res.lb
          /\ in_deferred' = res.def
          /\ in_retained' = res.ret
          /\ in_free_wrappers' = res.fw
          /\ double_free_fault' = res.df_fault
          /\ list_alias_fault' = res.al_fault
    /\ UNCHANGED <<
        in_use_by_read, in_use_by_send,
        cached_piece, cached_piece_buffer, deferred_piece_buffers, queued_responses,
        torrents_alive, shutting_down, shutdown_done, uaf_fault
       >>

\* 5. CancelQueuedResponse (seed_handler.zig:502-524)
CancelQueuedResponse(idx, to_retained) ==
    /\ ~shutting_down
    /\ idx \in 1..Len(queued_responses)
    /\ LET b == queued_responses[idx].buf
           new_q == SubSeq(queued_responses, 1, idx - 1) \o SubSeq(queued_responses, idx + 1, Len(queued_responses))
       IN
       /\ queued_responses' = new_q
       /\ IF MODE = "fix_refcounted"
          THEN LET decs == [x \in BUFFERS |-> IF x = b THEN 1 ELSE 0]
                   res == ApplyReleases(decs, {}, [x \in BUFFERS |-> to_retained])
               IN /\ ref_count' = res.rc
                  /\ live_bytes' = res.lb
                  /\ in_deferred' = res.def
                  /\ in_retained' = res.ret
                  /\ in_free_wrappers' = res.fw
                  /\ double_free_fault' = res.df_fault
                  /\ list_alias_fault' = res.al_fault
          ELSE UNCHANGED <<ref_count, live_bytes, in_deferred, in_retained, in_free_wrappers,
                           double_free_fault, list_alias_fault>>
    /\ UNCHANGED <<
        in_use_by_read, in_use_by_hasher, in_use_by_send, read_owner,
        cached_piece, cached_piece_buffer, deferred_piece_buffers,
        torrents_alive, shutting_down, shutdown_done, uaf_fault
       >>

\* 6. FlushQueuedResponses (seed_handler.zig:528-609)
\* Models retaining buffers into plaintext vectored sends (or copying/dropping)
\* and releasing deferred_piece_buffers (or queued_responses' own refs in fix_refcounted).
FlushQueuedResponses(vectored_mask, to_retained) ==
    /\ ~shutting_down
    /\ (Len(queued_responses) > 0 \/ Len(deferred_piece_buffers) > 0)
    /\ LET n == Len(queued_responses)
           \* Only alive-torrent responses chosen for plaintext vectored send retain a send ref
           sent_indices == {i \in 1..n : i \in vectored_mask /\ queued_responses[i].torrent \in torrents_alive}
           adds == [b \in BUFFERS |-> Cardinality({i \in sent_indices : queued_responses[i].buf = b})]
           \* Check UAF when reading queued_responses[i].buf during flush
           bad_uaf == \E i \in 1..n :
                         LET b == queued_responses[i].buf
                         IN queued_responses[i].torrent \in torrents_alive /\
                            (ref_count[b] = 0 \/ in_retained[b] \/ in_free_wrappers[b])
           \* First retain for vectored sends
           rc_after_retain == [b \in BUFFERS |-> ref_count[b] + adds[b]]
           \* Then release deferred_piece_buffers (main_bug/fix_deferred) or queued_responses (fix_refcounted)
           decs == [b \in BUFFERS |->
                       IF MODE = "fix_refcounted"
                       THEN CountInQueued(queued_responses, b)
                       ELSE CountInSeq(deferred_piece_buffers, b)]
           cleared_def == {deferred_piece_buffers[i] : i \in 1..Len(deferred_piece_buffers)}
           bad_df == \E b \in BUFFERS : decs[b] > rc_after_retain[b]
           new_rc == [b \in BUFFERS |->
                        IF decs[b] <= rc_after_retain[b] THEN rc_after_retain[b] - decs[b] ELSE 0]
           newly_freed == {b \in BUFFERS : rc_after_retain[b] > 0 /\ new_rc[b] = 0}
           still_def == [b \in BUFFERS |-> in_deferred[b] /\ b \notin cleared_def]
           bad_al == \E b \in newly_freed :
                        still_def[b] \/ in_retained[b] \/ in_free_wrappers[b]
       IN
       /\ TotalSends + Cardinality(sent_indices) <= MAX_SENDS
       /\ uaf_fault' = (uaf_fault \/ bad_uaf)
       /\ in_use_by_send' = [b \in BUFFERS |-> in_use_by_send[b] + adds[b]]
       /\ ref_count' = new_rc
       /\ live_bytes' = live_bytes - Cardinality(newly_freed)
       /\ in_deferred' = still_def
       /\ in_retained' = [b \in BUFFERS |->
                            IF b \in newly_freed THEN to_retained ELSE in_retained[b]]
       /\ in_free_wrappers' = [b \in BUFFERS |->
                                 IF b \in newly_freed THEN ~to_retained ELSE in_free_wrappers[b]]
       /\ double_free_fault' = (double_free_fault \/ bad_df)
       /\ list_alias_fault' = (list_alias_fault \/ bad_al)
       /\ queued_responses' = <<>>
       /\ deferred_piece_buffers' = <<>>
    /\ UNCHANGED <<
        in_use_by_read, in_use_by_hasher, read_owner,
        cached_piece, cached_piece_buffer,
        torrents_alive, shutting_down, shutdown_done
       >>

\* 7. SendComplete: releaseVectoredSendState (event_loop.zig:3960-3965)
SendComplete(b, to_retained) ==
    /\ in_use_by_send[b] > 0
    /\ LET bad_uaf == (ref_count[b] = 0 \/ in_retained[b] \/ in_free_wrappers[b])
           decs == [x \in BUFFERS |-> IF x = b THEN 1 ELSE 0]
           res == ApplyReleases(decs, {}, [x \in BUFFERS |-> to_retained])
       IN /\ uaf_fault' = (uaf_fault \/ bad_uaf)
          /\ in_use_by_send' = [in_use_by_send EXCEPT ![b] = @ - 1]
          /\ ref_count' = res.rc
          /\ live_bytes' = res.lb
          /\ in_deferred' = res.def
          /\ in_retained' = res.ret
          /\ in_free_wrappers' = res.fw
          /\ double_free_fault' = res.df_fault
          /\ list_alias_fault' = res.al_fault
    /\ UNCHANGED <<
        in_use_by_read, in_use_by_hasher, read_owner,
        cached_piece, cached_piece_buffer, deferred_piece_buffers, queued_responses,
        torrents_alive, shutting_down, shutdown_done
       >>

\* 8. RemoveTorrent (event_loop.zig:1359-1419)
RemoveTorrent(t, to_retained) ==
    /\ ~shutting_down
    /\ t \in torrents_alive
    /\ torrents_alive' = torrents_alive \ {t}
    /\ IF cached_piece /= NO_PIECE /\ cached_piece.torrent = t
       THEN
         IF MODE = "main_bug"
         THEN \* Current main at d75f2e93 (event_loop.zig:1406-1408):
              \* clears cached_piece = null WITHOUT releasing/deferring cached_piece_buffer!
              /\ cached_piece' = NO_PIECE
              /\ UNCHANGED <<cached_piece_buffer, deferred_piece_buffers,
                             ref_count, live_bytes, in_deferred, in_retained, in_free_wrappers,
                             double_free_fault, list_alias_fault>>
         ELSE IF MODE = "fix_deferred"
         THEN \* Fixed RemoveTorrent: clear both, defer cached_piece_buffer,
              \* and release immediately if queued_responses is empty.
              LET old == cached_piece_buffer
              IN /\ cached_piece' = NO_PIECE
                 /\ cached_piece_buffer' = NONE
                 /\ IF old = NONE
                    THEN UNCHANGED <<deferred_piece_buffers, ref_count, live_bytes,
                                     in_deferred, in_retained, in_free_wrappers,
                                     double_free_fault, list_alias_fault>>
                    ELSE IF Len(queued_responses) = 0
                    THEN LET decs == [x \in BUFFERS |-> IF x = old THEN 1 ELSE 0]
                             res == ApplyReleases(decs, {}, [x \in BUFFERS |-> to_retained])
                         IN /\ ref_count' = res.rc
                            /\ live_bytes' = res.lb
                            /\ in_deferred' = res.def
                            /\ in_retained' = res.ret
                            /\ in_free_wrappers' = res.fw
                            /\ double_free_fault' = res.df_fault
                            /\ list_alias_fault' = res.al_fault
                            /\ deferred_piece_buffers' = deferred_piece_buffers
                    ELSE LET defer_alias == in_deferred[old] \/ in_retained[old] \/ in_free_wrappers[old]
                         IN /\ in_deferred' = [in_deferred EXCEPT ![old] = TRUE]
                            /\ deferred_piece_buffers' = Append(deferred_piece_buffers, old)
                            /\ list_alias_fault' = (list_alias_fault \/ defer_alias)
                            /\ UNCHANGED <<ref_count, live_bytes, in_retained, in_free_wrappers, double_free_fault>>
         ELSE \* MODE = "fix_refcounted": release cached_piece_buffer directly!
              LET old == cached_piece_buffer
              IN /\ cached_piece' = NO_PIECE
                 /\ cached_piece_buffer' = NONE
                 /\ IF old /= NONE
                    THEN LET decs == [x \in BUFFERS |-> IF x = old THEN 1 ELSE 0]
                             res == ApplyReleases(decs, {}, [x \in BUFFERS |-> to_retained])
                         IN /\ ref_count' = res.rc
                            /\ live_bytes' = res.lb
                            /\ in_deferred' = res.def
                            /\ in_retained' = res.ret
                            /\ in_free_wrappers' = res.fw
                            /\ double_free_fault' = res.df_fault
                            /\ list_alias_fault' = res.al_fault
                    ELSE UNCHANGED <<ref_count, live_bytes, in_deferred, in_retained, in_free_wrappers,
                                     double_free_fault, list_alias_fault>>
                 /\ deferred_piece_buffers' = deferred_piece_buffers
       ELSE UNCHANGED <<cached_piece, cached_piece_buffer, deferred_piece_buffers,
                        ref_count, live_bytes, in_deferred, in_retained, in_free_wrappers,
                        double_free_fault, list_alias_fault>>
    /\ UNCHANGED <<
        in_use_by_read, in_use_by_hasher, in_use_by_send, read_owner,
        queued_responses, shutting_down, shutdown_done, uaf_fault
       >>

\* 9a. ShutdownBegin: deinit Phase -1 drops hasher checks (event_loop.zig:831-833)
ShutdownBegin(to_retained) ==
    /\ ~shutting_down
    /\ shutting_down' = TRUE
    /\ LET decs == [b \in BUFFERS |-> IF in_use_by_hasher[b] THEN 1 ELSE 0]
           res == ApplyReleases(decs, {}, [b \in BUFFERS |-> to_retained])
       IN /\ in_use_by_hasher' = [b \in BUFFERS |-> FALSE]
          /\ read_owner' = [b \in BUFFERS |-> IF in_use_by_hasher[b] THEN NO_PIECE ELSE read_owner[b]]
          /\ ref_count' = res.rc
          /\ live_bytes' = res.lb
          /\ in_deferred' = res.def
          /\ in_retained' = res.ret
          /\ in_free_wrappers' = res.fw
          /\ double_free_fault' = res.df_fault
          /\ list_alias_fault' = res.al_fault
    /\ UNCHANGED <<
        in_use_by_read, in_use_by_send,
        cached_piece, cached_piece_buffer, deferred_piece_buffers, queued_responses,
        torrents_alive, shutdown_done, uaf_fault
       >>

\* 9b. ShutdownFinalize: deinit Phase 3 after drainRemainingCqes (event_loop.zig:954-985)
ShutdownFinalize ==
    /\ shutting_down
    /\ ~shutdown_done
    /\ \A b \in BUFFERS : ~in_use_by_read[b] /\ ~in_use_by_hasher[b] /\ in_use_by_send[b] = 0
    /\ LET decs == [b \in BUFFERS |->
                       (IF cached_piece_buffer = b THEN 1 ELSE 0)
                     + (IF MODE = "fix_refcounted"
                        THEN CountInQueued(queued_responses, b)
                        ELSE CountInSeq(deferred_piece_buffers, b))]
           cleared_def == {deferred_piece_buffers[i] : i \in 1..Len(deferred_piece_buffers)}
           res == ApplyReleases(decs, cleared_def, [b \in BUFFERS |-> FALSE])
       IN /\ ref_count' = res.rc
          /\ live_bytes' = res.lb
          /\ double_free_fault' = res.df_fault
          /\ list_alias_fault' = res.al_fault
          \* piece_buffer_pool.deinit frees all retained & free_wrappers
          /\ in_deferred' = [b \in BUFFERS |-> FALSE]
          /\ in_retained' = [b \in BUFFERS |-> FALSE]
          /\ in_free_wrappers' = [b \in BUFFERS |-> FALSE]
    /\ cached_piece' = NO_PIECE
    /\ cached_piece_buffer' = NONE
    /\ deferred_piece_buffers' = <<>>
    /\ queued_responses' = <<>>
    /\ shutdown_done' = TRUE
    /\ UNCHANGED <<
        in_use_by_read, in_use_by_hasher, in_use_by_send, read_owner,
        torrents_alive, shutting_down, uaf_fault
       >>

\* Stutter after shutdown_done so TLC doesn't report terminal state as deadlock
ShutdownIdle ==
    /\ shutdown_done
    /\ UNCHANGED vars

-----------------------------------------------------------------------------
(* Next-state relation *)

Next ==
    \/ \E t \in TORRENTS, p \in PIECES : ServeCachedHit(t, p)
    \/ \E t \in TORRENTS, p \in PIECES, b \in BUFFERS : StartRead(t, p, b)
    \/ \E b \in BUFFERS : FinishReadToHasher(b)
    \/ \E b \in BUFFERS, r \in BOOLEAN : FinishReadDrop(b, r)
    \/ \E b \in BUFFERS, q \in BOOLEAN, r \in BOOLEAN : FinishReadDirectToCache(b, q, r)
    \/ \E b \in BUFFERS, q \in BOOLEAN, r \in BOOLEAN : FinishHashToCache(b, q, r)
    \/ \E b \in BUFFERS, r \in BOOLEAN : FinishHashDrop(b, r)
    \/ \E idx \in 1..MAX_QUEUED, r \in BOOLEAN : CancelQueuedResponse(idx, r)
    \/ \E mask \in SUBSET (1..MAX_QUEUED), r \in BOOLEAN : FlushQueuedResponses(mask, r)
    \/ \E b \in BUFFERS, r \in BOOLEAN : SendComplete(b, r)
    \/ \E t \in TORRENTS, r \in BOOLEAN : RemoveTorrent(t, r)
    \/ \E r \in BOOLEAN : ShutdownBegin(r)
    \/ ShutdownFinalize
    \/ ShutdownIdle

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants *)

TypeOK ==
    /\ ref_count \in [BUFFERS -> Nat]
    /\ in_deferred \in [BUFFERS -> BOOLEAN]
    /\ in_retained \in [BUFFERS -> BOOLEAN]
    /\ in_free_wrappers \in [BUFFERS -> BOOLEAN]
    /\ in_use_by_read \in [BUFFERS -> BOOLEAN]
    /\ in_use_by_hasher \in [BUFFERS -> BOOLEAN]
    /\ in_use_by_send \in [BUFFERS -> Nat]
    /\ live_bytes \in Nat
    /\ shutting_down \in BOOLEAN
    /\ shutdown_done \in BOOLEAN

NoUAF ==
    /\ ~uaf_fault
    /\ \A i \in 1..Len(queued_responses) :
          LET b == queued_responses[i].buf
          IN ref_count[b] > 0 /\ ~in_retained[b] /\ ~in_free_wrappers[b]
    /\ \A b \in BUFFERS :
          (in_use_by_read[b] \/ in_use_by_hasher[b] \/ in_use_by_send[b] > 0
            \/ cached_piece_buffer = b \/ in_deferred[b])
          => (ref_count[b] > 0 /\ ~in_retained[b] /\ ~in_free_wrappers[b])

NoDoubleFree == ~double_free_fault

NoIntrusiveListAliasing ==
    /\ ~list_alias_fault
    /\ \A b \in BUFFERS :
          (IF in_deferred[b] THEN 1 ELSE 0)
        + (IF in_retained[b] THEN 1 ELSE 0)
        + (IF in_free_wrappers[b] THEN 1 ELSE 0) <= 1

LiveBytesExact ==
    live_bytes = Cardinality({b \in BUFFERS : ref_count[b] > 0})

RefCountExact ==
    \A b \in BUFFERS :
        ref_count[b] =
            (IF in_use_by_read[b] THEN 1 ELSE 0)
          + (IF in_use_by_hasher[b] THEN 1 ELSE 0)
          + in_use_by_send[b]
          + (IF cached_piece_buffer = b THEN 1 ELSE 0)
          + (IF MODE = "fix_refcounted"
             THEN CountInQueued(queued_responses, b)
             ELSE CountInSeq(deferred_piece_buffers, b))

DeferredListConsistent ==
    IF MODE = "fix_refcounted"
    THEN deferred_piece_buffers = <<>> /\ \A b \in BUFFERS : ~in_deferred[b]
    ELSE \A b \in BUFFERS :
            /\ in_deferred[b] <=> (CountInSeq(deferred_piece_buffers, b) > 0)
            /\ CountInSeq(deferred_piece_buffers, b) <= 1

CachePairConsistent ==
    (cached_piece = NO_PIECE) <=> (cached_piece_buffer = NONE)

\* When the loop is active with surviving torrents and no in-flight work,
\* hasUploadRoom MUST allow serving a new piece (no permanent upload-room deadlock).
NoUploadRoomDeadlock ==
    ( /\ ~shutting_down
      /\ torrents_alive /= {}
      /\ Len(queued_responses) = 0
      /\ deferred_piece_buffers = <<>>
      /\ \A b \in BUFFERS : ~in_use_by_read[b] /\ ~in_use_by_hasher[b] /\ in_use_by_send[b] = 0
    ) => \A t \in torrents_alive, p \in PIECES : HasUploadRoom(t, p)

NoLeakOnShutdown ==
    shutdown_done =>
        /\ live_bytes = 0
        /\ cached_piece = NO_PIECE
        /\ cached_piece_buffer = NONE
        /\ deferred_piece_buffers = <<>>
        /\ queued_responses = <<>>
        /\ \A b \in BUFFERS :
              ref_count[b] = 0 /\ ~in_deferred[b] /\ ~in_retained[b] /\ ~in_free_wrappers[b]

=============================================================================
