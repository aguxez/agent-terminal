//! A real `vb serve` for the opt-in tests that need one (`AT_TEST_VB`).

/// A `vb serve` a test started, with the folder it keeps its work in, and
/// the process is killed when the test's scope ends.
pub struct Served {
    // XDG_CONFIG_HOME is the process's: one served board at a time.
    _alone: std::sync::MutexGuard<'static, ()>,
    child: std::process::Child,
    dir: std::path::PathBuf,
    pub url: String,
}

impl Served {
    /// A board on a free loopback port, its log under `dir`, its token and
    /// its CLI's claim files under `dir/.xdg`.
    pub fn start(vb: &std::path::Path, dir: &std::path::Path) -> Self {
        static ALONE: std::sync::Mutex<()> = std::sync::Mutex::new(());
        let alone = ALONE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let port = {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
            listener.local_addr().expect("the port it took").port()
        };
        // The CLI's token and claim files live under XDG, and the host reads
        // the token from there too: this process points at the scratch dir.
        std::env::set_var("XDG_CONFIG_HOME", dir.join(".xdg"));
        let child = std::process::Command::new(vb)
            .args(["serve", "--port", &port.to_string(), "--dir"])
            .arg(dir.join(".board"))
            .args(["--no-open", "--no-inspect"])
            .current_dir(dir)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .expect("vb serve starts");
        Self { _alone: alone, child, dir: dir.to_owned(), url: format!("http://127.0.0.1:{port}/api/board") }
    }

    /// `vb <args>` against this board, as the profile it names.
    pub fn cli(&self, vb: &std::path::Path, args: &[&str]) -> String {
        let output = std::process::Command::new(vb)
            .args(args)
            .env("BOARD_URL", &self.url)
            .current_dir(&self.dir)
            .output()
            .expect("vb runs");
        assert!(
            output.status.success(),
            "vb {args:?} failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8_lossy(&output.stdout).into_owned()
    }

    pub async fn wait_ready(&self) {
        let http = reqwest::Client::new();
        for _ in 0..100 {
            if http.get(&self.url).send().await.is_ok_and(|response| response.status().is_success()) {
                return;
            }
            tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        }
        panic!("the board at {} did not answer", self.url);
    }
}

impl Drop for Served {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
