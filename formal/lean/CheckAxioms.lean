import Varuna

-- Unified io_uring IoContract, LoanHolder, and SimIO/RealIO Refinement
#print axioms Varuna.IoContract.io_contract_always_safe
#print axioms Varuna.IoContract.deadline_parts_holds_loan_after_first_cqe
#print axioms Varuna.IoContract.tick_fail_preserves_loans
#print axioms Varuna.IoContract.bug_bare_close_causes_uaf

#print axioms Varuna.LoanHolder.RefPool.no_uaf_while_lent
#print axioms Varuna.LoanHolder.RefPool.exclusive_mutation_safe
#print axioms Varuna.LoanHolder.RefPool.quiesce_zero_live_bytes
#print axioms Varuna.LoanHolder.gen_table_rejects_stale_handle
#print axioms Varuna.LoanHolder.loan_holder_guarantees

#print axioms Varuna.SimRefinement.sim_refines_real_modulo_documented_gaps
#print axioms Varuna.SimRefinement.gap_two_cqe_deadline_parts
#print axioms Varuna.SimRefinement.gap_blocking_pool_split
#print axioms Varuna.SimRefinement.gap_sq_full_shutdown_fallback

-- Subsystem Instances (Superseding SeedCache.tla & UtpSharedPacket.tla + Writer + RPC)
#print axioms Varuna.Instances.SeedCache.seed_step_preserves_inv
#print axioms Varuna.Instances.SeedCache.seed_cache_no_upload_room_deadlock
#print axioms Varuna.Instances.SeedCache.exists_unreferenced_under_cache_only_pressure
#print axioms Varuna.Instances.SeedCache.evict_unreferenced_step_preserves_inv
#print axioms Varuna.Instances.SeedCache.evict_unreferenced_step_decreases_cache
#print axioms Varuna.Instances.SeedCache.evict_unreferenced_loop_reaches_room
#print axioms Varuna.Instances.SeedCache.cache_only_pressure_reaches_room
#print axioms Varuna.Instances.SeedCache.bug_remove_torrent_forgets_buffer_causes_deadlock
#print axioms Varuna.Instances.SeedCache.window_base_distinguishes_cache_keys

#print axioms Varuna.Instances.UtpSharedPacket.utp_step_preserves_inv
#print axioms Varuna.Instances.UtpSharedPacket.utp_in_place_retransmit_no_concurrent_mutation
#print axioms Varuna.Instances.UtpSharedPacket.utp_inflight_send_keeps_manager_and_packet_alive
#print axioms Varuna.Instances.UtpSharedPacket.bug_missing_is_shared_allows_concurrent_mutation
#print axioms Varuna.Instances.UtpSharedPacket.bug_retain_before_sendmsg_error_leaks_packet
#print axioms Varuna.Instances.UtpSharedPacket.bug_free_manager_on_detach_causes_uaf

#print axioms Varuna.Instances.FileHandles.store_wait_step_preserves_inv
#print axioms Varuna.Instances.FileHandles.file_handles_no_close_while_in_flight
#print axioms Varuna.Instances.FileHandles.file_handles_no_double_close
#print axioms Varuna.Instances.FileHandles.file_handles_closed_once_all_drained
#print axioms Varuna.Instances.FileHandles.bug_store_deinit_closes_while_sync_in_flight
#print axioms Varuna.Instances.FileHandles.bug_abandoned_sync_forgets_release_leaks_fds

#print axioms Varuna.Instances.RpcClientSlot.ClientSlot.closeClient_preserves_inv
#print axioms Varuna.Instances.RpcClientSlot.ClientSlot.finishClosingOp_preserves_inv
#print axioms Varuna.Instances.RpcClientSlot.slab_always_safe
#print axioms Varuna.Instances.RpcClientSlot.bug_reset_while_recv_in_flight_breaks_inv

#print axioms Varuna.Instances.TorrentStoreWriter.writer_step_preserves_inv
#print axioms Varuna.Instances.TorrentStoreWriter.writer_fail_closed_sound
#print axioms Varuna.Instances.TorrentStoreWriter.writer_loss_conservation
#print axioms Varuna.Instances.TorrentStoreWriter.bug_inverted_watermark_reports_rejected_as_saved

-- BEP 52 Merkle Trees & Hash Exchange
#print axioms Varuna.Merkle.climb_eq_merkleRoot
#print axioms Varuna.Merkle.encodeHashes_complete
#print axioms Varuna.Merkle.encodeHashes_complete_single
#print axioms Varuna.Merkle.hashes_root_sound
#print axioms Varuna.Merkle.emptyPieceHash_padding_commutes
#print axioms Varuna.Merkle.missingHashes_partition_512
#print axioms Varuna.Merkle.bug_witness_unomitted_uncles_breaks_root

-- Piece-to-File Multi-Span Layout Bijection & Selective Download
#print axioms Varuna.Layout.firstFileAtByte_exact
#print axioms Varuna.Layout.mapPiece_in_bounds
#print axioms Varuna.Layout.mapPiece_pairwise_disjoint
#print axioms Varuna.Layout.mapPiece_bijection
#print axioms Varuna.Layout.pieceInFile_eq_span
#print axioms Varuna.Layout.buildPieceMask_complete
#print axioms Varuna.Layout.buildPieceMask_disjoint_false
#print axioms Varuna.Layout.bug_witness_end_piece_without_ceil
#print axioms Varuna.Layout.bug_witness_omit_boundary_piece

