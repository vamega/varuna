//! Bugs in the daemon that the simulator finds and that are not fixed yet.
//!
//! While a switch is off, runs stay away from what triggers the bug, so that
//! they get further and find other things. When you fix a bug, delete its
//! switch here and what uses it. `--with NAME` turns one on, `--all` all.

pub const Known = struct {
    /// A move renames a file, and then the folder cannot be opened to sync it.
    /// The daemon takes the file for not moved and looks for it at the old
    /// place. Seed 94 when this was written.
    renamed_file_lost: bool = false,
};
