# Log priorities and delivery statistics

A debug burst could fill every slot and crowd out a later error. The daemon
now admits debug, info, warning and error records up to 96, 112, 120 and
128 slots per destination. Existing records stay in order. The terminal
client also reserves buffer space for higher severities.

[Delivery statistics](../docs/logging.md#monitoring-delivery) expose
cumulative losses by level, peak and current queue depth, completed writes
and destination health. A file-only stream that switches to stderr keeps
its counts under file. Polling cannot consume an overflow warning.

A simulated short write showed why a completion alone does not prove a
whole record was delivered. Tests now check record boundaries, partial
failure, repeated polls and 2,000 mixed-burst cases. Live checks on the
three Linux backends covered authenticated access, filtering, a full
device, a blocked reader and total output failure. A full error reserve
can still overflow. Watch changes in the counters between polls.

- `src/io/log_output.zig:72` reserves slots and `src/io/log_output.zig:106`
  advances the reporting cursor.
- `src/io/log_output.zig:204` counts completed records and
  `src/io/log_output.zig:280` accounts for a failed stream.
- `src/rpc/handlers.zig:209` serves the snapshot. `tests/api_endpoints_test.zig:895`
  checks authentication, polling and privacy. `tests/properties/logging.zig:8`
  checks that accepted and lost records add up.