-- Cross-Seed File Ownership & Manifest Path Safety
#print axioms Varuna.FileOwners.mayBelongToAnother_false_implies_sole_owner
#print axioms Varuna.FileOwners.interleaved_add_corrupts_claim
#print axioms Varuna.FileOwners.candidates_scan_complete
#print axioms Varuna.FileOwners.buggy_candidates_misses_alias
#print axioms Varuna.FileOwners.manifest_path_containment_posix
#print axioms Varuna.FileOwners.manifest_path_containment

-- uTP 16-Bit Modular Sequence, Window, Reorder Buffer & SACK (bv_decide)
#print axioms Varuna.UtpSeq.seqLessThan_window_iff
#print axioms Varuna.UtpSeq.seqLessThan_window_trans
#print axioms Varuna.UtpSeq.seqLessThan_antipodal_both_true
#print axioms Varuna.UtpSeq.seqLessThan_not_globally_trans
#print axioms Varuna.UtpSeq.reorder_slot_collision_free
#print axioms Varuna.UtpSeq.deliverReordered_contiguous
#print axioms Varuna.UtpSeq.buildSelectiveAck_processAck_roundtrip

-- DHT Bounded PeerStore Termination, Clock Sweep & Anti-Starvation
#print axioms Varuna.DhtPeerStore.evict_terminates_in_at_most_two_steps
#print axioms Varuna.DhtPeerStore.announce_preserves_valid
#print axioms Varuna.DhtPeerStore.announce_preserves_heldExact
#print axioms Varuna.DhtPeerStore.sweep_preserves_valid
#print axioms Varuna.DhtPeerStore.sweep_skip_guard_backward_clock_bug_witness
#print axioms Varuna.DhtPeerStore.sweep_skip_guard_sound_with_max_expiry
#print axioms Varuna.DhtPeerStore.minority_source_never_evicted
#print axioms Varuna.DhtPeerStore.naive_fifo_starves_minority_source

-- SmartBan Honest-Peer-Never-Blamed Soundness
#print axioms Varuna.SmartBan.honest_never_blamed_as_solo_sender
#print axioms Varuna.SmartBan.honest_never_blamed_on_pass
#print axioms Varuna.SmartBan.bug_cross_block_overwrite_blames_honest_peer
#print axioms Varuna.SmartBan.bug_oom_dropping_attribution_falsely_blames_solo

-- QueueManager Bulk Reorder Equivalence & Non-Flapping
#print axioms Varuna.QueueManager.moveManyToEdge_eq_sequential
#print axioms Varuna.QueueManager.enforce_slot_oracle_invariant
#print axioms Varuna.QueueManager.bug_forward_scan_disagrees_on_duplicate_requests

-- HugePageCache Unbounded Coalescing, Pigeonhole Lemma & Infallible free()
#print axioms Varuna.HugePageCache.free_ranges_le_outstanding
#print axioms Varuna.HugePageCache.allocFromFreeRange_spec
#print axioms Varuna.HugePageCache.allocWith_valid
#print axioms Varuna.HugePageCache.findInsertIndex_spec
#print axioms Varuna.HugePageCache.collapseTail_spec
#print axioms Varuna.HugePageCache.free_valid
#print axioms Varuna.HugePageCache.free_infallible_zig
#print axioms Varuna.HugePageCache.free_infallible_tight
#print axioms Varuna.HugePageCache.bug_witness_no_collapseTail
#print axioms Varuna.HugePageCache.bug_witness_no_coalesce

-- DownloadPool Arbitrary-(N,B) Intrusive Linked-List Disjointness
#print axioms Varuna.DownloadPool.init_valid
#print axioms Varuna.DownloadPool.releasePayload_valid
#print axioms Varuna.DownloadPool.takePayload_valid
#print axioms Varuna.DownloadPool.trim_valid
#print axioms Varuna.DownloadPool.clearPayloads_valid
#print axioms Varuna.DownloadPool.bug_witness_omit_unused_pop

-- Buffers, Bitfield Loop Equivalence, SmallSendPool & UInt64 TieredArena
#print axioms Varuna.BuffersAndBitfield.VectoredSend.advance_correct
#print axioms Varuna.BuffersAndBitfield.Bitfield.byteCount_spec
#print axioms Varuna.BuffersAndBitfield.Bitfield.hasAny_u64_stride_safe
#print axioms Varuna.BuffersAndBitfield.Bitfield.hasAny_iff
#print axioms Varuna.BuffersAndBitfield.SmallSendPool.alloc_correct
#print axioms Varuna.BuffersAndBitfield.SmallSendPool.release_correct
#print axioms Varuna.BuffersAndBitfield.SmallSendPool.bug_witness_unguarded_release_oob
#print axioms Varuna.BuffersAndBitfield.TieredArena.Inv.spilled_no_underflow
#print axioms Varuna.BuffersAndBitfield.TieredArena.vtableAlloc_inv
#print axioms Varuna.BuffersAndBitfield.TieredArena.vtableResize_inv
#print axioms Varuna.BuffersAndBitfield.TieredArena.bug_witness_inner_shrink_exceeds_cap
