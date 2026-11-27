//! The host side of the driver socket.

use std::path::Path;

use anyhow::Context;
use at_a2a::{decode, encode, FromDriver, ToDriver};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::net::unix::{OwnedReadHalf, OwnedWriteHalf};
use tokio::net::UnixStream;

pub struct DriverClient {
    reader: DriverReader,
    writer: DriverWriter,
}

/// The receiving half; [`DriverReader::next`] is cancel-safe, so it can sit in a `select!`.
pub struct DriverReader {
    lines: Lines<BufReader<OwnedReadHalf>>,
}

pub struct DriverWriter {
    writer: OwnedWriteHalf,
}

impl DriverClient {
    pub async fn connect(path: &Path) -> anyhow::Result<Self> {
        let stream = UnixStream::connect(path)
            .await
            .with_context(|| format!("connect {}", path.display()))?;
        let (read, writer) = stream.into_split();
        Ok(Self {
            reader: DriverReader {
                lines: BufReader::new(read).lines(),
            },
            writer: DriverWriter { writer },
        })
    }

    pub fn into_split(self) -> (DriverReader, DriverWriter) {
        (self.reader, self.writer)
    }

    pub async fn send(&mut self, msg: &ToDriver) -> anyhow::Result<()> {
        self.writer.send(msg).await
    }

    pub async fn next(&mut self) -> anyhow::Result<Option<FromDriver>> {
        self.reader.next().await
    }
}

impl DriverWriter {
    pub async fn send(&mut self, msg: &ToDriver) -> anyhow::Result<()> {
        let line = encode(msg)?;
        self.writer.write_all(line.as_bytes()).await?;
        self.writer.flush().await?;
        Ok(())
    }
}

impl DriverReader {
    pub async fn next(&mut self) -> anyhow::Result<Option<FromDriver>> {
        let Some(line) = self.lines.next_line().await? else {
            return Ok(None);
        };
        let msg = decode(&line).with_context(|| format!("bad driver line: {line}"))?;
        Ok(Some(msg))
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use at_a2a::TaskId;
    use tokio::time::timeout;

    use super::*;
    use crate::agent::socket::listen;

    #[tokio::test]
    async fn client_round_trips() {
        let path = std::env::temp_dir().join(format!("redil-sock-{}-client", std::process::id()));
        let listener = timeout(Duration::from_secs(5), listen(&path))
            .await
            .expect("timeout")
            .expect("listen");
        let ready = FromDriver::Ready {
            harness: "h".into(),
            session: "s".into(),
            open: None,
        };
        let sent = ready.clone();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.expect("accept");
            stream
                .write_all(encode(&sent).expect("encode").as_bytes())
                .await
                .expect("write");
            let mut line = String::new();
            BufReader::new(stream)
                .read_line(&mut line)
                .await
                .expect("read");
            line
        });

        let mut client = timeout(Duration::from_secs(5), DriverClient::connect(&path))
            .await
            .expect("timeout")
            .expect("connect");
        let got = timeout(Duration::from_secs(5), client.next())
            .await
            .expect("timeout")
            .expect("next");
        assert_eq!(got, Some(ready));
        let cancel = ToDriver::Cancel {
            task: TaskId("t1".into()),
        };
        timeout(Duration::from_secs(5), client.send(&cancel))
            .await
            .expect("timeout")
            .expect("send");
        let line = timeout(Duration::from_secs(5), server)
            .await
            .expect("timeout")
            .expect("join");
        assert_eq!(decode::<ToDriver>(&line).expect("decode"), cancel);
        assert!(line.contains("\"cancel\""));
        std::fs::remove_file(&path).expect("cleanup");
    }

    #[tokio::test]
    async fn next_survives_being_dropped_mid_line() {
        let path = std::env::temp_dir().join(format!("redil-sock-{}-cancel", std::process::id()));
        let listener = timeout(Duration::from_secs(5), listen(&path))
            .await
            .expect("timeout")
            .expect("listen");
        let ready = FromDriver::Ready {
            harness: "h".into(),
            session: "s".into(),
            open: None,
        };
        let line = encode(&ready).expect("encode");
        let (head, tail) = line.split_at(line.len() / 2);
        let (head, tail) = (head.to_string(), tail.to_string());
        let (go, wait) = tokio::sync::oneshot::channel::<()>();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.expect("accept");
            stream.write_all(head.as_bytes()).await.expect("write");
            wait.await.expect("go");
            stream.write_all(tail.as_bytes()).await.expect("write");
            stream
        });

        let mut client = timeout(Duration::from_secs(5), DriverClient::connect(&path))
            .await
            .expect("timeout")
            .expect("connect");
        assert!(timeout(Duration::from_millis(200), client.next())
            .await
            .is_err());
        go.send(()).expect("go");
        let got = timeout(Duration::from_secs(5), client.next())
            .await
            .expect("timeout")
            .expect("next");
        assert_eq!(got, Some(ready));
        drop(server);
        std::fs::remove_file(&path).expect("cleanup");
    }
}
