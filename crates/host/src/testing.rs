//! Fixtures for tests that run a program the test wrote.

use std::path::Path;
use std::process::Command;

/// `body` at `path` as an executable script, written by a child process.
/// Tests run on threads of one process: while this one held the file open to
/// write it, a fork on another thread would carry the descriptor into its
/// child until that child execs, and running the script then fails with
/// `Text file busy`.
pub fn write_script(path: &Path, body: &str) {
    let source = path.with_extension("source");
    std::fs::write(&source, body).expect("the script's source");
    let installed = Command::new("install").arg("-m").arg("755").arg(&source).arg(path).status().expect("install runs");
    assert!(installed.success(), "install wrote {}", path.display());
}
