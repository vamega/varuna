//! Root of the combined test program that `zig build test` runs.
//!
//! One program compiles varuna once. A program per file would compile it again
//! for each. The focused steps in `build.zig` (`test-safety`, ...) still build
//! single files.

const std = @import("std");
const printReport = @import("logging").report;
const builtin = @import("builtin");
const fs = @import("fs_compat");

test {
    _ = @import("add_flags_test.zig");
    _ = @import("bound_socket_test.zig");
    _ = @import("adversarial_peer_test.zig");
    _ = @import("api_categories_test.zig");
    _ = @import("api_endpoints_test.zig");
    _ = @import("api_native_preview_test.zig");
    _ = @import("api_share_limits_test.zig");
    _ = @import("api_sync_export_test.zig");
    _ = @import("api_tracker_edits_test.zig");
    _ = @import("bencode_scanner_buggify_test.zig");
    _ = @import("bep52_torrents_test.zig");
    _ = @import("connection_status_test.zig");
    _ = @import("dht_krpc_buggify_test.zig");
    _ = @import("disk_failure_test.zig");
    _ = @import("disk_scheduler_test.zig");
    _ = @import("event_loop_health_test.zig");
    _ = @import("executor_lifetime_test.zig");
    _ = @import("importer_test.zig");
    _ = @import("io_backend_parity_test.zig");
    _ = @import("io_random_test.zig");
    _ = @import("io_uring_policy_test.zig");
    _ = @import("kqueue_mmap_io_test.zig");
    _ = @import("kqueue_posix_io_test.zig");
    _ = @import("magnet_test.zig");
    _ = @import("memory_safety_validation_test.zig");
    _ = @import("metadata_fetch_live_buggify_test.zig");
    _ = @import("metadata_fetch_test.zig");
    _ = @import("metadata_utp_test.zig");
    _ = @import("peer_mode_regression_test.zig");
    _ = @import("peer_rules_test.zig");
    _ = @import("piece_hash_lifecycle_test.zig");
    _ = @import("mse_vectors_test.zig");
    _ = @import("piece_tracker_property_test.zig");
    _ = @import("property.zig");
    _ = @import("utp_property_test.zig");
    _ = @import("dht_bootstrap_test.zig");
    _ = @import("dht_few_nodes_test.zig");
    _ = @import("utp_link_test.zig");
    _ = @import("utp_peer_test.zig");
    _ = @import("dht_many_torrents_test.zig");
    _ = @import("private_torrent_dht_test.zig");
    _ = @import("private_tracker_test.zig");
    _ = @import("recheck_buggify_test.zig");
    _ = @import("received_once_test.zig");
    _ = @import("redirects_test.zig");
    _ = @import("web_seed_files_test.zig");
    _ = @import("speed_limit_test.zig");
    _ = @import("recheck_test.zig");
    _ = @import("rpc_arena_buggify_test.zig");
    _ = @import("rpc_arena_test.zig");
    _ = @import("rpc_server_sim_test.zig");
    _ = @import("rpc_server_stress_test.zig");
    _ = @import("safety_test.zig");
    _ = @import("seed_serve_after_free_pieces_test.zig");
    _ = @import("sim_io_durability_test.zig");
    _ = @import("sim_mse_handshake_test.zig");
    _ = @import("sim_multi_source_eventloop_test.zig");
    _ = @import("sim_multi_source_protocol_test.zig");
    _ = @import("sim_peer_test.zig");
    _ = @import("sim_resume_backend_test.zig");
    _ = @import("restore_test.zig");
    _ = @import("side_by_side.zig");
    _ = @import("torrent_store_test.zig");
    _ = @import("torrent_store_crash_test.zig");
    _ = @import("sim_smart_ban_eventloop_test.zig");
    _ = @import("sim_executors_test.zig");
    _ = @import("sim_hostility_test.zig");
    _ = @import("sim_socketpair_test.zig");
    _ = @import("sim_swarm_test.zig");
    _ = @import("skipped_files_test.zig");
    _ = @import("storage_writer_live_buggify_test.zig");
    _ = @import("storage_writer_test.zig");
    _ = @import("sync_incremental_test.zig");
    _ = @import("torrent_session_test.zig");
    _ = @import("torrent_sync_test.zig");
    _ = @import("tracker_announce_test.zig");
    _ = @import("transfer_integration_test.zig");
    _ = @import("padding_files_test.zig");
    _ = @import("transport_disposition_test.zig");
    _ = @import("udp_tracker_test.zig");
    _ = @import("ut_metadata_buggify_test.zig");
    _ = @import("utp_bytestream_test.zig");
    _ = @import("web_seed_buggify_test.zig");
    if (builtin.os.tag == .linux) {
        _ = @import("bind_device_test.zig");
        _ = @import("epoll_mmap_io_test.zig");
        _ = @import("epoll_posix_io_test.zig");
    }
}

test "every test file is part of the combined program" {
    var dir = try fs.cwd().openDir("tests", .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    while (try it.next()) |entry| {
        if (!std.mem.endsWith(u8, entry.name, "_test.zig")) continue;
        // Has its own `main`; see `zig build soak-test`.
        if (std.mem.eql(u8, entry.name, "soak_test.zig")) continue;
        if (std.mem.indexOf(u8, @embedFile("all.zig"), entry.name) == null) {
            printReport("add tests/{s} to tests/all.zig\n", .{entry.name});
            return error.TestFileNotListed;
        }
    }
}
